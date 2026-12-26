package server

import (
	"fmt"
	"net/http"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

// handleEvents streams SSE state snapshots, real-time events, and 25s heartbeats
// to connected clients via the shared sse.Hub.
func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) {
	if s.deps.Hub == nil {
		writeError(w, http.StatusServiceUnavailable, "sse hub unavailable")
		return
	}
	snap := s.deps.Machine.Snapshot()
	snap.Config = sanitizeConfigForClient(snap.Config)
	s.deps.Hub.ServeHTTP(w, r, snap)
}

func (s *Server) broadcastEvent(eventType string, payload any) {
	if s.deps.Hub == nil {
		return
	}
	s.deps.Hub.Broadcast(eventType, payload)
}

func (s *Server) broadcastAudioPlay(ev model.AudioPlayEvent) {
	s.broadcastEvent("audio_play", ev)
}

func (s *Server) broadcastAudioStop(reason string) {
	s.broadcastEvent("audio_stop", model.AudioStopEvent{Reason: reason})
	if s.voiceWS != nil {
		s.voiceWS.BroadcastJSON(map[string]any{
			"type":   "audio_stop",
			"reason": reason,
		})
	}
}

func (s *Server) broadcastDetailCard(card model.VoiceDetailCardEvent) {
	s.broadcastEvent("voice_detail_card", card)
	if s.voiceWS != nil {
		s.voiceWS.BroadcastJSON(map[string]any{
			"type":          "detail_card",
			"id":            card.ID,
			"gen":           card.Gen,
			"level":         card.Level,
			"title":         card.Title,
			"voice_summary": card.VoiceSummary,
			"markdown_body": card.MarkdownBody,
			"timestamp":     card.Timestamp,
		})
	}
}

func (s *Server) broadcastVoiceDegraded(reason, provider, fallback string) {
	payload := map[string]any{
		"type":     "degraded",
		"reason":   reason,
		"provider": provider,
		"fallback": fallback,
	}
	s.broadcastEvent("voice_degraded", payload)
	if s.voiceWS != nil {
		s.voiceWS.BroadcastJSON(payload)
	}
}

func (s *Server) broadcastLSStatusIfChanged() {
	if s.deps.Dispatcher == nil || s.deps.Hub == nil {
		return
	}
	cur := s.deps.Dispatcher.LSConnected()
	if s.lastLSConn.Swap(cur) != cur {
		s.deps.Hub.Broadcast("ls_status", map[string]any{
			"lsConnected": cur,
		})
	}
}

func (s *Server) emitVoiceTurnDone(gen uint64, hasAudio bool, route string) {
	if s.voiceGen.Load() != gen {
		return
	}
	s.broadcastEvent("voice_turn_done", model.VoiceTurnDoneEvent{
		Gen:      gen,
		HasAudio: hasAudio,
		Route:    route,
	})
	if s.voiceWS != nil {
		s.voiceWS.BroadcastJSON(map[string]any{
			"type":      "voice_turn_done",
			"gen":       gen,
			"hasAudio":  hasAudio,
			"has_audio": hasAudio,
			"route":     route,
		})
	}
}

func (s *Server) emitCue(cue model.Cue, text string, emotion model.Emotion, interrupt bool) {
	cfg := s.deps.ConfigStore.Get()
	s.emitCueForVoice(cue, cfg.VoiceID, text, emotion, interrupt)
}

func (s *Server) emitCueForVoice(cue model.Cue, voiceID, text string, emotion model.Emotion, interrupt bool) {
	s.emitCueForVoiceWithGen(cue, voiceID, text, emotion, interrupt, 0)
}

func (s *Server) emitCueForVoiceWithGen(cue model.Cue, voiceID, text string, emotion model.Emotion, interrupt bool, gen int64) {
	cfg := s.deps.ConfigStore.Get()
	if !cfg.TTSEnabled {
		return
	}
	audioURL := s.deps.AudioCache.CueURLForVoice(string(cue), voiceID)
	s.broadcastAudioPlay(model.AudioPlayEvent{
		ID:        fmt.Sprintf("cue-%d", s.audioSeq.Add(1)),
		Gen:       gen,
		URL:       audioURL,
		Cue:       string(cue),
		Text:      text,
		Emotion:   emotion,
		Interrupt: interrupt,
	})
}

func cueForEmotion(em model.Emotion) model.Cue {
	switch em {
	case model.EmotionJealous:
		return model.CueJealous
	case model.EmotionTsundere:
		return model.CuePoke
	case model.EmotionHappy:
		return model.CueHappy
	case model.EmotionWorried:
		return model.CueAlert
	default:
		return model.CuePet
	}
}
