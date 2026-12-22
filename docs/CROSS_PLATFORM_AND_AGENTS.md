# AGY-Pet 跨平台（macOS & Windows）与多 AI Agent 统一接入指南

AGY-Pet 现已全面升级为 **跨平台（macOS + Windows）** 与 **跨 AI Agent** 统一桌面伴侣框架：一套 Go 核心守护进程（`agy-petd`）同时服务 macOS 原生 Swift Metal 浮层与 Windows Electron GPU 浮层，并通过原生跨平台子命令 `agy-petd hook` + stdio MCP Server（`agy-petd --mcp`）+ HTTP Webhook，无缝兼容主流 AI 编程与办公 Agent。

---

## 1. 跨平台能力矩阵（macOS vs Windows）

| 能力维度 | macOS (`app/`) | Windows 10/11 (`windows-app/`) |
|---|---|---|
| **透明悬浮窗渲染** | 原生 Swift `AVPlayer` + Metal NV12 硬件管线（0 WebKit） | Electron 无边框透明置顶窗 + GPU WebGL2 Stacked-Alpha（`512×1024`） |
| **防录屏隐身** | 原生 `NSWindow.sharingType = .none` | 原生 `BrowserWindow.setContentProtection(true)`（`WDA_EXCLUDEFROMCAPTURE`） |
| **气泡与审批卡** | 纯原生 AppKit 磨砂玻璃浮层（极简文本 + `×`） | 无边框透明独立浮层（极简文本 + `×` / 审批放行 / 额度倒计时） |
| **设置中心 UI** | 共用 `settings.html`（含素材/音色/性格导入 + AI Agent 接入页） | 共用同一份 `settings.html`（Electron IPC 桥接原生文件对话框，零重复维护） |
| **本地离线语音 TTS** | MLX Qwen3-TTS + Kokoro（全量版） / 无语音进程（极简版） | Kokoro v1.1-zh（全量版） / 无语音进程（极简版） |
| **后台守护进程** | Go 单文件 `daemon/bin/agy-petd`（`127.0.0.1:17388`） | Go 单文件 `daemon/bin/agy-petd.exe`（`x64` & `arm64`） |
| **配置与资产路径** | `~/.config/agy-pet/` | `%APPDATA%\agy-pet\` |
| **受控电脑控制 & Peekaboo** | ✅ 可选（默认关闭，详见 [COMPUTER_CONTROL.md](./COMPUTER_CONTROL.md)） | ⏳ 规划中（设置页自动隐藏控制项，零报错） |
| **一键安装方式** | `curl -fsSL .../install.sh \| bash` | `irm .../install.ps1 \| iex` |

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

## 4. Windows 10 / 11 安装与运行指南

### 一键安装（PowerShell）

```powershell
# 默认全量安装（超级模式：含 voice-engine 及 Kokoro 本地语音模型）
irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1 | iex

# 可选非聊天极简版（不下载 voice-engine、模型与声音素材，免装 uv/Python，默认以极简模式启动）
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -Edition lite
```

### 日常启停与运行模式切换

```powershell
# 启动（可加 -Mode super 或 -Mode minimal 覆盖运行模式）
.\scripts\start.ps1
.\scripts\start.ps1 -Mode minimal

# 安全停止
.\scripts\stop.ps1
```

也可随时在桌宠右键 / 托盘菜单的 **「⚡ 运行模式」** 或设置中心顶部卡片一键切换 **🚀 超级模式** 与 **🪶 极简模式**（切换极简模式时会自动关闭 `voice-engine` 释放内存，同时保留全部动画、互动与多 Agent 联动）。

### Windows 本地打包为安装器（`.exe` NSIS / 绿色便携版）

```powershell
cd daemon
go build -o bin\agy-petd.exe .\cmd\agy-petd
cd ..\windows-app
npm install
npm run dist:win
```

打包产物位于 `windows-app\dist\`。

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

### 3) 内置 MCP 工具清单（`agy-petd --mcp`）

- **基础桌宠工具（默认暴露，跨平台，共 9 个）**：`pet_open_panel`、`pet_status`、`pet_switch_pack`、`pet_set_idle_motion`、`pet_play_motion`、`pet_toggle_showcase`、`pet_launch_desktop`、`pet_app_state`、`pet_app_update_config`。
- **受控桌面控制工具（仅 macOS 且同时开启 `controlEnabled` + `controlPeekabooEnabled` 后动态暴露，共 6 个）**：`desktop_list`、`desktop_see`、`desktop_click`、`desktop_type`、`desktop_hotkey`、`desktop_menu`。详细安全边界与安装步骤见 [macOS 电脑控制与安全护栏指南](./COMPUTER_CONTROL.md)。
