# AGY-Pet 音频合成与自定义音色指南

本文说明 AGY-Pet 的**纯本地离线语音合成（TTS）与语音识别（ASR）架构**、7 套内置音色的工作方式、参考音频录制标准，以及如何一键导入你自己的自定义音色。

---

## 1. 本地离线语音引擎架构

AGY-Pet 语音引擎（`voice-engine/server.py`，默认监听 `127.0.0.1:17389`）采用**按需懒加载 + 空闲自动卸载**机制，完全离线、零云端费用：

| 层级 | 引擎 | 用途 | 适用环境 |
|---|---|---|---|
| **L1 磁盘音效缓存** | `voice-engine/cues/` + `audio.Cache` | 高频互动/系统事件短句零延迟秒播 | 全平台（`<5ms`） |
| **主 TTS（推荐）** | **Qwen3-TTS-Base (MLX 8-bit)** | 基于 4–10 秒参考音频（`ref_audio` + `ref_text`）的零样本单说话人声音克隆，声纹高度一致 | Apple Silicon (M1–M4) |
| **轻量 CPU 兜底** | **Kokoro-82M (int8 ONNX)** | 极低内存占用的本地中文/双语合成 | 无 MLX / 低内存场景 |
| **零下载兜底** | **macOS `say`** | 系统自带离线发音，免模型下载即可发声 | 任意 macOS |
| **本地 STT** | **Qwen3-ASR-0.6B-8bit (MLX)** + Apple 实时听写 | 边说边出字 + 停顿后本地大模型精准纠错（支持技术热词） | Apple Silicon |

> 平时不说话时 `voice-engine` 处于休眠态（0% CPU / 0 MB），仅在需要语音合成或语音对话时由 `agy-petd` 自动按需拉起，空闲超过 `ttsIdleUnloadSec` 后自动卸载模型释放内存。

---

## 2. 7 套内置音色一览

内置音色定义在 [daemon/internal/voices/voices.go](../daemon/internal/voices/voices.go) 与 [voice-engine/voices.json](../voice-engine/voices.json)，对应锁定参考音位于 `voice-engine/refs/*.wav`：

| 音色 ID | 名称 | 气质 | 默认语速 | 适用角色 / 风格 |
|---|---|---|---|---|
| `neko_sweet` | 软萌猫娘 | `moe` | `1.00` | Gemini 娘、傲娇猫系人设 |
| `mochi_moe` | 软糯团子音 | `moe` | `0.96` | 大肥鱼、软糯治愈系（兼容旧别名 `healing_loli`） |
| `genki_girl` | 元气甜妹 | `genki` | `1.06` | 元气活泼、吐槽搭子 |
| `ojou_tsun` | 傲娇大小姐 | `ojou` | `1.00` | Claude 大小姐、千问娘 |
| `lazy_oneesan` | 慵懒御姐 | `ojou` | `0.92` | 美女豆姐、温柔大姐姐 |
| `cool_queen` | 清冷女王 | `ojou` | `0.94` | GPT 大小姐、Grok 娘、高冷学姐 |
| `hanpi_doubao` | 憨批豆包音 | `moe` | `0.91` | 憨批豆包专属（女配反串蜡笔小新风格中音闷鼻腔，含专属 DSP 塑形） |

---

## 3. 准备高质量自定义参考音频

Qwen3-TTS-Base 通过 **ICL（In-Context Learning）声音克隆** 锁定你的自定义音色，参考音频质量直接决定克隆效果：

1. **格式要求**：标准 PCM `.wav`（RIFF/WAVE 头，文件大小 ≤ 25 MB；推荐 **24kHz 单声道 16-bit WAV**）。
2. **时长建议**：**4–10 秒** 最佳（太短声纹特征不足，太长会拖慢首字延迟）。
3. **人声纯净度**：单人干声、无背景音乐（BGM）、无混响、无明显电流底噪或爆麦。
4. **强烈建议填写 `refText`（参考音频原话）**：把这段 WAV 里说的每一个字准确填进「参考音频对应原话」输入框，Qwen3-TTS 会精准对齐音素与声纹，避免吞字或口音漂移。

### 用 ffmpeg 将任意音频转换为推荐规格

```bash
ffmpeg -i raw_clip.mp3 -ac 1 -ar 24000 -sample_fmt s16 -ss 00:00:02 -t 7 my_voice_ref.wav
```

也可以直接用仓库内置脚本在麦克风录制参考音：

```bash
./scripts/record-voice-ref.sh my_voice
```

---

## 4. 一键导入自定义音色

自定义音色统一持久化保存在 `~/.config/agy-pet/custom_voices/`（包含 `voices.json` 与 `<voice_id>.wav`），**升级或重新拉取仓库不会丢失**，且 `voice-engine` 会在合成时按文件修改时间热加载，**无需重启服务**。

### 方式 A：设置中心图形化导入（推荐）
打开 **设置中心 → 声线与语音**：
1. 在顶部 **「🎙️ 导入自定义音色（WAV 参考音频）」** 卡片填写：
   - **音色名称**（如 `温柔学姐音`，留空则取文件名）
   - **语速**（`0.7` – `1.4`，默认 `1.0`）与气质（`moe` / `genki` / `ojou`）
   - **参考音频对应原话**（`refText`，强烈建议准确填写）
2. 点击 **「📂 选择本地 .wav 音频…」** 或直接将 `.wav` 文件拖入虚线框。
3. 导入成功后自动切换为当前音色，直接在下方 **「🎧 实时情绪试听台」** 点「一键试听」即可体验本地声音克隆；自定义音色卡片右上角支持一键 **「删除」**。

### 方式 B：通过本地 HTTP API 导入

```bash
# Multipart 上传 WAV 文件
curl -X POST http://127.0.0.1:17388/api/voices/import \
  -F "file=@./my_voice_ref.wav" \
  -F "name=温柔学姐音" \
  -F "refText=今天的代码写得好顺手呀，我们一起加油吧" \
  -F "speed=0.98" \
  -F "archetype=ojou" \
  -F "activate=true"

# 试听刚导入的自定义音色
curl -X POST http://127.0.0.1:17388/api/voice/audition \
  -H "Content-Type: application/json" \
  -d '{"voiceId":"<返回的voice.id>","emotion":"happy","text":"测试一下刚导入的专属音色！"}'

# 删除自定义音色（内置音色受保护不可删）
curl -X DELETE http://127.0.0.1:17388/api/voices/<voice.id>
```
