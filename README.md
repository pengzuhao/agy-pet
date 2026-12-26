<div align="center">

# ✨ AGY-Pet

**macOS-First · 100% Local Desktop Companion for AI Coding Agents**

Native Swift 6 Metal transparent overlay + local Go daemon (`127.0.0.1`) · Works out of the box with Antigravity, Claude Code, Codex, Cursor, WorkBuddy, DSH & MCP · Built-in flagship pack + 11 optional downloadable packs · Optional offline voice engine

[![macOS First](https://img.shields.io/badge/macOS-13%2B%20(Primary)-000000?logo=apple&logoColor=white)](https://github.com/pengzuhao/agy-pet/releases)
[![Windows Native WPF](https://img.shields.io/badge/Windows-10%2F11%20(.NET%208%20WPF)-0078D6?logo=windows&logoColor=white)](./docs/CROSS_PLATFORM_AND_AGENTS.md)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](./app/Package.swift)
[![Go 1.24](https://img.shields.io/badge/Go-1.24-00ADD8?logo=go&logoColor=white)](./daemon/go.mod)
[![100% Local](https://img.shields.io/badge/Privacy-100%25%20Local%20Loopback-10B981)](./SECURITY.md)
[![License: MIT](https://img.shields.io/badge/License-MIT-6366F1.svg)](./LICENSE)

<br/>

<img src="./docs/assets/hero-cast.png" alt="AGY-Pet 角色阵容：大肥鱼、Gemini 娘、美女豆姐、Claude 大小姐、GPT 白龙女王、憨批豆包、紫罗兰 Gemini 娘、国风千问娘、Grok 娘" width="100%" />

<p>
  <a href="#-30-second-quickstart">30s Quickstart</a> •
  <a href="#-platform-support">Platforms</a> •
  <a href="#-ai-agent-integrations">AI Agents</a> •
  <a href="#-character-packs">Packs (1+11)</a> •
  <a href="#-optional-offline-voice-engine">Voice & Personas</a> •
  <a href="#-architecture--documentation">Docs</a>
</p>

</div>

---

## 🚀 30-Second Quickstart

### Option 1: macOS `.dmg` (Recommended — Zero Toolchain Required)

1. Download **`AgyPet-v0.2.0-macos.dmg`** from [GitHub Releases](https://github.com/pengzuhao/agy-pet/releases).
2. Open the `.dmg` and drag **`AgyPet.app`** to **`/Applications`**.
3. Launch **`AgyPet.app`** — `agy-petd` and the flagship **大肥鱼 (`dafeiyu`)** pack are embedded inside the app bundle, so it runs standalone with zero repo clone.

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

<details>
<summary>Windows 10/11 (Native C# .NET 8 WPF + WebView2) Quickstart</summary>

**Zero Node.js · Zero Electron · Zero extra runtime required** (self-contained C# .NET 8 WPF + WebView2 desktop shell):

1. Download **`AgyPet-v0.2.0-win-x64.zip`** from [GitHub Releases](https://github.com/pengzuhao/agy-pet/releases), extract and launch `AgyPet.exe`, **or** run the one-line PowerShell installer:

```powershell
# Default install (downloads prebuilt self-contained C# WPF bundle; no Node.js or Python needed)
irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1 | iex

# Minimal / Lite edition (starts in minimal mode; install managed voice runtime anytime from Settings)
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -Edition lite

# Build from source (requires Go 1.24+ and .NET 8 SDK — zero Node.js)
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -FromSource
```

Need offline voice TTS/STT? Open **Settings Center → 通用与外观 → 本地语音运行时** and click **「一键安装本地语音」** to install an isolated `uv` + Python 3.12 runtime (auto-configured for ONNX on Windows, zero system Python pollution).

See [docs/CROSS_PLATFORM_AND_AGENTS.md](./docs/CROSS_PLATFORM_AND_AGENTS.md) for Windows packaging and details.

</details>

---

## 💻 Platform Support

| Platform | Status | Client | Highlights |
| --- | --- | --- | --- |
| **macOS 13+ (Apple Silicon & Intel)** | **Primary (First-Class)** | Native Swift 6 (`AgyPet.app`) | Metal NV12 stacked-alpha 24fps video, dual `NSPanel` zero-obstruction overlay, full-screen IDE visibility, screen-share hiding (`sharingType = .none`), global voice hotkeys, standalone `.dmg` |
| **Windows 10/11 (x64)** | **Native WPF** | **C# .NET 8 WPF + WebView2 原生桌面壳（零 Node.js、零额外运行库）** (`windows-app/`) | Self-contained `.exe` bundle, transparent WebView2 stacked-alpha pet overlay (`https://agypet.local/`), pure native WPF bubbles/approvals/tray, shared Settings UI, Go daemon multi-agent hooks & MCP |

---

## 🤖 AI Agent Integrations

### Hooks & MCP Always-On · Antigravity LS Optional Enhancement

- **Always-on primary path (Zero tokens required)**: Lifecycle **Hooks** and the built-in **stdio MCP server** (`pet_open_panel`, `pet_status`, `pet_switch_pack`, `pet_set_idle_motion`, `pet_play_motion`, `pet_toggle_showcase`, `pet_launch_desktop`) work out of the box across every supported AI agent with instant fail-open behavior.
- **Antigravity LS (Optional enhancement)**: When using Antigravity Desktop App, running `/pet-connect` inside an Antigravity chat session hot-syncs the in-memory Language Server context (`127.0.0.1`, never persisted to disk) to unlock voice-to-sidebar task dispatch and live quota badges. If LS is disconnected, Hooks and MCP continue running cleanly and silently.

### Connect in One Click

Open **Settings Center → AI Agent Integrations** to auto-detect installed tools and click **Connect** (existing configs are backed up automatically), or install directly via CLI:

| AI Agent | Capabilities | CLI / Plugin Install |
| --- | --- | --- |
| **Antigravity (`agy`)** | Lifecycle Hooks · Opt-in Approval · MCP · Optional `/pet-connect` Sidebar Dispatch | `agy plugin install https://github.com/pengzuhao/agy-pet` |
| **Claude Code** | `PreToolUse`/`PostToolUse`/`Stop` Hooks · Approval · MCP · `claude -p` | `claude plugin marketplace add pengzuhao/agy-pet && claude plugin install agy-pet@agy-pet` |
| **OpenAI Codex** | `config.toml` notify hook · MCP · `codex exec` | `codex plugin marketplace add pengzuhao/agy-pet && codex plugin add agy-pet@agy-pet` |
| **Cursor** | `hooks.json` (with shell approval) · MCP · CLI | `git clone --depth 1 https://github.com/pengzuhao/agy-pet.git ~/.cursor/plugins/local/agy-pet` |
| **WorkBuddy / DSH / Generic** | `mcp.json` · `SKILL.md` · `agy-petd hook --agent generic` · HTTP Webhook | `agy-petd install-agent --agent workbuddy --agent dsh` |

---

## 🌟 Character Packs

To keep the Git repository lightweight and fast to clone, AGY-Pet ships **1 flagship pack built-in** and provides **11 optional packs** for one-click on-demand download from **Settings Center → Character Packs** (powered by [`packs/catalog.json`](./packs/catalog.json) and GitHub Releases `packs-v1`). Custom `.vrm` / `.glb` / `.fbx` / `.mp4` drag-and-drop import is also built in.

<table>
  <tr>
    <td align="center" width="28%">
      <img src="./packs/dafeiyu/preview.png" alt="大肥鱼 · 干饭 DeepSeek" height="170" /><br/>
      <b>🐋 大肥鱼 · 干饭 DeepSeek</b><br/>
      <code>dafeiyu</code> · <b>Built-in Flagship</b><br/>
      <sub>16 × 24fps Stacked-Alpha clips · ~22 MB</sub>
    </td>
    <td width="72%" valign="top">
      <b>11 Optional Downloadable Packs (<code>packs/catalog.json</code>)</b><br/><br/>
      <table>
        <thead>
          <tr><th>Pack</th><th>ID</th><th>Clips</th><th>Default Persona × Voice</th></tr>
        </thead>
        <tbody>
          <tr><td>✨ Gemini 娘 · 星穹猫娘</td><td><code>gemini-chan</code></td><td>16</td><td>傲娇吃醋猫娘 × 软萌猫娘</td></tr>
          <tr><td>🧣 美女豆姐 · 御姐豆包</td><td><code>doujie</code></td><td>16</td><td>温柔慵懒大姐姐 × 慵懒御姐</td></tr>
          <tr><td>🌻 Claude 大小姐</td><td><code>claude-ojou</code></td><td>16</td><td>傲娇吃醋猫娘 × 傲娇大小姐</td></tr>
          <tr><td>🐉 GPT 大小姐 · 白龙女王</td><td><code>gpt-dragon</code></td><td>16</td><td>高冷反差学姐 × 清冷女王</td></tr>
          <tr><td>🤤 憨批豆包</td><td><code>doubao-hanpi</code></td><td>17</td><td>傻憨呆瓜 × 憨批豆包音</td></tr>
          <tr><td>🔮 Gemini 娘 · 紫罗兰星语</td><td><code>gemini-violet</code></td><td>16</td><td>傲娇吃醋猫娘 × 软萌猫娘</td></tr>
          <tr><td>🪭 千问娘 · 国风青花</td><td><code>qwen-chan</code></td><td>16</td><td>元气软萌小伙伴 × 元气甜妹</td></tr>
          <tr><td>🦇 Grok 娘 · 暗夜魅魔</td><td><code>grok-chan</code></td><td>16</td><td>毒舌吐槽搭子 × 慵懒御姐</td></tr>
          <tr><td>🦞 阿虾 · 暴走龙虾精</td><td><code>openclaw-lobster</code></td><td>12</td><td>毒舌吐槽搭子 × 热血少年音</td></tr>
          <tr><td>🍊 禅豚大师 · 佛系运维水豚</td><td><code>capy-monk</code></td><td>11</td><td>温柔慵懒大姐姐 × 佛系禅师低音</td></tr>
          <tr><td>🖥️ 小麦机 1984 · 复古终端精灵</td><td><code>retro-mac-bot</code></td><td>13</td><td>毒舌吐槽搭子 × 复古电子管家</td></tr>
        </tbody>
      </table>
    </td>
  </tr>
</table>

### Live Motion Previews (24fps Stacked-Alpha Video · 12 Public Packs)

<table>
  <tr>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/dafeiyu-eat.gif" alt="大肥鱼 · 闷头干饭" width="155" /><br/>
      <b>大肥鱼 · 闷头干饭</b>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gemini-chan-wave.gif" alt="Gemini 娘 · 双爪招财" width="155" /><br/>
      <b>Gemini 娘 · 双爪招财</b>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/doujie-heisi-kiss.gif" alt="美女豆姐 · 飞吻 Wink" width="155" /><br/>
      <b>美女豆姐 · 飞吻 Wink</b>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/claude-ojou-curtsy.gif" alt="Claude 大小姐 · 屈膝礼" width="155" /><br/>
      <b>Claude 大小姐 · 屈膝礼</b>
    </td>
  </tr>
  <tr>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gpt-dragon-wing.gif" alt="GPT 女王 · 振翼悬浮" width="155" /><br/>
      <b>GPT 女王 · 振翼悬浮</b>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/doubao-hanpi-geyou.gif" alt="憨批豆包 · 葛优躺" width="155" /><br/>
      <b>憨批豆包 · 葛优躺</b>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gemini-violet-twirl.gif" alt="紫罗兰 Gemini · 星纱转圈" width="155" /><br/>
      <b>紫罗兰 Gemini · 星纱转圈</b>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/qwen-chan-fan.gif" alt="千问娘 · 折扇轻摇" width="155" /><br/>
      <b>千问娘 · 折扇轻摇</b>
    </td>
  </tr>
  <tr>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/grok-chan-wing.gif" alt="Grok 娘 · 展翼坏笑" width="155" /><br/>
      <b>Grok 娘 · 展翼坏笑</b>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/openclaw-lobster-delc.gif" alt="阿虾 · 物理删 C 盘" width="155" /><br/>
      <b>阿虾 · 物理删 C 盘</b>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/capy-monk-p0.gif" alt="禅豚大师 · P0 红警敲木鱼" width="155" /><br/>
      <b>禅豚大师 · P0 红警敲木鱼</b>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/retro-mac-bot-oom.gif" alt="小麦机 1984 · 128K OOM 喷纸带" width="155" /><br/>
      <b>小麦机 1984 · 128K OOM 喷纸带</b>
    </td>
  </tr>
</table>

---

## 🎙️ Optional Offline Voice Engine & Personas

The local `voice-engine` is **100% optional**, runs inside an **isolated managed Python (`uv`) runtime with zero system Python pollution**, and **unloads automatically when idle (0 MB VRAM/RAM while sleeping)**. You can toggle between modes anytime from Settings, the menu bar, or CLI (`agy-pet mode minimal` / `agy-pet mode super`):

- **🪶 Minimal Mode (`--lite`)**: Zero Python/`uv`/voice models. Keeps transparent 24fps animations, petting/poking interactions, pinned/carousel motions, multi-agent status bubbles, opt-in approvals, and 21 system awareness triggers.
- **🚀 Super Mode (Full)**: Adds 100% local offline TTS (`Apple Silicon MLX Qwen3-TTS` ➔ `Kokoro v1.1-zh` ➔ `macOS say`), offline STT (`Qwen3-ASR` / `SenseVoice` / `SFSpeechRecognizer`), 7-emotion modulation, 8 instant WAV cues, and **Full-Duplex Voice Chat** (`⌥⌃Space`, `⌥Space`, `⌥⇧Space`, `Esc` cancel):
  - **Full-Duplex Barge-In & Thinking-Phase Supplement Capture**: Single-graph `AVAudioEngine` + macOS VPIO hardware AEC; interrupt mid-reply smoothly, or add follow-up words while the pet is still `.thinking` — it immediately aborts thinking, captures full pre-roll audio, and stitches your complete question together without polluting memory.
  - **Local Owner Voiceprint & Overlap Separation**: Guided 8s VPIO enrollment (`CAM++` + `TEN-VAD`) locks onto your voice from `t=0s`, ignores background playback/bystanders, supports dynamic multi-pack guest wake words with a 30s guest window, and optionally runs local `VoxLock INT8` target-speaker separation during simultaneous speech overlap.
  - **Selectable Chat Model & Read-Through / Write-Split Context**: Pick any live `agy models` chat brain directly in macOS Settings or the AGY MCP Plugin panel (instant hot-switch with memory intact). Casual pet preferences stay isolated in `~/.config/agy-pet/companion_profile.json`, while technical/work questions get `<5ms` zero-daemon **read-only** recall from your local knowledge vault (when present) plus active IDE session context.
- **📦 托管 Python (`uv`) 隔离语音运行时（零系统污染）**:
  - **不碰系统 Python / 全局 PATH**：由 `agy-petd` 在应用独立数据目录内托管安装 `uv`、Python 3.12、隔离虚拟环境与离线模型（macOS：`~/Library/Application Support/AgyPet/`；Windows：`%LOCALAPPDATA%\AgyPet\data\`）。
  - **设置页一键安装 / 一键清理**：打开 **设置中心 → 通用与外观 → 本地语音运行时**，支持自动/国内镜像（`hf-mirror`）选择、实时进度条展示，以及一键彻底清理运行时与模型释放磁盘空间。
  - **平台依赖自动分组**：macOS Apple Silicon (`darwin/arm64`) 自动启用 **Apple MLX** (`--extra mlx`) 加速；Windows 与 Intel macOS 自动启用跨平台 **ONNX (`sherpa-onnx`)** 后端。

| Feature | Included Presets |
| --- | --- |
| **6 Personas** | `tsundere_cat` (傲娇吃醋猫娘) · `genki_helper` (元气软萌小伙伴) · `gentle_sister` (温柔慵懒大姐姐) · `sarcastic_buddy` (毒舌吐槽搭子) · `kuudere_senpai` (高冷反差学姐) · `silly_goof` (傻憨呆瓜) |
| **13 Local Voices** | `neko_sweet` · `mochi_moe` · `genki_girl` · `ojou_tsun` · `lazy_oneesan` · `cool_queen` · `hanpi_doubao` · `nailong_goof` · `shinchan_classic` · `claw_bro` · `capy_zen` · `rtx_boss` · `mac_8bit` |
| **21 System Monitors** | CPU/RAM/Swap/Thermal spikes · Battery/Power/AirPods/External Display · Network drop/recovery · Idle/Late-night wellness · Focus/Music/Video & **Meeting anti-disturb mode** (auto-silences when mic/camera is active) |

---

## 🏗️ Architecture & Documentation

All services bind strictly to `127.0.0.1` with zero external cloud dependencies:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./docs/assets/architecture-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="./docs/assets/architecture-light.png" />
  <img src="./docs/assets/architecture-light.png" alt="AGY-Pet 100% local multi-process architecture" width="100%" />
</picture>

- 📐 **[DESIGN.md](./DESIGN.md)** — HTTP/SSE API contracts, state machine, and hook protocol.
- 🌐 **[docs/CROSS_PLATFORM_AND_AGENTS.md](./docs/CROSS_PLATFORM_AND_AGENTS.md)** — Multi-agent configuration paths, generic webhooks, and experimental Windows guide.
- 🎬 **[docs/ASSET_GENERATION.md](./docs/ASSET_GENERATION.md)** — Creating & importing 24fps transparent video and 3D packs.
- 🎙️ **[docs/VOICE_SYNTHESIS.md](./docs/VOICE_SYNTHESIS.md)** — Local TTS backends and custom reference voice cloning.
- 🎭 **[docs/PERSONA_GUIDE.md](./docs/PERSONA_GUIDE.md)** — Custom persona definitions and memory tuning.
- 🔌 **[docs/MARKETPLACE_SUBMISSION.md](./docs/MARKETPLACE_SUBMISSION.md)** — Packaging and validating the plugin bundle (`./scripts/package-plugin.sh`).
- 🤝 **[CONTRIBUTING.md](./CONTRIBUTING.md)** · 🔒 **[SECURITY.md](./SECURITY.md)** · 📋 **[CHANGELOG.md](./CHANGELOG.md)**

---

## 🛠️ Building & Packaging from Source

```bash
# 1. Run Go daemon tests and build binary
go -C daemon test -race -count=1 ./...
go -C daemon build -o bin/agy-petd ./cmd/agy-petd

# 2. Build standalone macOS AgyPet.app (embeds agy-petd + packs/dafeiyu + packs/catalog.json + lightweight voice-engine source)
APP_VERSION=0.2.0 ./app/bundle.sh

# 3. Create macOS .dmg installer (uses native hdiutil)
./scripts/build-dmg.sh --version 0.2.0

# 4. Build standalone Windows C# .NET 8 WPF bundle (on Windows with Go 1.24+ & .NET 8 SDK)
# pwsh -File ./scripts/build-windows.ps1 -Version 0.2.0

# 5. Package plugin archive & optional character pack tarballs
./scripts/package-plugin.sh
./scripts/package-packs.sh
```

---

## 📄 License & Notices

- Source code is licensed under the **[MIT License](./LICENSE)**.
- Third-party libraries and licenses are documented in **[THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)**.
- Character packs are provided for personal desktop companionship and non-commercial use.
