package voiceprovider

import (
	"context"
	"errors"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
)

// LocalProvider delegates STT and TTS to the local Apple Silicon MLX voice-engine via tts.Manager.
type LocalProvider struct {
	mgrFn func() *tts.Manager
}

// NewLocalProvider wraps an existing tts.Manager as the default local provider.
func NewLocalProvider(mgr *tts.Manager) *LocalProvider {
	return &LocalProvider{mgrFn: func() *tts.Manager { return mgr }}
}

// NewLocalProviderFunc wraps a dynamic tts.Manager accessor as the default local provider.
func NewLocalProviderFunc(fn func() *tts.Manager) *LocalProvider {
	return &LocalProvider{mgrFn: fn}
}

func (l *LocalProvider) manager() *tts.Manager {
	if l == nil || l.mgrFn == nil {
		return nil
	}
	return l.mgrFn()
}

func (l *LocalProvider) ID() string {
	return model.VoiceProviderLocal
}

func (l *LocalProvider) Transcribe(ctx context.Context, req STTRequest) (STTResult, error) {
	mgr := l.manager()
	if mgr == nil {
		return STTResult{}, errors.New("local voice engine unavailable")
	}
	res, err := mgr.TranscribeWithOptions(ctx, req.Audio, tts.TranscribeOptions{
		Backend:     req.Backend,
		Language:    req.Language,
		Hotwords:    req.Hotwords,
		PackID:      req.PackID,
		SampleRate:  req.SampleRate,
		ContentType: req.ContentType,
		SessionID:   req.SessionID,
		Source:      req.Source,
		NeuralVAD:        req.NeuralVAD,
		SpeakerLock:      req.SpeakerLock,
		GuestBypass:      req.GuestBypass,
		GuestWakeEnabled: req.GuestWakeEnabled,
		GuestWakeWords:   req.GuestWakeWords,
		OverlapSep:       req.OverlapSep,
		LockMode:         req.LockMode,
		AllowEnroll:      req.AllowEnroll,
	})
	if err != nil {
		return STTResult{}, err
	}
	return STTResult{
		OK:                res.OK,
		Text:              res.Text,
		RawText:           res.RawText,
		Backend:           res.Backend,
		Engine:            res.Engine,
		Provider:          model.VoiceProviderLocal,
		Language:          res.Language,
		DurationSec:       res.DurationSec,
		DurationMs:        res.DurationMs,
		TrimmedMs:         res.TrimmedMs,
		LatencyMs:         res.LatencyMs,
		Degraded:          res.Degraded,
		Filtered:          res.Filtered,
		FilterReason:      res.FilterReason,
		HasSpeech:         res.HasSpeech,
		SpeechSec:         res.SpeechSec,
		SpeechRatio:       res.SpeechRatio,
		SpeakerScore:      res.SpeakerScore,
		Threshold:         res.Threshold,
		LockState:         res.LockState,
		EnrolledSpeechSec: res.EnrolledSpeechSec,
		RejectedStreak:    res.RejectedStreak,
		OwnerEnrolled:     res.OwnerEnrolled,
		OwnerSpeechSec:    res.OwnerSpeechSec,
		LockSource:        res.LockSource,
		GuestWakeMatched:  res.GuestWakeMatched,
		OverlapSliced:     res.OverlapSliced,
		TSEApplied:           res.TSEApplied,
		TSEBackend:           res.TSEBackend,
		TSELatencyMs:         res.TSELatencyMs,
		MultiSpeakerDetected: res.MultiSpeakerDetected,
		DistinctSpeakers:     res.DistinctSpeakers,
	}, nil
}

func (l *LocalProvider) Synthesize(ctx context.Context, req TTSRequest) (TTSResult, error) {
	mgr := l.manager()
	if mgr == nil {
		return TTSResult{}, errors.New("local voice engine unavailable")
	}
	wav, err := mgr.Synthesize(ctx, tts.SynthesizeRequest{
		Text:    req.Text,
		VoiceID: req.VoiceID,
		Emotion: req.Emotion,
		Speed:   req.Speed,
	})
	if err != nil {
		return TTSResult{}, err
	}
	return TTSResult{
		WAV:      wav,
		Provider: model.VoiceProviderLocal,
	}, nil
}

func (l *LocalProvider) StreamSynthesizePCM(ctx context.Context, req TTSRequest, onChunk func([]byte) error) (PCMStreamMeta, error) {
	return l.StreamSynthesizePCMWithMeta(ctx, req, nil, onChunk)
}

func (l *LocalProvider) StreamSynthesizePCMWithMeta(ctx context.Context, req TTSRequest, onMeta func(PCMStreamMeta), onChunk func([]byte) error) (PCMStreamMeta, error) {
	mgr := l.manager()
	if mgr == nil {
		return PCMStreamMeta{}, errors.New("local voice engine unavailable")
	}
	var wrappedMeta func(tts.PCMStreamMeta)
	if onMeta != nil {
		wrappedMeta = func(m tts.PCMStreamMeta) {
			onMeta(PCMStreamMeta{
				SampleRate: m.SampleRate,
				Channels:   m.Channels,
				Bits:       m.Bits,
				Provider:   model.VoiceProviderLocal,
			})
		}
	}
	meta, err := mgr.StreamSynthesizePCMWithMeta(ctx, tts.SynthesizeRequest{
		Text:    req.Text,
		VoiceID: req.VoiceID,
		Emotion: req.Emotion,
		Speed:   req.Speed,
	}, wrappedMeta, onChunk)
	if err != nil {
		return PCMStreamMeta{}, err
	}
	return PCMStreamMeta{
		SampleRate: meta.SampleRate,
		Channels:   meta.Channels,
		Bits:       meta.Bits,
		Provider:   model.VoiceProviderLocal,
	}, nil
}
