# Target Speaker Extraction (TSE) for Same-Second Simultaneous Overlapping Speech under macOS VPIO — Empirical Evaluation

> **Scope**: Phase B (L3) feasibility audit, gated prototype (`voice-engine/tse_extractor.py`), unit & real-model integration tests (`voice-engine/test_tse_extractor.py`), and end-to-end Apple Silicon real-`VoxLock INT8` + real-`CAM++` + real-`Qwen3-ASR` overlap benchmark (`scripts/eval_tse_vpio.py`) for isolating an enrolled Owner's voice when a Bystander speaks **at the exact same second** under macOS `VoiceProcessingIO` (VPIO) audio.
>
> **Status**: Standalone prototype, real Apple Silicon **VoxLock INT8** verification, and real **`Qwen3-ASR`** CER evaluation complete. **Not yet wired into `speaker_gate.py` / `server.py`** — ready for opt-in on-demand integration (see Section 6).

---

## 1. Executive Summary & GO / NO-GO Verdict

| Component / Option | Verdict | Verified Apple Silicon Evidence |
|---|---|---|
| **Native `sherpa_onnx` VoxLock INT8** (`sherpa_voxlock` tier) | **STRONG GO (Opt-In On-Demand Plugin)** | Already compiled into our installed `sherpa_onnx 2.0.4` (`OfflineSpeechDenoiserVoxLockModelConfig`, Apache-2.0, **0 new Python deps**, strictly CPU, zero MLX Metal lock). Extracted footprint: `enroll.onnx` (`12 MB`) + `chunk_int8.onnx` (`64 MB`) = **76 MB** unzipped (`69.1 MB` tarball). On Apple Silicon (`threads=4`): **p50 = `658.6 ms` / p95 = `699.1 ms` (RTF = `0.235` — 4.25× faster than real-time)**. Rescues 100% simultaneous overlap CAM++ pass rate from **`37.5% -> 93.8%` at `0 dB`** (`+8.26 dB` SI-SDR) and **`31.2% -> 75.0%` at `-3 dB`** (`+8.46 dB` SI-SDR), including **same-gender `0 dB` (`+6.10 dB` SI-SDR, `87.5%` pass)**. Real `Qwen3-ASR` CER drops **7× from `16.2% -> 2.3%`** (`0.0%` regression on clean owner controls; zero hallucination on pure bystanders). |
| **Phase A 1 s Sliding-Window Slicing** | **GO (Always-On L2 Default)** | Recovers CAM++ pass rate on partial/staggered 50% overlap (`68.8% -> 87.5%` and `87.5% -> 93.8%`) in `58.3 ms` p50, zero extra disk/RAM. Cannot separate continuous 100% same-second mixed speech for ASR. |
| **Zero-Dep DSP (`spectral_tse_v1`)** | **NO-GO for Production ASR** | Fast (`7.8 ms` p50, 0 MB), helps cross-gender (`+1.76 to +2.97 dB` SI-SDR), but hits a hard monaural physics ceiling on **same-gender** overlap (`-0.37 to +0.15 dB` SI-SDR) and degrades `+6 dB` speech (`-1.04 dB`). Keep strictly as unit-test/benchmark baseline. |
| **Gray-Zone Gate (`should_trigger_tse`)** | **GO (Mandatory)** | **0 / 16 (0.0%) false triggers** on clean solo owner speech (`CAM++ min = 0.690`), ensuring **0 ms latency and 0% ASR regression** on normal conversations. |

---

## 2. Model & Runtime Feasibility Audit (Verified Evidence)

### 2.1 Audited Runtime Environment (`Python 3.12.16`, `sherpa_onnx 2.0.4`)
Inspecting `dir(sherpa_onnx)` in `"/Users/penghao/Library/Application Support/AgyPet/runtime/venv/bin/python"` confirmed built-in support for:
- **`OfflineSpeechDenoiser` + `OfflineSpeechDenoiserVoxLockModelConfig`** (`enroll_model`, `chunk_model`, `voice_sample`) — **native CPU Target Speaker Extraction**!
- `OfflineSpeechDenoiserGtcrnModelConfig` / `OfflineSpeechDenoiserDpdfNetModelConfig` (single-channel denoisers — not speaker-conditioned TSE).
- `OfflineSourceSeparation` (`Spleeter` / `UVR` music stem separation — not speaker-conditioned TSE).
- `SpeakerEmbeddingExtractor` (`3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx`, already shipped).
- Generic `onnxruntime` Python wheel (~5–8 MB on `macosx_arm64`) and `torch` (>200 MB) are **not** installed and **not** required for `sherpa_voxlock`.

### 2.2 Extracted Local VoxLock INT8 Bundle (Verified on Disk)
Downloaded from official release `https://github.com/k2-fsa/sherpa-onnx/releases/download/speech-enhancement-models/sherpa-onnx-voxlock-int8.tar.bz2` (`72,508,647` bytes / `69.1 MB`) into `~/Library/Application Support/AgyPet/models/sherpa-onnx-voxlock-int8/` (gitignored — zero binary bloat in repo):
- `enroll.onnx` — **12 MB** (speaker encoder; runs once per owner WAV, takes loudest 3 s of first 30 s)
- `chunk_int8.onnx` — **64 MB** (causal INT8 `TSE_BSRNN_SPK` Band-Split RNN, 27M params, Apache-2.0)
- `README.md` + `test_wavs/` (official Chinese/English verification clips)

### 2.3 Open-Source TSE Architecture Comparison

| Architecture / Project | Conditioning | Pre-Built ONNX Ready? | Disk Size | License | Extra Python Deps | Verdict |
|---|---|---|---|---|---|---|
| **`sherpa-onnx` VoxLock INT8** (`arbazsiddiqui/voxlock`, Causal `TSE_BSRNN_SPK`) | >=3 s owner WAV (`enroll.onnx` + `chunk_int8.onnx`) | **YES** (official `sherpa-onnx` release) | **69.1 MB** tarball / **76 MB** ONNX | **Apache-2.0** | **ZERO** (`sherpa_onnx 2.0.4` built-in) | **Winner** — real Apple Silicon RTF `0.235`, `+8.3 dB` SI-SDR, CER `16.2% -> 2.3%` |
| **WeSep** (`wenet-e2e/wesep`, BSRNN / TF-GridNet) | Speaker embedding | Partial (PyTorch `.pt`; needs custom ONNX export) | ~15–55 MB | Apache-2.0 (code) | Needs `onnxruntime` (~6 MB wheel) | Viable fallback if WAV-free embedding-only conditioning is strictly mandated |
| **ClearerVoice-Studio** (`AV_MossFormer2_TSE_16K`) | **Audio-Visual** (needs face/lip video) | No official ONNX | ~200–400+ MB (~55M params) | Apache-2.0 / MIT | Needs `torch` + camera | **Not suitable** for audio-only desktop voice chat |
| **VoiceFilter-Lite** (Google Interspeech 2020) | d-vector | **No** (never open-sourced) | N/A | Unofficial clones only | N/A | **Not viable** |
| **pDCCRN** | Speaker embedding | No maintained ONNX release | ~10–30 MB | Academic / varied | Needs `onnxruntime` + export | Superseded by official `sherpa-onnx` VoxLock |

---

## 3. Real Apple Silicon CPU Performance & Memory Profile (`sherpa_voxlock`)

Measured on this Apple Silicon MacBook using `"/Users/penghao/Library/Application Support/AgyPet/runtime/venv/bin/python"` (`provider="cpu"`, strictly off MLX Metal):

| Threads | Cold Load + Enroll (3 s ref) | 2.8 s Clip Inference (p50) | 2.8 s Clip Inference (p95) | Real-Time Factor (RTF) | Process RSS Delta |
|---:|---:|---:|---:|---:|---:|
| `num_threads=2` | 1164.1 ms | 940.0 ms | — | **0.336** (3.0× real-time) | **+304.6 MB** (39.1 -> 343.7 MB) |
| `num_threads=4` | **1094.9 ms** (median across 9 owners) | **658.6 ms** | **699.1 ms** | **0.235 / 0.250** (4.25× real-time) | ~+305–365 MB (reclaimable via `unload()`) |

*Key operational notes*:
- `enroll.onnx` + `chunk_int8.onnx` are cached per `(owner_wav_path, mtime_ns)`, so the ~1.1 s load/enroll cost is paid **once per chat session** (and only if a gray-zone overlap actually occurs!).
- On clean solo owner speech, `should_trigger_tse` bypasses VoxLock **100% of the time (`0 ms` latency, `0 MB` RAM if never triggered)**.
- Calling `TargetSpeakerExtractor.unload()` on idle timeout (synced with `STT_IDLE_UNLOAD_SEC`) reclaims the ~305 MB CPU session.

---

## 4. Real-`CAM++` Overlap Benchmark: Raw vs. 1 s Slicing vs. `spectral_tse_v1` vs. Real `sherpa_voxlock`

Command executed:
```bash
"/Users/penghao/Library/Application Support/AgyPet/runtime/venv/bin/python" scripts/eval_tse_vpio.py --backend voxlock --threads 4 --asr-check --seed 42
```

Dataset: **16 distinct-speaker public pairs** from `voice-engine/voices.json` (all pairwise clean `CAM++` cosine `< 0.35`: **8 cross-gender** + **8 same-gender**), held-out 3.1–3.4 s VPIO enrollment per owner, 2.8 s VPIO-emulated mixtures (105 Hz HPF + AGC + room RIR + noise), scored with real CPU `CAM++` (`balanced` threshold = `0.45`).

### 4.1 Overall Comparison Across All 16 Distinct-Speaker Pairs

| Scenario | Raw CAM++ Tgt / Bys | Raw Pass | 1 s Slice Pass | `spectral_tse_v1` Pass / dSI-SDR | **Real `sherpa_voxlock` Tgt Cos** | **VoxLock Cos Gain** | **VoxLock Pass** | **VoxLock dSI-SDR** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `full_100pct_+6dB` | 0.568 / 0.273 | 68.8% | 93.8% | 81.2% / -1.04 dB | **0.695** | **+0.127** | **100.0%** | **+7.56 dB** |
| `full_100pct_+3dB` | 0.516 / 0.338 | 62.5% | 100.0% | 68.8% / +0.05 dB | **0.662** | **+0.146** | **93.8%** | **+7.92 dB** |
| `full_100pct_0dB` | 0.395 / 0.435 | **37.5%** | 87.5% | 56.2% / +0.70 dB | **0.624** | **+0.228** | **93.8%** | **+8.26 dB** |
| `full_100pct_-3dB` | 0.325 / 0.520 | **31.2%** | 68.8% | 43.8% / +1.56 dB | **0.564** | **+0.239** | **75.0%** | **+8.46 dB** |
| `part_50pct_int_0dB` | 0.671 / 0.254 | 87.5% | 93.8% | 68.8% / -0.37 dB | **0.693** | +0.022 | **100.0%** | **+4.83 dB** |
| `part_50pct_stg_0dB` | 0.531 / 0.490 | 68.8% | 87.5% | 56.2% / +1.05 dB | **0.665** | **+0.135** | **93.8%** | **+7.89 dB** |

### 4.2 Cross-Gender vs. Same-Gender Breakdown (DSP Ceiling vs. Neural VoxLock)

| Scenario | Cross-Gender `spectral_tse_v1` (Cos / dSI-SDR) | **Cross-Gender `sherpa_voxlock` (Cos / Pass / dSI-SDR)** | Same-Gender `spectral_tse_v1` (Cos / dSI-SDR) | **Same-Gender `sherpa_voxlock` (Cos / Pass / dSI-SDR)** |
|---|---:|---:|---:|---:|
| `full_100pct_+6dB` | +0.060 / -0.45 dB | **+0.181 / 100.0% / +7.94 dB** | -0.040 / -1.62 dB | **+0.074 / 100.0% / +7.18 dB** |
| `full_100pct_+3dB` | +0.006 / +0.98 dB | **+0.202 / 100.0% / +9.71 dB** | -0.024 / -0.87 dB | **+0.089 / 87.5% / +6.13 dB** |
| `full_100pct_0dB` | +0.075 / +1.76 dB | **+0.337 / 100.0% / +10.42 dB** | -0.023 / -0.37 dB | **+0.119 / 87.5% / +6.10 dB** |
| `full_100pct_-3dB` | +0.083 / +2.97 dB | **+0.344 / 100.0% / +11.65 dB** | +0.005 / +0.15 dB | **+0.134 / 50.0% / +5.27 dB** |
| `part_50pct_int_0dB` | -0.015 / +0.64 dB | **-0.011 / 100.0% / +5.29 dB** | -0.061 / -1.37 dB | **+0.055 / 100.0% / +4.38 dB** |
| `part_50pct_stg_0dB` | -0.008 / +2.43 dB | **+0.211 / 100.0% / +10.48 dB** | +0.009 / -0.33 dB | **+0.058 / 87.5% / +5.30 dB** |

### 4.3 Safety Controls (Clean Owner Bypass & Pure Bystander Non-Hallucination)
- **Clean Single-Speaker Owner (`N=16`)**: `CAM++ mean = 0.769 (min = 0.690)`, `should_trigger_tse` false-trigger = **`0 / 16 (0.0%)`**.
- **Pure Bystander Non-Hallucination Probe** (forcing VoxLock on pure bystander clips enrolled to `neko_sweet`):
  - `capy_zen`: RMS **-10.8 dB**, CAM++ `0.219 -> 0.185` (stays rejected)
  - `rtx_boss`: RMS **-9.0 dB**, CAM++ `0.171 -> 0.039` (crushed)
  - `hanpi_doubao` (same-gender): RMS **-22.8 dB**, CAM++ `0.200 -> 0.168` (muted)
  - `cool_queen` (closest voice): RMS `+0.6 dB`, CAM++ `0.313 -> 0.305` (stays rejected; **zero false accepts**)
- *Tuning note*: On `Pure Bystander (N=16)`, `CAM++ mean = 0.205 (max = 0.303)` caused `12/16` gray-zone checks when `TSE_MIN_OWNER_FLOOR = 0.18`. Although post-TSE CAM++ rejects 100% of them safely, raising `TSE_MIN_OWNER_FLOOR` to `0.24` (or gating VoxLock behind a `max(window_scores) >= 0.28` hint when whole-score `< 0.25`) will cut unnecessary CPU work on pure bystanders before wiring into production.

---

## 5. Real `Qwen3-ASR` (`qwen3-asr-0.6b-8bit`) End-to-End Transcription Proof

Evaluated with the exact production MLX `LocalSTTEngine` (`qwen3-asr-0.6b-8bit`, `language="zh"`) on **2 clean owner controls** + **6 simultaneous 100% overlap pairs** (3 cross-gender + 3 same-gender at `0 dB` / `-3 dB`):

### 5.1 Clean Owner Controls (Zero Regression Proof)
- `neko_sweet`: `CAM++ = 0.694`, `triggered = False`, `applied = False`, **CER = `0.0%`** (`"要是累了，就摸摸我的耳朵，歇一会儿吧。"`)
- `rtx_boss`: `CAM++ = 0.805`, `triggered = False`, `applied = False`, **CER = `0.0%`** (`"省的越多，GPU全速运算。"`)

### 5.2 Simultaneous 100% Overlap (`0 dB` & `-3 dB`) — Raw Mixture vs. VoxLock Extracted

| Pair & Group | SIR | CAM++ (`Raw -> VoxLock`) | dSI-SDR | Clean Slice Reference | Raw Mix `Qwen3-ASR` (CER) | **VoxLock `Qwen3-ASR` (CER)** |
|---|---:|---:|---:|---|---|---|
| `neko_sweet + capy_zen` *(cross)* | 0 dB | `0.155 -> 0.623` | **+12.34 dB** | `"要是累了，就摸摸我的耳朵，歇一会儿吧。"` | `"生产累了，就摸摸我的耳朵，歇一会儿。"` (`18.8%`) | **`"要是累了，就摸摸我的耳朵，歇一会儿吧。"` (`0.0%`)** |
| `rtx_boss + neko_sweet` *(cross)* | 0 dB | `0.696 -> 0.608` | **+12.05 dB** | `"省的越多，GPU全速运算。"` | `"省的越多，GPU全速运行。"` (`9.1%`) | **`"省的越多，GPU全速运算。"` (`0.0%`)** |
| `mochi_moe + rtx_boss` *(cross)* | -3 dB | `0.081 -> 0.581` | **+9.92 dB** | `"我们都能一起解决。先喝口热水，传。"` | `"我们都能一起解决。GPU全速运行。"` (`50.0%`) | **`"我们都能一起解决。先喝口热水。"` (`7.1%`)** |
| `neko_sweet + hanpi_doubao` *(same)* | 0 dB | `0.174 -> 0.469` | **+7.47 dB** | `"要是累了，就摸摸我的耳朵，歇一会儿吧。"` | `"要是累了，就摸摸我的耳朵，歇会儿吧。"` (`6.2%`) | **`"要是累了，就摸摸我的耳朵，歇一会儿吧。"` (`0.0%`)** |
| `ojou_tsun + hanpi_doubao` *(same)* | 0 dB | `0.664 -> 0.627` | **+3.65 dB** | `"别忘了保存代码和提交变更记录。而"` | `"别忘了保存代码和提交变更记录。而已。"` (`6.7%`) | **`"别忘了保存代码和提交变更记录。而"` (`0.0%`)** |
| `cool_queen + hanpi_doubao` *(same)* | -3 dB | `0.618 -> 0.584` | -0.06 dB | `"由我来盯着，你专心处理核心逻辑就。"` | `"由我来盯着你，专心处理核心逻辑。"` (`6.7%`) | `"有我来盯着，你专心处理核心逻辑就。"` (`6.7%`) |

**Real `Qwen3-ASR` CER Summary (`N=6`)**:
- **Overall CER**: **`16.2%` -> `2.3%`** (**7.0× error reduction!**)
- **Cross-Gender CER**: **`25.9%` -> `2.4%`** (erased bystander hijack `"GPU全速运行"` even at `-3 dB`!)
- **Same-Gender CER**: **`6.5%` -> `2.2%`**

---

## 6. Recommended Integration Plan for `speaker_gate.py` / `server.py`

**Verdict: GO — Opt-In On-Demand L3 Plugin (`sherpa_voxlock`), Default OFF for DMG Size & Privacy.**

1. **Zero DMG Bloat & Zero New Python Deps**:
   - Keep `sherpa-onnx-voxlock-int8` (`69.1 MB` download, `76 MB` extracted, Apache-2.0) as an **on-demand downloadable plugin** into `~/Library/Application Support/AgyPet/models/sherpa-onnx-voxlock-int8/` (just like optional ASR/TTS packs).
   - Uses existing `sherpa_onnx 2.0.4` strictly on CPU (`num_threads=4`, `provider="cpu"`, zero MLX Metal lock).
2. **Privacy Contract (Explicit Opt-In Reference WAV)**:
   - Because `OfflineSpeechDenoiserVoxLockModelConfig.voice_sample` requires a >=3 s target WAV file (whereas Track 1's `owner_voiceprint.json` persists zero raw audio), ONLY save `~/.config/agy-pet/owner_voxlock_ref.wav` (`0600` permissions) when the user explicitly toggles **"L3 同秒抢话人声分离 (VoxLock)"**, and delete it atomically on `DELETE /api/voice/speaker/owner` or toggle-off.
3. **Production Wiring Guardrails in `speaker_gate.py` / `server.py`**:
   - Run L3 `TargetSpeakerExtractor` **ONLY on L2 chat STT (`/stt/transcribe`)**, NEVER on L1 barge-in `/speaker/probe` (660 ms latency is fine for L2 STT, too slow for L1 barge-in).
   - Trigger **strictly inside the overlap gray zone** after Phase A's 1 s sliding-window check fails or shows mixed-window overlap (never when clean owner `score >= threshold + 0.08`), raising `TSE_MIN_OWNER_FLOOR` to `0.24` (with window hint `>= 0.26`) to avoid running VoxLock on obvious pure bystanders.
   - Enforce `require_score_gain=True` + post-TSE CAM++ verification (`output_score >= threshold`), feeding the extracted waveform to `Qwen3-ASR` ONLY when it passes CAM++!
   - Hook `extractor.unload()` into `SpeakerGateManager.unload()` so idle RAM drops back to 0 MB.
