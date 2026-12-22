<div align="center">

# ✨ AGY-Pet

**跨平台（macOS & Windows）· 跨 AI Agent 的 100% 本地离线桌面伴侣**

支持 macOS 原生 Swift Metal + Windows Electron GPU 透明置顶 · 原生接入 Antigravity / Claude Code / Codex (GPT) / Cursor / WorkBuddy / DSH / 通用 MCP · 9 位内置角色与 145 条 24fps 透明动作视频 · 6 套灵魂性格 · 7 套本地声线

[![macOS](https://img.shields.io/badge/macOS-13%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Windows](https://img.shields.io/badge/Windows-10%2F11-0078D6?logo=windows&logoColor=white)](./docs/CROSS_PLATFORM_AND_AGENTS.md)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](./app/Package.swift)
[![Go](https://img.shields.io/badge/Go-1.24-00ADD8?logo=go&logoColor=white)](./daemon/go.mod)
[![Multi-Agent](https://img.shields.io/badge/Agents-AGY%20%7C%20Claude%20%7C%20Codex%20%7C%20Cursor%20%7C%20WorkBuddy%20%7C%20DSH-8B5CF6)](./docs/CROSS_PLATFORM_AND_AGENTS.md)
[![Privacy](https://img.shields.io/badge/100%25%20Local-Zero%20Cloud%20API-10B981)](#-系统架构与扩展文档)
[![License: MIT](https://img.shields.io/badge/License-MIT-6366F1.svg)](./LICENSE)

<br/>

<img src="./docs/assets/hero-cast.png" alt="AGY-Pet 9位内置角色阵容：大肥鱼、Gemini娘、美女豆姐、Claude大小姐、GPT白龙女王、憨批豆包、紫罗兰Gemini娘、国风千问娘、Grok娘" width="100%" />

<p>
  <a href="#-快速开始">快速安装</a> •
  <a href="#-支持的-ai-agent">支持 Agent</a> •
  <a href="#-角色与素材展示">角色与素材</a> •
  <a href="#-动作动图展示">动作动图</a> •
  <a href="#-性格脾气与本地声线">性格与声线</a> •
  <a href="#-核心交互与系统感知">核心功能</a> •
  <a href="#-系统架构与扩展文档">架构与文档</a>
</p>

</div>

---

## 🚀 快速开始

### 1. 一行命令安装

提供两种安装版本，按需选一条复制运行即可：

| 版本 | 包含内容 | 默认运行模式 |
|---|---|---|
| **全量版（默认）** | 全部功能 + `voice-engine` 本地离线语音模型、语音识别与音效 | 🚀 超级模式 |
| **非聊天极简版** | 透明动画、换装、摸头互动、多 Agent 联动、气泡/额度/电脑感知；**不含语音引擎、模型与声音素材（免装 Python/`uv`）** | 🪶 极简模式 |

**macOS（13+，需 Xcode CLT、Go 1.24+；全量版自动装 `uv`）**

```bash
# 默认全量安装
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash

# 可选：非聊天极简版
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- --lite
```

**Windows（10/11，需 Git、Go 1.24+、Node.js 20+；全量版需 `uv` 或 Python 3.12）**

```powershell
# 默认全量安装
irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1 | iex

# 可选：非聊天极简版
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -Edition lite
```

### 2. 接入你的 AI Agent（图形一键 / 各 Agent CLI 插件安装）

**方式 A（推荐，最省心）**：打开桌宠 **设置中心 → 「🤖 AI Agent 接入」**，自动检测本机已装工具，点卡片上的 **「⚡ 一键接入」**（自动备份原配置，随时可卸载）。

**方式 B（直接通过各 Agent CLI 作为原生插件安装）**：仓库已内置各平台标准插件清单（`plugin.json` / `.claude-plugin/` / `.codex-plugin/` + `.agents/plugins/` / `.cursor-plugin/` / `skills/`）：

| Agent CLI | 作为插件安装命令 |
|---|---|
| **Antigravity (`agy`)** | `agy plugin install https://github.com/pengzuhao/agy-pet` |
| **Claude Code (`claude`)** | `claude plugin marketplace add pengzuhao/agy-pet && claude plugin install agy-pet@agy-pet` |
| **OpenAI Codex (`codex`)** | `codex plugin marketplace add pengzuhao/agy-pet && codex plugin add agy-pet@agy-pet` |
| **Cursor (`cursor` / `cursor-agent`)** | `git clone --depth 1 https://github.com/pengzuhao/agy-pet.git ~/.cursor/plugins/local/agy-pet`（或在 CLI 内 `/plugin` 安装） |
| **WorkBuddy / DSH / 通用 Agent Skills** | `npx skills add pengzuhao/agy-pet` 或 `~/.agy-pet/daemon/bin/agy-petd install-agent --agent workbuddy --agent dsh` |

<details>
<summary>使用内置统一 CLI 一键批量接入任意 Agent（macOS / Windows 通用）</summary>

```bash
# 查看本机已检测到的 Agent
~/.agy-pet/daemon/bin/agy-petd agents

# 一键批量写入对应 Agent 的 Hook / MCP / Skill（自动备份）
~/.agy-pet/daemon/bin/agy-petd install-agent --agent agy --agent claude --agent codex --agent cursor --agent workbuddy --agent dsh
```

</details>

### 3. 运行时切换「超级模式 / 极简模式」

运行期间随时可在 **设置中心首页**、**macOS 菜单栏 / Windows 托盘右键** 或命令行一键切换：

- **🚀 超级模式（`super`）**：全功能开启（语音对话、连续聊天、本地语音识别与情感播报）。
- **🪶 极简模式（`minimal`）**：立即关闭语音交流并退出 `voice-engine` 释放内存，最大化省资源；展示、换装、互动、多 Agent 联动与气泡提醒全部保留。

```bash
agy-pet start          # 启动（可加 --minimal 或 --super 指定模式）
agy-pet stop           # 停止
agy-pet mode minimal   # 运行中一键切极简模式（切回用 agy-pet mode super）
agy-pet update         # 更新到最新版本
agy-pet uninstall      # 完整卸载
```

> Windows 启停使用 `.\scripts\start.ps1`（支持 `-Mode minimal|super`）与 `.\scripts\stop.ps1`。更多进阶参数、源码安装与 AGY 插件安装见文末 **[进阶与开发文档](#-进阶选项与开发)**。

---

## 🤖 支持的 AI Agent

| AI Agent | 支持能力 | 一键接入 |
|---|---|---|
| **Antigravity (AGY)** | 生命周期 Hooks · 高危审批 · MCP · 侧边栏语音派活 · 额度查询 | 设置中心一键接入 / `--agent agy` |
| **Claude Code** | `PreToolUse/PostToolUse/Stop` Hooks · 审批弹窗 · MCP · `claude -p` 派活 | 设置中心一键接入 / `--agent claude` |
| **OpenAI Codex / GPT** | `config.toml` `notify` 钩子 · MCP · `codex exec` 派活 | 设置中心一键接入 / `--agent codex` |
| **Cursor** | `hooks.json`（含 Shell 审批）· MCP · CLI 派活 | 设置中心一键接入 / `--agent cursor` |
| **WorkBuddy** | `mcp.json` 自动挂载 · 内置 `SKILL.md` | 设置中心一键接入 / `--agent workbuddy` |
| **DSH** | 内置 `SKILL.md` · CLI Hook & HTTP Webhook | 设置中心一键接入 / `--agent dsh` |
| **任意其他 Agent / 脚本** | `agy-petd hook --agent generic` · `POST /api/agents/generic/event` · stdio MCP | 详见 [多 Agent 接入指南](./docs/CROSS_PLATFORM_AND_AGENTS.md) |

---

## 🌟 角色与素材展示

内置 **9 套高颜值透明角色素材包**，全部升级为 **145 条真实 24fps 电影级首尾闭环 Stacked-Alpha 透明动作视频（`512×1024`）**，同时保留 **1:1 本地骨骼蒙皮 3D `.glb` 模型** 与共享 **38 套 3D 动捕动作库（20 `.vrma` + 18 `.bvh`）**，并支持在设置页直接拖放导入自定义 `.vrm` / `.glb` / `.fbx` 模型。

<table>
  <tr>
    <td align="center" width="33%">
      <img src="./packs/dafeiyu/preview.png" alt="大肥鱼" height="170" /><br/>
      <b>🐳 大肥鱼 · 干饭 DeepSeek</b><br/>
      <code>dafeiyu</code> · 16 条 24fps 动作视频<br/>
      <sub>默认：元气软萌小伙伴 × 软糯团子音</sub>
    </td>
    <td align="center" width="33%">
      <img src="./packs/gemini-chan/preview.png" alt="Gemini 娘" height="170" /><br/>
      <b>✨ Gemini 娘 · 星穹猫娘</b><br/>
      <code>gemini-chan</code> · 16 条 24fps 动作视频<br/>
      <sub>默认：傲娇吃醋猫娘 × 软萌猫娘</sub>
    </td>
    <td align="center" width="33%">
      <img src="./packs/doujie-heisi/preview.png" alt="美女豆姐" height="170" /><br/>
      <b>💃 美女豆姐 · 御姐豆包</b><br/>
      <code>doujie-heisi</code> · 16 条 24fps 动作视频<br/>
      <sub>默认：温柔慵懒大姐姐 × 慵懒御姐</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="33%">
      <img src="./packs/claude-ojou/preview.png" alt="Claude 大小姐" height="170" /><br/>
      <b>🌻 Claude 大小姐</b><br/>
      <code>claude-ojou</code> · 16 条 24fps 动作视频<br/>
      <sub>默认：傲娇吃醋猫娘 × 傲娇大小姐</sub>
    </td>
    <td align="center" width="33%">
      <img src="./packs/gpt-dragon/preview.png" alt="GPT 大小姐 · 白龙女王" height="170" /><br/>
      <b>🐉 GPT 大小姐 · 白龙女王</b><br/>
      <code>gpt-dragon</code> · 16 条 24fps 动作视频<br/>
      <sub>默认：高冷反差学姐 × 清冷女王</sub>
    </td>
    <td align="center" width="33%">
      <img src="./packs/doubao-hanpi/preview.png" alt="憨批豆包" height="170" /><br/>
      <b>🤤 憨批豆包</b><br/>
      <code>doubao-hanpi</code> · 17 条 24fps 动作视频<br/>
      <sub>默认：傻憨呆瓜 × 憨批豆包音</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="33%">
      <img src="./packs/gemini-violet/preview.png" alt="Gemini 娘 · 紫罗兰星语" height="170" /><br/>
      <b>🔮 Gemini 娘 · 紫罗兰星语</b><br/>
      <code>gemini-violet</code> · 16 条 24fps 动作视频<br/>
      <sub>默认：傲娇吃醋猫娘 × 软萌猫娘</sub>
    </td>
    <td align="center" width="33%">
      <img src="./packs/qwen-chan/preview.png" alt="千问娘 · 国风青花" height="170" /><br/>
      <b>🪭 千问娘 · 国风青花</b><br/>
      <code>qwen-chan</code> · 16 条 24fps 动作视频<br/>
      <sub>默认：元气软萌小伙伴 × 元气甜妹</sub>
    </td>
    <td align="center" width="33%">
      <img src="./packs/grok-chan/preview.png" alt="Grok 娘 · 暗夜魅魔" height="170" /><br/>
      <b>🦇 Grok 娘 · 暗夜魅魔</b><br/>
      <code>grok-chan</code> · 16 条 24fps 动作视频<br/>
      <sub>默认：毒舌吐槽搭子 × 慵懒御姐</sub>
    </td>
  </tr>
</table>

> 切换角色时支持自动联动推荐性格与声线（也可在设置页关闭联动、自由混搭）；右键菜单「动作与互动」与设置中心均支持按当前素材动作数自由设定 **📌 常驻单个动作**、**🔁 自选多动作连续轮播**（按角色独立记忆），以及可选的 **🎭 演示全部动作动画**。

---

## 🎬 动作动图展示

所有动图均直接由仓库内真实 `512×1024` Stacked-Alpha 透明动作视频导出，桌面运行时以硬件加速透明渲染，深浅壁纸与全屏 IDE 上均无白边/绿边。

<table>
  <tr>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/dafeiyu-eat.gif" alt="大肥鱼闷头干饭" width="165" /><br/>
      <b>大肥鱼 · 闷头干饭</b><br/>
      <sub><code>eat_gobble</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/dafeiyu-busy.gif" alt="大肥鱼服务器繁忙瘫" width="165" /><br/>
      <b>大肥鱼 · 服务器繁忙瘫</b><br/>
      <sub><code>server_busy_slump</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gemini-chan-wave.gif" alt="Gemini 娘双爪招财" width="165" /><br/>
      <b>Gemini 娘 · 双爪招财</b><br/>
      <sub><code>cat_wave</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gemini-chan-bounce.gif" alt="Gemini 娘弹性蹦蹦跳" width="165" /><br/>
      <b>Gemini 娘 · 弹性蹦蹦跳</b><br/>
      <sub><code>happy_bounce</code></sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/doujie-heisi-kiss.gif" alt="美女豆姐温柔飞吻" width="165" /><br/>
      <b>美女豆姐 · 温柔飞吻</b><br/>
      <sub><code>blow_kiss</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/doujie-heisi-hair.gif" alt="美女豆姐单手撩发" width="165" /><br/>
      <b>美女豆姐 · 单手撩秀发</b><br/>
      <sub><code>hair_flip</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/claude-ojou-curtsy.gif" alt="Claude 大小姐维多利亚屈膝礼" width="165" /><br/>
      <b>Claude 大小姐 · 屈膝礼</b><br/>
      <sub><code>curtsy_bow</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/claude-ojou-ban.gif" alt="Claude 大小姐合书威胁封号" width="165" /><br/>
      <b>Claude 大小姐 · 威胁封号</b><br/>
      <sub><code>ban_threat</code></sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gpt-dragon-wing.gif" alt="GPT 白龙女王振翼悬浮" width="165" /><br/>
      <b>GPT 女王 · 振翼悬浮</b><br/>
      <sub><code>wing_hover</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gpt-dragon-deny.gif" alt="GPT 白龙女王否认降智" width="165" /><br/>
      <b>GPT 女王 · 抱臂否认降智</b><br/>
      <sub><code>arms_crossed_deny</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/doubao-hanpi-wiggle.gif" alt="憨批豆包搞怪扭屁股" width="165" /><br/>
      <b>憨批豆包 · 搞怪扭屁股</b><br/>
      <sub><code>butt_wiggle</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/doubao-hanpi-geyou.gif" alt="憨批豆包葛优躺" width="165" /><br/>
      <b>憨批豆包 · 葛优躺</b><br/>
      <sub><code>geyou_lounge</code></sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gemini-violet-twirl.gif" alt="紫罗兰 Gemini 娘星纱旋裙转圈" width="165" /><br/>
      <b>紫罗兰 Gemini 娘 · 星纱旋裙</b><br/>
      <sub><code>twirl_skirt</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/gemini-violet-bow.gif" alt="紫罗兰 Gemini 娘星光优雅致意" width="165" /><br/>
      <b>紫罗兰 Gemini 娘 · 星光致意</b><br/>
      <sub><code>star_bow</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/qwen-chan-fan.gif" alt="国风千问娘折扇轻摇" width="165" /><br/>
      <b>国风千问娘 · 折扇轻摇</b><br/>
      <sub><code>fan_flutter</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/qwen-chan-twirl.gif" alt="国风千问娘青花广袖翩跹" width="165" /><br/>
      <b>国风千问娘 · 广袖翩跹</b><br/>
      <sub><code>graceful_twirl</code></sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/grok-chan-wing.gif" alt="Grok 娘魅魔展翼挑眉坏笑" width="165" /><br/>
      <b>Grok 娘 · 展翼挑眉坏笑</b><br/>
      <sub><code>wing_flutter_smirk</code></sub>
    </td>
    <td align="center" width="25%">
      <img src="./docs/assets/motions/grok-chan-boot.gif" alt="Grok 娘轻抬长腿炫暗夜短靴" width="165" /><br/>
      <b>Grok 娘 · 轻抬长腿炫短靴</b><br/>
      <sub><code>pearl_heel_pose</code></sub>
    </td>
    <td align="center" width="25%"></td>
    <td align="center" width="25%"></td>
  </tr>
</table>

<details>
<summary>📋 展开查看全部 9 角色内置特色动作目录（共 145 条 24fps 动作视频）</summary>

| 角色 | 核心状态动作 | 招牌趣味 / 日常动作 |
|---|---|---|
| **大肥鱼 (`dafeiyu`, 16 条)** | `idle` `working` `speaking` `sleeping` `pet` `poke` | `eat_gobble`（闷头干饭）、`server_busy_slump`（服务器繁忙瘫）、`deep_think_r1`（R1 思考冒烟）、`hug_cooker`（护食蹭锅）、`full_lounge`（吃饱拍肚）、`hungry_beg`、`happy_bounce`、`tiny_steps`、`stomp_angry`、`spin_cheer` |
| **Gemini 娘 (`gemini-chan`, 16 条)** | `idle` `working` `thinking` `speaking` `sleeping` `pet` `poke` | `cat_wave`（双爪招财）、`star_magic`（百万上下文星光护主）、`shy_fidget`（害羞戳手指）、`cat_stretch`（猫猫伸懒腰）、`peek_curious`、`happy_bounce`、`tiny_steps`、`stomp_angry`、`spin_cheer` |
| **美女豆姐 (`doujie-heisi`, 16 条)** | `idle` `working` `thinking` `speaking` `sleeping` `pet` `poke` | `blow_kiss`（温柔飞吻）、`hair_flip`（撩发眨眼）、`kneel_apologize`（滑跪秒认错）、`lean_tease`（俯身调侃）、`scarf_adjust`（整理围巾）、`runway_turn`（模特回眸）、`arms_crossed`、`pace_walk`、`stomp_angry` |
| **Claude 大小姐 (`claude-ojou`, 16 条)** | `idle` `working` `speaking` `sleeping` `pet` `poke` | `ban_threat`（合书威胁封号）、`curtsy_bow`（维多利亚屈膝礼）、`read_page`（翻书品茶）、`tsun_turn`（傲娇别过脸）、`quota_sigh`（45 轮额度告急叹气）、`hair_tuck`、`ojou_laugh`、`waltz_spin`、`pace_walk`、`stomp_angry` |
| **GPT 白龙女王 (`gpt-dragon`, 16 条)** | `idle` `working` `thinking` `speaking` `sleeping` `pet` `poke` | `wing_hover`（振翼悬浮俯视）、`arms_crossed_deny`（交叉抱臂否认降智）、`queen_command`（抬手敕令省略代码）、`tail_lash_jealous`（甩尾展翼吃醋）、`hair_sweep`、`noble_nod`、`royal_spin`、`pace_walk`、`stomp_angry` |
| **憨批豆包 (`doubao-hanpi`, 17 条)** | `idle` `working` `speaking` `sleeping` `pet` `poke` | `geyou_lounge`（葛优躺）、`butt_wiggle`（扭屁股）、`brain_freeze`（卡机石化）、`drool_wipe`（擦口水）、`drool_scuff`（鞋底蹭口水）、`sneeze_jolt`（打喷嚏甩围巾）、`spin_dizzy`、`peek_derp`、`happy_bounce`、`tiny_steps`、`stomp_angry` |
| **紫罗兰 Gemini 娘 (`gemini-violet`, 16 条)** | `idle` `working` `thinking` `speaking` `sleeping` `pet` `poke` | `open_source_cheer`（百万星光双拳应援）、`curious_tilt`（歪头好奇眨眼）、`twirl_skirt`（紫罗兰星纱旋舞）、`tiny_steps`（元气小碎步）、`stomp_angry`、`happy_bounce`、`shy_fidget`（害羞转脚尖）、`beret_adjust`（整理星芒贝雷帽）、`star_bow`（星光优雅致意） |
| **国风千问娘 (`qwen-chan`, 16 条)** | `idle` `working` `thinking` `speaking` `sleeping` `pet` `poke` | `fan_flutter`（青花折扇轻摇）、`two_hand_wave`（广袖双手招手）、`star_blessing`（广袖开源祈福）、`graceful_twirl`（青花广袖翩跹）、`shy_peek_fan`（折扇半掩羞涩）、`pace_walk`（莲步轻移巡逻）、`stomp_angry`、`happy_bounce`、`sleeve_bow`（青花广袖万福礼） |
| **Grok 娘 (`grok-chan`, 16 条)** | `idle` `working` `thinking` `speaking` `sleeping` `pet` `poke` | `wing_flutter_smirk`（展翼挑眉坏笑）、`sarcastic_roast`（叉腰毒舌吐槽）、`blow_kiss_wink`（单眼眨眼飞吻）、`hair_flip_ponytail`（甩动金色高马尾）、`runway_turn`（360° 回眸转身）、`pace_walk`（网袜短靴猫步）、`stomp_angry`（炸翼短靴跺脚）、`pearl_heel_pose`（轻抬长腿炫暗夜短靴）、`evil_giggle`（小恶魔窃笑） |

</details>

---

## 🎭 性格脾气与本地声线

### 6 套独立灵魂性格（支持跨重启 16 轮持久记忆）

所有性格均剥离 AI 客服腔与模板腔，内置多场景防复读台词库，并自动将最近 16 轮对话持久化到 `~/.config/agy-pet/companion_memory.json`；支持自定义用户称呼、调节主动搭话频率（`quiet` / `normal` / `chatty`）。

| 性格 ID | 名称 | 默认搭配声线 | 风格特点 |
|---|---|---|---|
| `tsundere_cat` | **傲娇吃醋猫娘** | `neko_sweet` | 嘴硬心软、超护短；切到 Cursor / Claude / ChatGPT 停留会触发吃醋炸毛彩蛋（内置冷却） |
| `genki_helper` | **元气软萌小伙伴** | `mochi_moe` | 像坐在身边的软萌好友，爱接梗打气、真心替你开心，绝无客服腔 |
| `gentle_sister` | **温柔慵懒大姐姐** | `lazy_oneesan` | 松弛从容、温柔体贴，写报错或深夜加班时稳稳托住节奏 |
| `sarcastic_buddy` | **毒舌吐槽搭子** | `genki_girl` | 嘴毒心善、懂程序员日常梗，吐槽精准但永远站你这边 |
| `kuudere_senpai` | **高冷反差学姐** | `cool_queen` | 平时寡言冷静、切中要害，被夸或摸头时瞬间耳红破防 |
| `silly_goof` | **傻憨呆瓜** | `hanpi_doubao` | 憨头憨脑、单核慢半拍的搞笑小呆瓜，满嘴「哦嚯嚯 / 哔哔哔 / 俺忘啦」 |

### 7 套全本地离线声线 + 7 维情绪 + 8 类瞬发短音效

本地 `voice-engine` 坚持 **100% 离线、按需启停、闲置自动卸载显存/内存（休眠 0 MB）**，按硬件能力自动选择最佳后端：

`Apple Silicon MLX (Qwen3-TTS-12Hz-1.7B-Base-6bit ICL 单说话人声纹锁定)` ➔ `Kokoro v1.1-zh (sherpa-onnx)` ➔ `Sherpa VITS` ➔ `macOS say`

| 声线 ID | 名称 | 气质定位 | 默认适配角色 | 示例试听台词 |
|---|---|---|---|---|
| `neko_sweet` | **软萌猫娘**（默认） | 甜美透亮、娇俏猫系尾音 | Gemini 娘 | 「喵呜~主人，写代码累了的话，要摸摸我的耳朵再继续哦~」 |
| `mochi_moe` | **软糯团子音** | 圆润绵软、治愈干饭少女 | 大肥鱼 | 「主人辛苦啦~慢慢来没关系的，先一起干口热乎饭再继续写代码吧~」 |
| `genki_girl` | **元气甜妹** | 明亮爽朗、活力损友搭子 | 毒舌/元气人设 | 「冲呀！这个需求咱们三下五除二就能搞定，今天的代码一定一把过！」 |
| `ojou_tsun` | **傲娇大小姐** | 清脆优雅、嘴硬心软反差萌 | Claude 大小姐 | 「哼，才不是特意来关心你的呢！只是顺路提醒你别忘了提交代码而已。」 |
| `lazy_oneesan` | **慵懒御姐** | 温柔知性、微哑磁性宠溺感 | 美女豆姐 | 「哎呀，这么晚还在写代码吗？别太勉强自己哦，剩下的交给我吧。」 |
| `cool_queen` | **清冷女王** | 高贵清冽、沉稳克制气场 | GPT 白龙女王 | 「效率不错，不过别太逞强。接下来的日志由我盯着，你专心写核心逻辑。」 |
| `hanpi_doubao` | **憨批豆包音** | 低沉圆润、搞笑闷鼻卡通腔 | 憨批豆包 | 「老大老大，俺刚才想跟你说啥来着……全忘光光啦哦嚯嚯~」 |

- **7 维情感实时调制**：`neutral`（平静）/ `happy`（开心）/ `tsundere`（傲娇）/ `jealous`（吃醋）/ `shy`（害羞）/ `worried`（担心）/ `sleepy`（困倦），设置页支持「声线 × 情绪」实时试听且热生效。
- **8 类瞬发 WAV 短音效（按声线独立生成）**：`pet`（摸头）、`poke`（轻戳）、`poke_burst`（连戳炸毛）、`jealous`（吃醋）、`happy`（开心）、`error`（报错）、`alert`（审批/告警）、`listen`（开始听写）。
- **编程词读音优化**：内置文本清洗器自动清理 Markdown/URL/本机路径并修正 `git / PR / API / CPU / Bug / Cursor` 等中英混读停顿。

---

## ⚡ 核心交互与系统感知

### 全局快捷键与交互闭环

| 快捷键 / 手势 | 功能说明 |
|---|---|
| `⌥ ⌃ Space`（或点宠物 `💬`） | **连续聊天模式（免唤醒）**：开口说完自动语义+韵律断句发送 → 播报完毕自动继续听下一轮（半双工防回声），说「退出聊天」或再按一次结束 |
| `⌥ Space`（按住说话） | **语音对话（自动分流）**：支持本地 `Qwen3-ASR-0.6B-8bit` / `SenseVoice` / `Apple SFSpeechRecognizer` 三档离线识别 + 开发者热词纠偏 → 陪伴脑自动判断闲聊 / 查本机资源 / 自动派活 |
| `⌥ ⇧ Space`（按住说话） | **语音直发任务**：直接调用 `ConversationService/CreateConversation` 往 Antigravity App 侧边栏新建可见任务会话（无隐式 CLI 后台兜底，断连时如实提示重连） |
| 右键桌宠 → 动作与互动 | **自定义待机动作**：按当前素材动作数（16/17）自由选择 **智能默认**、**常驻单个动作**、**自选多动作连续轮播**，或按需开启 **演示全部动作动画** |
| `⌘ + 滚轮` | 悬停宠物无级缩放（`60%–200%`），气泡大小独立可调 |
| `Esc` / 点朗读气泡 `×` | **硬打断（Barge-in）**：立刻停播音频并取消后端 TTS 推理队列 |
| 摸头 / 轻戳 / 连戳 / 拖拽 / 贴边 | 差异化语音+动作反馈、拖拽记位、贴边隐藏与偷看、点击 `✦` 或悬停查看 `agy usage` 实时额度卡 |

### Antigravity 深度集成
- **官方 Hooks 实时联动**：通过 `~/.gemini/config/hooks.json` 安全挂载 `SessionStart` / `PreInvocation` / `PreToolUse` / `PostToolUse` / `PostInvocation` / `Stop`，自带防自回环过滤。
- **可控不阻塞的任务汇报**：垂直 3 气泡上推高亮、音画同步分句播报；提供 **4 档汇报模式**（`全部` / `仅派发`（默认）/ `仅文字` / `关闭`），设置页与菜单栏随时切换。
- **双 `NSPanel` 零挡点 + 防社死**：角色与气泡分离，全屏 IDE 之上可见，支持全屏应用自动避让（Keynote / IINA / VLC）与屏幕共享隐身（`sharingType = .none`）。
- **可选高危命令气泡审批**：默认关闭（`approvalEnabled: false` 防打扰），开启后可在气泡内直接点 Allow / Deny / 交给 IDE，超时自动回退 `ask`。

### 21 类电脑硬件与场景实时感知（6 级优先级仲裁）

> 优先级仲裁：`1. AGY 审批` > `2. 语音对话` > `3. AGY 干活` > `4. 紧急硬件告警` > `5. 日常环境反应` > `6. 待机/睡觉`

| 监控分类 | 感知事件 | 表现与交互 |
|---|---|---|
| **性能与散热 (`perf`)** | CPU 飙高（带出 Top 进程）、内存吃紧、Swap 暴涨、机器过热/降频 | 告警气泡附带「看谁在吃资源」展开 Top 3 进程 + 「1 小时内别提醒」 |
| **电源与外设 (`power`)** | 低电量（<20% / <10%）、插电/拔电、充满电、AirPods/蓝牙耳机接入、外接显示器 | 连蓝牙耳机自动戴上 3D 耳机挂件；低电量带一键「知道了」 |
| **网络 (`network`)** | 断网告警、恢复联网 | 断网即时提醒，恢复联网自动清除告警 |
| **作息关怀 (`wellness`)** | 休眠唤醒问候、久别归来迎接、90 分钟久坐提醒、凌晨熬夜催睡 | 按时段问候，冷却防刷屏 |
| **前台场景 (`scene`)** | 写代码专注、听歌（Apple Music/Spotify/网易云）、看视频、**开会防社死** | 通过 `CoreAudio` / `CoreMediaIO` 监测麦/摄占用与会议软件，自动进入**零弹窗、零出声**安静模式 |

### 可选 macOS 电脑控制与安全护栏（默认关闭 · 按需启用）

面向希望让桌宠进一步帮手的用户，AGY-Pet 提供**默认关闭、按需开启（Opt-in）**的受控 macOS 操作层（**设置中心 → 「电脑控制」**），非 macOS 平台会自动隐藏：

| 能力 | 默认策略 | 所需系统权限 | 平台支持 |
|---|---|---|---|
| **打开应用 / 打开网页 / 网页搜索** | 开启总开关后直接执行 | 无需额外授权 | macOS 13+ |
| **关闭应用 / 关闭浏览器标签页** | 先弹原生确认卡 | 自动化（首次弹窗） | macOS 13+ |
| **微信/飞书/钉钉/Slack 等发消息 + 微信本地通讯录同音纠错** | 先弹确认卡（默认仅填草稿，手动勾选后才自动回车） | 自动化 + 辅助功能 | macOS 13+ |
| **Peekaboo 通用桌面控制（MCP 6 原语）** | 默认关闭（严格 Opt-in，未开启时 MCP 隐藏） | 辅助功能 + 屏幕录制 + `brew install openclaw/tap/peekaboo` | macOS 13+ |

- **3 条硬安全护栏**：① 密码管理器（1Password / 钥匙串 / Bitwarden 等）、系统认证弹窗与 AGY-Pet 自身确认卡**代码级硬拦截**（读/写均禁）；② 微信联系人名单仅存本机 `~/.config/agy-pet/wechat_contacts.json`（`0600` 权限、零上传），多候选冲突时只提醒不盲改；③ 审计日志对消息正文与输入文本自动脱敏。
- 完整能力矩阵、系统权限排障与 Peekaboo 配置详见 **[macOS 电脑控制与安全护栏指南](./docs/COMPUTER_CONTROL.md)**。

---

## 🏗️ 系统架构与扩展文档

三进程全本地架构（均监听 `127.0.0.1` 回环地址，无任何外部云端 API 依赖）：

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./docs/assets/architecture-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="./docs/assets/architecture-light.png" />
  <img src="./docs/assets/architecture-light.png" alt="AGY-Pet 本地多进程系统架构图" width="100%" />
</picture>

- 📐 **[DESIGN.md](./DESIGN.md)**：HTTP / SSE 接口契约、状态机流转与 Hook 协议。
- 🌐 **[跨平台与多 AI Agent 接入指南](./docs/CROSS_PLATFORM_AND_AGENTS.md)**：Windows 打包（NSIS / 便携版）、7 类 Agent 配置路径与通用 Webhook 协议。
- 🖥️ **[macOS 电脑控制与安全护栏指南](./docs/COMPUTER_CONTROL.md)**：分层开关策略、浏览器/聊天软件矩阵、微信本地同音字/模糊拼音纠错与 Peekaboo MCP 代理。
- 🎬 **[素材生成与导入指南](./docs/ASSET_GENERATION.md)**：24fps 透明视频制作、`pack.json` 规范及 `.zip` / 文件夹 / `.mp4` / 3D 模型一键导入。
- 🎙️ **[音频合成与自定义音色指南](./docs/VOICE_SYNTHESIS.md)**：本地语音克隆与 4–10 秒干声 WAV 自定义音色导入。
- 🎭 **[性格与脾气定制指南](./docs/PERSONA_GUIDE.md)**：4 层动态人设与自定义性格 JSON 导入。

---

## 🛠️ 进阶选项与开发

<details>
<summary>📂 展开查看项目目录结构</summary>

```text
agy-pet/
├── app/                   # macOS 原生 Swift 6 客户端（Metal NV12 透明渲染 + AppKit 气泡）
├── windows-app/           # Windows 10/11 Electron 客户端（WebGL2 透明渲染 + 共用 settings.html）
├── daemon/                # Go 跨平台后台服务 (127.0.0.1:17388) + 多 Agent 接入与 MCP Server
├── voice-engine/          # 本地离线语音引擎 (127.0.0.1:17389，全量版安装；非聊天极简版不下载)
├── packs/                 # 9 位内置角色 24fps 透明视频素材包 + 3D 共享动捕库
├── install.sh             # macOS 一键安装脚本（默认全量 / --lite 非聊天极简版）
├── install.ps1            # Windows 一键安装脚本（默认全量 / -Edition lite 非聊天极简版）
├── scripts/               # macOS & Windows 启停、Hook 与素材工具脚本
└── docs/                  # 跨平台、素材、音频、性格定制指南
```

</details>

<details>
<summary>⚙️ 本地源码安装与进阶安装参数</summary>

```bash
# 从源码目录安装（macOS）
git clone https://github.com/pengzuhao/agy-pet.git && cd agy-pet
./install.sh              # 全量安装
./install.sh --lite       # 非聊天极简版
./install.sh --with-peekaboo  # 可选：额外通过 Homebrew 安装实验性 Peekaboo CLI（默认不安装）
./install.sh --dir ~/Applications/agy-pet --no-hooks --no-start
```

- **命令行未找到 `agy-pet`**：将 `~/.local/bin` 加入 `PATH`（`export PATH="$HOME/.local/bin:$PATH"`）。
- **Antigravity 侧边栏直连**：在 Antigravity 对话内执行一次 `agy-pet start`，即可内存热同步侧边栏上下文。
- **Live2D Cubism 4 模型**：因许可合规原因未内置闭源 runtime，如需使用请自行下载 `live2dcubismcore.min.js` 放入 `packs/_vendor/`。

</details>

<details>
<summary>🔌 Antigravity 官方 Marketplace 干净原创包（DeskPaw Companion）</summary>

```bash
# 校验官方 Marketplace 干净原创包（DeskPaw Companion）
agy plugin validate --strict ./marketplace-plugin
```

上架说明与发布清单详见 [docs/MARKETPLACE_SUBMISSION.md](./docs/MARKETPLACE_SUBMISSION.md)。

</details>

<details>
<summary>🧪 本地开发与单测</summary>

```bash
# Go Daemon 全量单测（含竞态检测）
go test -C daemon -race -count=1 ./...

# macOS Release 打包与签名
./app/bundle.sh

# Windows 客户端打包（需在 Windows 下执行）
cd windows-app && npm install && npm run dist:win
```

</details>

---

## 📄 开源协议与致谢

- 本项目代码采用 **MIT License** 开源，详见 [LICENSE](./LICENSE)。
- 第三方前端渲染库与开源依赖许可详见 [THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)。
- 角色素材包仅供个人桌面学习、交流与非商业展示使用；如需二次分发请遵循对应素材及品牌规范。
