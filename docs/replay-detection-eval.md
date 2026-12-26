# Physical Access (PA) Loudspeaker Replay Detection under macOS VPIO — Empirical Evaluation

> **Scope**: Track 2 evaluation of distinguishing **external device loudspeaker playback** (phone, another laptop, TV, or desk speaker playing speech in the same room — outside local AEC loopback) from **live near-field human speech** after macOS `VoiceProcessingIO` (VPIO) front-end processing.
>
> **Status**: Standalone CPU-only prototype (`voice-engine/replay_detector.py`), unit tests (`voice-engine/test_replay_detector.py`), and reproducible benchmark/recording CLI (`scripts/eval_replay_vpio.py`) complete. **Not yet wired into `speaker_gate.py`** pending real-room MacBook VPIO calibration.

---

## 1. Executive Summary & Go / No-Go Recommendation

| Question | Verdict | Rationale |
|---|---|---|
| Can a CPU-only acoustic PA module run safely alongside TEN-VAD + CAM++ without touching MLX Metal? | **GO** | Pure NumPy FFT (`acoustic_pa_v1`), zero new dependencies, **2.35 ms p50 / 2.79 ms p95** latency on 2.6 s utterances. |
| Should acoustic PA be used as a **hard solo rejector**? | **NO-GO** | Even in simulation, a close desk speaker (`near_desk_spk`) has **27.3% EER**; real Apple VPIO neural dereverb/denoise and echoey rooms will narrow margins further. Hard rejection risks unacceptable live-user false rejects. |
| Should `soft_threshold_boost()` (`+0.00` to `+0.08` CAM++ cosine bump) be wired into `speaker_gate.py`? | **CONDITIONAL GO (Opt-In Experimental Only)** | In simulated VPIO tests across 13 public voices, owner-calibrated `soft_threshold_boost` achieved **0.0% false boost on live speech** while boosting **63.6% of replay clips** (**90.9%** phone, **69.7%** TV, **66.7%** laptop). Wire behind an **opt-in flag** only after running the 2-minute real MacBook VPIO capture (`eval_replay_vpio.py record` + `eval`) to confirm `<2%` live boost rate on real VPIO audio. |

---

## 2. Environment & Lightweight PA ONNX Feasibility Audit

### 2.1 Audited Runtime Environment
Inspected `"/Users/penghao/Library/Application Support/AgyPet/runtime/venv/bin/python"` (`Python 3.12.16`):

| Package / Tool | Status | Version / Notes |
|---|---|---|
| `numpy` | Installed | `2.5.5` |
| `scipy` | Installed | `1.18.1` (detector also degrades cleanly to pure `numpy` FFT/interp if absent) |
| `sherpa_onnx` | Installed | `2.0.4` (internal C++ ORT for fixed VAD/CAM++/ASR/TTS APIs only) |
| `soundfile` / `sounddevice` | Installed | `0.14.0` / `0.5.6` |
| `mlx` | Installed | Reserved for TTS/ASR on Apple Silicon GPU — **never touched by replay detection** |
| `onnxruntime` (generic Python) | **Missing** | Not installed in runtime venv |
| `torch` / `torchaudio` / `librosa` / `sklearn` | **Missing** | Not installed (avoiding multi-GB deps) |
| macOS CLI audio tools | Installed | `/opt/homebrew/bin/ffmpeg`, `/opt/homebrew/bin/sox`, `/opt/homebrew/bin/rec` |

Existing models in `voice-engine/models/` and `~/Library/Application Support/AgyPet/models/`:
- `ten-vad.onnx` (332 KB)
- `3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx` (28.3 MB)
- `kokoro-int8-multi-lang-v1_1/`, `qwen3-asr-0.6b-8bit/`, `qwen3-tts-base/`

### 2.2 Why Pre-Trained ASVspoof PA ONNX Models Are Not Drop-In Ready Today
1. **No `sherpa-onnx` PA anti-spoofing API**: `sherpa-onnx` exposes VAD, speaker embeddings, ASR, TTS, diarization, and audio tagging, but does **not** ship a Physical Access (PA) anti-spoofing model or generic tensor execution API.
2. **Ecosystem gap (LA vs. PA & PyTorch vs. ONNX)**: Open-source ASVspoof 2019/2021 PA baselines (LCNN+LFCC, RawNet2, AASIST) are published primarily as PyTorch `.pth` checkpoints (e.g., `asvspoof-challenge/2021`, `clovaai/aasist`, `Jungjee/ASVspoof_PA`), and most public community checkpoints target **LA (synthetic TTS / deepfake)** rather than **PA (loudspeaker replay)**. Generic `onnxruntime` is also absent from the runtime venv.
3. **Severe macOS VPIO Domain Shift**: Raw-mic ASVspoof PA models rely heavily on sub-bass roll-off (<100 Hz) and stationary device noise floors. Apple's `VoiceProcessingIO` applies a ~100 Hz high-pass filter, AGC, beamforming, and neural noise suppression — invalidating raw-mic sub-bass and noise-floor cues.

**Architectural decision**: Ship a zero-dependency, VPIO-aware CPU acoustic detector (`acoustic_pa_v1`) as the default backend, plus an optional pluggable CPU-only ONNX PA slot (`AGY_PET_REPLAY_MODEL` or `<models_dir>/pa_replay.onnx` via `onnxruntime` `CPUExecutionProvider`) so a future VPIO-fine-tuned PA ONNX model can drop in without API changes.

---

## 3. VPIO-Aware Acoustic Feature Design (`voice-engine/replay_detector.py`)

All spectral features are computed strictly **above 200 Hz** (avoiding VPIO's ~100 Hz HPF) and gated over **active speech frames** (avoiding VPIO's silence-interval noise suppression):

| Feature Group | Features Extracted | Physical Cue Surviving VPIO |
|---|---|---|
| **Modulation / Reverb (DRR proxy)** | `mod_depth_2_12hz` (Parseval-normalized 2–12 Hz syllable modulation index across 4 sub-bands), `mod_hf_ratio` (16–32 Hz / 2–12 Hz), `env_dynamic_range_db` (P90–P15), `decay_asymmetry` (onset/decay slope ratio) | Room reflections smear syllable valleys and blunt sharp speech onsets relative to decays, lowering 2–12 Hz modulation depth and envelope dynamic range even after AGC. |
| **High-Frequency Roll-off & Tilt** | `spectral_slope` (dB/kHz across 0.3–7.5 kHz), `uhf_ratio_db` (5.0–7.6 kHz / 0.3–3.0 kHz), `hf_ratio_db` (3.5–7.5 kHz / 0.3–3.0 kHz), `hf_flatness` | Small phone/laptop drivers, off-axis directivity, and room air/wall absorption steepen upper-band spectral tilt. |
| **Mid-Band Bandpass Coloration** | `low_mid_ratio_db` (200–550 Hz / 800–2500 Hz), `mid_band_peaking_db` (800–2500 Hz vs. lower+upper shoulders), `mid_spectral_peakiness` | Small speaker enclosures roll off below ~400–600 Hz (still above VPIO's 100 Hz HPF!) and concentrate energy in 800–2500 Hz. |
| **Voiced Harmonicity** | `hnr_proxy` (FFT autocorrelation pitch-peak ratio, 80–400 Hz) | Room reverb + transducer nonlinear distortion lower frame-level voiced periodicity. |
| **Owner Baseline Calibration** | Optional `owner_baseline` dict (`build_owner_baseline()` from enrolled live clips) | Replaces population priors with relative deltas against the owner's own vocal timbre and MacBook mic acoustics, eliminating false positives for naturally deep/soft voices. |

### Safety Guardrails
- **Short-utterance protection**: Active speech `<0.50 s` is capped at `confidence <= 0.25`; `<0.80 s` is strictly `<0.60` (capped at `0.50`), guaranteeing `soft_threshold_boost() == 0.0` on brief commands ("你好", "继续").
- **Conservative soft boost**: `soft_threshold_boost(result)` returns `+0.00` unless `available and confidence >= 0.60 and replay_score >= 0.72`, ramping smoothly to at most `+0.08` cosine threshold bump.

---

## 4. Empirical Results — Simulated macOS VPIO Benchmark

> **Important Distinction**: The numbers below were measured on **simulated macOS VPIO audio** (real human/character speech from the **13 public voice references** in `voice-engine/voices.json`, sliced into 2.6 s utterances, convolved with synthetic room RIRs + speaker EQ/nonlinearity, and processed through a VPIO emulator with 4th-order ~105 Hz HPF, frame AGC, and pause attenuation). They **do not** replace real-room MacBook VPIO recordings (see Section 5).

Command executed:
```bash
"/Users/penghao/Library/Application Support/AgyPet/runtime/venv/bin/python" scripts/eval_replay_vpio.py simulate --seed 42
```

Dataset: **66 live near-field VPIO clips** (untreated home-office RIR: `DRR 7–16 dB`, `T60 0.18–0.38 s`, SNR `20–35 dB`) vs. **132 external loudspeaker VPIO clips** across 4 device profiles (33 clips each), with owner baselines built on held-out enrollment clips per speaker.

### 4.1 Overall Performance & Latency

| Mode | Samples (Live / Replay) | ROC-AUC | EER | FRR @ FAR=5% | Live Soft-Boost (>0) | Replay Soft-Boost (>0) | Latency p50 / p95 / max |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Uncalibrated** (`acoustic_pa_v1`) | 66 / 132 | **0.9176** | 15.15% | 28.03% (TPR 71.97%) | **0.0%** (+0.0000) | 35.6% (+0.0095) | 2.39 / 2.94 / 6.29 ms |
| **Owner-Calibrated** (`owner_baseline`) | 66 / 132 | **0.9382** | 15.15% | 24.24% (TPR 75.76%) | **0.0%** (+0.0000) | **63.6%** (+0.0245) | 2.35 / 2.79 / 5.15 ms |

### 4.2 Per-Device Breakdown (vs. All 66 Live Clips)

| Device Profile | Acoustic Scenario | Uncal AUC / EER | Calibrated AUC / EER | Calibrated FRR@FAR=5% | Calibrated Soft-Boost Rate |
|---|---|---:|---:|---:|---:|
| `phone_speaker` | Small phone across desk (420–620 Hz HPF, 4.2–5.8 kHz LPF, resonance, DRR -1..5 dB) | 0.9826 / 6.06% | **0.9972 / 3.03%** | **3.03%** | **90.9%** |
| `tv_fullrange` | Full-range TV / BT speaker across room (140–220 Hz HPF, DRR -4..2 dB, T60 0.45–0.80 s) | 0.9573 / 12.12% | **0.9729 / 9.09%** | 18.18% | **69.7%** |
| `laptop_speaker` | Another laptop across desk (260–420 Hz HPF, 5.0–6.6 kHz LPF, DRR -2..4 dB) | 0.9513 / 12.12% | **0.9711 / 12.12%** | 15.15% | **66.7%** |
| `near_desk_spk` *(hard stress test)* | Good desk speaker placed close (0.5–0.8 m, DRR 4–9 dB, mild EQ) | 0.7792 / 31.82% | **0.8118 / 27.27%** | 60.61% | 27.3% |

### 4.3 Per-Feature Separation (Cohen's $d$, Replay vs. Live)

| Feature | Cohen's $d$ | Live Mean ± Std | Replay Mean ± Std | Role in Classifier |
|---|---:|---:|---:|---|
| `spectral_slope` | **-1.47** | -2.73 ± 1.05 | -4.07 ± 0.83 | High-weight spectral tilt cue |
| `mod_depth_2_12hz` | **-1.31** | +0.77 ± 0.18 | +0.56 ± 0.15 | Primary reverberation / DRR cue |
| `decay_asymmetry` | **-1.11** | +1.53 ± 0.24 | +1.30 ± 0.19 | Onset/decay blunting cue |
| `rms_db` | -1.03 | -18.31 ± 1.15 | -19.66 ± 1.37 | Excluded uncal; minimal 0.04 weight calibrated (real AGC can equalize) |
| `mod_hf_ratio` | **+0.90** | +0.07 ± 0.03 | +0.11 ± 0.05 | Fast-to-syllable modulation ratio |
| `uhf_ratio_db` | **-0.79** | -18.61 ± 5.91 | -22.81 ± 5.04 | 5.0–7.6 kHz roll-off cue |
| `low_mid_ratio_db` | **-0.78** | +6.72 ± 5.53 | +2.01 ± 6.27 | Small-speaker 200–550 Hz roll-off |
| `mid_band_peaking_db` | **+0.76** | -7.24 ± 4.51 | -3.74 ± 4.69 | 800–2500 Hz enclosure coloration |
| `env_dynamic_range_db` | **-0.71** | +24.31 ± 7.05 | +19.30 ± 7.00 | Intra-syllable valley filling |
| `hnr_proxy` | -0.55 | +0.76 ± 0.12 | +0.69 ± 0.14 | Voiced harmonicity / THD proxy |
| `hf_ratio_db` | -0.34 | -14.65 ± 4.90 | -16.16 ± 4.27 | Broad 3.5–7.5 kHz ratio |
| `hf_flatness` | -0.14 | +0.34 ± 0.10 | +0.32 ± 0.11 | Low-weight diagnostic |
| `mid_spectral_peakiness` | -0.06 | +12.62 ± 5.13 | +12.31 ± 4.87 | Diagnostic only (0 weight) |

### 4.4 Interaction with Track 1 CAM++ Speaker Gate (Measured on Local CAM++ ONNX)
Running the local `3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx` model on the same 13 public voices under simulated VPIO:
- **Live same-speaker CAM++ cosine**: `mean = 0.801`, `min = 0.700`
- **Different-speaker phone replay CAM++ cosine**: `mean = 0.233`, `max = 0.603`
- **Same-speaker replay CAM++ cosine**: `mean = 0.557` (phone, max `0.765`), `0.593` (laptop, max `0.736`), `0.632` (TV, max `0.749`)

**Key takeaway**:
- Track 1 (CAM++ owner voiceprint, `balanced` threshold `0.40–0.45`) already blocks most different-speaker external playback.
- Adding `soft_threshold_boost` (`+0.00` to `+0.08`, raising `balanced` up to `0.48–0.53` on high-confidence replay) closes the **borderline different-speaker replay zone** (`0.40–0.53`) and weaker same-speaker phone replays while having **zero impact** on live owner speech (`min = 0.700`, `0.0%` false boost rate).
- **Honest limitation**: Intentional **same-speaker replay** from a loud/clear speaker still scores `0.55–0.76` on CAM++, so `+0.08` soft-weighting will **not** defeat a high-fidelity same-speaker replay attack on its own.

---

## 5. What Still Requires Real-Room MacBook VPIO Verification

Simulation cannot perfectly capture Apple's proprietary `VoiceProcessingIO` DSP:
1. **Apple VPIO neural dereverberation / noise suppression** may partially restore syllable modulation depth on far-field playback or alter `decay_asymmetry` differently from our 20 ms AGC + floor gate emulator.
2. **MacBook Pro built-in mic beamforming** changes off-axis frequency response depending on where the external phone/TV sits relative to the lid angle.
3. **Real room & speaking-distance diversity**: leaning back 1 m in a reverberant room vs. speaking 35 cm away directly affects `mod_depth_2_12hz`.

### 2-Minute Real MacBook Calibration Protocol
Run these three commands on the target MacBook (with macOS Mic Mode set to **Voice Isolation** or capturing directly through AGY-Pet's VPIO pipeline):

```bash
PY="/Users/penghao/Library/Application Support/AgyPet/runtime/venv/bin/python"

# 1. Record 5 live clips (30-50 cm in front of MacBook, natural speech)
"$PY" scripts/eval_replay_vpio.py record --label live --out-dir /tmp/vpio_eval/live --duration 6 --count 5

# 2. Record 5 external-device replay clips (play human speech from phone / other laptop / TV)
"$PY" scripts/eval_replay_vpio.py record --label replay --out-dir /tmp/vpio_eval/replay --duration 6 --count 5

# 3. Evaluate real ROC-AUC, EER, Cohen's d, and live soft-boost rate (auto leave-one-out calibration)
"$PY" scripts/eval_replay_vpio.py eval --live-dir /tmp/vpio_eval/live --replay-dir /tmp/vpio_eval/replay
```

**Gate for enabling soft-weighting in production**:
- Real-VPIO **owner-calibrated** `live_soft_boost_rate <= 2%` (ideally `0%`) AND `replay_soft_boost_rate >= 40%` (or real AUC `>= 0.80`).
- If real VPIO neural dereverb collapses `mod_depth_2_12hz`, re-weight toward whichever features show `|Cohen's d| >= 0.7` in the real `eval` table (typically `spectral_slope`, `uhf_ratio_db`, `low_mid_ratio_db`, `mid_band_peaking_db`).

---

## 6. Proposed Future Integration Path (`speaker_gate.py`)

Do **not** enable by default until real-room `eval` passes the gate above. When ready:
1. Store an optional `owner_acoustic_baseline: dict[str, float]` alongside the persistent owner CAM++ centroid during owner voiceprint enrollment (using `ReplayDetector.build_owner_baseline()`).
2. Behind an opt-in env/config flag (e.g., `AGY_PET_REPLAY_SOFT_BOOST=1`, default `0`), run `ReplayDetector.detect(speech_samples, owner_baseline=...)` only when `speaker_lock` is active and `speech_sec >= 0.80`.
3. Add `boost = soft_threshold_boost(replay_res)` (`+0.00` to `+0.08`) to `threshold_for_duration(mode, speech_sec)` and expose `replayScore`, `replayConfidence`, and `replayBoost` in probe/STT diagnostics for observability.
