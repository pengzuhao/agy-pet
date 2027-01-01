package server

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"log"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voice"
	"github.com/pengzuhao/agy-pet/daemon/internal/voiceprovider"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

func (s *Server) enqueueSentence(ctx context.Context, gen uint64, ch chan<- string, sentence string, emotion model.Emotion) {
	if ctx.Err() != nil || s.voiceGen.Load() != gen || strings.TrimSpace(sentence) == "" {
		return
	}
	snap := s.deps.Machine.Snapshot()
	if snap.State != model.StateSpeaking {
		s.deps.Machine.SetState(model.StateSpeaking, "", emotion, 0, "", 0)
	}
	select {
	case ch <- sentence:
	case <-ctx.Done():
	}
}

func (s *Server) consumeSpeechQueue(ctx context.Context, gen uint64, sentences <-chan string, voiceID string, emotion model.Emotion, showcaseFlag *atomic.Bool) {
	s.consumeSpeechQueueWithFinalState(ctx, gen, sentences, voiceID, emotion, showcaseFlag, "", 0, "chat")
}

func (s *Server) consumeSpeechQueueWithFinalState(
	ctx context.Context,
	gen uint64,
	sentences <-chan string,
	voiceID string,
	emotion model.Emotion,
	showcaseFlag *atomic.Bool,
	finalState model.PetState,
	finalFallback time.Duration,
	bubbleKind string,
) {
	s.consumeSpeechQueueWithSource(ctx, gen, sentences, voiceID, emotion, showcaseFlag, finalState, finalFallback, bubbleKind, model.BubbleSource{})
}

func (s *Server) consumeSpeechQueueWithSource(
	ctx context.Context,
	gen uint64,
	sentences <-chan string,
	voiceID string,
	emotion model.Emotion,
	showcaseFlag *atomic.Bool,
	finalState model.PetState,
	finalFallback time.Duration,
	bubbleKind string,
	src model.BubbleSource,
) {
	s.consumeSpeechQueueFull(ctx, gen, sentences, voiceID, emotion, showcaseFlag, nil, finalState, finalFallback, bubbleKind, src)
}

func (s *Server) consumeSpeechQueueFull(
	ctx context.Context,
	gen uint64,
	sentences <-chan string,
	voiceID string,
	emotion model.Emotion,
	showcaseFlag *atomic.Bool,
	captureFlag *atomic.Bool,
	finalState model.PetState,
	finalFallback time.Duration,
	bubbleKind string,
	src model.BubbleSource,
) {
	if strings.TrimSpace(bubbleKind) == "" {
		bubbleKind = "chat"
	}
	defer func() {
		if captureFlag == nil || !captureFlag.Load() {
			s.finishVoiceTurn(gen)
		}
	}()
	first := true
	emittedAudio := false
	voiceID = voices.ResolveVoiceID(voiceID)
	speed := voiceSpeed(voiceID)
	var audioDoneAt time.Time
	recordHold := func(d time.Duration) {
		if d <= 0 {
			return
		}
		now := time.Now()
		if audioDoneAt.Before(now) {
			audioDoneAt = now
		}
		audioDoneAt = audioDoneAt.Add(d)
	}

	type synthResult struct {
		sentence string
		id       string
		wavDur   time.Duration
		ok       bool
	}
	// Parallel TTS prefetch pipeline: synthesizes sentence N+1 while sentence N plays via SSE + /audio/tts-*.wav.
	prefetchCh := make(chan chan synthResult, 4)
	go func() {
		defer close(prefetchCh)
		for sentence := range sentences {
			if ctx.Err() != nil || s.voiceGen.Load() != gen {
				return
			}
			resCh := make(chan synthResult, 1)
			select {
			case prefetchCh <- resCh:
			case <-ctx.Done():
				return
			}
			sentCopy := sentence
			cfgSnap := s.deps.ConfigStore.Get()
			if !cfgSnap.TTSEnabled {
				resCh <- synthResult{sentence: sentCopy, ok: false}
				continue
			}
			id, wavDur, ok := s.synthesizeCached(ctx, sentCopy, voiceID, emotion, speed)
			resCh <- synthResult{sentence: sentCopy, id: id, wavDur: wavDur, ok: ok}
		}
	}()

	for resCh := range prefetchCh {
		var sr synthResult
		select {
		case sr = <-resCh:
		case <-ctx.Done():
			return
		}
		if ctx.Err() != nil || s.voiceGen.Load() != gen {
			return
		}
		sentence := sr.sentence
		cfg := s.deps.ConfigStore.Get()
		if cfg.TTSEnabled && sr.ok {
			if sr.wavDur > 0 {
				recordHold(sr.wavDur + 200*time.Millisecond)
			}
			s.deps.Machine.ShowBubbleWithSource(sentence, emotion, 7000, "speech_sync", src)
			log.Printf("voice tts_cached: gen=%d kind=%s voice=%s emotion=%s id=%s durMs=%d text=%q", gen, bubbleKind, voiceID, emotion, sr.id, sr.wavDur.Milliseconds(), sentence)
			s.broadcastAudioPlay(model.AudioPlayEvent{
				ID:             sr.id,
				Gen:            int64(gen),
				URL:            "/audio/" + sr.id + ".wav",
				Cue:            "",
				Text:           sentence,
				Emotion:        emotion,
				Kind:           bubbleKind,
				Interrupt:      first && bubbleKind != "report",
				ProjectName:    src.ProjectName,
				SessionTitle:   src.SessionTitle,
				AgentName:      src.AgentName,
				ConversationID: src.ConversationID,
			})
			emittedAudio = true
			first = false
			continue
		}
		s.deps.Machine.ShowBubbleWithSource(sentence, emotion, 7500, bubbleKind, src)
		if cfg.TTSEnabled && first {
			if cueDur := s.cuePlaybackDuration(model.CuePet, voiceID); cueDur > 0 {
				recordHold(cueDur + 150*time.Millisecond)
			}
			s.emitCueForVoiceWithGen(model.CuePet, voiceID, "", emotion, bubbleKind != "report", int64(gen))
			emittedAudio = true
			first = false
		}
	}

	if captureFlag != nil && captureFlag.Load() {
		return
	}

	if showcaseFlag != nil && showcaseFlag.Load() {
		if !s.waitForAudioDone(ctx, gen, audioDoneAt, 15*time.Second) {
			return
		}
		if ctx.Err() == nil && s.voiceGen.Load() == gen {
			s.deps.Machine.StartShowcase(s.activePackShowcaseOptions(0))
			s.finishVoiceTurn(gen)
			s.emitVoiceTurnDoneEvent(gen, emittedAudio, "showcase")
		}
		return
	}

	if emittedAudio && !audioDoneAt.IsZero() {
		if !s.waitForAudioDone(ctx, gen, audioDoneAt, 90*time.Second) {
			return
		}
	}

	if ctx.Err() == nil && s.voiceGen.Load() == gen {
		snap := s.deps.Machine.Snapshot()
		if snap.State == model.StateSpeaking {
			if finalState != "" {
				s.deps.Machine.SetState(finalState, "", emotion, 0, "", finalFallback)
			} else if len(snap.ActiveSessions) > 0 {
				s.deps.Machine.SetState(model.StateWorking, "", model.EmotionNeutral, 0, "", 0)
			} else {
				s.deps.Machine.SetState(model.StateIdle, "", model.EmotionNeutral, 0, "", 0)
			}
		}
		s.finishVoiceTurn(gen)
		s.emitVoiceTurnDoneEvent(gen, emittedAudio, "chat")
	}
}

func (s *Server) waitForAudioDone(ctx context.Context, gen uint64, audioDoneAt time.Time, maxWait time.Duration) bool {
	if ctx.Err() != nil || s.voiceGen.Load() != gen {
		return false
	}
	wait := time.Until(audioDoneAt)
	if wait <= 0 {
		return true
	}
	if maxWait > 0 && wait > maxWait {
		wait = maxWait
	}
	timer := time.NewTimer(wait)
	defer timer.Stop()
	var closeDone <-chan struct{}
	if s.closeCtx != nil {
		closeDone = s.closeCtx.Done()
	}
	select {
	case <-timer.C:
		return ctx.Err() == nil && s.voiceGen.Load() == gen
	case <-ctx.Done():
		return false
	case <-closeDone:
		return false
	}
}

func (s *Server) speakSingle(ctx context.Context, gen uint64, text, voiceID string, emotion model.Emotion, fallbackCue model.Cue, interrupt bool) bool {
	if ctx.Err() != nil || s.voiceGen.Load() != gen {
		return false
	}
	cfg := s.deps.ConfigStore.Get()
	if !cfg.TTSEnabled {
		return false
	}
	voiceID = voices.ResolveVoiceID(voiceID)
	speed := voiceSpeed(voiceID)
	if id, _, ok := s.synthesizeCached(ctx, text, voiceID, emotion, speed); ok {
		if ctx.Err() != nil || s.voiceGen.Load() != gen {
			return false
		}
		log.Printf("voice tts_single: gen=%d voice=%s emotion=%s id=%s text=%q", gen, voiceID, emotion, id, text)
		s.broadcastAudioPlay(model.AudioPlayEvent{
			ID:        id,
			Gen:       int64(gen),
			URL:       "/audio/" + id + ".wav",
			Cue:       "",
			Text:      text,
			Emotion:   emotion,
			Interrupt: interrupt,
		})
		return true
	}
	if ctx.Err() != nil || s.voiceGen.Load() != gen {
		return false
	}
	if fallbackCue != "" {
		s.emitCueForVoiceWithGen(fallbackCue, voiceID, "", emotion, interrupt, int64(gen))
		return true
	}
	return false
}

// buildTTSCacheKey incorporates voiceID, emotion, speed, custom reference audio fingerprint (mtime+size),
// provider id, generic preset CacheVersion, and normalized speech text so speed/voice-clone updates never
// hit stale cache entries.
func buildTTSCacheKey(voiceID string, emotion model.Emotion, speed float64, providerID, text string) string {
	voiceID = voices.ResolveVoiceID(voiceID)
	if speed <= 0 {
		speed = 1.0
	}
	cacheVer := "v4"
	refSig := "builtin"
	if preset, ok := voices.Get(voiceID); ok {
		if strings.TrimSpace(preset.CacheVersion) != "" {
			cacheVer = strings.TrimSpace(preset.CacheVersion)
		}
		if preset.IsCustom && strings.TrimSpace(preset.RefAudio) != "" {
			if info, err := os.Stat(preset.RefAudio); err == nil {
				h := sha256.Sum256([]byte(fmt.Sprintf("%s|%d|%d", preset.RefAudio, info.Size(), info.ModTime().UnixNano())))
				refSig = hex.EncodeToString(h[:8])
			}
		}
	}
	if providerID == "" {
		providerID = model.VoiceProviderLocal
	}
	return fmt.Sprintf("%s|%s|%.2f|%s|%s|%s|%s", voiceID, emotion, speed, refSig, providerID, cacheVer, text)
}

func ttsCacheKey(voiceID string, emotion model.Emotion, speed float64, text string) string {
	return buildTTSCacheKey(voiceID, emotion, speed, model.VoiceProviderLocal, text)
}

func (s *Server) resolveTTSSpokenAndKey(text, voiceID string, emotion model.Emotion, speed float64) (resolvedVoiceID, spoken, providerID, cacheKey string, ok bool) {
	resolvedVoiceID = voices.ResolveVoiceID(voiceID)
	spoken = voice.NormalizeForSpeech(text)
	if spoken == "" {
		spoken = strings.TrimSpace(text)
	}
	if spoken == "" {
		return resolvedVoiceID, "", "", "", false
	}
	providerID = model.VoiceProviderLocal
	if s.deps.ConfigStore != nil {
		vp := s.deps.ConfigStore.Get().VoiceProviders
		if vp.CloudEnabled && vp.TTSProvider != "" {
			providerID = vp.TTSProvider
		}
	}
	cacheKey = buildTTSCacheKey(resolvedVoiceID, emotion, speed, providerID, spoken)
	return resolvedVoiceID, spoken, providerID, cacheKey, true
}

func (s *Server) lookupCachedTTS(text, voiceID string, emotion model.Emotion, speed float64) (string, time.Duration, bool) {
	if s.deps.AudioCache == nil {
		return "", 0, false
	}
	_, _, _, cacheKey, ok := s.resolveTTSSpokenAndKey(text, voiceID, emotion, speed)
	if !ok {
		return "", 0, false
	}
	id, hit := s.deps.AudioCache.GetTTS(cacheKey)
	if !hit {
		return "", 0, false
	}
	var dur time.Duration
	if wav, exists := s.deps.AudioCache.Get(id); exists {
		dur = wavPlaybackDuration(wav)
	}
	return id, dur, true
}

func (s *Server) synthesizeCached(ctx context.Context, text, voiceID string, emotion model.Emotion, speed float64) (string, time.Duration, bool) {
	voiceID, spoken, providerID, cacheKey, ok := s.resolveTTSSpokenAndKey(text, voiceID, emotion, speed)
	if !ok {
		return "", 0, false
	}
	if id, ok := s.deps.AudioCache.GetTTS(cacheKey); ok {
		var dur time.Duration
		if wav, exists := s.deps.AudioCache.Get(id); exists {
			dur = wavPlaybackDuration(wav)
		}
		return id, dur, true
	}

	var wav []byte
	var degraded bool
	if s.deps.VoiceProviders != nil {
		res, err := s.deps.VoiceProviders.Synthesize(ctx, voiceprovider.TTSRequest{
			Text:    spoken,
			VoiceID: voiceID,
			Emotion: string(emotion),
			Speed:   speed,
		})
		if err != nil || len(res.WAV) == 0 {
			return "", 0, false
		}
		wav = res.WAV
		degraded = res.Degraded
	} else {
		var err error
		wav, err = s.deps.TTS.Synthesize(ctx, tts.SynthesizeRequest{
			Text:    spoken,
			VoiceID: voiceID,
			Emotion: string(emotion),
			Speed:   speed,
		})
		if err != nil || len(wav) == 0 {
			return "", 0, false
		}
	}
	storeKey := cacheKey
	if degraded {
		s.emitVoiceDegraded("tts_cloud_fallback", providerID, model.VoiceProviderLocal, s.voiceGen.Load())
		storeKey = buildTTSCacheKey(voiceID, emotion, speed, model.VoiceProviderLocal, spoken)
	}
	id := s.deps.AudioCache.PutTTS(storeKey, wav)
	return id, wavPlaybackDuration(wav), true
}

func (s *Server) runVoiceShowcase(ctx context.Context, gen uint64, cfg model.Config, p personas.Persona) {
	defer s.finishVoiceTurn(gen)
	if ctx.Err() != nil || s.voiceGen.Load() != gen {
		return
	}
	intro := p.PickLineForUser("showcase_start", cfg.UserNickname)
	emotion := p.EmotionForState(model.StateHappy)
	s.deps.Machine.SetState(model.StateSpeaking, intro, emotion, 5000, "chat", 0)

	var audioHold time.Duration
	if cfg.TTSEnabled && s.deps.TTS != nil && s.deps.TTS.Status() == tts.StatusReady {
		ttsCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		id, wavDur, ok := s.synthesizeCached(ttsCtx, intro, cfg.VoiceID, emotion, voiceSpeed(cfg.VoiceID))
		cancel()
		if ok && ctx.Err() == nil && s.voiceGen.Load() == gen {
			log.Printf("voice tts_showcase: gen=%d voice=%s emotion=%s id=%s text=%q", gen, cfg.VoiceID, emotion, id, intro)
			s.broadcastAudioPlay(model.AudioPlayEvent{
				ID:        id,
				Gen:       int64(gen),
				URL:       "/audio/" + id + ".wav",
				Cue:       "",
				Text:      intro,
				Emotion:   emotion,
				Interrupt: true,
			})
			if wavDur > 0 {
				audioHold = wavDur + 250*time.Millisecond
			}
		}
	}

	if cfg.TTSEnabled && audioHold == 0 && ctx.Err() == nil && s.voiceGen.Load() == gen {
		if cueDur := s.cuePlaybackDuration(model.CueHappy, cfg.VoiceID); cueDur > 0 {
			audioHold = cueDur + 150*time.Millisecond
		}
		s.emitCueForVoiceWithGen(model.CueHappy, cfg.VoiceID, "", emotion, true, int64(gen))
	}

	if audioHold > 0 {
		if audioHold > 4500*time.Millisecond {
			audioHold = 4500 * time.Millisecond
		}
		select {
		case <-time.After(audioHold):
		case <-ctx.Done():
			return
		}
	}

	if ctx.Err() != nil || s.voiceGen.Load() != gen {
		return
	}
	s.deps.Machine.StartShowcase(s.activePackShowcaseOptions(0))
	s.finishVoiceTurn(gen)
	s.emitVoiceTurnDoneEvent(gen, audioHold > 0, "showcase")
}

func (s *Server) cuePlaybackDuration(cue model.Cue, voiceID string) time.Duration {
	audioURL := s.deps.AudioCache.CueURLForVoice(string(cue), voiceID)
	if audioURL == "" {
		return 0
	}
	id := strings.TrimPrefix(audioURL, "/audio/")
	wav, ok := s.deps.AudioCache.Get(id)
	if !ok {
		return 0
	}
	return wavPlaybackDuration(wav)
}

func wavPlaybackDuration(wav []byte) time.Duration {
	if len(wav) < 44 || string(wav[0:4]) != "RIFF" || string(wav[8:12]) != "WAVE" {
		return 0
	}
	var byteRate uint32
	var dataSize uint32
	pos := 12
	for pos+8 <= len(wav) {
		chunkID := string(wav[pos : pos+4])
		chunkSize := binary.LittleEndian.Uint32(wav[pos+4 : pos+8])
		dataStart := pos + 8
		if chunkID == "fmt " && chunkSize >= 16 && dataStart+12 <= len(wav) {
			byteRate = binary.LittleEndian.Uint32(wav[dataStart+8 : dataStart+12])
		} else if chunkID == "data" {
			remaining := uint32(len(wav) - dataStart)
			if chunkSize == 0 || chunkSize > remaining {
				dataSize = remaining
			} else {
				dataSize = chunkSize
			}
			break
		}
		step := int(chunkSize)
		if step < 0 || dataStart+step > len(wav) {
			break
		}
		if step%2 == 1 {
			step++
		}
		pos = dataStart + step
	}
	if byteRate == 0 || dataSize == 0 {
		return 0
	}
	dur := time.Duration(float64(dataSize) / float64(byteRate) * float64(time.Second))
	if dur > 60*time.Second {
		return 60 * time.Second
	}
	return dur
}

func voiceSpeed(voiceID string) float64 {
	if preset, ok := voices.Get(voiceID); ok && preset.Speed > 0 {
		return preset.Speed
	}
	return 1.0
}

const (
	defaultTaskReportQuietCooldown = 3 * time.Second
	ttsCancelSyncTimeout           = 150 * time.Millisecond
	reportMaxClauseRunes           = 90
	reportTTSTimeout               = 60 * time.Second
	reportQueueMaxLen              = 32
	reportQueueMaxBgLen            = 3
	reportQueueGap                 = 350 * time.Millisecond
)

type queuedTaskReport struct {
	agentName          string
	isErr              bool
	wasDispatched      bool
	rawForSummary      string
	taskPrompt         string
	fallbackReportText string
	emotion            model.Emotion
	finalState         model.PetState
	finalFallback      time.Duration
	source             model.BubbleSource
}

func (s *Server) notifyVoiceDone() {
	if s.voiceDoneWake == nil {
		return
	}
	select {
	case s.voiceDoneWake <- struct{}{}:
	default:
	}
}

func (s *Server) hasPendingTaskReports() bool {
	s.reportQueueMu.Lock()
	n := len(s.reportQueue)
	s.reportQueueMu.Unlock()
	return n > 0
}

func (s *Server) clearPendingTaskReports() {
	s.reportQueueMu.Lock()
	s.reportQueue = nil
	s.reportQueueGen.Add(1)
	s.reportQueueMu.Unlock()
	if s.reportQueueWake != nil {
		select {
		case s.reportQueueWake <- struct{}{}:
		default:
		}
	}
}

func (s *Server) enqueueTaskReport(item queuedTaskReport) {
	if s.closeCtx != nil && s.closeCtx.Err() != nil {
		return
	}
	s.reportQueueMu.Lock()
	coalesced := false
	if convID := strings.TrimSpace(item.source.ConversationID); convID != "" {
		for i, existing := range s.reportQueue {
			if strings.TrimSpace(existing.source.ConversationID) == convID {
				item.wasDispatched = existing.wasDispatched || item.wasDispatched
				item.isErr = existing.isErr || item.isErr
				s.reportQueue[i] = item
				coalesced = true
				break
			}
		}
	}
	if !coalesced {
		if !item.wasDispatched && !item.isErr {
			bgCount := 0
			for _, existing := range s.reportQueue {
				if !existing.wasDispatched && !existing.isErr {
					bgCount++
				}
			}
			for bgCount >= reportQueueMaxBgLen {
				evicted := false
				for i, existing := range s.reportQueue {
					if !existing.wasDispatched && !existing.isErr {
						s.reportQueue = append(s.reportQueue[:i], s.reportQueue[i+1:]...)
						bgCount--
						evicted = true
						break
					}
				}
				if !evicted {
					break
				}
			}
		}
		if len(s.reportQueue) >= reportQueueMaxLen {
			s.reportQueue = append([]queuedTaskReport(nil), s.reportQueue[1:]...)
		}
		s.reportQueue = append(s.reportQueue, item)
	}
	qLen := len(s.reportQueue)
	s.reportQueueMu.Unlock()

	if coalesced {
		log.Printf("voice task_report coalesced: convID=%s project=%q queueLen=%d", item.source.ConversationID, item.source.ProjectName, qLen)
	} else if qLen > 1 || s.hasActiveVoiceTurn() {
		log.Printf("voice task_report queued: agent=%s project=%q queueLen=%d", item.agentName, item.source.ProjectName, qLen)
	}
	if s.reportQueueWake != nil {
		select {
		case s.reportQueueWake <- struct{}{}:
		default:
		}
	}
}

func (s *Server) popTaskReport() (queuedTaskReport, uint64, bool) {
	s.reportQueueMu.Lock()
	defer s.reportQueueMu.Unlock()
	if len(s.reportQueue) == 0 {
		return queuedTaskReport{}, s.reportQueueGen.Load(), false
	}
	item := s.reportQueue[0]
	s.reportQueue = s.reportQueue[1:]
	if len(s.reportQueue) == 0 {
		s.reportQueue = nil
	}
	return item, s.reportQueueGen.Load(), true
}

func (s *Server) waitVoiceIdleOrWake() (closed bool) {
	for {
		if s.closeCtx != nil && s.closeCtx.Err() != nil {
			return true
		}
		if !s.hasActiveVoiceTurn() || !s.hasPendingTaskReports() {
			return false
		}
		waitTimer := time.NewTimer(100 * time.Millisecond)
		if s.closeCtx != nil {
			select {
			case <-s.closeCtx.Done():
				waitTimer.Stop()
				return true
			case <-s.voiceDoneWake:
				waitTimer.Stop()
			case <-s.reportQueueWake:
				waitTimer.Stop()
			case <-waitTimer.C:
			}
		} else {
			select {
			case <-s.voiceDoneWake:
				waitTimer.Stop()
			case <-s.reportQueueWake:
				waitTimer.Stop()
			case <-waitTimer.C:
			}
		}
	}
}

func (s *Server) runTaskReportWorker() {
	for {
		if s.closeCtx != nil && s.closeCtx.Err() != nil {
			return
		}
		if !s.hasPendingTaskReports() {
			if s.closeCtx == nil {
				return
			}
			select {
			case <-s.closeCtx.Done():
				return
			case <-s.reportQueueWake:
				continue
			}
		}
		if s.waitVoiceIdleOrWake() {
			return
		}
		if s.hasActiveVoiceTurn() {
			continue
		}
		item, queueGen, ok := s.popTaskReport()
		if !ok {
			continue
		}
		if s.closeCtx != nil && s.closeCtx.Err() != nil {
			return
		}
		s.executeQueuedTaskReport(item, queueGen)
		if s.hasPendingTaskReports() && (s.closeCtx == nil || s.closeCtx.Err() == nil) {
			gapTimer := time.NewTimer(reportQueueGap)
			if s.closeCtx != nil {
				select {
				case <-s.closeCtx.Done():
					gapTimer.Stop()
					return
				case <-gapTimer.C:
				}
			} else {
				<-gapTimer.C
			}
		}
	}
}

// claimSequentialReportTurn waits for any active voice turn to finish naturally without
// interrupting or canceling it, then claims the next turn generation atomically.
func (s *Server) claimSequentialReportTurn(queueGen uint64) (context.Context, uint64, bool) {
	for {
		if s.closeCtx != nil && s.closeCtx.Err() != nil {
			return nil, 0, false
		}
		if s.reportQueueGen.Load() != queueGen {
			return nil, 0, false
		}
		s.voiceMu.Lock()
		if s.reportQueueGen.Load() != queueGen {
			s.voiceMu.Unlock()
			return nil, 0, false
		}
		if s.voiceCancel == nil {
			baseCtx := context.Background()
			if s.closeCtx != nil {
				baseCtx = s.closeCtx
			}
			gen := s.voiceGen.Add(1)
			ctx, cancel := context.WithCancel(baseCtx)
			s.voiceCancel = cancel
			s.voiceMu.Unlock()
			return ctx, gen, true
		}
		s.voiceMu.Unlock()

		waitTimer := time.NewTimer(100 * time.Millisecond)
		if s.closeCtx != nil {
			select {
			case <-s.closeCtx.Done():
				waitTimer.Stop()
				return nil, 0, false
			case <-s.voiceDoneWake:
				waitTimer.Stop()
			case <-waitTimer.C:
			}
		} else {
			select {
			case <-s.voiceDoneWake:
				waitTimer.Stop()
			case <-waitTimer.C:
			}
		}
	}
}

func (s *Server) hasActiveVoiceTurn() bool {
	s.voiceMu.Lock()
	active := s.voiceCancel != nil
	s.voiceMu.Unlock()
	return active
}

func (s *Server) cancelTTSOnlySync(ttsMgr *tts.Manager) {
	if ttsMgr == nil {
		return
	}
	cancelCtx, c := context.WithTimeout(context.Background(), ttsCancelSyncTimeout)
	ttsMgr.CancelTarget(cancelCtx, "tts")
	c()
}

func (s *Server) beginVoiceTurn() (context.Context, uint64) {
	s.cancelPendingCapture("barge_in")
	s.voiceMu.Lock()
	hadActive := s.voiceCancel != nil
	if s.voiceCancel != nil {
		s.voiceCancel()
	}
	gen := s.voiceGen.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	s.voiceCancel = cancel
	s.voiceMu.Unlock()

	if hadActive {
		s.cancelTTSOnlySync(s.deps.TTS)
		if s.deps.Hub != nil {
			s.deps.Hub.Broadcast("audio_stop", model.AudioStopEvent{Reason: "new_turn"})
		}
	}
	return ctx, gen
}

// tryBeginBackgroundVoiceTurn atomically claims a voice turn ONLY when no voice turn is
// currently active and no voice turn just finished within the quiet cooldown window.
func (s *Server) tryBeginBackgroundVoiceTurn() (ctx context.Context, gen uint64, ok bool, skipReason string) {
	s.voiceMu.Lock()
	defer s.voiceMu.Unlock()
	if s.voiceCancel != nil {
		return nil, 0, false, "active_voice_turn"
	}
	cooldown := s.taskReportQuietCooldown
	if cooldown <= 0 {
		cooldown = defaultTaskReportQuietCooldown
	}
	if !s.voiceLastFinishedAt.IsZero() && time.Since(s.voiceLastFinishedAt) < cooldown {
		return nil, 0, false, "recent_voice_turn"
	}
	gen = s.voiceGen.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	s.voiceCancel = cancel
	return ctx, gen, true, ""
}

func (s *Server) finishVoiceTurn(gen uint64) {
	s.voiceMu.Lock()
	finished := false
	if s.voiceGen.Load() == gen && s.voiceCancel != nil {
		s.voiceCancel = nil
		s.voiceLastFinishedAt = time.Now()
		finished = true
	}
	s.voiceMu.Unlock()
	if finished {
		s.notifyVoiceDone()
	}
}

func (s *Server) cancelVoiceTurn() bool {
	s.clearPendingTaskReports()
	s.cancelPendingCapture("stop")
	s.voiceMu.Lock()
	wasActive := s.voiceCancel != nil
	if s.voiceCancel != nil {
		s.voiceCancel()
		s.voiceCancel = nil
	}
	s.voiceGen.Add(1)
	s.voiceMu.Unlock()

	if wasActive {
		s.cancelTTSOnlySync(s.deps.TTS)
		if s.deps.Hub != nil {
			s.deps.Hub.Broadcast("audio_stop", model.AudioStopEvent{Reason: "canceled"})
		}
		s.notifyVoiceDone()
	}
	return wasActive
}

func (s *Server) isReportSpeaking() bool {
	rg := s.reportGen.Load()
	return rg != 0 && s.voiceGen.Load() == rg
}

func (s *Server) speakTaskReport(
	agentName string,
	isErr, wasDispatched bool,
	rawForSummary, taskPrompt, fallbackReportText string,
	emotion model.Emotion,
	finalState model.PetState,
	finalFallback time.Duration,
) {
	s.enqueueTaskReport(queuedTaskReport{
		agentName:          agentName,
		isErr:              isErr,
		wasDispatched:      wasDispatched,
		rawForSummary:      rawForSummary,
		taskPrompt:         taskPrompt,
		fallbackReportText: fallbackReportText,
		emotion:            emotion,
		finalState:         finalState,
		finalFallback:      finalFallback,
		source:             model.BubbleSource{AgentName: agentName},
	})
}

func (s *Server) executeQueuedTaskReport(item queuedTaskReport, queueGen uint64) {
	turnCtx, turnGen, ok := s.claimSequentialReportTurn(queueGen)
	if !ok {
		return
	}
	s.reportGen.Store(turnGen)
	defer func() {
		s.reportGen.CompareAndSwap(turnGen, 0)
		s.finishVoiceTurn(turnGen)
	}()
	if s.reportQueueGen.Load() != queueGen {
		return
	}

	cfg := s.deps.ConfigStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	reportText := item.fallbackReportText
	summarizedOK := false

	if !cfg.TTSEnabled {
		s.deps.Machine.ShowBubbleWithSource(reportText, item.emotion, 9000, "report", item.source)
		return
	}

	if cfg.CompanionEnabled && s.deps.Companion != nil && strings.TrimSpace(item.rawForSummary) != "" {
		packSelfName := ""
		if s.deps.PackLoader != nil {
			if pk, ok := s.deps.PackLoader.Get(cfg.PackID); ok {
				packSelfName = pk.SelfName
			}
		}
		sumCtx, sumCancel := context.WithTimeout(turnCtx, 15*time.Second)
		summarized, err := s.deps.Companion.SummarizeTaskReport(sumCtx, agy.TaskReportSummaryRequest{
			PackSelfName:  packSelfName,
			PersonaName:   p.Name,
			PersonaTraits: p.CoreTraits,
			UserNickname:  cfg.UserNickname,
			AgentName:     item.agentName,
			ProjectName:   item.source.ProjectName,
			SessionTitle:  item.source.SessionTitle,
			UserPrompt:    item.taskPrompt,
			RawOutput:     item.rawForSummary,
			IsError:       item.isErr,
			WasDispatched: item.wasDispatched,
		})
		sumCancel()
		if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
			return
		}
		if err == nil && strings.TrimSpace(summarized) != "" {
			reportText = prependProjectToReportFallback(item.source.ProjectName, summarized)
			summarizedOK = true
		} else if err != nil {
			log.Printf("task report summarization failed (falling back): %v", err)
		}
	}

	if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
		return
	}

	rawPreview := strings.TrimSpace(item.rawForSummary)
	if runes := []rune(rawPreview); len(runes) > 100 {
		rawPreview = string(runes[:100]) + "..."
	}
	log.Printf("voice task_report: gen=%d agent=%s project=%q wasDispatched=%v isErr=%v summarized=%v pack=%s voice=%s text=%q rawPreview=%q",
		turnGen, item.agentName, item.source.ProjectName, item.wasDispatched, item.isErr, summarizedOK, cfg.PackID, cfg.VoiceID, reportText, rawPreview)

	ttsCtx, cancel := context.WithTimeout(turnCtx, reportTTSTimeout)
	defer cancel()

	s.deps.Machine.SetState(model.StateSpeaking, "", item.emotion, 0, "", 0)

	clauses := agy.SplitSpeechClauses(reportText, reportMaxClauseRunes)
	if len(clauses) == 0 {
		clauses = []string{reportText}
	}
	sentCh := make(chan string, len(clauses))
	for _, c := range clauses {
		sentCh <- c
	}
	close(sentCh)

	finalStateForItem := item.finalState
	finalFallbackForItem := item.finalFallback
	if s.hasPendingTaskReports() {
		finalStateForItem = ""
		finalFallbackForItem = 0
	}

	s.consumeSpeechQueueWithSource(ttsCtx, turnGen, sentCh, cfg.VoiceID, item.emotion, nil, finalStateForItem, finalFallbackForItem, "report", item.source)
}
