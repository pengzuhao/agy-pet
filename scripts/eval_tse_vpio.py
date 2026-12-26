#!/usr/bin/env python3
"""Empirical benchmark for simultaneous overlapping speech & Target Speaker Extraction (TSE).

Uses ONLY public voice references from `voice-engine/voices.json` + macOS VPIO
HPF/AGC emulation + the REAL local CPU `CAM++` speaker embedding model via
`sherpa_onnx` (and optional REAL `Qwen3-ASR` transcription via `stt.LocalSTTEngine`)
to evaluate:
  1. Clean single-speaker owner & pure bystander controls (trigger safety check)
  2. Same-second 100% overlapping speech at SIR = +6 dB, +3 dB, 0 dB, -3 dB
  3. 50% partial overlapping speech (interrupted & staggered) at SIR = 0 dB

Compares three stages on identical VPIO-processed mixtures:
  - Raw mixture (whole-utterance CAM++ cosine to target vs. bystander)
  - 1.0 s sliding-window slicing (hop 0.5 s, Phase A L2 mechanism)
  - Gated TSE (`TargetSpeakerExtractor`: real `sherpa_voxlock` if installed,
    `onnx_tse`, or zero-dep `spectral_tse_v1` baseline) — reporting CAM++ cosine
    gain, SI-SDR delta (dB), pass-rate recovery, cross-gender vs. same-gender
    split, CPU latency p50 / p95 & RTF, and optional real `Qwen3-ASR` CER.
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

import numpy as np

REPO_ROOT = Path(__file__).resolve().parent.parent
VOICE_ENGINE_DIR = REPO_ROOT / "voice-engine"
SCRIPTS_DIR = REPO_ROOT / "scripts"
for p in (str(VOICE_ENGINE_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import eval_replay_vpio  # noqa: E402
from tse_extractor import (  # noqa: E402
    TSE_SAMPLE_RATE,
    TargetSpeakerExtractor,
    build_owner_spectral_profile,
    should_trigger_tse,
)

CAMPPLUS_FILENAME = "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
BALANCED_THRESHOLD_LONG = 0.45
BALANCED_THRESHOLD_1S = 0.40

_PUNCT_SPACE_RE = re.compile(r"[\s，。！？、,.!?;；:：\"'“”‘’（）()\[\]【】\-—…~～]+")


def _resolve_campplus_model(models_dir: Path | None = None) -> Path | None:
    candidates: list[Path] = []
    if models_dir is not None:
        candidates.append(models_dir / CAMPPLUS_FILENAME)
    candidates.append(VOICE_ENGINE_DIR / "models" / CAMPPLUS_FILENAME)
    candidates.append(Path.home() / "Library/Application Support/AgyPet/models" / CAMPPLUS_FILENAME)
    for cand in candidates:
        if cand.is_file():
            return cand
    return None


def _resolve_asr_models_dir(models_dir: Path | None = None) -> Path | None:
    candidates: list[Path] = []
    if models_dir is not None:
        candidates.append(models_dir)
    candidates.append(VOICE_ENGINE_DIR / "models")
    candidates.append(Path.home() / "Library/Application Support/AgyPet/models")
    for cand in candidates:
        if (cand / "qwen3-asr-0.6b-8bit" / "config.json").is_file():
            return cand
    return None


def _load_public_ref_texts() -> dict[str, str]:
    voices_json = VOICE_ENGINE_DIR / "voices.json"
    cfg = json.loads(voices_json.read_text(encoding="utf-8"))
    out: dict[str, str] = {}
    for entry in cfg.get("voices", []):
        vid = str(entry.get("id", "")).strip()
        txt = str(entry.get("refText", "")).strip()
        if vid and txt:
            out[vid] = txt
    return out


def compute_cer(reference: str, hypothesis: str) -> float:
    """Character Error Rate (Levenshtein edit distance / len(ref)) ignoring punctuation/spaces."""
    ref = _PUNCT_SPACE_RE.sub("", (reference or "").lower())
    hyp = _PUNCT_SPACE_RE.sub("", (hypothesis or "").lower())
    if not ref:
        return 0.0 if not hyp else 1.0
    m, n = len(ref), len(hyp)
    prev = list(range(n + 1))
    for i in range(1, m + 1):
        curr = [i] + [0] * n
        rc = ref[i - 1]
        for j in range(1, n + 1):
            cost = 0 if rc == hyp[j - 1] else 1
            curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
        prev = curr
    return float(prev[n]) / float(m)


class CamPlusScorer:
    """Thin standalone sherpa_onnx CAM++ wrapper (strictly CPU, read-only)."""

    def __init__(self, model_path: Path, num_threads: int = 2) -> None:
        import sherpa_onnx

        cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(
            model=str(model_path),
            num_threads=num_threads,
            debug=False,
            provider="cpu",
        )
        self._extractor = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)

    def embed(self, wav_16k: np.ndarray) -> np.ndarray | None:
        x = np.asarray(wav_16k, dtype=np.float32).reshape(-1)
        if x.size < int(0.35 * TSE_SAMPLE_RATE):
            return None
        stream = self._extractor.create_stream()
        stream.accept_waveform(TSE_SAMPLE_RATE, x)
        stream.input_finished()
        if not self._extractor.is_ready(stream):
            return None
        vec = np.asarray(self._extractor.compute(stream), dtype=np.float32).reshape(-1)
        norm = float(np.linalg.norm(vec))
        if norm <= 1e-8 or not math.isfinite(norm):
            return None
        return (vec / norm).astype(np.float32)

    def cosine(self, wav_16k: np.ndarray, ref_emb: np.ndarray) -> float | None:
        emb = self.embed(wav_16k)
        if emb is None:
            return None
        return float(np.dot(emb, ref_emb))


def compute_si_sdr_db(estimate: np.ndarray, reference: np.ndarray) -> float:
    """Scale-Invariant Signal-to-Distortion Ratio (SI-SDR) in dB."""
    n = min(estimate.size, reference.size)
    if n < 160:
        return float("nan")
    s = reference[:n].astype(np.float64)
    s_hat = estimate[:n].astype(np.float64)
    s = s - np.mean(s)
    s_hat = s_hat - np.mean(s_hat)
    s_energy = float(np.dot(s, s)) + 1e-12
    alpha = float(np.dot(s_hat, s)) / s_energy
    s_target = alpha * s
    e_noise = s_hat - s_target
    t_pow = float(np.dot(s_target, s_target)) + 1e-12
    n_pow = float(np.dot(e_noise, e_noise)) + 1e-12
    return float(10.0 * math.log10(t_pow / n_pow))


def _trim_active(x: np.ndarray, target_sec: float, sr: int = TSE_SAMPLE_RATE) -> np.ndarray:
    """Take a clean speech-active slice of exact length `target_sec`."""
    need = int(round(target_sec * sr))
    if x.size <= need:
        return np.pad(x, (0, max(0, need - x.size))).astype(np.float32)
    hop = int(0.25 * sr)
    best_s = 0
    best_e = -1.0
    for s in range(0, x.size - need + 1, hop):
        seg = x[s : s + need]
        e = float(np.mean(seg * seg))
        if e > best_e:
            best_e = e
            best_s = s
    return x[best_s : best_s + need].astype(np.float32)


def _scale_to_sir(target: np.ndarray, interferer: np.ndarray, sir_db: float) -> np.ndarray:
    """Scale `interferer` so 20*log10(rms(target)/rms(interferer)) == sir_db."""
    t_rms = float(np.sqrt(np.mean(target * target))) + 1e-7
    i_rms = float(np.sqrt(np.mean(interferer * interferer))) + 1e-7
    desired_i_rms = t_rms * (10.0 ** (-sir_db / 20.0))
    return (interferer * (desired_i_rms / i_rms)).astype(np.float32)


def _mix_full_overlap(
    target_clean: np.ndarray,
    interferer_clean: np.ndarray,
    sir_db: float,
    rng: np.random.Generator,
) -> tuple[np.ndarray, np.ndarray]:
    """Generate 100% simultaneous overlap through simulated VPIO."""
    n = min(target_clean.size, interferer_clean.size)
    t_seg = target_clean[:n].copy()
    i_seg = _scale_to_sir(t_seg, interferer_clean[:n], sir_db)
    t_mic = eval_replay_vpio._convolve_same_len(
        t_seg,
        eval_replay_vpio._synth_room_rir(rng, t60_sec=0.20, drr_db=13.0, hf_damp=0.25),
    )
    i_mic = eval_replay_vpio._convolve_same_len(
        i_seg,
        eval_replay_vpio._synth_room_rir(rng, t60_sec=0.35, drr_db=6.0, hf_damp=0.40),
    )
    mix_noisy = eval_replay_vpio._add_room_noise(t_mic + i_mic, rng, snr_db=28.0)
    mix_vpio = eval_replay_vpio.emulate_macos_vpio(mix_noisy, hpf_hz=105.0)
    ref_hpf = eval_replay_vpio._apply_sos_or_fft_band(t_mic, hp_hz=105.0, order=4)
    return mix_vpio, ref_hpf


def _mix_partial_overlap_50(
    target_clean: np.ndarray,
    interferer_clean: np.ndarray,
    sir_db: float,
    rng: np.random.Generator,
) -> tuple[np.ndarray, np.ndarray]:
    """Generate 50% partial overlap: first half owner solo, second half owner+bystander."""
    n = min(target_clean.size, interferer_clean.size)
    half = n // 2
    t_seg = target_clean[:n].copy()
    i_seg = np.zeros(n, dtype=np.float32)
    i_seg[half:] = _scale_to_sir(t_seg[half:], interferer_clean[: n - half], sir_db)

    t_mic = eval_replay_vpio._convolve_same_len(
        t_seg,
        eval_replay_vpio._synth_room_rir(rng, t60_sec=0.20, drr_db=13.0, hf_damp=0.25),
    )
    i_mic = eval_replay_vpio._convolve_same_len(
        i_seg,
        eval_replay_vpio._synth_room_rir(rng, t60_sec=0.35, drr_db=6.0, hf_damp=0.40),
    )
    mix_noisy = eval_replay_vpio._add_room_noise(t_mic + i_mic, rng, snr_db=28.0)
    mix_vpio = eval_replay_vpio.emulate_macos_vpio(mix_noisy, hpf_hz=105.0)
    ref_hpf = eval_replay_vpio._apply_sos_or_fft_band(t_mic, hp_hz=105.0, order=4)
    return mix_vpio, ref_hpf


def _mix_partial_overlap_staggered(
    target_clean: np.ndarray,
    interferer_clean: np.ndarray,
    sir_db: float,
    rng: np.random.Generator,
) -> tuple[np.ndarray, np.ndarray]:
    """Generate realistic staggered overlap: bystander leads [0..1.8s], owner speaks [0.9..2.8s]."""
    n = min(target_clean.size, interferer_clean.size)
    t_start = int(round(0.9 * TSE_SAMPLE_RATE))
    i_end = int(round(1.8 * TSE_SAMPLE_RATE))
    t_seg = np.zeros(n, dtype=np.float32)
    i_seg = np.zeros(n, dtype=np.float32)

    t_active = target_clean[: n - t_start]
    i_active = _scale_to_sir(t_active, interferer_clean[:i_end], sir_db)
    t_seg[t_start:] = t_active
    i_seg[:i_end] = i_active

    t_mic = eval_replay_vpio._convolve_same_len(
        t_seg,
        eval_replay_vpio._synth_room_rir(rng, t60_sec=0.20, drr_db=13.0, hf_damp=0.25),
    )
    i_mic = eval_replay_vpio._convolve_same_len(
        i_seg,
        eval_replay_vpio._synth_room_rir(rng, t60_sec=0.35, drr_db=6.0, hf_damp=0.40),
    )
    mix_noisy = eval_replay_vpio._add_room_noise(t_mic + i_mic, rng, snr_db=28.0)
    mix_vpio = eval_replay_vpio.emulate_macos_vpio(mix_noisy, hpf_hz=105.0)
    ref_hpf = eval_replay_vpio._apply_sos_or_fft_band(t_mic, hp_hz=105.0, order=4)
    return mix_vpio, ref_hpf


def evaluate_sliding_window_slicing(
    wav_16k: np.ndarray,
    owner_emb: np.ndarray,
    scorer: CamPlusScorer,
    *,
    threshold_1s: float = BALANCED_THRESHOLD_1S,
) -> dict[str, Any]:
    """Run Phase A 1.0 s sliding-window CAM++ slicing (hop 0.5 s, max 10 windows)."""
    t0 = time.perf_counter()
    win_len = int(1.0 * TSE_SAMPLE_RATE)
    hop_len = int(0.5 * TSE_SAMPLE_RATE)
    keep_thr = max(0.28, threshold_1s - 0.04)

    windows: list[tuple[int, int, float]] = []
    pos = 0
    while pos + win_len <= wav_16k.size and len(windows) < 10:
        seg = wav_16k[pos : pos + win_len]
        sc = scorer.cosine(seg, owner_emb)
        if sc is not None:
            windows.append((pos, pos + win_len, sc))
        pos += hop_len

    win_scores = [w[2] for w in windows]
    kept_intervals = [(s, e) for s, e, sc in windows if sc >= keep_thr]
    if not kept_intervals:
        return {
            "window_scores": win_scores,
            "recovered": False,
            "kept_sec": 0.0,
            "sliced_score": None,
            "latency_ms": (time.perf_counter() - t0) * 1000.0,
        }

    merged: list[tuple[int, int]] = []
    for s, e in kept_intervals:
        if not merged or s > merged[-1][1]:
            merged.append((s, e))
        else:
            merged[-1] = (merged[-1][0], max(merged[-1][1], e))

    kept_audio = np.concatenate([wav_16k[s:e] for s, e in merged]).astype(np.float32)
    kept_sec = float(kept_audio.size) / float(TSE_SAMPLE_RATE)
    sliced_score = scorer.cosine(kept_audio, owner_emb) if kept_sec >= 0.75 else None
    req_thr = 0.40 if kept_sec < 2.5 else 0.45
    recovered = bool(kept_sec >= 0.75 and sliced_score is not None and sliced_score >= req_thr)

    return {
        "window_scores": win_scores,
        "recovered": recovered,
        "kept_sec": kept_sec,
        "sliced_score": sliced_score,
        "latency_ms": (time.perf_counter() - t0) * 1000.0,
    }


# Public voice speaker pairs (strictly from voice-engine/voices.json, all pairwise CAM++ cos < 0.35)
CROSS_GENDER_PAIRS: tuple[tuple[str, str], ...] = (
    ("neko_sweet", "capy_zen"),
    ("mochi_moe", "capy_zen"),
    ("genki_girl", "capy_zen"),
    ("neko_sweet", "rtx_boss"),
    ("mochi_moe", "rtx_boss"),
    ("rtx_boss", "neko_sweet"),
    ("capy_zen", "mochi_moe"),
    ("claw_bro", "neko_sweet"),
)

SAME_GENDER_PAIRS: tuple[tuple[str, str], ...] = (
    ("neko_sweet", "hanpi_doubao"),
    ("mochi_moe", "hanpi_doubao"),
    ("neko_sweet", "shinchan_classic"),
    ("ojou_tsun", "hanpi_doubao"),
    ("neko_sweet", "nailong_goof"),
    ("lazy_oneesan", "hanpi_doubao"),
    ("cool_queen", "hanpi_doubao"),
    ("neko_sweet", "cool_queen"),
)


def _run_qwen3_asr_check(
    extractor: TargetSpeakerExtractor,
    scorer: CamPlusScorer,
    owner_embs: dict[str, np.ndarray],
    owner_profiles: dict[str, dict[str, Any]],
    owner_wav_paths: dict[str, Path | None],
    eval_slices: dict[str, np.ndarray],
    ref_texts: dict[str, str],
    rng: np.random.Generator,
    asr_models_dir: Path,
) -> dict[str, Any]:
    """Run real local Qwen3-ASR transcription on 6 overlap pairs + 2 clean owner controls."""
    import stt as stt_mod

    stt_engine = stt_mod.LocalSTTEngine(asr_models_dir, threading.Lock())
    stt_engine.ensure_loaded("qwen3_asr")

    def _asr(wav: np.ndarray) -> str:
        res = stt_engine.transcribe(
            b"",
            backend="qwen3_asr",
            language="zh",
            predecoded_samples=wav.astype(np.float32),
            skip_energy_gate=True,
            trim_silence=False,
        )
        return str(res.get("text", "")).strip()

    # 3 cross-gender + 3 same-gender (0 dB and -3 dB simultaneous 100% overlap)
    asr_cases = [
        ("cross_gender", "neko_sweet", "capy_zen", 0.0),
        ("cross_gender", "rtx_boss", "neko_sweet", 0.0),
        ("cross_gender", "mochi_moe", "rtx_boss", -3.0),
        ("same_gender", "neko_sweet", "hanpi_doubao", 0.0),
        ("same_gender", "ojou_tsun", "hanpi_doubao", 0.0),
        ("same_gender", "cool_queen", "hanpi_doubao", -3.0),
    ]
    clean_controls = ["neko_sweet", "rtx_boss"]

    print("\n=== Real Qwen3-ASR Transcription Check (Clean Owner Controls & 0/-3 dB Simultaneous Overlap) ===")
    clean_rows: list[dict[str, Any]] = []
    for vid in clean_controls:
        clean_vpio = eval_replay_vpio.simulate_live_vpio(eval_slices[vid], rng)
        sc = scorer.cosine(clean_vpio, owner_embs[vid])
        sw = evaluate_sliding_window_slicing(clean_vpio, owner_embs[vid], scorer)
        trig = should_trigger_tse(sc, BALANCED_THRESHOLD_LONG, sw["window_scores"], 2.8)
        txt_clean = _asr(clean_vpio)
        # Verify gated extract bypasses cleanly (0% regression!)
        gated = extractor.extract(
            clean_vpio,
            owner_emb=owner_embs[vid],
            owner_profile=owner_profiles[vid],
            owner_wav_path=owner_wav_paths.get(vid),
            owner_score=sc,
            threshold=BALANCED_THRESHOLD_LONG,
            window_scores=sw["window_scores"],
            force=False,
        )
        txt_gated = _asr(gated.audio)
        cer_gated = compute_cer(txt_clean, txt_gated)
        clean_rows.append(
            {
                "voice": vid,
                "cam_score": sc,
                "triggered": trig,
                "applied": gated.applied,
                "clean_text": txt_clean,
                "gated_text": txt_gated,
                "cer_vs_clean": cer_gated,
                "full_ref_text": ref_texts.get(vid, ""),
            }
        )
        print(
            f"  [CLEAN {vid:12s}] cos={sc:.3f} trig={trig} applied={gated.applied} "
            f"CER={cer_gated*100:.1f}% | ASR=\"{txt_clean}\""
        )

    overlap_rows: list[dict[str, Any]] = []
    for group, t_vid, i_vid, sir_db in asr_cases:
        # Clean slice reference transcript (transcribing the exact clean target slice through VPIO)
        clean_ref_vpio = eval_replay_vpio.simulate_live_vpio(eval_slices[t_vid], rng)
        ref_slice_txt = _asr(clean_ref_vpio)

        mix_vpio, ref_target = _mix_full_overlap(eval_slices[t_vid], eval_slices[i_vid], sir_db, rng)
        raw_cos = scorer.cosine(mix_vpio, owner_embs[t_vid])
        txt_raw = _asr(mix_vpio)

        tse_res = extractor.extract(
            mix_vpio,
            owner_emb=owner_embs[t_vid],
            owner_profile=owner_profiles[t_vid],
            owner_wav_path=owner_wav_paths.get(t_vid),
            owner_score=raw_cos,
            threshold=BALANCED_THRESHOLD_LONG,
            force=True,
            speaker_scorer=lambda w, emb=owner_embs[t_vid]: scorer.cosine(w, emb),
        )
        txt_tse = _asr(tse_res.audio)

        cer_raw = compute_cer(ref_slice_txt, txt_raw)
        cer_tse = compute_cer(ref_slice_txt, txt_tse)
        sisdr_delta = compute_si_sdr_db(tse_res.audio, ref_target) - compute_si_sdr_db(mix_vpio, ref_target)

        row = {
            "group": group,
            "target": t_vid,
            "interferer": i_vid,
            "sir_db": sir_db,
            "backend": tse_res.backend,
            "raw_cos": raw_cos,
            "tse_cos": tse_res.output_score,
            "sisdr_delta_db": sisdr_delta,
            "latency_ms": tse_res.latency_ms,
            "full_ref_text": ref_texts.get(t_vid, ""),
            "clean_slice_ref": ref_slice_txt,
            "raw_mix_asr": txt_raw,
            "tse_out_asr": txt_tse,
            "cer_raw": cer_raw,
            "cer_tse": cer_tse,
        }
        overlap_rows.append(row)
        print(
            f"  [{group:12s} {t_vid}+{i_vid} {sir_db:+.0f}dB] "
            f"cos {raw_cos:.3f}->{tse_res.output_score:.3f} dSISDR={sisdr_delta:+.2f}dB "
            f"CER {cer_raw*100:5.1f}% -> {cer_tse*100:5.1f}%"
        )
        print(f"      Ref(slice): \"{ref_slice_txt}\"  (refText: \"{ref_texts.get(t_vid, '')[:36]}...\")")
        print(f"      Raw Mix   : \"{txt_raw}\"")
        print(f"      TSE Out   : \"{txt_tse}\"")

    mean_cer_raw = float(np.mean([r["cer_raw"] for r in overlap_rows]))
    mean_cer_tse = float(np.mean([r["cer_tse"] for r in overlap_rows]))
    cross_cer_raw = float(np.mean([r["cer_raw"] for r in overlap_rows if r["group"] == "cross_gender"]))
    cross_cer_tse = float(np.mean([r["cer_tse"] for r in overlap_rows if r["group"] == "cross_gender"]))
    same_cer_raw = float(np.mean([r["cer_raw"] for r in overlap_rows if r["group"] == "same_gender"]))
    same_cer_tse = float(np.mean([r["cer_tse"] for r in overlap_rows if r["group"] == "same_gender"]))
    print(
        f"  ASR CER Summary (N=6): Overall {mean_cer_raw*100:.1f}% -> {mean_cer_tse*100:.1f}% | "
        f"Cross-Gender {cross_cer_raw*100:.1f}% -> {cross_cer_tse*100:.1f}% | "
        f"Same-Gender {same_cer_raw*100:.1f}% -> {same_cer_tse*100:.1f}%"
    )
    stt_engine.unload()
    return {
        "clean_controls": clean_rows,
        "overlap_cases": overlap_rows,
        "summary": {
            "overall_cer_raw": mean_cer_raw,
            "overall_cer_tse": mean_cer_tse,
            "cross_cer_raw": cross_cer_raw,
            "cross_cer_tse": cross_cer_tse,
            "same_cer_raw": same_cer_raw,
            "same_cer_tse": same_cer_tse,
        },
    }


def run_benchmark(args: argparse.Namespace) -> int:
    model_path = _resolve_campplus_model(Path(args.models_dir) if args.models_dir else None)
    if model_path is None:
        print(f"ERROR: Could not find {CAMPPLUS_FILENAME}", file=sys.stderr)
        return 1

    refs_list = eval_replay_vpio.load_public_voice_refs()
    refs = {vid: eval_replay_vpio.load_wav_16k(path) for vid, path in refs_list}
    ref_texts = _load_public_ref_texts()
    if len(refs) < 4:
        print("ERROR: Need at least 4 public voice refs from voice-engine/voices.json", file=sys.stderr)
        return 1

    rng = np.random.default_rng(int(args.seed))
    scorer = CamPlusScorer(model_path, num_threads=2)
    models_dir = Path(args.models_dir) if args.models_dir else (VOICE_ENGINE_DIR / "models")
    extractor = TargetSpeakerExtractor(models_dir=models_dir, num_threads=int(args.threads))

    use_voxlock = args.backend in ("auto", "voxlock") and extractor._resolve_voxlock_dir() is not None
    if args.backend == "voxlock" and not use_voxlock:
        print("ERROR: --backend voxlock requested but sherpa-onnx-voxlock-int8 not found", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory() as enroll_tmp:
        tmp_dir = Path(enroll_tmp)
        owner_embs: dict[str, np.ndarray] = {}
        owner_profiles: dict[str, dict[str, Any]] = {}
        owner_wav_paths: dict[str, Path | None] = {}
        eval_slices: dict[str, np.ndarray] = {}

        # 1. Enroll every public voice on first >=3.2 s (held-out from evaluation slice!)
        for vid, wav in refs.items():
            enroll_len = min(int(3.4 * TSE_SAMPLE_RATE), max(int(3.1 * TSE_SAMPLE_RATE), wav.size // 2))
            enroll_raw = wav[:enroll_len]
            if (wav.size - enroll_len) >= int(2.4 * TSE_SAMPLE_RATE):
                eval_raw = wav[enroll_len:]
            else:
                eval_raw = wav[-int(2.8 * TSE_SAMPLE_RATE) :]

            enroll_vpio = eval_replay_vpio.simulate_live_vpio(enroll_raw, rng)
            emb = scorer.embed(enroll_vpio)
            if emb is None:
                continue
            owner_embs[vid] = emb
            owner_profiles[vid] = build_owner_spectral_profile(enroll_vpio)
            if use_voxlock:
                wav_p = tmp_dir / f"enroll_{vid}.wav"
                eval_replay_vpio.save_wav_16k(wav_p, enroll_vpio)
                owner_wav_paths[vid] = wav_p
            else:
                owner_wav_paths[vid] = None
            eval_slices[vid] = _trim_active(eval_raw, 2.8)

        pairs = [
            (t, i, "cross_gender") for t, i in CROSS_GENDER_PAIRS if t in owner_embs and i in owner_embs
        ] + [
            (t, i, "same_gender") for t, i in SAME_GENDER_PAIRS if t in owner_embs and i in owner_embs
        ]

        active_backend = extractor.backend_name(has_owner_wav=use_voxlock)
        print(
            f"Loaded {len(owner_embs)} public voices | {len(pairs)} overlap pairs "
            f"(cross_gender={sum(1 for _, _, g in pairs if g == 'cross_gender')}, "
            f"same_gender={sum(1 for _, _, g in pairs if g == 'same_gender')}) | "
            f"TSE backend={active_backend} (threads={args.threads}) | CAM++={model_path.name}"
        )

        # 2. Control Checks: Clean Single-Speaker Owner & Pure Bystander
        clean_scores: list[float] = []
        clean_triggers = 0
        bystander_scores: list[float] = []
        bystander_triggers = 0

        for t_vid, i_vid, _ in pairs:
            clean_vpio = eval_replay_vpio.simulate_live_vpio(eval_slices[t_vid], rng)
            sc = scorer.cosine(clean_vpio, owner_embs[t_vid])
            if sc is not None:
                clean_scores.append(sc)
                sw = evaluate_sliding_window_slicing(clean_vpio, owner_embs[t_vid], scorer)
                if should_trigger_tse(sc, BALANCED_THRESHOLD_LONG, sw["window_scores"], 2.8):
                    clean_triggers += 1

            bys_vpio = eval_replay_vpio.simulate_live_vpio(eval_slices[i_vid], rng)
            sc_b = scorer.cosine(bys_vpio, owner_embs[t_vid])
            if sc_b is not None:
                bystander_scores.append(sc_b)
                sw_b = evaluate_sliding_window_slicing(bys_vpio, owner_embs[t_vid], scorer)
                if should_trigger_tse(sc_b, BALANCED_THRESHOLD_LONG, sw_b["window_scores"], 2.8):
                    bystander_triggers += 1

        print("\n=== Control Checks (Zero-Distortion Safety) ===")
        print(
            f"Clean Owner (N={len(clean_scores)}):     CAM++ mean={np.mean(clean_scores):.3f} "
            f"(min={np.min(clean_scores):.3f}) | TSE false-trigger={clean_triggers}/{len(clean_scores)} "
            f"({100.0 * clean_triggers / max(1, len(clean_scores)):.1f}%)"
        )
        print(
            f"Pure Bystander (N={len(bystander_scores)}):  CAM++ mean={np.mean(bystander_scores):.3f} "
            f"(max={np.max(bystander_scores):.3f}) | TSE trigger={bystander_triggers}/{len(bystander_scores)} "
            f"({100.0 * bystander_triggers / max(1, len(bystander_scores)):.1f}%)"
        )

        # 3. Pre-generate all mixtures deterministically, then group by target owner so
        # VoxLock's cached denoiser only enrolls ONCE per distinct target owner!
        scenarios = [
            ("full_100pct_+6dB", "full", +6.0),
            ("full_100pct_+3dB", "full", +3.0),
            ("full_100pct_0dB", "full", 0.0),
            ("full_100pct_-3dB", "full", -3.0),
            ("part_50pct_int_0dB", "partial50", 0.0),
            ("part_50pct_stg_0dB", "staggered", 0.0),
        ]

        mix_bank: dict[tuple[str, str, str], tuple[np.ndarray, np.ndarray, str]] = {}
        for sc_name, mode, sir_db in scenarios:
            for t_vid, i_vid, group in pairs:
                if mode == "full":
                    mix_vpio, ref_target = _mix_full_overlap(
                        eval_slices[t_vid], eval_slices[i_vid], sir_db, rng
                    )
                elif mode == "partial50":
                    mix_vpio, ref_target = _mix_partial_overlap_50(
                        eval_slices[t_vid], eval_slices[i_vid], sir_db, rng
                    )
                else:
                    mix_vpio, ref_target = _mix_partial_overlap_staggered(
                        eval_slices[t_vid], eval_slices[i_vid], sir_db, rng
                    )
                mix_bank[(sc_name, t_vid, i_vid)] = (mix_vpio, ref_target, group)

        rows_by_scenario: dict[str, list[dict[str, Any]]] = {sc[0]: [] for sc in scenarios}
        all_tse_latencies: list[float] = []
        all_win_latencies: list[float] = []
        load_times_ms: list[float] = []

        # Group by target owner so VoxLock loads once per owner and warm inference latency is clean
        distinct_targets = list(dict.fromkeys(t for t, _, _ in pairs))
        for t_vid in distinct_targets:
            # Warm-load VoxLock for this owner and measure exact cold-load time
            if use_voxlock and owner_wav_paths.get(t_vid) is not None:
                t_load = time.perf_counter()
                _ = extractor.extract(
                    eval_slices[t_vid][: int(0.5 * TSE_SAMPLE_RATE)],
                    owner_wav_path=owner_wav_paths[t_vid],
                    force=True,
                )
                load_times_ms.append((time.perf_counter() - t_load) * 1000.0)

            for sc_name, _, _ in scenarios:
                for pt_vid, i_vid, group in pairs:
                    if pt_vid != t_vid:
                        continue
                    mix_vpio, ref_target, _ = mix_bank[(sc_name, t_vid, i_vid)]
                    raw_tgt = scorer.cosine(mix_vpio, owner_embs[t_vid])
                    raw_bys = scorer.cosine(mix_vpio, owner_embs[i_vid])
                    if raw_tgt is None or raw_bys is None:
                        continue

                    sw = evaluate_sliding_window_slicing(mix_vpio, owner_embs[t_vid], scorer)
                    all_win_latencies.append(sw["latency_ms"])
                    trig = should_trigger_tse(raw_tgt, BALANCED_THRESHOLD_LONG, sw["window_scores"], 2.8)

                    t_ext0 = time.perf_counter()
                    tse_res = extractor.extract(
                        mix_vpio,
                        owner_emb=owner_embs[t_vid],
                        owner_profile=owner_profiles[t_vid],
                        owner_wav_path=owner_wav_paths.get(t_vid),
                        owner_score=raw_tgt,
                        threshold=BALANCED_THRESHOLD_LONG,
                        window_scores=sw["window_scores"],
                        force=True,
                    )
                    ext_ms = (time.perf_counter() - t_ext0) * 1000.0
                    all_tse_latencies.append(ext_ms)

                    out_tgt = scorer.cosine(tse_res.audio, owner_embs[t_vid])
                    if out_tgt is None:
                        out_tgt = raw_tgt

                    sisdr_in = compute_si_sdr_db(mix_vpio, ref_target)
                    sisdr_out = compute_si_sdr_db(tse_res.audio, ref_target)
                    rows_by_scenario[sc_name].append(
                        {
                            "group": group,
                            "raw_tgt": raw_tgt,
                            "raw_bys": raw_bys,
                            "raw_pass": raw_tgt >= BALANCED_THRESHOLD_LONG,
                            "win_pass": sw["recovered"],
                            "tse_triggered": trig,
                            "tse_tgt": out_tgt,
                            "cos_gain": out_tgt - raw_tgt,
                            "tse_pass": out_tgt >= BALANCED_THRESHOLD_LONG,
                            "sisdr_in": sisdr_in,
                            "sisdr_out": sisdr_out,
                            "sisdr_delta": sisdr_out - sisdr_in,
                            "ext_ms": ext_ms,
                        }
                    )

        all_results: dict[str, Any] = {
            "seed": int(args.seed),
            "backend": active_backend,
            "threads": int(args.threads),
            "pairs_count": len(pairs),
            "controls": {
                "clean_owner_mean_cos": float(np.mean(clean_scores)),
                "clean_owner_min_cos": float(np.min(clean_scores)),
                "clean_owner_trigger_rate": float(clean_triggers / max(1, len(clean_scores))),
                "pure_bystander_mean_cos": float(np.mean(bystander_scores)),
                "pure_bystander_max_cos": float(np.max(bystander_scores)),
                "pure_bystander_trigger_rate": float(bystander_triggers / max(1, len(bystander_scores))),
            },
            "scenarios": {},
        }

        print(f"\n=== Overlap Evaluation (Real CAM++ + 1s Sliding-Window + {active_backend}) ===")
        print(
            f"{'Scenario':18s} {'RawTgt':>7s} {'RawBys':>7s} {'RawPass':>8s} {'WinPass':>8s} "
            f"{'TSETrig':>8s} {'TSETgt':>7s} {'CosGain':>8s} {'TSEPass':>8s} {'dSI-SDR':>8s} {'p50/p95ms':>13s}"
        )

        def _agg(sub: list[dict[str, Any]]) -> dict[str, float]:
            return {
                "n": len(sub),
                "raw_tgt": float(np.mean([r["raw_tgt"] for r in sub])),
                "raw_bys": float(np.mean([r["raw_bys"] for r in sub])),
                "raw_pass": float(np.mean([r["raw_pass"] for r in sub])),
                "win_pass": float(np.mean([r["win_pass"] for r in sub])),
                "tse_trig": float(np.mean([r["tse_triggered"] for r in sub])),
                "tse_tgt": float(np.mean([r["tse_tgt"] for r in sub])),
                "cos_gain": float(np.mean([r["cos_gain"] for r in sub])),
                "tse_pass": float(np.mean([r["tse_pass"] for r in sub])),
                "sisdr_in": float(np.mean([r["sisdr_in"] for r in sub])),
                "sisdr_out": float(np.mean([r["sisdr_out"] for r in sub])),
                "sisdr_delta": float(np.mean([r["sisdr_delta"] for r in sub])),
                "p50_ms": float(np.percentile([r["ext_ms"] for r in sub], 50)),
                "p95_ms": float(np.percentile([r["ext_ms"] for r in sub], 95)),
            }

        for sc_name, _, _ in scenarios:
            rows = rows_by_scenario[sc_name]
            agg_all = _agg(rows)
            agg_cross = _agg([r for r in rows if r["group"] == "cross_gender"])
            agg_same = _agg([r for r in rows if r["group"] == "same_gender"])
            all_results["scenarios"][sc_name] = {
                "all": agg_all,
                "cross_gender": agg_cross,
                "same_gender": agg_same,
            }
            print(
                f"{sc_name:18s} {agg_all['raw_tgt']:7.3f} {agg_all['raw_bys']:7.3f} "
                f"{agg_all['raw_pass']*100:7.1f}% {agg_all['win_pass']*100:7.1f}% "
                f"{agg_all['tse_trig']*100:7.1f}% {agg_all['tse_tgt']:7.3f} "
                f"{agg_all['cos_gain']:+8.3f} {agg_all['tse_pass']*100:7.1f}% "
                f"{agg_all['sisdr_delta']:+7.2f}dB {agg_all['p50_ms']:5.1f}/{agg_all['p95_ms']:5.1f}ms"
            )

        print(f"\n=== Cross-Gender vs. Same-Gender Breakdown ({active_backend}) ===")
        print(
            f"{'Scenario':18s} | {'Cross CosGain':>13s} {'Cross Pass':>10s} {'Cross dSISDR':>12s} | "
            f"{'Same CosGain':>12s} {'Same Pass':>9s} {'Same dSISDR':>11s}"
        )
        for sc_name, _, _ in scenarios:
            cg = all_results["scenarios"][sc_name]["cross_gender"]
            sg = all_results["scenarios"][sc_name]["same_gender"]
            print(
                f"{sc_name:18s} | {cg['cos_gain']:+13.3f} {cg['tse_pass']*100:9.1f}% {cg['sisdr_delta']:+10.2f}dB | "
                f"{sg['cos_gain']:+12.3f} {sg['tse_pass']*100:8.1f}% {sg['sisdr_delta']:+9.2f}dB"
            )

        p50_tse = float(np.percentile(all_tse_latencies, 50))
        p95_tse = float(np.percentile(all_tse_latencies, 95))
        rtf_p50 = (p50_tse / 1000.0) / 2.8
        rtf_p95 = (p95_tse / 1000.0) / 2.8
        print(
            f"\nLatency Summary (2.8 s clips, threads={args.threads}): "
            f"{active_backend} p50={p50_tse:.1f}ms (RTF={rtf_p50:.3f}), "
            f"p95={p95_tse:.1f}ms (RTF={rtf_p95:.3f}) | "
            f"1s sliding-window CAM++ p50={np.percentile(all_win_latencies, 50):.1f}ms, "
            f"p95={np.percentile(all_win_latencies, 95):.1f}ms"
        )
        if load_times_ms:
            print(f"VoxLock cold load+enroll (per owner): median={np.median(load_times_ms):.1f}ms")

        all_results["latency_summary_ms"] = {
            "tse_p50": p50_tse,
            "tse_p95": p95_tse,
            "tse_rtf_p50": rtf_p50,
            "tse_rtf_p95": rtf_p95,
            "voxlock_cold_load_median_ms": float(np.median(load_times_ms)) if load_times_ms else 0.0,
            "sliding_window_p50": float(np.percentile(all_win_latencies, 50)),
            "sliding_window_p95": float(np.percentile(all_win_latencies, 95)),
        }

        if args.asr_check:
            asr_dir = _resolve_asr_models_dir(Path(args.models_dir) if args.models_dir else None)
            if asr_dir is None:
                print("\nWARNING: qwen3-asr-0.6b-8bit not found; skipping --asr-check", file=sys.stderr)
            else:
                all_results["qwen3_asr"] = _run_qwen3_asr_check(
                    extractor,
                    scorer,
                    owner_embs,
                    owner_profiles,
                    owner_wav_paths,
                    eval_slices,
                    ref_texts,
                    rng,
                    asr_dir,
                )

        extractor.unload()

        if args.json_out:
            out_p = Path(args.json_out)
            out_p.parent.mkdir(parents=True, exist_ok=True)
            out_p.write_text(json.dumps(all_results, indent=2, ensure_ascii=False), encoding="utf-8")
            print(f"\nSaved JSON results to {out_p}")

    return 0


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Empirical VPIO overlap & TSE benchmark using real CAM++.")
    p.add_argument("--seed", type=int, default=42, help="Random seed (default: 42).")
    p.add_argument(
        "--backend",
        choices=["auto", "voxlock", "spectral"],
        default="auto",
        help="TSE backend to evaluate (default: auto -> sherpa_voxlock if installed else spectral_tse_v1).",
    )
    p.add_argument("--threads", type=int, default=4, help="CPU threads for VoxLock/ONNX TSE (default: 4).")
    p.add_argument("--models-dir", type=str, default="", help="Optional models directory.")
    p.add_argument(
        "--asr-check",
        action="store_true",
        help="Run real local Qwen3-ASR transcription CER check on 6 overlap pairs + 2 clean controls.",
    )
    p.add_argument("--json-out", type=str, default="", help="Optional JSON output path.")
    return run_benchmark(p.parse_args(argv))


if __name__ == "__main__":
    raise SystemExit(main())
