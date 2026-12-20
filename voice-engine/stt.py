#!/usr/bin/env python3
"""Local on-demand high-accuracy STT engine for AGY-Pet.

Supports pluggable local ASR backends sharing `voice-engine`'s virtualenv and
process-wide MLX Metal lock, with lazy loading and independent idle unloading
so standby memory overhead stays at 0 MB:

  1. qwen3_asr  (mlx-community/Qwen3-ASR-0.6B-8bit via mlx-audio, ~700MB disk,
                 fast on Apple Silicon, strong ZH+EN code-switching & hotwords)
  2. sensevoice (optional ultra-lightweight fallback: MLX SenseVoiceSmall or
                 sherpa-onnx int8 CPU SenseVoiceSmall, ~230MB)
"""

from __future__ import annotations

import gc
import io
import logging
import math
import os
import re
import sys
import threading
import time
from pathlib import Path
from typing import Any

import numpy as np
import soundfile as sf

logger = logging.getLogger("agy-pet.voice-engine.stt")

STT_SAMPLE_RATE = 16000
DEFAULT_STT_IDLE_UNLOAD_SEC = 60
DEFAULT_MLX_CACHE_LIMIT_MB = 64

DEFAULT_TECH_HOTWORDS: list[str] = [
    "Antigravity",
    "AGY-Pet",
    "大肥鱼",
    "Kubernetes",
    "K8s",
    "Docker",
    "GitHub",
    "PR",
    "API",
    "CPU",
    "RAM",
    "MLX",
    "Qwen3",
    "Daemon",
    "Cursor",
    "Bug",
    "Commit",
    "Deploy",
    "Swift",
    "Go",
    "Python",
    "SSE",
    "Pod",
    "MCP",
]

# Deterministic homophone corrections applied after ASR decoding across all backends.
_STT_CORRECTIONS: tuple[tuple[str, str], ...] = (
    ("大飞鱼", "大肥鱼"),
)

# Strip SenseVoice / ASR control tags such as <|zh|><|NEUTRAL|><|Speech|><|woitn|>
_CONTROL_TAG_RE = re.compile(r"<\|[^|>]+\|>")
_MULTI_SPACE_RE = re.compile(r"\s+")


def _configure_mlx_limits() -> None:
    if "mlx.core" not in sys.modules:
        return
    try:
        import mlx.core as mx

        limit_mb = int(os.environ.get("AGY_PET_MLX_CACHE_LIMIT_MB", str(DEFAULT_MLX_CACHE_LIMIT_MB)))
        limit_bytes = max(0, limit_mb) * 1024 * 1024
        if hasattr(mx, "set_cache_limit"):
            mx.set_cache_limit(limit_bytes)
        elif hasattr(mx, "metal") and hasattr(mx.metal, "set_cache_limit"):
            mx.metal.set_cache_limit(limit_bytes)
    except Exception:
        pass


def _clear_mlx_cache() -> None:
    if "mlx.core" not in sys.modules:
        return
    try:
        import mlx.core as mx

        if hasattr(mx, "clear_cache"):
            mx.clear_cache()
        elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
            mx.metal.clear_cache()
    except Exception:
        pass


def _decode_audio_to_16k_mono(audio_bytes: bytes) -> tuple[np.ndarray, float]:
    """Decode WAV/PCM bytes into mono float32 16kHz numpy array and return (samples, duration_sec)."""
    if not audio_bytes:
        return np.zeros(0, dtype=np.float32), 0.0

    with io.BytesIO(audio_bytes) as bio:
        samples, sr = sf.read(bio, dtype="float32", always_2d=False)

    arr = np.asarray(samples, dtype=np.float32)
    if arr.ndim > 1:
        arr = arr.mean(axis=-1)
    arr = np.nan_to_num(arr, nan=0.0, posinf=0.0, neginf=0.0)
    sr = int(sr)
    if arr.size == 0 or sr <= 0:
        return np.zeros(0, dtype=np.float32), 0.0

    if sr != STT_SAMPLE_RATE:
        from scipy.signal import resample_poly

        g = math.gcd(sr, STT_SAMPLE_RATE)
        up = STT_SAMPLE_RATE // g
        down = sr // g
        arr = resample_poly(arr, up, down).astype(np.float32)

    duration_sec = float(arr.size) / float(STT_SAMPLE_RATE)
    return arr, duration_sec


def _clean_transcript(text: str) -> str:
    cleaned = _CONTROL_TAG_RE.sub("", text or "")
    cleaned = _MULTI_SPACE_RE.sub(" ", cleaned).strip()
    for wrong, right in _STT_CORRECTIONS:
        cleaned = cleaned.replace(wrong, right)
    return cleaned


def _has_complete_mlx_dir(path: Path) -> bool:
    if not path.is_dir():
        return False
    has_cfg = (path / "config.json").is_file()
    has_weights = (path / "model.safetensors").is_file() or any(
        path.glob("model-*.safetensors")
    )
    return has_cfg and has_weights


def _find_sherpa_sensevoice_dir(models_dir: Path) -> tuple[Path, Path] | None:
    if not models_dir.is_dir():
        return None
    for child in sorted(models_dir.iterdir()):
        if not child.is_dir() or "sense" not in child.name.lower():
            continue
        tokens = child / "tokens.txt"
        if not tokens.is_file():
            continue
        for fname in ("model.int8.onnx", "model.onnx"):
            cand = child / fname
            if cand.is_file():
                return child, cand
    return None


class LocalSTTEngine:
    """Lazy-loading, idle-unloading local STT manager sharing MLX Metal lock with TTS."""

    def __init__(
        self,
        models_dir: Path,
        metal_lock: threading.Lock,
        idle_unload_sec: int = DEFAULT_STT_IDLE_UNLOAD_SEC,
        num_threads: int = 4,
    ) -> None:
        self.models_dir = models_dir
        self._metal_lock = metal_lock
        self._state_lock = threading.Lock()
        self._idle_unload_sec = max(15, int(idle_unload_sec))
        self._num_threads = max(1, int(num_threads))

        self._model: Any = None
        self._loaded_backend: str | None = None
        self._loaded_model_ref: str | None = None
        self._loaded_impl: str | None = None  # "mlx" | "sherpa"
        self._last_used: float = 0.0
        self._idle_timer: threading.Timer | None = None

    def _resolve_qwen3_path(self) -> str | None:
        env_model = os.environ.get("AGY_PET_STT_QWEN3_MODEL", "").strip()
        if env_model:
            p = Path(env_model)
            return str(p) if _has_complete_mlx_dir(p) else env_model
        for name in ("qwen3-asr-0.6b-8bit", "qwen3-asr-0.6b-4bit", "qwen3-asr"):
            cand = self.models_dir / name
            if _has_complete_mlx_dir(cand):
                return str(cand)
        return None

    def _resolve_sensevoice_mlx_path(self) -> str | None:
        env_model = os.environ.get("AGY_PET_STT_SENSEVOICE_MODEL", "").strip()
        if env_model:
            p = Path(env_model)
            return str(p) if _has_complete_mlx_dir(p) else env_model
        for name in ("sensevoice-small", "SenseVoiceSmall", "sensevoice"):
            cand = self.models_dir / name
            if _has_complete_mlx_dir(cand):
                return str(cand)
        return None

    def available_backends(self) -> list[str]:
        out: list[str] = []
        if self._resolve_qwen3_path() is not None:
            out.append("qwen3_asr")
        if (
            self._resolve_sensevoice_mlx_path() is not None
            or _find_sherpa_sensevoice_dir(self.models_dir) is not None
        ):
            out.append("sensevoice")
        return out

    def _pick_backend(self, requested: str) -> str | None:
        req = (requested or "auto").strip().lower()
        avail = self.available_backends()
        if not avail:
            return None
        if req in ("auto", "default", ""):
            return avail[0]
        if req in ("qwen3_asr", "qwen3", "qwen3_asr_0.6b"):
            return "qwen3_asr" if "qwen3_asr" in avail else avail[0]
        if req in ("sensevoice", "sensevoice_small"):
            return "sensevoice" if "sensevoice" in avail else avail[0]
        return avail[0]

    def status(self) -> dict[str, Any]:
        with self._state_lock:
            avail = self.available_backends()
            return {
                "available": len(avail) > 0,
                "availableBackends": avail,
                "backend": self._loaded_backend or (avail[0] if avail else "none"),
                "impl": self._loaded_impl or "none",
                "modelLoaded": self._model is not None,
                "modelPath": self._loaded_model_ref or "",
                "idleUnloadSec": self._idle_unload_sec,
            }

    def _touch_idle_timer_locked(self) -> None:
        self._last_used = time.monotonic()
        if self._idle_timer is not None:
            self._idle_timer.cancel()
        timer = threading.Timer(self._idle_unload_sec, self._on_idle_timeout)
        timer.daemon = True
        timer.start()
        self._idle_timer = timer

    def _on_idle_timeout(self) -> None:
        with self._state_lock:
            if self._model is None:
                return
            elapsed = time.monotonic() - self._last_used
            if elapsed < self._idle_unload_sec - 1.0:
                return
        logger.info(
            "STT idle for >=%ds; unloading local ASR model to reclaim memory",
            self._idle_unload_sec,
        )
        self.unload()

    def unload(self) -> None:
        with self._state_lock:
            if self._idle_timer is not None:
                self._idle_timer.cancel()
                self._idle_timer = None
            was_mlx = self._loaded_impl == "mlx"
            had_model = self._model is not None
            self._model = None
            self._loaded_backend = None
            self._loaded_model_ref = None
            self._loaded_impl = None

        if had_model:
            if was_mlx:
                with self._metal_lock:
                    _clear_mlx_cache()
            gc.collect()
            logger.info("Unloaded local STT model cleanly")

    def ensure_loaded(self, requested_backend: str = "auto") -> str:
        target = self._pick_backend(requested_backend)
        if target is None:
            raise RuntimeError(
                "No local STT model installed under voice-engine/models/ "
                "(expected qwen3-asr-0.6b-8bit or sensevoice-small)"
            )

        with self._state_lock:
            if self._model is not None and self._loaded_backend == target:
                self._touch_idle_timer_locked()
                return target

        # Unload any different model first to keep unified memory footprint tight on 16GB Macs.
        self.unload()

        t0 = time.perf_counter()
        if target == "qwen3_asr":
            model_ref = self._resolve_qwen3_path()
            if not model_ref:
                raise RuntimeError("Qwen3-ASR model directory not found")
            with self._metal_lock:
                from mlx_audio.stt import load as load_stt

                _configure_mlx_limits()
                loaded = load_stt(model_ref)
            impl = "mlx"
        elif target == "sensevoice":
            sherpa_found = _find_sherpa_sensevoice_dir(self.models_dir)
            if sherpa_found is not None:
                model_dir, onnx_file = sherpa_found
                import sherpa_onnx

                loaded = sherpa_onnx.OfflineRecognizer.from_sense_voice(
                    model=str(onnx_file),
                    tokens=str(model_dir / "tokens.txt"),
                    num_threads=self._num_threads,
                    use_itn=True,
                    provider="cpu",
                )
                model_ref = str(model_dir)
                impl = "sherpa"
            else:
                model_ref = self._resolve_sensevoice_mlx_path()
                if not model_ref:
                    raise RuntimeError("SenseVoice model directory not found")
                with self._metal_lock:
                    from mlx_audio.stt import load as load_stt

                    _configure_mlx_limits()
                    loaded = load_stt(model_ref)
                impl = "mlx"
        else:
            raise RuntimeError(f"Unsupported STT backend: {target}")

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        with self._state_lock:
            self._model = loaded
            self._loaded_backend = target
            self._loaded_model_ref = model_ref
            self._loaded_impl = impl
            self._touch_idle_timer_locked()

        logger.info(
            "Loaded local STT backend=%s (%s) from %s in %.0fms",
            target,
            impl,
            model_ref,
            elapsed_ms,
        )
        return target

    def transcribe(
        self,
        audio_bytes: bytes,
        backend: str = "auto",
        language: str = "auto",
        hotwords: list[str] | None = None,
    ) -> dict[str, Any]:
        t0 = time.perf_counter()
        samples, duration_sec = _decode_audio_to_16k_mono(audio_bytes)
        if duration_sec < 0.15:
            return {
                "ok": True,
                "text": "",
                "backend": backend,
                "durationSec": round(duration_sec, 3),
                "latencyMs": int(round((time.perf_counter() - t0) * 1000.0)),
                "language": "",
                "emotion": "",
            }

        # Guard against near-silent clips triggering hallucinated tokens on generative ASR.
        rms = float(np.sqrt(np.mean(samples * samples)))
        if rms < 0.0018:
            return {
                "ok": True,
                "text": "",
                "backend": backend,
                "durationSec": round(duration_sec, 3),
                "latencyMs": int(round((time.perf_counter() - t0) * 1000.0)),
                "language": "",
                "emotion": "",
            }

        active_backend = self.ensure_loaded(backend)
        with self._state_lock:
            model = self._model
            impl = self._loaded_impl
            self._touch_idle_timer_locked()

        if model is None:
            raise RuntimeError("STT model unexpectedly unloaded")

        effective_hotwords = [
            w.strip()
            for w in (hotwords if hotwords else DEFAULT_TECH_HOTWORDS)
            if isinstance(w, str) and w.strip()
        ][:48]

        detected_lang = ""
        detected_emotion = ""
        text = ""

        if active_backend == "qwen3_asr":
            lang_arg = None
            lang_norm = (language or "").strip().lower()
            if lang_norm and lang_norm not in ("auto", "zh-en", "mixed"):
                lang_arg = language

            # Constrain Qwen3-ASR to verbatim code-switching transcription so English
            # technical terms (API, PR, K8s, Docker, Antigravity) stay intact.
            system_prompt = (
                "请逐字忠实转写这段中文或中英混说口语，保留英文技术术语原样，不要翻译或改写。"
            )
            max_tokens = min(512, max(64, int(duration_sec * 18) + 48))

            with self._metal_lock:
                try:
                    result = model.generate(
                        samples,
                        language=lang_arg,
                        hotwords=effective_hotwords,
                        system_prompt=system_prompt,
                        temperature=0.0,
                        max_tokens=max_tokens,
                        verbose=False,
                    )
                finally:
                    _clear_mlx_cache()
            text = _clean_transcript(getattr(result, "text", ""))
            raw_lang = getattr(result, "language", "")
            if isinstance(raw_lang, list):
                detected_lang = ",".join(str(x) for x in raw_lang if x)
            elif raw_lang:
                detected_lang = str(raw_lang)

        elif active_backend == "sensevoice" and impl == "sherpa":
            stream = model.create_stream()
            stream.accept_waveform(STT_SAMPLE_RATE, samples)
            model.decode_stream(stream)
            res = stream.result
            text = _clean_transcript(getattr(res, "text", ""))
            detected_lang = str(getattr(res, "lang", "") or "")
            detected_emotion = str(getattr(res, "emotion", "") or "")

        elif active_backend == "sensevoice" and impl == "mlx":
            lang_arg = (language or "auto").strip().lower() or "auto"
            if lang_arg in ("zh-cn", "chinese"):
                lang_arg = "zh"
            with self._metal_lock:
                try:
                    result = model.generate(
                        samples,
                        language=lang_arg,
                        use_itn=True,
                    )
                finally:
                    _clear_mlx_cache()
            text = _clean_transcript(getattr(result, "text", ""))
            detected_lang = str(getattr(result, "language", "") or "")
            segs = getattr(result, "segments", None) or []
            if segs and isinstance(segs[0], dict):
                detected_emotion = str(segs[0].get("emotion", "") or "")

        latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
        logger.info(
            "STT transcribed %.2fs audio in %dms via %s (%d chars)",
            duration_sec,
            latency_ms,
            active_backend,
            len(text),
        )
        return {
            "ok": True,
            "text": text,
            "backend": active_backend,
            "durationSec": round(duration_sec, 3),
            "latencyMs": latency_ms,
            "language": detected_lang,
            "emotion": detected_emotion,
        }
