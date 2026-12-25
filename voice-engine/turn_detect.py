#!/usr/bin/env python3
"""Semantic + acoustic End-of-Turn (EOT) detector for AGY-Pet voice-engine.

Tries to load a local Smart Turn v3.2 ONNX model lazily if present on disk and
`onnxruntime` is available; otherwise uses a zero-dependency enhanced acoustic
prosody (tail energy decay + trailing pause duration) + ZH/EN semantic
end-of-utterance heuristic. Startup is strictly zero-blocking and zero-error.
"""

from __future__ import annotations

import logging
import os
import re
import threading
from pathlib import Path
from typing import Any

import numpy as np

from stt import STT_SAMPLE_RATE, _decode_audio_to_16k_mono

logger = logging.getLogger("agy-pet.voice-engine.turn_detect")

_TERMINAL_PUNCT_RE = re.compile(r"[。！？.!?…]+[\"'”’）)】\]]*\s*$")
_INCOMPLETE_PUNCT_RE = re.compile(r"[,，、:：;；\-—(（\[【/\\]\s*$")
_TRAILING_ELLIPSIS_INCOMPLETE_RE = re.compile(r"(?:\.{2,}|…+)\s*$")

# Trailing Chinese continuation conjunctions / hesitation fillers
_ZH_INCOMPLETE_TAILS: tuple[str, ...] = (
    "换句话说",
    "也就是说",
    "那个什么",
    "比如说",
    "就是说",
    "如果说",
    "但是",
    "不过",
    "而且",
    "然后",
    "所以",
    "因为",
    "如果",
    "虽然",
    "或者",
    "还有",
    "就是",
    "那个",
    "这个",
    "比如",
    "另外",
    "以及",
    "还是",
    "接着",
    "其实",
    "首先",
    "其次",
    "第一",
    "第二",
    "并且",
    "同时",
    "哪怕",
    "只要",
    "既然",
    "关于",
    "对于",
    "嗯",
    "呃",
    "额",
    "唔",
)

# Standalone or trailing short complete confirmations / commands
_COMPLETE_SHORT_UTTERANCES: frozenset[str] = frozenset(
    {
        "好",
        "好的",
        "行",
        "行吧",
        "对",
        "对的",
        "是的",
        "没错",
        "可以",
        "没问题",
        "明白",
        "懂了",
        "知道",
        "知道了",
        "谢谢",
        "谢了",
        "多谢",
        "不用",
        "不用了",
        "算了",
        "不是",
        "不对",
        "停",
        "停下",
        "停止",
        "闭嘴",
        "别说了",
        "安静",
        "继续",
        "开始",
        "取消",
        "ok",
        "okay",
        "yes",
        "yeah",
        "yep",
        "no",
        "nope",
        "thanks",
        "thank you",
        "stop",
        "cancel",
        "done",
        "sure",
        "got it",
    }
)

_ZH_COMPLETE_TAILS: tuple[str, ...] = (
    "吗",
    "呢",
    "吧",
    "呀",
    "啦",
    "哦",
    "嘛",
    "了",
    "谢谢",
    "谢了",
    "看看",
    "一下",
    "怎么说",
    "怎么样",
    "为什么",
    "什么",
    "哪里",
    "多少",
    "好的",
    "可以",
    "没问题",
    "不用了",
    "算了",
)

_EN_INCOMPLETE_WORDS: frozenset[str] = frozenset(
    {
        "and",
        "but",
        "or",
        "so",
        "because",
        "if",
        "when",
        "while",
        "that",
        "which",
        "who",
        "where",
        "the",
        "a",
        "an",
        "to",
        "for",
        "with",
        "of",
        "in",
        "on",
        "at",
        "from",
        "about",
        "like",
        "well",
        "um",
        "uh",
        "er",
        "hmm",
    }
)

_EN_LAST_WORD_RE = re.compile(r"([A-Za-z]+)\s*$")


def _extract_acoustic_features(
    samples: np.ndarray,
    sample_rate: int = STT_SAMPLE_RATE,
) -> dict[str, float]:
    """Compute lightweight frame-level prosody features: trailing pause & tail energy decay."""
    if samples.size == 0 or sample_rate <= 0:
        return {
            "has_speech": 0.0,
            "duration_ms": 0.0,
            "speech_ms": 0.0,
            "trailing_silence_ms": 0.0,
            "tail_decay_ratio": 1.0,
        }

    x = np.asarray(samples, dtype=np.float32)
    duration_ms = (x.size / float(sample_rate)) * 1000.0
    frame_ms = 20.0
    frame_len = max(1, int(round(sample_rate * frame_ms / 1000.0)))
    n_frames = x.size // frame_len
    if n_frames <= 0:
        rms = float(np.sqrt(np.mean(x * x)))
        return {
            "has_speech": 1.0 if rms >= 0.003 else 0.0,
            "duration_ms": duration_ms,
            "speech_ms": duration_ms if rms >= 0.003 else 0.0,
            "trailing_silence_ms": 0.0 if rms >= 0.003 else duration_ms,
            "tail_decay_ratio": 1.0,
        }

    frames = x[: n_frames * frame_len].reshape(n_frames, frame_len)
    frame_rms = np.sqrt(np.mean(frames * frames, axis=1))
    max_rms = float(np.max(frame_rms))
    if max_rms < 0.003:
        return {
            "has_speech": 0.0,
            "duration_ms": duration_ms,
            "speech_ms": 0.0,
            "trailing_silence_ms": duration_ms,
            "tail_decay_ratio": 1.0,
        }

    p20 = float(np.percentile(frame_rms, 20))
    thresh = max(0.003, min(p20 * 2.5, max_rms * 0.22))
    active = np.flatnonzero(frame_rms >= thresh)
    if active.size == 0:
        return {
            "has_speech": 0.0,
            "duration_ms": duration_ms,
            "speech_ms": 0.0,
            "trailing_silence_ms": duration_ms,
            "tail_decay_ratio": 1.0,
        }

    first_idx = int(active[0])
    last_idx = int(active[-1])
    speech_ms = float(last_idx - first_idx + 1) * frame_ms
    trailing_frames = max(0, (n_frames - 1) - last_idx)
    trailing_silence_ms = float(trailing_frames) * frame_ms

    # Compare final ~200ms (10 frames) of active speech against the preceding ~400ms (20 frames)
    active_rms = frame_rms[first_idx : last_idx + 1]
    if active_rms.size >= 15:
        tail_n = min(10, active_rms.size // 3)
        body_end = active_rms.size - tail_n
        body_start = max(0, body_end - 20)
        tail_energy = float(np.mean(active_rms[body_end:]))
        body_energy = float(np.mean(active_rms[body_start:body_end]))
        tail_decay_ratio = tail_energy / max(body_energy, 1e-5)
    else:
        tail_decay_ratio = 1.0

    return {
        "has_speech": 1.0,
        "duration_ms": duration_ms,
        "speech_ms": speech_ms,
        "trailing_silence_ms": trailing_silence_ms,
        "tail_decay_ratio": tail_decay_ratio,
    }


def _semantic_completion_delta(partial_text: str) -> tuple[float, str]:
    """Return (probability_delta, cue_tag) from Chinese/English end-of-utterance text cues."""
    text = (partial_text or "").strip()
    if not text:
        return 0.0, "empty"

    lower = text.lower()
    stripped_punct = re.sub(r"[。！？.!?，,、\s]+$", "", lower)

    # Check explicit incomplete punctuation first (comma, colon, ellipsis, open bracket)
    if _INCOMPLETE_PUNCT_RE.search(text) or _TRAILING_ELLIPSIS_INCOMPLETE_RE.search(text):
        return -0.34, "incomplete_punct"

    # Strong complete terminal punctuation
    if _TERMINAL_PUNCT_RE.search(text):
        return 0.30, "terminal_punct"

    # Standalone complete short replies/commands
    if lower in _COMPLETE_SHORT_UTTERANCES or stripped_punct in _COMPLETE_SHORT_UTTERANCES:
        return 0.32, "complete_short"

    # Trailing English conjunction / preposition / filler
    en_match = _EN_LAST_WORD_RE.search(lower)
    if en_match and en_match.group(1) in _EN_INCOMPLETE_WORDS:
        return -0.34, "en_incomplete_tail"

    # Trailing Chinese hesitation / conjunction
    for tail in _ZH_INCOMPLETE_TAILS:
        if text.endswith(tail):
            return -0.34, "zh_incomplete_tail"

    # Trailing Chinese sentence-final particles / questions
    if len(text) >= 2:
        for tail in _ZH_COMPLETE_TAILS:
            if text.endswith(tail):
                return 0.24, "zh_complete_tail"

    # Very short fragment (1-2 chars) without complete marker -> likely mid-word/hesitation
    if len(text) <= 2:
        return -0.18, "short_fragment"

    # Multi-character utterance with no incomplete marker
    if len(text) >= 6:
        return 0.12, "clause_complete"

    return 0.04, "neutral_text"


class TurnDetector:
    """Lazy Smart Turn v3.2 ONNX turn detector with zero-dependency acoustic+semantic fallback."""

    def __init__(self, models_dir: Path) -> None:
        self.models_dir = models_dir
        self._lock = threading.Lock()
        self._onnx_checked = False
        self._onnx_session: Any = None
        self._onnx_model_path: Path | None = None

    def _find_smart_turn_model(self) -> Path | None:
        env_path = os.environ.get("AGY_PET_SMART_TURN_MODEL", "").strip()
        if env_path:
            p = Path(env_path).expanduser()
            if p.is_file():
                return p
        if not self.models_dir.is_dir():
            return None
        candidates = [
            self.models_dir / "smart-turn-v3.2.onnx",
            self.models_dir / "smart-turn-v3.onnx",
            self.models_dir / "smart_turn_v3.onnx",
            self.models_dir / "smart-turn-v3" / "model.onnx",
            self.models_dir / "smart-turn" / "model.onnx",
        ]
        for cand in candidates:
            if cand.is_file():
                return cand
        for child in sorted(self.models_dir.iterdir()):
            if "smart" in child.name.lower() and "turn" in child.name.lower():
                if child.is_file() and child.suffix == ".onnx":
                    return child
                if child.is_dir():
                    for onnx_file in sorted(child.glob("*.onnx")):
                        return onnx_file
        return None

    def _ensure_onnx_session(self) -> Any | None:
        if self._onnx_checked:
            return self._onnx_session
        with self._lock:
            if self._onnx_checked:
                return self._onnx_session
            self._onnx_checked = True
            model_path = self._find_smart_turn_model()
            if model_path is None:
                return None
            try:
                import onnxruntime as ort

                sess = ort.InferenceSession(
                    str(model_path),
                    providers=["CPUExecutionProvider"],
                )
                self._onnx_session = sess
                self._onnx_model_path = model_path
                logger.info("Loaded Smart Turn v3 ONNX model from %s", model_path)
            except Exception as exc:
                logger.warning(
                    "Smart Turn v3 ONNX unavailable (%s); falling back to heuristic turn detector",
                    exc,
                )
                self._onnx_session = None
            return self._onnx_session

    def _infer_smart_turn(self, sess: Any, samples: np.ndarray) -> float | None:
        """Run Smart Turn v3 ONNX inference on up to 8s of 16kHz float32 audio."""
        if samples.size == 0:
            return None
        try:
            # Smart Turn v3 expects 16kHz audio padded/truncated to 8s (128000 samples)
            # or log-mel input depending on export; inspect first input shape safely.
            inp = sess.get_inputs()[0]
            shape = inp.shape
            if len(shape) == 2:
                target_len = int(shape[1]) if isinstance(shape[1], int) and shape[1] > 0 else STT_SAMPLE_RATE * 8
                buf = np.zeros(target_len, dtype=np.float32)
                if samples.size >= target_len:
                    buf[:] = samples[-target_len:]
                else:
                    buf[-samples.size :] = samples
                feed = {inp.name: buf[np.newaxis, :]}
                outputs = sess.run(None, feed)
                val = float(np.asarray(outputs[0]).reshape(-1)[0])
                # Handle logits vs already-sigmoid probabilities
                if val < 0.0 or val > 1.0:
                    val = float(1.0 / (1.0 + np.exp(-np.clip(val, -20.0, 20.0))))
                return max(0.0, min(1.0, val))
        except Exception as exc:
            logger.warning("Smart Turn v3 inference failed (%s); falling back to heuristic", exc)
        return None

    def detect(
        self,
        audio_bytes: bytes | None = None,
        *,
        sample_rate: int | None = None,
        input_format: str = "auto",
        partial_text: str = "",
        silence_ms: int | None = None,
    ) -> dict[str, Any]:
        """Estimate whether the user's turn is complete.

        Returns:
            {
                "complete": bool,
                "probability": float,
                "recommended_wait_ms": int,
                "engine": "smart-turn-v3" | "heuristic",
            }
        """
        samples = np.zeros(0, dtype=np.float32)
        if audio_bytes:
            samples, _ = _decode_audio_to_16k_mono(
                audio_bytes,
                sample_rate=sample_rate,
                input_format=input_format,
            )

        clean_text = (partial_text or "").strip()
        if samples.size == 0 and not clean_text:
            return {
                "complete": False,
                "probability": 0.0,
                "recommended_wait_ms": 800,
                "engine": "heuristic",
            }

        # Priority 1: Smart Turn v3 ONNX if model & runtime are locally available
        sess = self._ensure_onnx_session()
        if sess is not None and samples.size > 0:
            onnx_prob = self._infer_smart_turn(sess, samples)
            if onnx_prob is not None:
                sem_delta, _ = _semantic_completion_delta(clean_text)
                # Gently blend semantic cue (bounded) with Smart Turn acoustic probability
                prob = max(0.0, min(1.0, onnx_prob + sem_delta * 0.25))
                complete = prob >= 0.55
                wait_ms = self._recommended_wait_ms(prob, complete)
                return {
                    "complete": complete,
                    "probability": round(prob, 3),
                    "recommended_wait_ms": wait_ms,
                    "engine": "smart-turn-v3",
                }

        # Priority 2: Zero-dependency enhanced acoustic prosody + semantic heuristic
        acoustic = _extract_acoustic_features(samples, STT_SAMPLE_RATE)
        sem_delta, sem_tag = _semantic_completion_delta(clean_text)

        has_audio = samples.size > 0
        has_speech = acoustic["has_speech"] > 0.5

        if has_audio and not has_speech and not clean_text:
            return {
                "complete": False,
                "probability": 0.0,
                "recommended_wait_ms": 800,
                "engine": "heuristic",
            }

        prob = 0.50 + sem_delta

        if has_audio and has_speech:
            trailing_ms = acoustic["trailing_silence_ms"]
            if silence_ms is not None and silence_ms > 0:
                trailing_ms = max(trailing_ms, float(silence_ms))
            decay = acoustic["tail_decay_ratio"]

            if trailing_ms >= 1100.0:
                prob += 0.26
            elif trailing_ms >= 650.0:
                prob += 0.16
            elif trailing_ms >= 350.0:
                prob += 0.06
            elif trailing_ms < 180.0:
                prob -= 0.20

            # Falling tail energy indicates natural phrase finality; rising/abrupt energy indicates continuation
            if decay <= 0.65:
                prob += 0.10
            elif decay >= 1.15:
                prob -= 0.08
        elif has_audio and not has_speech and clean_text:
            # Audio chunk is all pause after user already spoke partial_text
            effective_pause_ms = acoustic["duration_ms"]
            if silence_ms is not None and silence_ms > 0:
                effective_pause_ms = max(effective_pause_ms, float(silence_ms))
            if effective_pause_ms >= 600.0 and sem_tag not in (
                "incomplete_punct",
                "en_incomplete_tail",
                "zh_incomplete_tail",
            ):
                prob += 0.12
        elif not has_audio and clean_text and silence_ms is not None and silence_ms > 0:
            if sem_tag not in ("incomplete_punct", "en_incomplete_tail", "zh_incomplete_tail"):
                if silence_ms >= 1100:
                    prob += 0.22
                elif silence_ms >= 650:
                    prob += 0.12
                elif silence_ms >= 350:
                    prob += 0.04

        prob = max(0.0, min(1.0, prob))
        complete = prob >= 0.55
        wait_ms = self._recommended_wait_ms(prob, complete)
        return {
            "complete": complete,
            "probability": round(prob, 3),
            "recommended_wait_ms": wait_ms,
            "engine": "heuristic",
        }

    @staticmethod
    def _recommended_wait_ms(probability: float, complete: bool) -> int:
        if complete:
            if probability >= 0.80:
                return 0
            # 0.55 -> ~280ms, 0.79 -> ~80ms
            return int(round(max(0.0, (0.82 - probability) * 1000.0)))
        # Incomplete: wait longer (550ms .. 1400ms) so user can finish speaking
        return int(round(max(500.0, min(1400.0, 1450.0 - probability * 1400.0))))
