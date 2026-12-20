# Antigravity Official Plugin Marketplace 上架清单（DeskPaw Companion）

本文档用于指导将本项目的**轨 2 干净原创插件**（`marketplace-plugin/`，品牌名 **`DeskPaw Companion` / `desk-paw`**）提交至 Antigravity 官方 Plugin Marketplace。

---

## 1. 双轨分发策略说明

| 维度 | 轨 1：仓库直装完整版（根目录） | 轨 2：官方 Marketplace 版（`marketplace-plugin/`） |
| :--- | :--- | :--- |
| 插件 ID / 显示名 | `agy-pet` / `AGY-Pet Desktop Companion` | `desk-paw` / `DeskPaw Companion` |
| 安装方式 | `agy plugin install https://github.com/pengzuhao/agy-pet` | Antigravity Plugin Marketplace / `desk-paw-plugin.zip` |
| 包体策略 | 仓库全量（含 9 角色 145 条视频、macOS 源码与 Go Daemon） | 极轻量纯插件包（< 30 KB），按需自动检测本地或从 GitHub Releases 下载 `agy-petd` 至 `${PLUGIN_DATA}` |
| IP / 商标合规 | 开源社区同人角色展示 | 100% 独立原创品牌与矢量图标，无任何第三方 AI 品牌名冲突 |

---

## 2. 提交前必检清单（Pre-Submission Checklist）

提交表单前，请按顺序执行并确认以下全部检查项均通过：

- [ ] **严格本地插件校验（0 errors, 0 warnings）**：
  ```bash
  agy plugin validate --strict ./marketplace-plugin
  ```
- [ ] **压缩包真实结构校验（模拟 Marketplace 分发包）**：
  ```bash
  (cd marketplace-plugin && zip -r /tmp/desk-paw-plugin.zip . -x "*.DS_Store" "__MACOSX/*")
  agy plugin validate --strict /tmp/desk-paw-plugin.zip
  ```
- [ ] **脚本权限与语法校验**：
  ```bash
  ls -la marketplace-plugin/scripts/
  bash -n marketplace-plugin/scripts/mcp-server.sh
  bash -n marketplace-plugin/scripts/hook-bridge.sh
  ```
- [ ] **Hook 非阻塞 Fail-Open 实测**（本机未启动 `agy-petd` 时应瞬间返回合法 JSON 且退出码为 0）：
  ```bash
  printf '{}' | ./marketplace-plugin/scripts/hook-bridge.sh PreToolUse
  # 预期输出: {"decision":"allow"}
  printf '{}' | ./marketplace-plugin/scripts/hook-bridge.sh SessionStart
  # 预期输出: {}
  ```
- [ ] **发布 GitHub Release 产物**（确保 `mcp-server.sh` 首次按需下载可用）：
  ```bash
  git tag v0.1.0
  git push origin v0.1.0
  ```
  等待 `.github/workflows/release.yml` 运行成功，并确认 Release 页面包含：
  - `agy-petd-darwin-arm64`
  - `agy-petd-darwin-amd64`
  - `agy-petd-darwin-universal`
  - `agy-petd-linux-amd64`
  - `agy-petd-linux-arm64`
  - `AgyPet.app.zip`
  - `desk-paw-plugin.zip`
  - `SHA256SUMS.txt`
- [ ] **端到端冷启动实测**：
  使用干净的临时 `PLUGIN_DATA` 目录测试 `mcp-server.sh` 自动下载并响应 MCP `initialize` / `tools/list` / `resources/read`。

---

## 3. 官方提交入口与预填表单项

- **官方提交表单链接**：<https://forms.gle/2EX5RFYPoJe1UgxR9>

下表为可直接复制填写的标准表单信息：

| 表单项 | 建议填写内容 |
| :--- | :--- |
| **Plugin ID (`name`)** | `desk-paw` |
| **Display Name (`displayName`)** | `DeskPaw Companion` |
| **Version** | `0.1.0` |
| **Short Description** | `A lightweight, local-first desktop companion plugin with an interactive control panel, lifecycle hooks, and optional native macOS pet overlay.` |
| **Author / Publisher** | `pengzuhao` (`https://github.com/pengzuhao`) |
| **Repository URL** | `https://github.com/pengzuhao/agy-pet` |
| **Plugin Directory URL (Subfolder)** | `https://github.com/pengzuhao/agy-pet/tree/main/marketplace-plugin` |
| **Release Zip URL (Optional)** | `https://github.com/pengzuhao/agy-pet/releases/latest/download/desk-paw-plugin.zip` |
| **Homepage / Documentation** | `https://github.com/pengzuhao/agy-pet` |
| **License** | `MIT` |
| **Logo Path** | `assets/logo.svg`（128×128 透明底 SVG，四周 ≥10% 安全边距，明暗主题高对比） |
| **Category / Tags** | Productivity, Developer Experience, Companion, MCP App |
| **Included Components** | 1 MCP Server (`desk-paw` + MCP App UI for side pane & sidebar), 1 Lifecycle Hook group (`desk-paw`), 1 Skill (`desk-paw`), 1 Rule (`AGENTS.md`) |
| **Suggested Prompts (3)** | 1. `Open the DeskPaw Companion panel and show current status`<br>2. `Pin a favorite idle motion or configure an animation carousel`<br>3. `Start the local desktop companion overlay and preview its motions` |
| **Network & Privacy Disclosure** | 100% local runtime on `127.0.0.1:17388` with zero cloud LLM APIs, zero analytics, and zero telemetry. The only outbound network request occurs if `agy-petd` is not already installed locally, in which case `scripts/mcp-server.sh` fetches the open-source binary once from `github.com/pengzuhao/agy-pet/releases` into `${PLUGIN_DATA}/bin/agy-petd`. |

---

## 4. IP、品牌与审核合规注意事项

1. **品牌命名红线**：
   - 插件 `name` 与 `displayName` **严禁**以 `Antigravity`、`Gemini`、`Claude`、`Cursor`、`OpenAI`、`GPT` 等官方或第三方商标词开头。
   - 轨 2 全程使用独立原创名称 **`desk-paw` / `DeskPaw Companion`**。
2. **素材与文案纯净度**：
   - `marketplace-plugin/` 目录内严禁包含第三方 AI 品牌角色形象、同人视频、第三方 Logo 或未经授权的字体/音频。
   - `marketplace-plugin/assets/logo.svg` 为 100% 原创矢量猫爪像素星芒图标：透明背景、`128×128` viewBox、四周保留 >10% 留白、自带明暗双主题描边高对比。
3. **Manifest 与配置规范红线**：
   - `plugin.json` 仅保留官方白名单字段（`name`, `displayName`, `version`, `description`, `author`, `homepage`, `repository`, `logo`, `suggestedPrompts`），不添加未知顶层键。
   - `hooks.json` 位于插件根目录，脚本路径使用相对路径 `./scripts/hook-bridge.sh`（不使用 `${PLUGIN_ROOT}`），且全部 hook 严格 Fail-Open，不阻塞 IDE 主循环。
   - `mcp_config.json` 使用 `bash` + `${PLUGIN_ROOT}/scripts/mcp-server.sh`，不在 `env` 中重复声明 `PLUGIN_ROOT` 或 `PLUGIN_DATA`；`mcpServers` 键名带插件前缀 `desk-paw` 防止全局冲突。
   - `skills/desk-paw/SKILL.md` 的 YAML frontmatter `name` 与父目录名 `desk-paw` 完全一致；`rules/AGENTS.md` 为纯 Markdown 且不含 frontmatter。
4. **安全与可审计性**：
   - `scripts/mcp-server.sh` 所有日志均输出至 `stderr`，避免污染 MCP JSON-RPC `stdout` 管道。
   - Release 工作流同时发布 `SHA256SUMS.txt` 校验文件，便于审核与用户核验二进制完整性。
