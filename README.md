<div align="center">

# ✨ AGY Pet

**macOS-Native · 100% Local Desktop Companion for AI Coding Agents**

Native Swift 6 Metal + SwiftUI/AppKit transparent overlay + local Go daemon (`127.0.0.1`) · Built-in flagship `gemini-chan` pack + optional external `agy-pet-studio` / user packs · Push-to-talk voice Q&A (`⌥Space`), voice task dispatch (`⌥⇧Space`), task completion voice reports, and native Antigravity MCP App plugin

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B%20Native-000000?logo=apple&logoColor=white)](https://github.com/pengzuhao/agy-pet/releases)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](./app/Package.swift)
[![Go 1.24](https://img.shields.io/badge/Go-1.24-00ADD8?logo=go&logoColor=white)](./daemon/go.mod)
[![100% Local](https://img.shields.io/badge/Privacy-100%25%20Local%20Loopback-10B981)](./SECURITY.md)
[![License: MIT](https://img.shields.io/badge/License-MIT-6366F1.svg)](./LICENSE)

<br/>

<img src="./docs/assets/hero-cast.png" alt="AGY Pet 角色阵容预览" width="100%" />

<p>
  <a href="#-30-second-quickstart">30s Quickstart</a> •
  <a href="#-macos-native-experience">macOS Native</a> •
  <a href="#-ai-agent-integrations">AI Agents & MCP</a> •
  <a href="#-character-packs">Character Packs</a> •
  <a href="#-optional-local-voice--personas">Voice & Personas</a> •
  <a href="#-architecture--documentation">Docs</a>
</p>

</div>

---

## 🚀 30-Second Quickstart

### Option 1: macOS `.dmg` (Recommended — Zero Toolchain Required)

1. Download **`AgyPet-v0.2.1-macos.dmg`** from [GitHub Releases](https://github.com/pengzuhao/agy-pet/releases).
2. Open the `.dmg` and drag **`AgyPet.app`** to **`/Applications`**.
3. Launch **`AgyPet.app`** — `agy-petd` and the flagship **Gemini 大小姐 (`gemini-chan`)** pack are embedded inside the app bundle, so it runs standalone with zero repo clone.

### Option 2: Homebrew Cask (macOS)

```bash
# Using the repository Cask formula template
brew install --cask ./packaging/homebrew/agy-pet.rb
```

### Option 3: One-Line Installer (`install.sh`)

`install.sh` downloads the latest prebuilt standalone `AgyPet.app` from GitHub Releases first, and automatically falls back to building from source if no release is published yet (or when `--from-source` is passed):

```bash
# Default install (tries prebuilt Release first; includes optional voice-engine setup)
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash

# Minimal / Lite install (no voice-engine, no Python/uv — ultra-fast, low memory)
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- --lite

# Force build from source (requires Xcode CLT + Go 1.24+)
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- --from-source
```

---

## 💻 macOS-Native Experience

**AGY Pet** is built specifically for **macOS 13+ (Apple Silicon & Intel)** with a lean, zero-Electron native stack:

- **Metal + SwiftUI / AppKit (`AgyPet.app`)**: Hardware-accelerated Metal NV12 stacked-alpha 24fps transparent video rendering with **`60%–300%` (`S`–`3XL`) Retina scaling**, dual `NSPanel` zero-obstruction floating overlay, edge-docking, full-screen IDE visibility, screen-share hiding (`sharingType = .none`), and native menu bar / settings controls.
- **Local Go Daemon (`agy-petd` on `127.0.0.1:17388`)**: State machine, SSE event stream, multi-agent lifecycle hook ingestion, native stdio MCP server + MCP App UI panel, character pack & persona/voice management, and lazy voice-engine supervision.
- **Lazy Local Python TTS/STT (`voice-engine` on `127.0.0.1:17389`)**: 100% optional, runs in an isolated managed `uv` + Python 3.12 runtime under `~/Library/Application Support/AgyPet/`, starts only on demand, and automatically unloads models when idle (0 MB while sleeping).

---

## 🤖 AI Agent Integrations

### Hooks & MCP Always-On · Antigravity LS Optional Enhancement

- **Native Antigravity MCP App Plugin & Always-On Hooks (Zero tokens required)**: Lifecycle **Hooks** and the built-in **stdio MCP server** (`pet_open_panel`, `pet_status`, `pet_switch_pack`, `pet_set_idle_motion`, `pet_play_motion`, `pet_toggle_showcase`, `pet_launch_desktop`) work out of the box across every supported AI coding agent with instant fail-open behavior.
- **Task Completion Voice Reports**: Automatically announces task completion and error summaries via speech bubble and/or local TTS (configurable output verbosity; stays voice-only without popping bubbles when edge-docked).
- **Antigravity LS (Optional enhancement)**: When using Antigravity Desktop App, running `/pet-connect` inside an Antigravity chat session hot-syncs the in-memory Language Server context (`127.0.0.1`, never persisted to disk) to unlock voice-to-sidebar task dispatch and live quota badges. If LS is disconnected, Hooks and MCP continue running cleanly and silently.

### Connect in One Click

Open **Settings Center → AI Agent Integrations** to auto-detect installed tools and click **Connect** (existing configs are backed up automatically), or install directly via CLI:

| AI Agent | Capabilities | CLI / Plugin Install |
| --- | --- | --- |
| **Antigravity (`agy`)** | Lifecycle Hooks · Native MCP App Panel · Voice Task Reports · Optional `/pet-connect` Sidebar Dispatch | `agy plugin install https://github.com/pengzuhao/agy-pet` |
| **Claude Code** | `PreToolUse`/`PostToolUse`/`Stop` Hooks · MCP · `claude -p` | `claude plugin marketplace add pengzuhao/agy-pet && claude plugin install agy-pet@agy-pet` |
| **OpenAI Codex** | `config.toml` notify hook · MCP · `codex exec` | `codex plugin marketplace add pengzuhao/agy-pet && codex plugin add agy-pet@agy-pet` |
| **Cursor** | `hooks.json` Lifecycle Hooks · MCP · CLI | `git clone --depth 1 https://github.com/pengzuhao/agy-pet.git ~/.cursor/plugins/local/agy-pet` |
| **WorkBuddy / DSH / Generic** | `mcp.json` · `SKILL.md` · `agy-petd hook --agent generic` · HTTP Webhook | `agy-petd install-agent --agent workbuddy --agent dsh` |

---

## 🌟 Character Packs

To keep the repository lean and fast to clone, **AGY Pet** bundles **1 flagship pack built-in** (`gemini-chan`) and supports **optional external packs** via:

- **External `agy-pet-studio` Asset Repo**: Automatically discovered when placed alongside the repo (or configured via `AGY_PET_ASSETS_DIR`).
- **On-Demand Catalog Packs**: Install optional packs from **Settings Center → Character Packs** using [`packs/catalog.json`](./packs/catalog.json) and GitHub Releases (`packs-v1`).
- **Custom User Packs**: Built-in drag-and-drop import for custom `.vrm` / `.glb` / `.fbx` 3D models and `.mp4` transparent video packs.

<table>
  <tr>
    <td align="center" width="32%">
      <img src="./packs/gemini-chan/preview.png" alt="Gemini 大小姐 · 星穹 3D" height="180" /><br/>
      <b>✨ Gemini 大小姐 · 星穹 3D</b><br/>
      <code>gemini-chan</code> · <b>Built-in Flagship</b><br/>
      <sub>16 × 24fps Stacked-Alpha clips · ~26 MB</sub>
    </td>
    <td align="center" width="34%">
      <img src="./docs/assets/motions/gemini-chan-wave.gif" alt="Gemini 大小姐 · 双爪招财" width="170" /><br/>
      <b>双爪招财 (`cat_wave`)</b><br/>
      <sub>24fps Metal NV12 Stacked-Alpha</sub>
    </td>
    <td align="center" width="34%">
      <img src="./docs/assets/motions/gemini-chan-bounce.gif" alt="Gemini 大小姐 · 开心蹦跳" width="170" /><br/>
      <b>开心蹦跳 (`happy_bounce`)</b><br/>
      <sub>Petting, poking & task-complete reactions</sub>
    </td>
  </tr>
</table>

### 2D 番剧超清 v3 Public Packs (`1280×2560` · 300% Retina Sharp)

Install either v3 pack in one click from **Settings Center → Character Packs** (downloaded from GitHub Release [`packs-v1`](https://github.com/pengzuhao/agy-pet/releases/tag/packs-v1) with SHA-256 verification). Both packs stay crisp up to **`3XL · 300%`** Retina scale:

<table>
  <tr>
    <td align="center" width="25%">
      <img src="./docs/assets/previews/grok-v3.png" alt="Grok 娘 v3 · 暗夜傲娇大小姐" height="160" /><br/>
      <b>🦇 Grok 娘 v3</b><br/>
      <code>grok-v3</code> · ~221 MB<br/>
      <sub>16 × 1280×2560 · 24fps</sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/grok-v3-twirl.gif" alt="Grok 娘 v3 · 360° 红裙旋身" width="160" /><br/>
      <b>360° 红裙旋身</b><br/>
      <sub><code>subtask_crimson_twirl</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/previews/gemini-v3.png" alt="Gemini 娘 v3 · 星穹大尾猫娘" height="160" /><br/>
      <b>✨ Gemini 娘 v3</b><br/>
      <code>gemini-v3</code> · ~217 MB<br/>
      <sub>16 × 1280×2560 · 24fps</sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gemini-v3-twirl.gif" alt="Gemini 娘 v3 · 星穹偶像 360° 转圈" width="160" /><br/>
      <b>星穹 360° 转圈</b><br/>
      <sub><code>all_done_star_twirl_hop</code></sub>
    </td>
  </tr>
</table>

<table>
  <tr>
    <td align="center" width="33%">
      <img src="./docs/assets/previews/dafeiyu.png" alt="大肥鱼 · 干饭 DeepSeek" height="140" />
      <img src="./docs/assets/motions/dafeiyu-eat.gif" alt="大肥鱼 · 狂炫干饭" width="140" /><br/>
      <b>🐋 大肥鱼 v3</b> · <code>dafeiyu</code> · ~116 MB<br/>
      <sub>16 × 1280×2560 · 24fps</sub>
    </td>
    <td align="center" width="33%">
      <img src="./docs/assets/previews/claude-ojou.png" alt="Claude 大小姐" height="140" />
      <img src="./docs/assets/motions/claude-ojou-curtsy.gif" alt="Claude 大小姐 · 提裙礼" width="140" /><br/>
      <b>🌻 Claude 大小姐 v3</b> · <code>claude-ojou</code> · ~122 MB<br/>
      <sub>16 × 1280×2560 · 24fps</sub>
    </td>
    <td align="center" width="33%">
      <img src="./docs/assets/previews/gpt-dragon.png" alt="GPT 大小姐 · 白龙女王" height="140" />
      <img src="./docs/assets/motions/gpt-dragon-wing.gif" alt="GPT 大小姐 · 展翼悬停" width="140" /><br/>
      <b>🐉 白龙女王 v3</b> · <code>gpt-dragon</code> · ~178 MB<br/>
      <sub>16 × 1280×2560 · 24fps</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="33%">
      <img src="./docs/assets/previews/qwen-chan.png" alt="千问娘 · 国风青花" height="140" />
      <img src="./docs/assets/motions/qwen-chan-twirl.gif" alt="千问娘 · 青花旋舞" width="140" /><br/>
      <b>🪭 千问娘 v3</b> · <code>qwen-chan</code> · ~113 MB<br/>
      <sub>16 × 1280×2560 · 24fps</sub>
    </td>
  </tr>
</table>

### Classic HD Upgraded Packs (`1280×2560` · 300% Retina Sharp)

Install in one click from **Settings Center → Character Packs** ([`packs-v1`](https://github.com/pengzuhao/agy-pet/releases/tag/packs-v1), SHA-256 verified):

<table>
  <tr>
    <td align="center" width="33%">
      <img src="./docs/assets/previews/retro-mac-bot.png" alt="小麦机 1984 · 复古终端精灵" height="140" />
      <img src="./docs/assets/motions/retro-mac-bot-oom.gif" alt="小麦机 1984 · 128K OOM" width="140" /><br/>
      <b>🖥️ 小麦机 1984</b><br/>
      <code>retro-mac-bot</code> · ~60 MB<br/>
      <sub>13 × 1280×2560 · 24fps</sub>
    </td>
    <td align="center" width="33%">
      <img src="./docs/assets/previews/openclaw-lobster.png" alt="阿虾 · 暴走龙虾精" height="140" />
      <img src="./docs/assets/motions/openclaw-lobster-delc.gif" alt="阿虾 · 崩裂 C 盘" width="140" /><br/>
      <b>🦞 阿虾 · 暴走龙虾精</b><br/>
      <code>openclaw-lobster</code> · ~88 MB<br/>
      <sub>12 × 1280×2560 · 24fps</sub>
    </td>
    <td align="center" width="33%">
      <img src="./docs/assets/previews/capy-monk.png" alt="禅豚大师 · 佛系运维水豚" height="140" />
      <img src="./docs/assets/motions/capy-monk-p0.gif" alt="禅豚大师 · P0 红警敲木鱼" width="140" /><br/>
      <b>🍊 禅豚大师</b><br/>
      <code>capy-monk</code> · ~58 MB<br/>
      <sub>11 × 1280×2560 · 24fps</sub>
    </td>
  </tr>
</table>

---

## 🎙️ Optional Local Voice & Personas

The local `voice-engine` is **100% optional**, runs inside an **isolated managed Python (`uv`) runtime with zero system Python pollution**, and **unloads automatically when idle (0 MB VRAM/RAM while sleeping)**. You can switch runtime modes anytime from Settings, the menu bar, or CLI (`agy-pet mode minimal` / `agy-pet mode super`):

- **🪶 Minimal Mode (`--lite`)**: Zero Python/`uv`/voice models. Keeps transparent 24fps animations, petting/poking interactions, pinned/carousel motions, multi-agent status bubbles, and MCP controls.
- **🚀 Super Mode (Voice Enabled)**: Adds 100% local offline TTS (`Apple Silicon MLX Qwen3-TTS` ➔ `Kokoro v1.1-zh` ➔ `macOS say`), offline STT (`Qwen3-ASR` / `SFSpeechRecognizer`), emotion modulation, instant WAV cues, and **Simplex Push-to-Talk Voice Interaction**:
  - **Push-to-Talk Q&A (`⌥Space`)**: Hold to ask questions or chat with your desktop companion; release to transcribe, answer, and speak back locally.
  - **Voice Task Dispatch (`⌥⇧Space`)**: Hold to dictate a coding task and dispatch it straight to Antigravity sidebar (via `/pet-connect`) or CLI, with `Esc` to cancel at any time.
  - **Task Completion Voice Reports & Transcript Drawer**: Configurable voice output verbosity levels plus a collapsible voice transcript drawer for reviewing recent Q&A and task summaries.
  - **Selectable Chat Model**: Pick any live `agy models` chat brain directly in macOS Settings or the Antigravity MCP App panel (instant hot-switch).
- **📦 Managed Isolated `uv` Runtime (`~/Library/Application Support/AgyPet/`)**:
  - Never modifies system Python or global `PATH`; supports one-click install, mirror selection (`hf-mirror`), progress tracking, and one-click cleanup in **Settings Center → 通用与外观 → 本地语音运行时**.
  - Apple Silicon (`darwin/arm64`) automatically enables **Apple MLX** acceleration; Intel macOS automatically uses the CPU ONNX (`sherpa-onnx` / Kokoro) and `macOS say` backends.

| Feature | Included Presets |
| --- | --- |
| **6 Built-in Personas** | `tsundere_cat` (傲娇吃醋猫娘) · `genki_helper` (元气软萌小伙伴) · `gentle_sister` (温柔慵懒大姐姐) · `sarcastic_buddy` (毒舌吐槽搭子) · `kuudere_senpai` (高冷反差学姐) · `silly_goof` (傻憨呆瓜) + custom JSON import |
| **Local Voices** | Built-in `neko_sweet` reference voice (`voice-engine/refs/neko_sweet.wav`), Kokoro / MLX / `macOS say` presets, optional external studio refs, and one-click custom `.wav` voice cloning |

---

## 🏗️ Architecture & Documentation

All services bind strictly to `127.0.0.1` with zero external cloud dependencies:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./docs/assets/architecture-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="./docs/assets/architecture-light.png" />
  <img src="./docs/assets/architecture-light.png" alt="AGY Pet 100% local multi-process architecture" width="100%" />
</picture>

- 🎙️ **[docs/VOICE_SYNTHESIS.md](./docs/VOICE_SYNTHESIS.md)** — Local TTS/STT backends and custom reference voice cloning.
- 🎭 **[docs/PERSONA_GUIDE.md](./docs/PERSONA_GUIDE.md)** — Built-in personas, custom persona JSON schema, and nickname placeholders.
- 🔌 **[docs/MARKETPLACE_SUBMISSION.md](./docs/MARKETPLACE_SUBMISSION.md)** — Packaging and validating the Antigravity plugin bundle (`./scripts/package-plugin.sh`).
- 🤝 **[CONTRIBUTING.md](./CONTRIBUTING.md)** · 🔒 **[SECURITY.md](./SECURITY.md)** · 📋 **[CHANGELOG.md](./CHANGELOG.md)**

---

## 🛠️ Building & Packaging from Source

```bash
# 1. Run Go daemon tests and build binary
go -C daemon test -race -count=1 ./...
go -C daemon build -o bin/agy-petd ./cmd/agy-petd

# 2. Build standalone macOS AgyPet.app (embeds agy-petd + packs/gemini-chan + packs/catalog.json + lightweight voice-engine source)
APP_VERSION=0.2.1 ./app/bundle.sh

# 3. Create macOS .dmg installer (uses native hdiutil)
./scripts/build-dmg.sh --version 0.2.1

# 4. Package plugin archive & optional character pack tarballs
./scripts/package-plugin.sh
./scripts/package-packs.sh
```

---

## 📄 License & Notices

- Source code is licensed under the **[MIT License](./LICENSE)**.
- Third-party libraries and licenses are documented in **[THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)**.
- Character packs are provided for personal desktop companionship and non-commercial use.
