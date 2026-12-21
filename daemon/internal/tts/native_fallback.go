package tts

import (
	"context"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

// synthesizeNativeOS generates WAV audio directly via built-in OS speech engines
// (Windows System.Speech SAPI or macOS say + afconvert) with zero Python/model dependencies.
func synthesizeNativeOS(ctx context.Context, text string, speed float64) ([]byte, error) {
	clean := strings.TrimSpace(text)
	if clean == "" {
		return nil, fmt.Errorf("%w: empty text", ErrUnavailable)
	}
	if speed <= 0 {
		speed = 1.0
	}

	switch runtime.GOOS {
	case "darwin":
		return synthesizeDarwinSay(ctx, clean, speed)
	case "windows":
		return synthesizeWindowsSAPI(ctx, clean, speed)
	default:
		return nil, fmt.Errorf("%w: no native OS TTS fallback on %s", ErrUnavailable, runtime.GOOS)
	}
}

func synthesizeDarwinSay(ctx context.Context, text string, speed float64) ([]byte, error) {
	sayBin, err := exec.LookPath("say")
	if err != nil {
		return nil, fmt.Errorf("%w: macOS say not found", ErrUnavailable)
	}
	afconvertBin, err := exec.LookPath("afconvert")
	if err != nil {
		return nil, fmt.Errorf("%w: macOS afconvert not found", ErrUnavailable)
	}

	tmpDir, err := os.MkdirTemp("", "agypet-native-tts-*")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmpDir)

	aiffPath := filepath.Join(tmpDir, "out.aiff")
	wavPath := filepath.Join(tmpDir, "out.wav")
	rate := int(math.Round(195 * speed))
	if rate < 120 {
		rate = 120
	}
	if rate > 300 {
		rate = 300
	}

	cmd := exec.CommandContext(ctx, sayBin, "-v", "Tingting", "-r", fmt.Sprintf("%d", rate), "-o", aiffPath, text)
	if err := cmd.Run(); err != nil {
		// Retry with system default voice if Tingting is not installed.
		cmd2 := exec.CommandContext(ctx, sayBin, "-r", fmt.Sprintf("%d", rate), "-o", aiffPath, text)
		if err2 := cmd2.Run(); err2 != nil {
			return nil, fmt.Errorf("%w: macOS say failed: %v", ErrUnavailable, err2)
		}
	}

	conv := exec.CommandContext(ctx, afconvertBin, "-f", "WAVE", "-d", "LEI16@24000", aiffPath, wavPath)
	if err := conv.Run(); err != nil {
		return nil, fmt.Errorf("%w: afconvert failed: %v", ErrUnavailable, err)
	}
	wav, err := os.ReadFile(wavPath)
	if err != nil || len(wav) < 44 {
		return nil, fmt.Errorf("%w: invalid wav output", ErrUnavailable)
	}
	return wav, nil
}

func synthesizeWindowsSAPI(ctx context.Context, text string, speed float64) ([]byte, error) {
	psBin, err := exec.LookPath("powershell")
	if err != nil {
		psBin, err = exec.LookPath("pwsh")
		if err != nil {
			return nil, fmt.Errorf("%w: powershell not found", ErrUnavailable)
		}
	}

	tmpDir, err := os.MkdirTemp("", "agypet-native-tts-*")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmpDir)

	wavPath := filepath.Join(tmpDir, "out.wav")
	sapiRate := int(math.Round((speed - 1.0) * 5.0))
	if sapiRate < -4 {
		sapiRate = -4
	}
	if sapiRate > 4 {
		sapiRate = 4
	}

	psScript := `
Add-Type -AssemblyName System.Speech
$s = New-Object System.Speech.Synthesis.SpeechSynthesizer
$s.Rate = [int]$env:AGY_TTS_RATE
$zh = $s.GetInstalledVoices() | Where-Object { $_.VoiceInfo.Culture.Name -like 'zh*' } | Select-Object -First 1
if ($zh) { $s.SelectVoice($zh.VoiceInfo.Name) }
$s.SetOutputToWaveFile($env:AGY_TTS_OUT)
$s.Speak($env:AGY_TTS_TEXT)
$s.Dispose()
`
	cmd := exec.CommandContext(ctx, psBin, "-NoProfile", "-NonInteractive", "-Command", psScript)
	cmd.Env = append(os.Environ(),
		"AGY_TTS_TEXT="+text,
		"AGY_TTS_OUT="+wavPath,
		fmt.Sprintf("AGY_TTS_RATE=%d", sapiRate),
	)
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("%w: windows SAPI failed: %v", ErrUnavailable, err)
	}
	wav, err := os.ReadFile(wavPath)
	if err != nil || len(wav) < 44 {
		return nil, fmt.Errorf("%w: invalid windows SAPI wav output", ErrUnavailable)
	}
	return wav, nil
}
