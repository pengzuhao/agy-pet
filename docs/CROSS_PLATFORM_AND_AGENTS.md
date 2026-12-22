# AGY-Pet 跨平台（macOS & Windows）与多 AI Agent 统一接入指南

AGY-Pet 现已全面升级为 **跨平台（macOS + Windows）** 与 **跨 AI Agent** 统一桌面伴侣框架：一套 Go 核心守护进程（`agy-petd`）同时服务 **macOS 原生 Swift Metal 浮层** 与 **Windows C# .NET 8 WPF + WebView2 原生桌面壳（零 Node.js、零额外运行库）**，配合 **托管 Python (`uv`) 隔离语音运行时**，并通过原生跨平台子命令 `agy-petd hook` + stdio MCP Server（`agy-petd --mcp`）+ HTTP Webhook，无缝兼容主流 AI 编程与办公 Agent。

---

## 1. 跨平台能力矩阵（macOS vs Windows）

| 能力维度 | macOS (`app/`) | Windows 10/11 (`windows-app/`) |
|---|---|---|
| **桌面端架构** | 原生 Swift 6 + AppKit（`AgyPet.app`） | **C# .NET 8 WPF + WebView2 原生桌面壳（零 Node.js、零额外运行库）** |
| **透明悬浮窗渲染** | 原生 Swift `AVPlayer` + Metal NV12 硬件管线（0 WebKit） | WPF 透明无边框置顶窗 + WebView2（`https://agypet.local/` 虚拟域名映射，24fps Stacked-Alpha） |
| **防录屏隐身** | 原生 `NSWindow.sharingType = .none` | 原生 Win32 `WDA_EXCLUDEFROMCAPTURE` |
| **气泡与审批卡** | 纯原生 AppKit 磨砂玻璃浮层（极简文本 + `×`） | **纯原生 WPF** 高 DPI 独立浮层（极简文本 + `×` / 审批放行 / 状态胶囊，零额外 WebView） |
| **设置中心 UI** | 共用 `settings.html`（WKWebView 原生桥接） | 共用同一份 `settings.html`（WebView2 虚拟域名直连 `127.0.0.1:17388`，零 CORS、零重复维护） |
| **托管语音运行时** | `uv` 隔离 Python 3.12 · 自动启用 **Apple MLX**（Apple Silicon）或 **ONNX**（Intel）；设置页一键安装/清理 | `uv` 隔离 Python 3.12 · 自动启用 **ONNX (`sherpa-onnx`)**；设置页一键安装/清理 |
| **后台守护进程** | Go 单文件 `AgyPet.app/Contents/Helpers/agy-petd`（`127.0.0.1:17388`） | Go 单文件 `bin\agy-petd.exe`（`x64`） |
| **配置与托管数据路径** | 配置：`~/.config/agy-pet/` · 托管语音：`~/Library/Application Support/AgyPet/` | 配置：`%APPDATA%\agy-pet\` · 托管语音：`%LOCALAPPDATA%\AgyPet\data\` |
| **一键安装方式** | `.dmg` 拖入 `/Applications` 或 `curl -fsSL .../install.sh \| bash` | `AgyPet-*-win-x64.zip` 解压即用 或 `irm .../install.ps1 \| iex` |

---

## 1.5 托管 Python (`uv`) 隔离语音运行时（零系统污染）

为了避免污染用户的系统 Python 或全局环境变量，AGY-Pet 将本地离线语音引擎升级为 **按需托管的隔离 Python 3.12 运行时**：

- **完全隔离、不碰系统 Python**：`agy-petd` 自动在独立应用数据目录（macOS：`~/Library/Application Support/AgyPet/`；Windows：`%LOCALAPPDATA%\AgyPet\data\`）内维护 `runtime/uv`、`runtime/python`（Python 3.12）、`runtime/venv` 与 `models/`，全程不修改系统 Python 或全局 `PATH`。
- **平台依赖自动分组**：
  - **macOS Apple Silicon (`darwin/arm64`)**：自动附带 `--extra mlx`，启用 **Apple MLX** 加速（Qwen3-TTS / Qwen3-ASR + ONNX 兜底）。
  - **Windows / Intel macOS**：自动仅安装跨平台 **ONNX (`sherpa-onnx`)** 依赖组，跳过 macOS 专属 MLX 包，杜绝跨平台装包报错。
- **设置页一键安装与一键清理**：
  - 打开 **设置中心 → 通用与外观 → 本地语音运行时（托管 Python 3.12 · 零系统污染）** 卡片。
  - 支持选择 **自动 / 国内镜像 (`hf-mirror`)**，点击 **「一键安装本地语音」** 即可通过 SSE (`voice_setup_progress`) 实时查看每一步安装进度与磁盘占用。
  - 不再需要本地语音时，点击 **「清理语音运行时与模型」**（行内二次确认）即可彻底删除托管 `runtime/` 与 `models/` 并自动切回极简模式（若检测到开发仓库 `voice-engine/.venv`，自动进入开发模式且不误删开发目录）。
- **核心本地接口 (`127.0.0.1:17388`)**：
  - `GET /api/voice/runtime`：查询安装状态、平台后端 (`mlx` / `onnx`)、进度、磁盘占用与目录路径。
  - `POST /api/voice/setup`：触发后台安装（支持 `{"downloadModels":true,"mirror":"auto|china"}`），通过 SSE `voice_setup_progress` 实时推送进度。
  - `POST /api/voice/uninstall`：停止语音进程并安全清理托管目录（`{"removeModels":true}`）。

---

## 2. 支持的 AI Agent 清单与接入方式

所有钩子均直接调用 `agy-petd hook --agent <id> --event <ev>`，**不依赖 bash、jq 或 curl**，在 macOS 与 Windows 上 100% 一致。所有写入配置文件的操作都会先自动生成 `.agypet.bak` 备份，且支持随时无损卸载。

| Agent | 标识 (`id`) | Hook 联动 | MCP 控宠 | Skill 技能 | 语音派活 | 配置文件位置 |
|---|---|---|---|---|---|---|
| **Antigravity (AGY)** | `agy` | ✅ 全生命周期 + 高危审批 | ✅ `mcp_config.json` | — | ✅ 侧边栏直连 | `~/.gemini/config/hooks.json` & `~/.gemini/antigravity/mcp_config.json` |
| **Claude Code** | `claude` | ✅ `PreToolUse` / `PostToolUse` / `UserPromptSubmit` / `Stop` / `Notification` | ✅ `~/.claude.json` | — | ✅ `claude -p` | `~/.claude/settings.json` & `~/.claude.json` |
| **OpenAI Codex / GPT** | `codex` (别名 `gpt`) | ✅ `notify` (`agent-turn-complete`) | ✅ `[mcp_servers.agy-pet]` | — | ✅ `codex exec` | `~/.codex/config.toml` |
| **Cursor** | `cursor` | ✅ `beforeSubmitPrompt` / `beforeShellExecution` / `preToolUse` / `afterFileEdit` / `stop` | ✅ `~/.cursor/mcp.json` | — | ✅ `cursor-agent` | `~/.cursor/hooks.json` & `~/.cursor/mcp.json` |
| **WorkBuddy** | `workbuddy` | — | ✅ `~/.workbuddy/mcp.json` | ✅ `SKILL.md` | — | `~/.workbuddy/mcp.json` & `~/.workbuddy/skills/agy-pet/SKILL.md` |
| **DSH** | `dsh` | ✅ CLI / Webhook | ✅ `agy-petd --mcp` | ✅ `SKILL.md` | — | `~/.dsh/skills/agy-pet/SKILL.md` |
| **任意其他 Agent / 脚本** | `generic` | ✅ `agy-petd hook` & Webhook | ✅ `agy-petd --mcp` | — | — | `POST http://127.0.0.1:17388/api/agents/generic/event` |

---

## 3. 三种一键接入方式

### 方式 A：直接通过各 Agent CLI 作为原生插件安装（推荐）

本仓库已按各平台官方规范内置完整插件清单，可直接使用对应 Agent 的插件命令安装：

#### 1) Antigravity (`agy` CLI)
清单：`plugin.json` + `mcp_config.json` + `hooks.json` + `skills/agy-pet/SKILL.md`
```bash
agy plugin install https://github.com/pengzuhao/agy-pet
```

#### 2) Claude Code (`claude` CLI)
清单：`.claude-plugin/marketplace.json` + `.claude-plugin/plugin.json` + `.claude-plugin/mcp.json` + `hooks/claude-hooks.json` + `skills/agy-pet/SKILL.md`
```bash
# 终端命令行安装
claude plugin marketplace add pengzuhao/agy-pet
claude plugin install agy-pet@agy-pet

# 或在 Claude Code 对话内执行
/plugin marketplace add pengzuhao/agy-pet
/plugin install agy-pet@agy-pet
```

#### 3) OpenAI Codex / GPT (`codex` CLI)
清单：`.agents/plugins/marketplace.json` + `.codex-plugin/plugin.json` + `.codex-plugin/mcp.json` + `skills/agy-pet/SKILL.md`
```bash
# 通过 Codex 原生插件市场安装
codex plugin marketplace add pengzuhao/agy-pet
codex plugin add agy-pet@agy-pet

# 或单独注册 MCP（若已通过 install.sh / install.ps1 安装）
codex mcp add agy-pet -- ~/.agy-pet/daemon/bin/agy-petd --mcp
```

#### 4) Cursor (`cursor` / `cursor-agent` CLI)
清单：`.cursor-plugin/plugin.json` + `.cursor-plugin/marketplace.json` + `.cursor-plugin/mcp.json` + `hooks/cursor-hooks.json` + `skills/agy-pet/SKILL.md`
```bash
# 克隆为 Cursor 本地用户级插件（重启 Cursor 或执行 Reload Window 生效）
git clone --depth 1 https://github.com/pengzuhao/agy-pet.git ~/.cursor/plugins/local/agy-pet

# 或直接通过 AGY-Pet 写入 ~/.cursor/hooks.json 与 ~/.cursor/mcp.json
~/.agy-pet/daemon/bin/agy-petd install-agent --agent cursor
```

#### 5) WorkBuddy / DSH / 通用 Agent Skills（Open Agent Skills 标准）
清单：`skills/agy-pet/SKILL.md` + `agy-petd --mcp`
```bash
# 通过开源 Agent Skills CLI 安装技能
npx skills add pengzuhao/agy-pet

# 或通过 AGY-Pet 写入 WorkBuddy / DSH 配置
~/.agy-pet/daemon/bin/agy-petd install-agent --agent workbuddy --agent dsh
```

> 提示：通过各 Agent CLI 安装插件后，如需桌面悬浮透明桌宠，请确保已运行一次 [install.sh](../install.sh)（macOS）或 [install.ps1](../install.ps1)（Windows）完成本地 `agy-petd` 与桌面端构建。

### 方式 B：图形界面一键接入
1. 打开桌宠右键菜单 → **「🤖 AI Agent 接入管理…」**（或打开设置中心 → 左侧 **「🤖 AI Agent 接入」**）。
2. 页面会自动扫描本机已安装的 Agent，并展示检测状态、Hook / MCP / Skill 接入状态与活跃任务数。
3. 点击对应卡片上的 **「⚡ 一键接入」** 即可自动完成备份与配置写入；不需要时点 **「卸载」** 无损清理。
4. 在页面顶部可自由选择 **「🎙️ 语音派活默认目标 Agent」**（`auto` 智能自动 / 指定 `agy` / `claude` / `codex` / `cursor`）。

### 方式 C：统一 CLI 批量管理（macOS / Windows 通用）

```bash
# 1. 扫描并查看本机所有 Agent 的接入状态
./daemon/bin/agy-petd agents

# 2. 一键接入指定的一个或多个 Agent（支持别名 gpt -> codex）
./daemon/bin/agy-petd install-agent --agent claude --agent cursor --agent codex --agent agy --agent workbuddy --agent dsh

# 3. 卸载指定 Agent 的 AGY-Pet 钩子与 MCP 配置（不破坏原有其他配置）
./daemon/bin/agy-petd uninstall-agent --agent claude
```

Windows PowerShell 下只需将 `./daemon/bin/agy-petd` 替换为 `.\daemon\bin\agy-petd.exe`。

---

## 4. Windows 10 / 11 安装与运行指南（原生 C# .NET 8 WPF）

Windows 桌面端采用 **C# .NET 8 WPF + WebView2 原生桌面壳（零 Node.js、零额外运行库）**，通过自包含发布直接打包为独立目录 / `.zip` 发行包。

### 方式一：下载预编译包或一键安装（推荐，免装 Node.js / Python / .NET）

从 [GitHub Releases](https://github.com/pengzuhao/agy-pet/releases) 下载 `AgyPet-v0.2.0-win-x64.zip` 解压后运行 `AgyPet.exe`，或在 PowerShell 中一键安装到 `%LOCALAPPDATA%\AgyPet`：

```powershell
# 默认安装（优先下载预编译 C# WPF 发行包，自动创建快捷方式；免 Node.js、免手动装 Python）
irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1 | iex

# 极简模式启动（如需语音，后续随时在「设置中心 → 通用与外观」一键安装托管 Python 语音运行时）
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -Edition lite

# 从源码构建安装（需本机已安装 Go 1.24+ 与 .NET 8 SDK，无需 Node.js）
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -FromSource
```

### 日常启停与运行模式切换

```powershell
# 启动原生 AgyPet.exe 与 agy-petd.exe（可加 -Mode super 或 -Mode minimal 覆盖运行模式）
.\scripts\start.ps1
.\scripts\start.ps1 -Mode minimal

# 安全停止
.\scripts\stop.ps1
```

也可随时在桌宠右键 / 系统托盘菜单的 **「⚡ 运行模式」** 或设置中心顶部卡片一键切换 **🚀 超级模式** 与 **🪶 极简模式**（切换极简模式时会自动关闭 `voice-engine` 释放内存，同时保留全部动画、互动与多 Agent 联动）；本地语音运行时也可在设置中心卡片中随时一键安装或彻底清理。

### Windows 本地源码构建与打包（自包含 `.zip`）

需要 Go 1.24+ 与 .NET 8 SDK（无需 Node.js）：

```powershell
# 一键编译 agy-petd.exe + dotnet publish (win-x64 self-contained) + 打包独立发行包
.\scripts\build-windows.ps1 -Version 0.2.0
```

打包产物位于 `dist\AgyPet-win-x64\` 与 `dist\AgyPet-v0.2.0-win-x64.zip`（内置 `AgyPet.exe`、`bin\agy-petd.exe`、共享 Web 资源、内置 `dafeiyu` 角色包与轻量 `voice-engine` 源码）。

---

## 5. 通用 HTTP / CLI 事件协议（接入自研 Agent 或脚本）

任何编程语言、CI 流水线、自定义 Agent 或终端脚本都可以通过下面两种方式实时驱动桌宠动画与语音播报：

### 1) HTTP Webhook（最简单）

```bash
# 汇报开始干活
curl -X POST http://127.0.0.1:17388/api/agents/dsh/event \
  -H 'Content-Type: application/json' \
  -d '{"status":"working","summary":"正在执行集群巡检..."}'

# 汇报任务完成（会触发开心动作 + 气泡提示）
curl -X POST http://127.0.0.1:17388/api/agents/generic/event \
  -H 'Content-Type: application/json' \
  -d '{"status":"done","summary":"镜像构建并推送完成"}'
```

`status` 支持：`thinking`、`working`、`done`、`error`、`alert`、`idle`。

### 2) 跨平台 CLI 钩子

```bash
echo '{"tool_name":"Bash","summary":"kubectl get pods"}' | agy-petd hook --agent claude --event PreToolUse
```

`agy-petd hook` 会根据 `--agent` 自动输出对应客户端期望的审批方言 JSON：
- **Claude Code**：`{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow|deny|ask"}}`
- **Cursor**：`{"permission":"allow|deny|ask"}`
- **Antigravity**：`{"decision":"allow|deny|ask"}`
