package server

import (
	"fmt"
	"log"
	"net/http"
	"strings"
	"sync/atomic"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

var voiceEventSeq atomic.Uint64

func nextVoiceEventID(prefix string) string {
	return fmt.Sprintf("%s-%d", prefix, voiceEventSeq.Add(1))
}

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
	s.broadcastEvent("audio_stop", model.AudioStopEvent{
		EventID: nextVoiceEventID("stop"),
		Reason:  reason,
	})
}

func (s *Server) emitVoiceDetailCard(card model.VoiceDetailCardEvent) {
	if strings.TrimSpace(card.ID) == "" {
		card.ID = fmt.Sprintf("card-%d", s.cardSeq.Add(1))
	}
	s.broadcastEvent("voice_detail_card", card)
}

func (s *Server) emitVoiceDegraded(reason, provider, fallback string, gen uint64) {
	eventID := nextVoiceEventID("deg")
	s.broadcastEvent("voice_degraded", map[string]any{
		"type":     "degraded",
		"event_id": eventID,
		"eventId":  eventID,
		"gen":      gen,
		"reason":   reason,
		"provider": provider,
		"fallback": fallback,
	})
}

func (s *Server) emitVoiceTurnDoneEvent(gen uint64, hasAudio bool, route string) {
	if s.voiceGen.Load() != gen {
		return
	}
	s.broadcastEvent("voice_turn_done", model.VoiceTurnDoneEvent{
		EventID:  nextVoiceEventID("done"),
		Gen:      gen,
		HasAudio: hasAudio,
		Route:    route,
	})
}

func (s *Server) emitCaptureRequest(ev model.CaptureRequestEvent) {
	if strings.TrimSpace(ev.EventID) == "" {
		ev.EventID = nextVoiceEventID("cap")
	}
	s.broadcastEvent("capture_request", ev)
}

func (s *Server) emitCaptureCancel(gen uint64, reason string) {
	s.broadcastEvent("capture_cancel", model.CaptureCancelEvent{
		EventID: nextVoiceEventID("capcancel"),
		Gen:     gen,
		Reason:  reason,
	})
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
	if audioURL == "" && strings.TrimSpace(text) == "" {
		return
	}
	log.Printf("voice cue: gen=%d cue=%s voice=%s url=%s interrupt=%v", gen, cue, voiceID, audioURL, interrupt)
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
