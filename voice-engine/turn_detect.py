#!/usr/bin/env python3
"""Semantic + acoustic End-of-Turn (EOT) detector for AGY-Pet voice-engine.

Tries to load a local Smart Turn v3.2 ONNX model lazily if present on disk and
`onnxruntime` is available; otherwise uses a zero-dependency enhanced acoustic
prosody (tail energy decay + trailing pause duration) + ZH/EN semantic
end-of-utterance heuristic. Startup is strictly zero-blocking and zero-error.
"""

from __future__ import annotations

import gc
import logging
import os
import re
import threading
from pathlib import Path
from typing import Any

import numpy as np

from stt import STT_SAMPLE_RATE, _decode_audio_to_16k_mono

logger = logging.getLogger("agy-pet.voice-engine.turn_detect")

_TERMINAL_PUNCT_RE = re.compile(r"[。！？.!?]+[\"'”’）)】\]]*\s*$")
_INCOMPLETE_PUNCT_RE = re.compile(r"[,，、:：;；\-—(（\[【/\\]\s*$")
_TRAILING_ELLIPSIS_INCOMPLETE_RE = re.compile(r"(?:\.{2,}|…+)\s*$")
_STRIP_TRAILING_PUNCT_RE = re.compile(r"[。！？.!?，,、:：;；…\"'”’）)】\]\s]+$")

# Trailing Chinese continuation conjunctions / hesitation fillers / dangling starters
_ZH_INCOMPLETE_TAILS: tuple[str, ...] = (
    "换句话说",
    "也就是说",
    "那个什么",
    "比如说",
    "就是说",
    "如果说",
    "要不然",
    "怎么说呢",
    "问题在于",
    "帮我查一下",
    "帮我看一下",
    "我想问一下",
    "让我想想",
    "我想一下",
    "我想想",
    "帮我把",
    "帮我查",
    "帮我看",
    "帮我找",
    "帮我写",
    "帮我改",
    "帮我看看",
    "能不能把",
    "可不可以把",
    "能不能",
    "可不可以",
    "是不是",
    "有没有",
    "要不要",
    "主要是",
    "大概是",
    "好像是",
    "应该是",
    "意思是",
    "但是",
    "不过",
    "可是",
    "然而",
    "只是",
    "而且",
    "然后",
    "于是",
    "所以",
    "因为",
    "由于",
    "如果",
    "要是",
    "假如",
    "倘若",
    "虽然",
    "尽管",
    "或者",
    "还有",
    "就是",
    "那个",
    "这个",
    "这种",
    "那种",
    "哪种",
    "哪个",
    "哪些",
    "一个",
    "两个",
    "几个",
    "一些",
    "一点",
    "比如",
    "例如",
    "另外",
    "此外",
    "以及",
    "还是",
    "接着",
    "其实",
    "顺便",
    "对了",
    "等等",
    "稍等",
    "首先",
    "其次",
    "第一",
    "第二",
    "第三",
    "并且",
    "同时",
    "哪怕",
    "即使",
    "只要",
    "除非",
    "既然",
    "不管",
    "无论",
    "关于",
    "对于",
    "针对",
    "按照",
    "根据",
    "通过",
    "为了",
    "除了",
    "帮我",
    "我想",
    "我要",
    "我想问",
    "我想让",
    "我准备",
    "我打算",
    "我觉得",
    "我认为",
    "我记得",
    "我看到",
    "我发现",
    "我需要",
    "我把",
    "你把",
    "给我",
    "让你",
    "请问",
    "正在",
    "已经",
    "打算",
    "准备",
    "需要",
    "应该",
    "必须",
    "想要",
    "希望",
    "刚才",
    "刚刚",
    "啊这",
    "嗯",
    "呃",
    "额",
    "唔",
    "把",
    "被",
    "给",
    "让",
    "向",
    "往",
    "从",
    "跟",
    "和",
    "与",
    "的",
    "地",
    "得",
)

# Standalone or trailing short complete confirmations / commands
_COMPLETE_SHORT_UTTERANCES: frozenset[str] = frozenset(
    {
        "你好",
        "您好",
        "嗨",
        "哈喽",
        "在吗",
        "在不在",
        "早",
        "早安",
        "晚安",
        "午安",
        "好",
        "好的",
        "好哒",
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
        "退出",
        "再见",
        "拜拜",
        "hi",
        "hello",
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
        "bye",
    }
)

# Unambiguous Chinese sentence-final particles & complete question endings.
# Deliberately excludes mid-sentence traps like "了", "一下", "可以", "什么", "哪里", "多少".
_ZH_COMPLETE_TAILS: tuple[str, ...] = (
    "吗",
    "呢",
    "吧",
    "呀",
    "啦",
    "哦",
    "嘛",
    "呗",
    "谢谢",
    "谢了",
    "怎么说",
    "怎么样",
    "怎么回事",
    "怎么办",
    "为什么",
    "好不好",
    "行不行",
    "对不对",
    "可以吗",
    "行吗",
    "对吗",
    "好吗",
    "几点了",
    "多少钱",
    "在哪里",
    "在哪儿",
    "是谁",
    "没问题",
    "不用了",
    "算了",
    "简短点",
    "展开说说",
    "详细讲讲",
    "只看文字",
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
        "what",
        "how",
        "why",
        "the",
        "a",
        "an",
        "my",
        "your",
        "this",
        "these",
        "those",
        "to",
        "for",
        "with",
        "of",
        "in",
        "on",
        "at",
        "from",
        "about",
        "by",
        "is",
        "are",
        "was",
        "were",
        "can",
        "could",
        "would",
        "should",
        "will",
        "want",
        "need",
        "like",
        "well",
        "actually",
        "basically",
        "please",
        "let",
        "help",
        "um",
        "uh",
        "er",
        "hmm",
    }
)

_EN_LAST_WORD_RE = re.compile(r"([A-Za-z]+)\s*$")
_OPEN_BRACKET_PAIRS: tuple[tuple[str, str], ...] = (
    ("（", "）"),
    ("(", ")"),
    ("「", "」"),
    ("《", "》"),
    ("“", "”"),
)


def _has_unclosed_bracket(text: str) -> bool:
    for left, right in _OPEN_BRACKET_PAIRS:
        if text.count(left) > text.count(right):
            return True
    return False


def _extract_acoustic_features(
    samples: np.ndarray,
    sample_rate: int = STT_SAMPLE_RATE,
) -> dict[str, float]:
    """Compute lightweight frame-level prosody features: trailing pause, tail decay,
    hesitation elongation, and intra-utterance pause cadence."""
    if samples.size == 0 or sample_rate <= 0:
        return {
            "has_speech": 0.0,
            "duration_ms": 0.0,
            "speech_ms": 0.0,
            "trailing_silence_ms": 0.0,
            "tail_decay_ratio": 1.0,
            "tail_elongated": 0.0,
            "max_internal_pause_ms": 0.0,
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
            "tail_elongated": 0.0,
            "max_internal_pause_ms": 0.0,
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
            "tail_elongated": 0.0,
            "max_internal_pause_ms": 0.0,
        }

    # Estimate sustained speech peak energy using a 3-frame (60ms) rolling minimum
    # when available so isolated 20ms clicks/breaths (even straddling a frame boundary)
    # cannot inflate peak speech energy or fake speech presence in elevated AGC noise.
    if n_frames >= 3:
        sustained_rms = np.minimum(
            np.minimum(frame_rms[:-2], frame_rms[1:-1]),
            frame_rms[2:],
        )
        peak_speech_rms = float(np.max(sustained_rms))
    elif n_frames == 2:
        peak_speech_rms = float(min(frame_rms[0], frame_rms[1]))
    else:
        peak_speech_rms = max_rms

    if peak_speech_rms < 0.003:
        return {
            "has_speech": 0.0,
            "duration_ms": duration_ms,
            "speech_ms": 0.0,
            "trailing_silence_ms": duration_ms,
            "tail_decay_ratio": 1.0,
            "tail_elongated": 0.0,
            "max_internal_pause_ms": 0.0,
        }

    p20 = float(np.percentile(frame_rms, 20))
    p10 = float(np.percentile(frame_rms, 10))

    # Pure stationary elevated noise floor (e.g. macOS VPIO AGC boosting quiet room
    # noise up to -43..-32 dBFS, linear RMS ~0.007..0.025) has low dynamic range and
    # modest sustained RMS; never classify it as active speech.
    if peak_speech_rms < 0.032 and peak_speech_rms < p20 * 1.85:
        return {
            "has_speech": 0.0,
            "duration_ms": duration_ms,
            "speech_ms": 0.0,
            "trailing_silence_ms": duration_ms,
            "tail_decay_ratio": 1.0,
            "tail_elongated": 0.0,
            "max_internal_pause_ms": 0.0,
        }

    # Use lower-percentile noise floor when silence is present in the buffer, combined
    # with a relative margin to sustained peak speech energy. Using max() instead of min()
    # ensures an elevated VPIO-AGC noise floor is never pulled below itself.
    if p20 < peak_speech_rms * 0.45:
        noise_floor = p20
    elif p10 < peak_speech_rms * 0.45:
        noise_floor = p10
    else:
        noise_floor = 0.0

    thresh = max(0.003, noise_floor * 1.85, peak_speech_rms * 0.22)
    active_mask = frame_rms >= thresh

    # Identify contiguous active runs (each frame = 20ms) and require >= 2 consecutive
    # active frames (>= 40ms) to ignore isolated 1-frame 20ms tail clicks/breaths.
    padded = np.concatenate(([False], active_mask, [False]))
    changes = np.diff(padded.astype(np.int8))
    run_starts = np.flatnonzero(changes == 1)
    run_ends = np.flatnonzero(changes == -1) - 1  # inclusive

    if n_frames >= 2:
        runs = [
            (int(s), int(e))
            for s, e in zip(run_starts, run_ends)
            if (e - s + 1) >= 2
        ]
    else:
        runs = [(int(s), int(e)) for s, e in zip(run_starts, run_ends)]

    if not runs:
        return {
            "has_speech": 0.0,
            "duration_ms": duration_ms,
            "speech_ms": 0.0,
            "trailing_silence_ms": duration_ms,
            "tail_decay_ratio": 1.0,
            "tail_elongated": 0.0,
            "max_internal_pause_ms": 0.0,
        }

    # Drop isolated brief trailing bursts (<= 2 frames / 40ms, e.g. a 20ms click
    # straddling a frame boundary) separated from earlier speech by >= 160ms (8 frames).
    while len(runs) >= 2:
        last_s, last_e = runs[-1]
        prev_s, prev_e = runs[-2]
        if (last_e - last_s + 1) <= 2 and (last_s - prev_e - 1) >= 8:
            runs.pop()
        else:
            break

    first_idx = runs[0][0]
    last_idx = runs[-1][1]
    speech_ms = float(last_idx - first_idx + 1) * frame_ms
    trailing_frames = max(0, (n_frames - 1) - last_idx)
    trailing_silence_ms = float(trailing_frames) * frame_ms

    # Longest internal silence gap between active speech runs -> detects slow / thinking speakers
    max_gap_frames = 0
    for i in range(1, len(runs)):
        gap = runs[i][0] - runs[i - 1][1] - 1
        if gap > max_gap_frames:
            max_gap_frames = gap
    max_internal_pause_ms = float(max_gap_frames) * frame_ms

    # Compare final ~200ms (10 frames) of active speech against the preceding ~400ms (20 frames)
    active_rms = frame_rms[first_idx : last_idx + 1]
    tail_elongated = 0.0
    if active_rms.size >= 15:
        tail_n = min(10, active_rms.size // 3)
        body_end = active_rms.size - tail_n
        body_start = max(0, body_end - 20)
        tail_slice = active_rms[body_end:]
        tail_energy = float(np.mean(tail_slice))
        body_energy = float(np.mean(active_rms[body_start:body_end]))
        tail_decay_ratio = tail_energy / max(body_energy, 1e-5)
        # Held/elongated vowel at the tail (e.g. "那——个——", "然后——"): high steady energy, low variance
        if tail_slice.size >= 6 and tail_decay_ratio >= 0.88:
            tail_cv = float(np.std(tail_slice)) / max(tail_energy, 1e-5)
            if tail_cv <= 0.22:
                tail_elongated = 1.0
    else:
        tail_decay_ratio = 1.0

    return {
        "has_speech": 1.0,
        "duration_ms": duration_ms,
        "speech_ms": speech_ms,
        "trailing_silence_ms": trailing_silence_ms,
        "tail_decay_ratio": tail_decay_ratio,
        "tail_elongated": tail_elongated,
        "max_internal_pause_ms": max_internal_pause_ms,
    }


def _semantic_completion_delta(partial_text: str) -> tuple[float, str]:
    """Return (probability_delta, cue_tag) from Chinese/English end-of-utterance text cues.

    Crucially checks incomplete tails on punctuation-stripped text BEFORE trusting
    terminal punctuation, because macOS SFSpeechRecognizer frequently auto-inserts '。'
    during mid-sentence thinking pauses.
    """
    text = (partial_text or "").strip()
    if not text:
        return 0.0, "empty"

    # 1. Explicit incomplete punctuation or unclosed brackets/quotes
    if (
        _INCOMPLETE_PUNCT_RE.search(text)
        or _TRAILING_ELLIPSIS_INCOMPLETE_RE.search(text)
        or _has_unclosed_bracket(text)
    ):
        return -0.38, "incomplete_punct"

    stripped = _STRIP_TRAILING_PUNCT_RE.sub("", text).strip()
    lower = text.lower()
    stripped_lower = stripped.lower()
    if not stripped:
        return -0.25, "punct_only"

    # 2. Standalone complete short replies / commands
    if lower in _COMPLETE_SHORT_UTTERANCES or stripped_lower in _COMPLETE_SHORT_UTTERANCES:
        return 0.34, "complete_short"

    # 3. Trailing English conjunction / preposition / filler (checked on stripped text)
    en_match = _EN_LAST_WORD_RE.search(stripped_lower)
    if en_match and en_match.group(1) in _EN_INCOMPLETE_WORDS:
        return -0.36, "en_incomplete_tail"

    # 4. Trailing Chinese hesitation / conjunction / dangling starter (checked BEFORE trusting '。')
    _noun_ba = ("一把", "两把", "几把", "拖把", "扫把", "火把", "手把", "车把", "门把", "握把", "刀把", "枪把", "伞把")
    for tail in _ZH_INCOMPLETE_TAILS:
        if stripped.endswith(tail):
            if tail == "把" and any(stripped.endswith(ok) for ok in _noun_ba):
                continue
            return -0.36, "zh_incomplete_tail"

    # 5. Very short fragment (1-2 chars) without complete marker -> likely mid-word/hesitation
    if len(stripped) <= 2:
        return -0.24, "short_fragment"

    # 6. Explicit complete question / terminal particle endings
    if len(stripped) >= 3:
        for tail in _ZH_COMPLETE_TAILS:
            if stripped.endswith(tail):
                # Guard short filler combos like "那个吧" / "就是吧"
                if len(stripped) <= 3 and stripped[:2] in ("那个", "这个", "就是", "然后", "但是"):
                    return -0.18, "zh_hesitation_particle"
                return 0.28, "zh_complete_tail"

    # 7. Strong complete terminal punctuation (only trusted after incomplete-tail check passes)
    if _TERMINAL_PUNCT_RE.search(text) and len(stripped) >= 4:
        # Question/exclamation marks are much stronger finality signals than auto-inserted '。'
        if any(ch in text[-2:] for ch in ("？", "?", "！", "!")):
            return 0.30, "terminal_question_punct"
        return 0.18, "terminal_period_punct"

    # 8. Short 3-5 char phrase without terminal particle -> often subject-only ("今天天气", "帮我查")
    if len(stripped) <= 5:
        return -0.12, "tentative_short"

    # 9. Longer declarative clause without explicit terminal marker -> mild neutral lean
    return 0.04, "clause_neutral"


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

                opts = ort.SessionOptions()
                opts.intra_op_num_threads = 1
                opts.inter_op_num_threads = 1
                sess = ort.InferenceSession(
                    str(model_path),
                    sess_options=opts,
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

    def is_loaded(self) -> bool:
        return self._onnx_session is not None

    def unload(self) -> None:
        with self._lock:
            had = self._onnx_session is not None
            self._onnx_session = None
            self._onnx_model_path = None
            self._onnx_checked = False
        if had:
            gc.collect()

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
        is_incomplete_sem = sem_tag in (
            "incomplete_punct",
            "en_incomplete_tail",
            "zh_incomplete_tail",
            "short_fragment",
            "zh_hesitation_particle",
            "punct_only",
        )
        is_crisp_sem = sem_tag in (
            "complete_short",
            "zh_complete_tail",
            "terminal_question_punct",
        )

        if has_audio and has_speech:
            trailing_ms = acoustic["trailing_silence_ms"]
            client_silence_ms = float(silence_ms) if (silence_ms is not None and silence_ms > 0) else 0.0
            if client_silence_ms > 0.0:
                trailing_ms = max(trailing_ms, client_silence_ms)
            decay = acoustic["tail_decay_ratio"]

            if is_incomplete_sem:
                if trailing_ms >= 2200.0:
                    prob += 0.16
                elif trailing_ms >= 1400.0:
                    prob += 0.06
                elif trailing_ms < 350.0:
                    prob -= 0.22
            else:
                if trailing_ms >= 1450.0:
                    prob += 0.28
                elif trailing_ms >= 950.0:
                    prob += 0.18
                elif trailing_ms >= 600.0:
                    prob += 0.14 if is_crisp_sem else 0.08
                elif trailing_ms >= 350.0:
                    prob += 0.06 if is_crisp_sem else -0.04
                else:
                    # Barely paused (<350ms): never rush-commit
                    prob -= 0.24

            # Falling tail energy indicates natural phrase finality; rising/abrupt energy indicates continuation
            if decay <= 0.65:
                prob += 0.10
            elif decay >= 1.15 and trailing_ms < 350.0:
                prob -= 0.10

            # Elongated steady vowel at the tail (e.g. "那——个——", "然后——") signals hesitation
            # during short pauses, but should not block completion after >= 1s of clear silence.
            if acoustic["tail_elongated"] > 0.5 and trailing_ms < 1000.0:
                prob -= 0.12

            # Internal pauses within the recent clip reveal a slow / deliberative speaker cadence
            max_internal = acoustic["max_internal_pause_ms"]
            if max_internal >= 400.0:
                prob -= 0.12
            elif max_internal >= 260.0:
                prob -= 0.06
        elif has_audio and not has_speech and clean_text:
            # Audio chunk is all pause after user already spoke partial_text
            effective_pause_ms = acoustic["duration_ms"]
            if silence_ms is not None and silence_ms > 0:
                effective_pause_ms = max(effective_pause_ms, float(silence_ms))
            if not is_incomplete_sem:
                if effective_pause_ms >= 1300.0:
                    prob += 0.22
                elif effective_pause_ms >= 750.0:
                    prob += 0.12
        elif not has_audio and clean_text and silence_ms is not None and silence_ms > 0:
            if not is_incomplete_sem:
                if silence_ms >= 1400:
                    prob += 0.24
                elif silence_ms >= 900:
                    prob += 0.14
                elif silence_ms >= 550 and is_crisp_sem:
                    prob += 0.10
                elif silence_ms < 400:
                    prob -= 0.18

        prob = max(0.0, min(1.0, prob))
        complete = prob >= 0.64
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
            if probability >= 0.82:
                return 0
            # 0.64 -> ~220ms, 0.81 -> ~50ms
            return int(round(max(0.0, (0.84 - probability) * 1100.0)))
        # Incomplete: additional milliseconds to wait so user can finish speaking (550ms .. 1600ms)
        return int(round(max(550.0, min(1600.0, 1600.0 - probability * 1450.0))))
