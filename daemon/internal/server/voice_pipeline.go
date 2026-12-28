package server

import (
	"bytes"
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
	if snap.State != model.StateSpeaking && snap.State != model.StateApproval && snap.PendingApprovals == 0 && snap.Approval == nil {
		s.deps.Machine.SetState(model.StateSpeaking, "", emotion, 0, "", 0)
	}
	select {
	case ch <- sentence:
	case <-ctx.Done():
	}
}

func (s *Server) consumeSpeechQueue(ctx context.Context, gen uint64, sentences <-chan string, voiceID string, emotion model.Emotion, showcaseFlag *atomic.Bool) {
	s.consumeSpeechQueueWithControl(ctx, gen, sentences, voiceID, emotion, showcaseFlag, nil, "", 0, "chat")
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
	s.consumeSpeechQueueWithControl(ctx, gen, sentences, voiceID, emotion, showcaseFlag, nil, finalState, finalFallback, bubbleKind)
}

func (s *Server) consumeSpeechQueueWithControl(
	ctx context.Context,
	gen uint64,
	sentences <-chan string,
	voiceID string,
	emotion model.Emotion,
	showcaseFlag *atomic.Bool,
	ignoredFlag *atomic.Bool,
	finalState model.PetState,
	finalFallback time.Duration,
	bubbleKind string,
) {
	if strings.TrimSpace(bubbleKind) == "" {
		bubbleKind = "chat"
	}
	defer s.finishVoiceTurn(gen)
	first := true
	emittedAudio := false
	voiceID = voices.ResolveVoiceID(voiceID)
	speed := voiceSpeed(voiceID)
	var audioDoneAt time.Time
	recordHoldFrom := func(startAt time.Time, d time.Duration) {
		if d <= 0 {
			return
		}
		if audioDoneAt.Before(startAt) {
			audioDoneAt = startAt
		}
		audioDoneAt = audioDoneAt.Add(d)
	}
	recordHold := func(d time.Duration) {
		recordHoldFrom(time.Now(), d)
	}

	// Fast path: when full-duplex WS audio clients are connected, stream raw PCM16 frames directly over /ws/voice.
	// Emit stream_tts_end ONCE per turn (after all sentences finish, or via defer on cancel/interrupt).
	if s.voiceWS != nil && s.voiceWS.HasClients() && s.deps.VoiceProviders != nil {
		turnStreamStarted := false
		turnPCMBytes := 0
		turnEndEmitted := false
		degradedEmitted := false
		emitTurnStreamEnd := func(interrupted bool) {
			if !turnStreamStarted || turnEndEmitted {
				return
			}
			turnEndEmitted = true
			payload := map[string]any{
				"type":  "stream_tts_end",
				"gen":   gen,
				"bytes": turnPCMBytes,
			}
			if interrupted {
				payload["interrupted"] = true
			}
			s.voiceWS.BroadcastJSON(payload)
		}
		defer func() {
			if turnStreamStarted && !turnEndEmitted {
				emitTurnStreamEnd(ctx.Err() != nil || s.voiceGen.Load() != gen)
			}
		}()

		if bubbleKind == "report" {
			type reportClauseSynth struct {
				sentence   string
				spoken     string
				ttsEnabled bool
				pcm        []byte
				meta       voiceprovider.PCMStreamMeta
				sampleRate int
				channels   int
				bits       int
				streamErr  error
			}

			prefetchCtx, prefetchCancel := context.WithCancel(ctx)
			defer prefetchCancel()

			// Buffer each report clause's PCM completely before emitting stream_tts_start so
			// clients never experience mid-clause underruns under slow MLX RTF, while prefetching
			// clause N+1 in the background as clause N is delivered and played.
			prefetchCh := make(chan chan reportClauseSynth, 4)
			go func() {
				defer close(prefetchCh)
				for {
					if prefetchCtx.Err() != nil || s.voiceGen.Load() != gen {
						return
					}
					var (
						sentence string
						ok       bool
					)
					select {
					case <-prefetchCtx.Done():
						return
					case sentence, ok = <-sentences:
						if !ok {
							return
						}
					}
					if prefetchCtx.Err() != nil || s.voiceGen.Load() != gen {
						return
					}
					resCh := make(chan reportClauseSynth, 1)
					select {
					case prefetchCh <- resCh:
					case <-prefetchCtx.Done():
						return
					}

					cfgSnap := s.deps.ConfigStore.Get()
					if !cfgSnap.TTSEnabled {
						resCh <- reportClauseSynth{sentence: sentence, ttsEnabled: false}
						continue
					}
					spoken := voice.NormalizeForSpeech(sentence)
					if spoken == "" {
						spoken = sentence
					}
					streamSampleRate := 24000
					streamChannels := 1
					streamBits := 16
					var pcmBuf bytes.Buffer
					meta, streamErr := s.deps.VoiceProviders.StreamSynthesizePCMWithMeta(prefetchCtx, voiceprovider.TTSRequest{
						Text:    spoken,
						VoiceID: voiceID,
						Emotion: string(emotion),
						Speed:   speed,
					}, func(m voiceprovider.PCMStreamMeta) {
						if m.SampleRate > 0 {
							streamSampleRate = m.SampleRate
						}
						if m.Channels > 0 {
							streamChannels = m.Channels
						}
						if m.Bits > 0 {
							streamBits = m.Bits
						}
					}, func(chunk []byte) error {
						if prefetchCtx.Err() != nil || s.voiceGen.Load() != gen {
							return context.Canceled
						}
						if len(chunk) == 0 {
							return nil
						}
						_, _ = pcmBuf.Write(chunk)
						return nil
					})
					resCh <- reportClauseSynth{
						sentence:   sentence,
						spoken:     spoken,
						ttsEnabled: true,
						pcm:        pcmBuf.Bytes(),
						meta:       meta,
						sampleRate: streamSampleRate,
						channels:   streamChannels,
						bits:       streamBits,
						streamErr:  streamErr,
					}
				}
			}()

			for {
				if ctx.Err() != nil || s.voiceGen.Load() != gen {
					emitTurnStreamEnd(true)
					return
				}
				var (
					resCh chan reportClauseSynth
					ok    bool
				)
				select {
				case <-ctx.Done():
					emitTurnStreamEnd(true)
					return
				case resCh, ok = <-prefetchCh:
					if !ok {
						goto wsStreamDone
					}
				}
				var res reportClauseSynth
				select {
				case <-ctx.Done():
					emitTurnStreamEnd(true)
					return
				case res = <-resCh:
				}
				if ctx.Err() != nil || s.voiceGen.Load() != gen {
					emitTurnStreamEnd(true)
					return
				}
				sentence := res.sentence
				if !res.ttsEnabled || !s.deps.ConfigStore.Get().TTSEnabled {
					s.deps.Machine.ShowBubble(sentence, emotion, 7500, bubbleKind)
					continue
				}
				if res.streamErr == nil && len(res.pcm) > 0 {
					if res.meta.Degraded && !degradedEmitted {
						degradedEmitted = true
						s.emitVoiceDegraded("tts_cloud_fallback", "cloud", model.VoiceProviderLocal, gen)
					}
					sr := res.meta.SampleRate
					if sr <= 0 {
						sr = res.sampleRate
					}
					if sr <= 0 {
						sr = 24000
					}
					ch := res.meta.Channels
					if ch <= 0 {
						ch = res.channels
					}
					if ch <= 0 {
						ch = 1
					}
					bits := res.meta.Bits
					if bits <= 0 {
						bits = res.bits
					}
					if bits <= 0 {
						bits = 16
					}
					bps := bits / 8
					if bps <= 0 {
						bps = 2
					}
					chunkBytes := reportWSPCMChunkBytes
					if frameAlign := ch * bps; frameAlign > 1 {
						chunkBytes -= chunkBytes % frameAlign
						if chunkBytes <= 0 {
							chunkBytes = frameAlign
						}
					}

					sentenceStartAt := time.Now()
					turnStreamStarted = true
					s.deps.Machine.ShowBubble(sentence, emotion, 7000, "speech_sync")
					s.voiceWS.BroadcastJSON(map[string]any{
						"type":        "stream_tts_start",
						"id":          nextVoiceEventID("tts"),
						"gen":         gen,
						"sample_rate": sr,
						"channels":    ch,
						"bits":        bits,
						"text":        sentence,
						"emotion":     emotion,
						"voice_id":    voiceID,
						"kind":        bubbleKind,
						"interrupt":   first,
					})

					sentFrames := 0
					for off := 0; off < len(res.pcm); off += chunkBytes {
						if ctx.Err() != nil || s.voiceGen.Load() != gen {
							emitTurnStreamEnd(true)
							return
						}
						end := off + chunkBytes
						if end > len(res.pcm) {
							end = len(res.pcm)
						}
						s.voiceWS.BroadcastPCM(res.pcm[off:end])
						turnPCMBytes += end - off
						sentFrames++
					}
					sentencePCMBytes := len(res.pcm)
					audioDur := time.Duration(float64(sentencePCMBytes) / float64(sr*ch*bps) * float64(time.Second))
					dur := audioDur + 150*time.Millisecond
					log.Printf("voice tts_stream: gen=%d kind=%s voice=%s emotion=%s bytes=%d durMs=%d sr=%d buffered=true frames=%d degraded=%v text=%q spoken=%q",
						gen, bubbleKind, voiceID, emotion, sentencePCMBytes, audioDur.Milliseconds(), sr, sentFrames, res.meta.Degraded, sentence, res.spoken)
					recordHoldFrom(sentenceStartAt, dur)
					emittedAudio = true
					first = false
					continue
				}
				if res.streamErr != nil {
					log.Printf("voice tts_stream_err: gen=%d kind=%s voice=%s text=%q spoken=%q err=%v",
						gen, bubbleKind, voiceID, sentence, res.spoken, res.streamErr)
				}
				if ctx.Err() != nil || s.voiceGen.Load() != gen {
					emitTurnStreamEnd(true)
					return
				}
				// Streaming failed before audio output: fall back seamlessly to cached WAV SSE delivery.
				if id, wavDur, ok := s.synthesizeCached(ctx, sentence, voiceID, emotion, speed); ok {
					if wavDur > 0 {
						recordHold(wavDur + 200*time.Millisecond)
					}
					s.deps.Machine.ShowBubble(sentence, emotion, 7000, "speech_sync")
					log.Printf("voice tts_cached_fallback: gen=%d kind=%s voice=%s emotion=%s id=%s durMs=%d text=%q", gen, bubbleKind, voiceID, emotion, id, wavDur.Milliseconds(), sentence)
					s.broadcastAudioPlay(model.AudioPlayEvent{
						ID:        id,
						Gen:       int64(gen),
						URL:       "/audio/" + id + ".wav",
						Text:      sentence,
						Emotion:   emotion,
						Kind:      bubbleKind,
						Interrupt: first,
					})
					emittedAudio = true
					first = false
					continue
				}
				s.deps.Machine.ShowBubble(sentence, emotion, 7500, bubbleKind)
				if first {
					if cueDur := s.cuePlaybackDuration(model.CuePet, voiceID); cueDur > 0 {
						recordHold(cueDur + 150*time.Millisecond)
					}
					s.emitCueForVoiceWithGen(model.CuePet, voiceID, "", emotion, true, int64(gen))
					emittedAudio = true
					first = false
				}
			}
		} else {
			for {
				if ctx.Err() != nil || s.voiceGen.Load() != gen {
					emitTurnStreamEnd(true)
					return
				}
				var (
					sentence string
					ok       bool
				)
				select {
				case <-ctx.Done():
					emitTurnStreamEnd(true)
					return
				case sentence, ok = <-sentences:
					if !ok {
						goto wsStreamDone
					}
				}
				if ctx.Err() != nil || s.voiceGen.Load() != gen {
					emitTurnStreamEnd(true)
					return
				}
				cfg := s.deps.ConfigStore.Get()
				if !cfg.TTSEnabled {
					s.deps.Machine.ShowBubble(sentence, emotion, 7500, bubbleKind)
					continue
				}
				spoken := voice.NormalizeForSpeech(sentence)
				if spoken == "" {
					spoken = sentence
				}
				sentStart := false
				var sentenceStartAt time.Time
				sentencePCMBytes := 0
				streamSampleRate := 24000
				streamChannels := 1
				streamBits := 16
				emitStart := func() {
					if sentStart {
						return
					}
					sentStart = true
					sentenceStartAt = time.Now()
					turnStreamStarted = true
					s.deps.Machine.ShowBubble(sentence, emotion, 7000, "speech_sync")
					s.voiceWS.BroadcastJSON(map[string]any{
						"type":        "stream_tts_start",
						"id":          nextVoiceEventID("tts"),
						"gen":         gen,
						"sample_rate": streamSampleRate,
						"channels":    streamChannels,
						"bits":        streamBits,
						"text":        sentence,
						"emotion":     emotion,
						"voice_id":    voiceID,
						"kind":        bubbleKind,
						"interrupt":   first,
					})
				}
				meta, streamErr := s.deps.VoiceProviders.StreamSynthesizePCMWithMeta(ctx, voiceprovider.TTSRequest{
					Text:    spoken,
					VoiceID: voiceID,
					Emotion: string(emotion),
					Speed:   speed,
				}, func(m voiceprovider.PCMStreamMeta) {
					if m.SampleRate > 0 {
						streamSampleRate = m.SampleRate
					}
					if m.Channels > 0 {
						streamChannels = m.Channels
					}
					if m.Bits > 0 {
						streamBits = m.Bits
					}
				}, func(chunk []byte) error {
					if ctx.Err() != nil || s.voiceGen.Load() != gen {
						return context.Canceled
					}
					if len(chunk) == 0 {
						return nil
					}
					emitStart()
					if ctx.Err() != nil || s.voiceGen.Load() != gen {
						return context.Canceled
					}
					sentencePCMBytes += len(chunk)
					turnPCMBytes += len(chunk)
					s.voiceWS.BroadcastPCM(chunk)
					return nil
				})
				if ctx.Err() != nil || s.voiceGen.Load() != gen {
					emitTurnStreamEnd(true)
					return
				}
				if streamErr == nil && sentStart {
					if meta.Degraded && !degradedEmitted {
						degradedEmitted = true
						s.emitVoiceDegraded("tts_cloud_fallback", "cloud", model.VoiceProviderLocal, gen)
					}
					sr := meta.SampleRate
					if sr <= 0 {
						sr = streamSampleRate
					}
					ch := meta.Channels
					if ch <= 0 {
						ch = streamChannels
					}
					bps := meta.Bits / 8
					if bps <= 0 {
						bps = streamBits / 8
					}
					if bps <= 0 {
						bps = 2
					}
					audioDur := time.Duration(float64(sentencePCMBytes) / float64(sr*ch*bps) * float64(time.Second))
					dur := audioDur + 150*time.Millisecond
					log.Printf("voice tts_stream: gen=%d kind=%s voice=%s emotion=%s bytes=%d durMs=%d sr=%d degraded=%v text=%q spoken=%q",
						gen, bubbleKind, voiceID, emotion, sentencePCMBytes, audioDur.Milliseconds(), sr, meta.Degraded, sentence, spoken)
					if sentenceStartAt.IsZero() {
						recordHold(dur)
					} else {
						recordHoldFrom(sentenceStartAt, dur)
					}
					emittedAudio = true
					first = false
					continue
				}
				if streamErr != nil {
					log.Printf("voice tts_stream_err: gen=%d kind=%s voice=%s text=%q spoken=%q err=%v",
						gen, bubbleKind, voiceID, sentence, spoken, streamErr)
				}
				if ctx.Err() != nil || s.voiceGen.Load() != gen {
					emitTurnStreamEnd(true)
					return
				}
				// Streaming failed before audio output: fall back seamlessly to cached WAV SSE delivery.
				if id, wavDur, ok := s.synthesizeCached(ctx, sentence, voiceID, emotion, speed); ok {
					if wavDur > 0 {
						recordHold(wavDur + 200*time.Millisecond)
					}
					s.deps.Machine.ShowBubble(sentence, emotion, 7000, "speech_sync")
					log.Printf("voice tts_cached_fallback: gen=%d kind=%s voice=%s emotion=%s id=%s durMs=%d text=%q", gen, bubbleKind, voiceID, emotion, id, wavDur.Milliseconds(), sentence)
					s.broadcastAudioPlay(model.AudioPlayEvent{
						ID:        id,
						Gen:       int64(gen),
						URL:       "/audio/" + id + ".wav",
						Text:      sentence,
						Emotion:   emotion,
						Kind:      bubbleKind,
						Interrupt: first,
					})
					emittedAudio = true
					first = false
					continue
				}
				s.deps.Machine.ShowBubble(sentence, emotion, 7500, bubbleKind)
				if first {
					if cueDur := s.cuePlaybackDuration(model.CuePet, voiceID); cueDur > 0 {
						recordHold(cueDur + 150*time.Millisecond)
					}
					s.emitCueForVoiceWithGen(model.CuePet, voiceID, "", emotion, true, int64(gen))
					emittedAudio = true
					first = false
				}
			}
		}
	wsStreamDone:
		// All sentences finished streaming for this turn: emit stream_tts_end ONCE.
		emitTurnStreamEnd(ctx.Err() != nil || s.voiceGen.Load() != gen)
	} else {
		type synthResult struct {
			sentence string
			id       string
			wavDur   time.Duration
			ok       bool
		}
		// Parallel TTS prefetch pipeline: synthesizes sentence N+1 in MLX while sentence N is already playing!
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
				// Tag bubble as speech_sync so audio-capable clients synchronize text display with actual audio playback.
				s.deps.Machine.ShowBubble(sentence, emotion, 7000, "speech_sync")
				log.Printf("voice tts_cached: gen=%d kind=%s voice=%s emotion=%s id=%s durMs=%d text=%q", gen, bubbleKind, voiceID, emotion, sr.id, sr.wavDur.Milliseconds(), sentence)
				s.broadcastAudioPlay(model.AudioPlayEvent{
					ID:        sr.id,
					Gen:       int64(gen),
					URL:       "/audio/" + sr.id + ".wav",
					Cue:       "",
					Text:      sentence,
					Emotion:   emotion,
					Kind:      bubbleKind,
					Interrupt: first,
				})
				emittedAudio = true
				first = false
				continue
			}
			// Silent mode (TTS disabled) or TTS unavailable fallback: show normal text bubble directly.
			s.deps.Machine.ShowBubble(sentence, emotion, 7500, bubbleKind)
			if cfg.TTSEnabled && first {
				if cueDur := s.cuePlaybackDuration(model.CuePet, voiceID); cueDur > 0 {
					recordHold(cueDur + 150*time.Millisecond)
				}
				s.emitCueForVoiceWithGen(model.CuePet, voiceID, "", emotion, true, int64(gen))
				emittedAudio = true
				first = false
			}
		}
	}

	if ignoredFlag != nil && ignoredFlag.Load() {
		if ctx.Err() == nil && s.voiceGen.Load() == gen {
			snap := s.deps.Machine.Snapshot()
			if (snap.State == model.StateThinking || snap.State == model.StateSpeaking) &&
				snap.PendingApprovals == 0 && snap.Approval == nil {
				if len(snap.ActiveSessions) > 0 {
					s.deps.Machine.SetState(model.StateWorking, "", model.EmotionNeutral, 0, "", 0)
				} else {
					s.deps.Machine.SetState(model.StateIdle, "", model.EmotionNeutral, 0, "", 0)
				}
			}
			s.finishVoiceTurn(gen)
			s.emitVoiceTurnDoneEvent(gen, false, "ignored")
		}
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

	// Wait for queued audio playback to finish before leaving StateSpeaking so lip-sync
	// and speaking animation stay aligned with client playback (bounded to 90s for long L2 turns & cancelable on barge-in).
	if emittedAudio && !audioDoneAt.IsZero() {
		if !s.waitForAudioDone(ctx, gen, audioDoneAt, 90*time.Second) {
			return
		}
	}

	// Return cleanly from speaking to finalState (if set) or idle/working after playback finishes,
	// never overwriting an active approval prompt.
	if ctx.Err() == nil && s.voiceGen.Load() == gen {
		snap := s.deps.Machine.Snapshot()
		if snap.State == model.StateSpeaking && snap.PendingApprovals == 0 && snap.Approval == nil {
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

func (s *Server) synthesizeCached(ctx context.Context, text, voiceID string, emotion model.Emotion, speed float64) (string, time.Duration, bool) {
	voiceID = voices.ResolveVoiceID(voiceID)
	spoken := voice.NormalizeForSpeech(text)
	if spoken == "" {
		spoken = strings.TrimSpace(text)
	}
	if spoken == "" {
		return "", 0, false
	}
	providerID := model.VoiceProviderLocal
	if s.deps.ConfigStore != nil {
		vp := s.deps.ConfigStore.Get().VoiceProviders
		if vp.CloudEnabled && vp.TTSProvider != "" {
			providerID = vp.TTSProvider
		}
	}
	cacheKey := buildTTSCacheKey(voiceID, emotion, speed, providerID, spoken)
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
		// Never store local fallback audio under the cloud provider cache key.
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
	// 32 KiB per WS binary frame (even-aligned for PCM16 mono/stereo): even a 30s
	// 24kHz mono PCM16 report (1.44 MB) uses only 44 frames, safely under wsClientSendQueue (256).
	reportWSPCMChunkBytes = 32768
)

func (s *Server) isQuietMeetingMode() bool {
	return s.deps.Machine != nil && s.deps.Machine.IsInMeeting()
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
	// Ordered, bounded synchronous cancel of target:"tts" ONLY:
	// 1) Never sends target:"all", so concurrent /stt/transcribe is never aborted.
	// 2) Completes before returning to the caller, so a stale cancel from turn N can never
	//    arrive late and kill turn N+1's newly started /synthesize/stream.
	cancelCtx, c := context.WithTimeout(context.Background(), ttsCancelSyncTimeout)
	ttsMgr.CancelTarget(cancelCtx, "tts")
	c()
}

func (s *Server) beginVoiceTurn() (context.Context, uint64) {
	s.voiceMu.Lock()
	hadActive := s.voiceCancel != nil
	if s.voiceCancel != nil {
		s.voiceCancel()
	}
	gen := s.voiceGen.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	s.voiceCancel = cancel
	s.voiceMu.Unlock()

	s.clearPlayedProgress(0)

	if hadActive {
		if s.voiceWS != nil {
			s.voiceWS.DropPendingPCM()
		}
		s.cancelTTSOnlySync(s.deps.TTS)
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
	if s.voiceGen.Load() == gen && s.voiceCancel != nil {
		s.voiceCancel = nil
		s.voiceLastFinishedAt = time.Now()
	}
	s.voiceMu.Unlock()
	s.clearPlayedProgress(gen)
}

func (s *Server) cancelVoiceTurn() bool {
	_, wasActive, _ := s.cancelVoiceTurnForGen(0)
	return wasActive
}

func (s *Server) cancelVoiceTurnForGen(gen uint64) (prevGen uint64, wasActive bool, stale bool) {
	s.voiceMu.Lock()
	prevGen = s.voiceGen.Load()
	if gen > 0 && prevGen > 0 && gen < prevGen {
		s.voiceMu.Unlock()
		return prevGen, false, true
	}
	wasActive = s.voiceCancel != nil
	if s.voiceCancel != nil {
		s.voiceCancel()
		s.voiceCancel = nil
	}
	s.voiceGen.Add(1)
	s.voiceMu.Unlock()

	if wasActive {
		s.cancelTTSOnlySync(s.deps.TTS)
	}
	return prevGen, wasActive, false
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
	var (
		turnCtx context.Context
		turnGen uint64
	)
	if !wasDispatched {
		// Non-intrusive guard: background (non-dispatched) task reports must NEVER preempt
		// an active voice conversation, another ongoing report, or a just-finished voice turn.
		var (
			ok         bool
			skipReason string
		)
		turnCtx, turnGen, ok, skipReason = s.tryBeginBackgroundVoiceTurn()
		if !ok {
			log.Printf("voice task_report skipped: agent=%s wasDispatched=%v skipped_reason=%s text=%q",
				agentName, wasDispatched, skipReason, fallbackReportText)
			if skipReason == "active_voice_turn" {
				s.deps.Machine.ShowBubble(fallbackReportText, emotion, 7000, "report")
			} else if finalState != "" {
				snap := s.deps.Machine.Snapshot()
				if snap.State != model.StateSpeaking && snap.State != model.StateApproval && snap.PendingApprovals == 0 && snap.Approval == nil {
					s.deps.Machine.SetStateFromHook(finalState, fallbackReportText, emotion, 7000, "report", finalFallback)
				} else {
					s.deps.Machine.ShowBubble(fallbackReportText, emotion, 7000, "report")
				}
			} else {
				s.deps.Machine.ShowBubble(fallbackReportText, emotion, 7000, "report")
			}
			return
		}
		s.clearPlayedProgress(0)
	} else {
		// Dispatched task reports explicitly requested by the user can start their voice turn.
		turnCtx, turnGen = s.beginVoiceTurn()
	}
	s.reportGen.Store(turnGen)
	defer func() {
		s.reportGen.CompareAndSwap(turnGen, 0)
		s.finishVoiceTurn(turnGen)
	}()

	cfg := s.deps.ConfigStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	reportText := fallbackReportText
	summarizedOK := false

	if cfg.CompanionEnabled && s.deps.Companion != nil && strings.TrimSpace(rawForSummary) != "" {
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
			AgentName:     agentName,
			UserPrompt:    taskPrompt,
			RawOutput:     rawForSummary,
			IsError:       isErr,
			WasDispatched: wasDispatched,
		})
		sumCancel()
		if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
			return
		}
		if err == nil && strings.TrimSpace(summarized) != "" {
			reportText = summarized
			summarizedOK = true
		} else if err != nil {
			log.Printf("task report summarization failed (falling back): %v", err)
		}
	}

	if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
		return
	}

	rawPreview := strings.TrimSpace(rawForSummary)
	if runes := []rune(rawPreview); len(runes) > 100 {
		rawPreview = string(runes[:100]) + "..."
	}
	log.Printf("voice task_report: gen=%d agent=%s wasDispatched=%v isErr=%v summarized=%v pack=%s voice=%s text=%q rawPreview=%q",
		turnGen, agentName, wasDispatched, isErr, summarizedOK, cfg.PackID, cfg.VoiceID, reportText, rawPreview)

	ttsCtx, cancel := context.WithTimeout(turnCtx, reportTTSTimeout)
	defer cancel()

	if snap := s.deps.Machine.Snapshot(); snap.State != model.StateApproval && snap.PendingApprovals == 0 && snap.Approval == nil {
		s.deps.Machine.SetState(model.StateSpeaking, "", emotion, 0, "", 0)
	}

	clauses := agy.SplitSpeechClauses(reportText, reportMaxClauseRunes)
	if len(clauses) == 0 {
		clauses = []string{reportText}
	}
	sentCh := make(chan string, len(clauses))
	for _, c := range clauses {
		sentCh <- c
	}
	close(sentCh)

	s.consumeSpeechQueueWithFinalState(ttsCtx, turnGen, sentCh, cfg.VoiceID, emotion, nil, finalState, finalFallback, "report")
}
