# AGY-Pet macOS 电脑控制与安全护栏指南

AGY-Pet 内置**默认关闭、按需启用（Opt-in）**的 macOS 受控电脑操作层，支持通过语音、本地 HTTP API 或受控 MCP 代理执行轻量桌面操作与可选通用 UI 自动化。所有动作均经过 Go 守护进程（`127.0.0.1:17388`）的策略引擎、确认卡片与审计脱敏管道。

> **平台支持**：当前仅支持 **macOS 13+**。Windows 客户端共用同一份设置页，会自动隐藏本页操作控件并保持安全停用，不影响桌宠动画、语音与多 Agent 联动。

---

## 1. 三层安全开关与默认策略

为遵循开源最小权限原则，全新安装时高风险开关**全部默认关闭**；你可以在 **设置中心 → 「电脑控制」** 按需逐层解锁：

| 层级 | 配置项 | 默认值 | 说明 |
|---|---|---|---|
| **L1 · 基础本机控制** | `controlEnabled` | `false`（关闭） | 开启后才允许执行应用启停、关标签页、网页、发消息，以及启用 Peekaboo 代理 |
| **L1.5 · 发消息自动回车** | `controlMsgAutoSend` | `false`（关闭） | 默认仅将消息内容填入目标聊天窗口作为**草稿**，由你核对后手动按回车；勾选后确认即自动发出 |
| **L2 · 微信本地通讯录纠错** | `~/.config/agy-pet/wechat_contacts.json` | 空名单 | 仅在你主动添加联系人后生效；零云端上传，文件权限强制 `0600` |
| **L3 · Peekaboo 通用桌面控制** | `controlPeekabooEnabled` | `false`（关闭） | 实验性 MCP 代理；未开启时 `agy-petd --mcp` 的 `tools/list` **完全隐藏** 6 个 `desktop_*` 工具 |

开启 `controlEnabled` 后，各类动作默认策略如下（均可在设置页改为 `allow` / `confirm` / `deny`）：

| 动作 (`type` / `action`) | 默认策略 | 风险等级 | 支持范围 |
|---|---|---|---|
| `open_app` | `allow` | 低 | 任意合法 macOS 应用（支持中文/常见别名如 `微信` → `WeChat`） |
| `open_url` / `web_search` | `allow` | 低 | 仅允许 `http://` 与 `https://`，硬拦截 `file:` / `javascript:` / `applescript:` / `data:` |
| `close_app` | `confirm` | 中 | 优雅退出应用；系统核心进程与桌宠自身硬保护不可关闭 |
| `close_tab` | `confirm` | 中 | Chrome / Safari / Edge / Brave / Arc 支持关闭当前标签页或按标题/URL 关键词关闭；**Firefox 仅支持关闭当前标签页** |
| `send_message` | `confirm` | 高 | 微信 (`WeChat`) / 飞书 (`Feishu`/`Lark`) / 钉钉 (`DingTalk`) / 企业微信 (`WeCom`) / QQ / Slack / Telegram / 信息 (`Messages`)；内置频率上限（默认 6 条/分钟） |
| `desktop_read` (`desktop_list` / `desktop_see`) | `allow`（需开 Peekaboo） | 低 | 只读枚举应用/窗口/菜单或抓取界面 AX 元素树 |
| `desktop_act` (`desktop_click` / `desktop_type` / `desktop_hotkey` / `desktop_menu`) | `confirm`（需开 Peekaboo） | 高 | 必须经 AGY-Pet 悬浮确认卡同步确认后才执行 |

---

## 2. 系统权限授予与常见排障

在 **设置中心 → 「电脑控制」** 顶部提供「检测系统权限」以及直达 macOS 隐私页的快捷按钮（辅助功能 / 自动化 / 屏幕录制）：

| 所需能力 | 系统权限 | 获取方式 |
|---|---|---|
| 打开应用 / 打开网页 / 搜索网页 | **无需额外授权** | 开箱可用 |
| 关闭应用 / 关闭浏览器标签页 | **自动化（Automation）** | 首次执行时 macOS 自动弹窗，点允许即可 |
| 社交软件发消息（粘贴、回车） | **自动化 + 辅助功能（Accessibility）** | 在「系统设置 → 隐私与安全性 → 辅助功能」勾选 `AgyPet`（及必要时的终端/调用宿主） |
| Peekaboo 通用桌面控制 | **辅助功能 + 屏幕录制（Screen Recording）** | 需同时对 `AgyPet` / `peekaboo` 授予辅助功能与屏幕录制权限 |

> **常见问题：重新编译打包 `AgyPet.app` 后辅助功能失效？**
> 因为本地 `app/bundle.sh` 使用 ad-hoc 签名，重签后 macOS TCC 可能认为二进制身份发生变化。此时只需在「系统设置 → 隐私与安全性 → 辅助功能」先取消勾选或删除旧条目，再重新勾选 `AgyPet.app` 即可恢复。

---

## 3. 本地微信联系人名单（同音字 / 多音字 / 模糊拼音纠错）

语音识别经常把人名错写成同音字（例如把「王卓阳」听成「王卓扬」或「王左洋」，把「宁晶晶」听成「宁金金」）。在 **设置中心 → 「电脑控制」→ 「本地微信联系人名单」** 录入常用微信备注/昵称后，发送微信消息前会自动完成本地核对与纠错。

### 导入格式（支持单条添加或批量粘贴）

每行一条，`#` 开头为注释，使用 `|`（或全角 `｜`）分隔字段，别名用逗号/顿号分隔：

```text
# 备注名 | 别名或拼音（可选） | 说明（可选）
中工-王卓阳 | 卓阳, 王总 | 研发
文件传输助手
Alice Chen | 爱丽丝 | 产品
```

### 6 级匹配与安全防护机制

1. **精确匹配 (`exact`)**：与规范备注名完全一致，直接通过。
2. **别名匹配 (`alias`)**：命中手动录入的口语称呼/英文名。
3. **备注名片段 (`segment`)**：自动按 `-` / `_` / 空格 / 括号等分隔符拆段，说「王卓阳」可命中「中工-王卓阳」。
4. **同音字纠错 (`homophone`)**：内置 20,992 个 CJK 汉字的无声调拼音表，并针对常见多音姓氏（如 `曾/解/单/区/朴/乐/仇/查` 等）保留多读音，避免误判。
5. **模糊拼音与纯拼音输入 (`fuzzy_pinyin` / `pinyin_input`)**：容错平翘舌（`z/zh`、`c/ch`、`s/sh`）、前后鼻音（`an/ang`、`en/eng`、`in/ing`）、边鼻音（`l/n`）、`f/h` 以及 `wangzhuoyang` / `wang zhuo yang` 等纯拼音输入。
6. **保守编辑距离 (`edit_distance`)**：仅对 3 字及以上姓名且姓氏读音一致时启用极小编辑距离容错，避免跨姓氏乱改。

**歧义保护（宁可不改，绝不盲改）**：
- 若本地名单同时存在读音相同的多个联系人（如「王涛」与「汪滔」），输入「王滔」时系统会标记 `ambiguous: true`，**保留原输入不自动替换**，并在确认卡和语音提示中列出候选人供你核对。
- 单字、过短缩写或无关人名不会触发误匹配。

---

## 4. Peekaboo 通用桌面控制（实验性 MCP 代理）

当你需要 AI Agent 在 macOS 上执行跨应用多步桌面 UI 操作（查看屏幕元素树、点击按钮、输入文本、发送快捷键、点击菜单栏）时，可按需安装 [Peekaboo](https://github.com/steipete/Peekaboo) 并开启实验性代理：

### 安装方式（二选一，主安装脚本默认不安装）

```bash
# 方式 1：已安装 AGY-Pet 后按需安装 CLI
brew install openclaw/tap/peekaboo

# 方式 2：初次运行安装脚本时显式加上 --with-peekaboo
./install.sh --with-peekaboo
```

然后在 **设置中心 → 「电脑控制」** 依次开启：
1. `启用 macOS 电脑控制`
2. 展开 `Peekaboo 通用桌面控制（实验性 MCP 代理）` 并开启开关
3. 点击 `检测系统权限` 确认 Peekaboo 状态为 `✅ 已就绪`

### 动态暴露的 6 个 MCP 工具

仅当 `controlEnabled && controlPeekabooEnabled` 同时为 `true`（且运行在 macOS）时，`agy-petd --mcp` 才会在 `tools/list` 中暴露以下 6 个工具：

| 工具名 | 类型 | 默认策略 | 用途 |
|---|---|---|---|
| `desktop_list` | 只读 | `allow` | 列出运行中应用、指定应用窗口或菜单结构 |
| `desktop_see` | 只读 | `allow` | 获取当前界面 AX 元素树（返回 `snapshotId` 与 `elem_*` ID） |
| `desktop_click` | 写操作 | `confirm` | 按元素 ID / 文本 / 坐标点击界面控件 |
| `desktop_type` | 写操作 | `confirm` | 向目标应用或元素输入文本（审计日志自动脱敏） |
| `desktop_hotkey` | 写操作 | `confirm` | 发送组合键（如 `cmd,shift,t` / `return`） |
| `desktop_menu` | 写操作 | `confirm` | 点击应用菜单栏路径（如 `File > New Tab`） |

> 提示：在 `极简模式 (minimal)` 下语音功能关闭，但已启用的 MCP 桌面控制与本地 API 仍可正常工作；语音触发的电脑控制命令仅在 `超级模式 (super)` 下生效。

---

## 5. 安全模型与硬拦截边界

无论策略如何配置，守护进程均在代码层强制执行以下不可绕过的不变量：

1. **敏感凭证与系统弹窗硬拦截（读/写双禁）**：`1Password`、`Keychain Access`（钥匙串访问）、`Passwords`（密码）、`Bitwarden`、`KeePassXC`、`Dashlane`、`LastPass`、`Enpass`、`Vaultwarden`、`SecurityAgent`、`CoreServicesUIAgent`、`loginwindow`、`WindowServer` 始终禁止 Peekaboo 读取与点击。
2. **防自点击保护**：禁止通过桌面控制关闭或点击 `AgyPet` / `agy-petd` 自身确认卡以及 `Finder`，防止 Agent 替用户点「允许」。
3. **输入注入防护**：严格校验应用名、URL 协议、坐标格式、元素 ID 与快捷键语法，所有子进程均使用参数数组直接执行（不经 Shell 拼接）。
4. **本地隐私与审计脱敏**：
   - 本地通讯录文件 `~/.config/agy-pet/wechat_contacts.json` 原子写入且固定 `0600` 权限；
   - 审计日志 `~/.config/agy-pet/control_audit.jsonl` 对 `send_message` 消息正文和 `desktop_type` 输入文本自动脱敏（仅记录脱敏标记与字数）。
