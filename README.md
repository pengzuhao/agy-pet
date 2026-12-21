<div align="center">

# ✨ AGY-Pet

**跨平台（macOS & Windows）· 跨 AI Agent 的 100% 本地离线桌面伴侣**

支持 macOS 原生 Swift Metal + Windows Electron GPU 透明置顶 · 原生接入 Antigravity / Claude Code / Codex (GPT) / Cursor / WorkBuddy / DSH / 通用 MCP · 9 位内置角色与 145 条 24fps 透明动作视频 · 6 套灵魂性格 · 7 套本地声线

[![macOS](https://img.shields.io/badge/macOS-13%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Windows](https://img.shields.io/badge/Windows-10%2F11-0078D6?logo=windows&logoColor=white)](./docs/CROSS_PLATFORM_AND_AGENTS.md)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](./app/Package.swift)
[![Go](https://img.shields.io/badge/Go-1.24-00ADD8?logo=go&logoColor=white)](./daemon/go.mod)
[![Multi-Agent](https://img.shields.io/badge/Agents-AGY%20%7C%20Claude%20%7C%20Codex%20%7C%20Cursor%20%7C%20WorkBuddy%20%7C%20DSH-8B5CF6)](./docs/CROSS_PLATFORM_AND_AGENTS.md)
[![Privacy](https://img.shields.io/badge/100%25%20Local-Zero%20Cloud%20API-10B981)](#-系统架构)
[![License: MIT](https://img.shields.io/badge/License-MIT-6366F1.svg)](./LICENSE)

<br/>

<img src="./docs/assets/hero-cast.png" alt="AGY-Pet 9位内置角色阵容：大肥鱼、Gemini娘、美女豆姐、Claude大小姐、GPT白龙女王、憨批豆包、紫罗兰Gemini娘、国风千问娘、Grok娘" width="100%" />

<p>
  <a href="#-跨平台与多-ai-agent-支持">跨平台 &amp; 多 Agent</a> •
  <a href="#-角色与素材展示">角色与素材</a> •
  <a href="#-动作动图展示">动作动图</a> •
  <a href="#-性格脾气与本地声线">性格与声线</a> •
  <a href="#-核心交互与系统感知">核心功能</a> •
  <a href="#-系统架构">系统架构</a> •
  <a href="#-一键安装与快速开始">一键安装</a> •
  <a href="#-作为-antigravity-agy-插件安装双轨方案">AGY 插件</a>
</p>

</div>

---

## 🌐 跨平台与多 AI Agent 支持

AGY-Pet 已重构为 **跨平台（macOS 13+ & Windows 10/11）+ 跨 AI Agent** 统一桌面伴侣，一套纯 Go 后台引擎（`agy-petd`）无 Bash/curl 依赖地驱动双端渲染与 7 类主流 Agent：

| AI Agent | 接入能力 | 一键接入命令（或在设置中心「🤖 AI Agent 接入」点击按钮） |
|---|---|---|
| **Antigravity (AGY)** | Hooks 全生命周期 + 高危审批 + MCP + 侧边栏语音派活 | `agy-petd install-agent --agent agy` |
| **Claude Code** | `PreToolUse/PostToolUse/Stop` Hooks + 审批方言 + MCP + `claude -p` 派活 | `agy-petd install-agent --agent claude` |
| **OpenAI Codex / GPT** | `config.toml` `notify` 钩子 + `[mcp_servers.agy-pet]` + `codex exec` 派活 | `agy-petd install-agent --agent codex` |
| **Cursor** | `hooks.json`（含 `beforeShellExecution` 审批）+ `mcp.json` + CLI 派活 | `agy-petd install-agent --agent cursor` |
| **WorkBuddy** | `mcp.json` 自动挂载 + 内置 `SKILL.md` | `agy-petd install-agent --agent workbuddy` |
| **DSH** | 内置 `SKILL.md` + CLI Hook & HTTP Webhook 实时同步 | `agy-petd install-agent --agent dsh` |
| **任意自定义 Agent / 脚本** | `agy-petd hook --agent generic` / `POST /api/agents/generic/event` / stdio MCP | 详见 [跨平台与多 Agent 接入指南](./docs/CROSS_PLATFORM_AND_AGENTS.md) |

> 完整平台能力对比、Windows 打包与通用 Webhook 协议详见 **[docs/CROSS_PLATFORM_AND_AGENTS.md](./docs/CROSS_PLATFORM_AND_AGENTS.md)**。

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

---

## 🏗️ 系统架构

三进程全本地架构（均监听 `127.0.0.1` 回环地址，无任何外部云端 API 依赖）：

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./docs/assets/architecture-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="./docs/assets/architecture-light.png" />
  <img src="./docs/assets/architecture-light.png" alt="AGY-Pet 本地多进程系统架构图" width="100%" />
</picture>

- 完整 HTTP / SSE 接口契约、状态机流转与 Hook 协议详见 [DESIGN.md](./DESIGN.md)。
- **定制与扩展指南**：
  - 🌐 **[跨平台（macOS & Windows）与多 AI Agent 接入指南](./docs/CROSS_PLATFORM_AND_AGENTS.md)**：Windows 一键安装与打包、Antigravity / Claude Code / Codex (GPT) / Cursor / WorkBuddy / DSH / 通用 Webhook 一键接入与卸载。
  - 🎬 **[素材生成与导入指南](./docs/ASSET_GENERATION.md)**：24fps 上下拼合透明视频制作管线、绿幕抠图、首尾帧对齐/活力倍速校准、`pack.json` 规范及 `.zip` / 文件夹 / `.mp4` / 3D 模型一键导入。
  - 🎙️ **[音频合成与自定义音色指南](./docs/VOICE_SYNTHESIS.md)**：本地 Qwen3-TTS 零样本克隆架构、7 套内置音色说明、4–10 秒干声 WAV 录制规范及自定义音色一键导入。
  - 🎭 **[性格与脾气定制指南](./docs/PERSONA_GUIDE.md)**：4 层动态人设架构、性格 JSON Schema 与昵称占位符语法、一键下载模板 / 表单新建 / JSON 导入。

---

## 📂 项目结构

```text
agy-pet/
├── app/                                # macOS 原生 SwiftPM 浮层客户端 (Swift 6)
│   ├── Package.swift                   # SwiftPM 清单（无第三方 Swift 依赖）
│   ├── bundle.sh                       # Release 编译、打包 AgyPet.app 与 ad-hoc 签名
│   └── Sources/AgyPetApp/
│       ├── AppDelegate.swift           # 主控、连续聊天状态机、语音断句与生命周期
│       ├── NativeMetalPetView.swift    # 原生 Swift AVPlayer + Metal NV12 24fps 透明视频渲染器（0 WebKit）
│       ├── PetPanelController.swift    # 透明宠物 NSPanel（全屏置顶 / 拖拽 / 缩放 / 防录屏 / 3D 懒加载回退）
│       ├── BubblePanelController.swift # 纯原生 AppKit 磨砂玻璃气泡（极简说话卡 / 听写 / 审批 / 额度倒计时 / 系统卡）
│       ├── SettingsWindowController.swift # 设置中心窗口（含素材/音色/性格原生导入选择器）
│       ├── StatusBarController.swift   # macOS 顶部菜单栏控制入口
│       ├── SystemMonitor.swift         # 21 类硬件/电源/网络/麦摄开会感知
│       ├── AppWatcher.swift            # 前台应用切换、全屏避让与吃醋彩蛋检测
│       ├── VoiceRecognizer.swift       # macOS 离线 SFSpeechRecognizer 语音识别
│       ├── HotkeyManager.swift         # Carbon 全局快捷键注册 (⌥Space / ⌥⇧Space / ⌥⌃Space)
│       ├── AudioManager.swift          # 音频顺序播放、硬打断与实时口型振幅回传
│       ├── DaemonClient.swift          # HTTP & 原生字节流 SSE 客户端
│       └── Resources/web/              # 3D 懒加载回退舞台 pet.html、设置中心 settings.html
├── windows-app/                        # Windows 10/11 跨平台 Electron 悬浮客户端（WebGL2 透明视频 + 共用 settings.html）
│   ├── package.json                    # Electron & electron-builder（NSIS / Portable）打包配置
│   ├── main.js                         # 透明置顶双窗、防录屏、系统托盘、SSE 驱动与自启 agy-petd.exe
│   ├── pet-stage.html                  # GPU WebGL2 512×1024 Stacked-Alpha 双槽平滑过渡舞台
│   ├── bubble.html                     # 极简说话气泡（文本 + ×）/ 审批卡 / 额度倒计时卡
│   └── preload-{pet,settings}.js       # 安全 IPC 桥接与 settings.html 无缝兼容垫片
├── daemon/                             # Go 本地核心服务 (127.0.0.1:17388，跨平台 macOS + Windows，纯标准库)
│   ├── cmd/agy-petd/                   # 服务入口 + 跨平台子命令（hook / install-agent / uninstall-agent / agents）
│   └── internal/
│       ├── agents/                     # 多 Agent 统一注册表、事件/审批方言归一化、一键安装/卸载与跨 Agent 语音派活
│       ├── agy/                        # Antigravity LS 侧边栏直连、陪伴脑、转录解析与额度查询
│       ├── state/                      # 状态机、21 类系统事件 6 级优先级仲裁与轮播控制
│       ├── personas/                   # 内置性格 Prompt、台词库与自定义性格 JSON 导入/持久层
│       ├── voices/                     # 7 套内置声线与自定义 WAV 音色导入/持久层
│       ├── packs/                      # 素材包缓存扫描、防路径穿越服务、ZIP/目录/MP4 与 3D 模型热导入
│       ├── tts/                        # voice-engine 进程按需拉起、代理与闲置卸载
│       ├── approval/                   # PreToolUse 高危命令气泡审批挂起与超时回退
│       ├── audio/                      # TTS WAV 缓存与按声线短音效路由
│       ├── config/                     # ~/.config/agy-pet/config.json 原子持久化
│       ├── sse/                        # 实时事件广播中心
│       └── server/                     # 全量 HTTP API（严格本机 CORS）与 SSE 路由
├── voice-engine/                       # 本地离线情感 TTS 引擎 (127.0.0.1:17389，Python 3.12)
│   ├── pyproject.toml                  # uv 依赖声明（含 scipy 与 optional [mlx]）
│   ├── setup.sh                        # 一键建 venv 与按需下载 MLX Qwen3-TTS / Kokoro 模型
│   ├── server.py                       # FastAPI 服务（MLX 克隆 / Kokoro / say 三级降级 + 自定义音色热加载）
│   ├── voices.json                     # 7 套声线、7 维情绪与 8 类短音效配置
│   ├── cues/                           # 声线专属瞬发 WAV 音效库
│   └── test_smoke.py                   # 端到端语音与声学 QA 冒烟测试
├── packs/                              # 热插拔角色素材包目录（9 角色全 24fps 电影级透明视频）
│   ├── dafeiyu/                        # 大肥鱼（16 条视频 + 缩略图）
│   ├── gemini-chan/                    # Gemini 娘（16 条视频 + 缩略图）
│   ├── doujie-heisi/                   # 美女豆姐（16 条视频 + 缩略图）
│   ├── claude-ojou/                    # Claude 大小姐（16 条视频 + 缩略图）
│   ├── gpt-dragon/                     # GPT 白龙女王（16 条视频 + 缩略图）
│   ├── doubao-hanpi/                   # 憨批豆包（17 条视频 + 缩略图）
│   ├── gemini-violet/                  # Gemini 娘 · 紫罗兰星语（16 条视频 + 缩略图）
│   ├── qwen-chan/                      # 千问娘 · 国风青花（16 条视频 + 缩略图）
│   ├── grok-chan/                      # Grok 娘 · 暗夜魅魔（16 条视频 + 缩略图）
│   ├── _animations/                    # 31 套共享 3D 动捕库（19 .vrma + 12 .bvh，供自定义 3D 复用）
│   └── _vendor/                        # MIT 开源浏览器 3D/渲染模块（Three.js / three-vrm / Pixi）
├── install.sh                          # macOS 一键安装脚本（支持 curl | bash 与本地运行）
├── install.ps1                         # Windows PowerShell 一键安装脚本（支持 irm | iex）
├── scripts/                            # 运维与素材工具脚本
│   ├── start.sh / stop.sh              # macOS 一键构建、同步 LS 上下文、启动与优雅停止
│   ├── start.ps1 / stop.ps1            # Windows 一键启动与安全停止脚本
│   ├── uninstall.sh                    # 安全停止服务、移除 agy-pet hooks 与快捷命令
│   ├── install-hooks.sh                # 安全备份并合并/卸载 ~/.gemini/config/hooks.json
│   ├── hook-bridge.sh                  # AGY Hook stdin/stdout 桥接脚本
│   ├── process_greenscreen_video.py    # 绿幕视频批量抠图打包为 512×1024 Stacked-Alpha MP4
│   ├── calibrate_clip_transforms.py    # 零重拍亚像素脚底对齐校准
│   ├── calibrate_clip_speeds.py        # 动作活力倍速自动校准
│   ├── convert-pack.sh                 # 社区透明 .webm / APNG / WebP 动图包转码脚本
│   └── regen_cues.py                   # 批量重生成全声线短音效 + 声学 QA 脚本
├── docs/                               # 指南与文档资源
│   ├── ASSET_GENERATION.md             # 素材生成与导入指南
│   ├── VOICE_SYNTHESIS.md              # 音频合成与自定义音色指南
│   ├── PERSONA_GUIDE.md                # 性格与脾气定制指南
│   ├── MARKETPLACE_SUBMISSION.md       # 插件市场上架清单
│   └── assets/                         # README 9 角色头图、18 条动作 GIF 与 Light/Dark 架构图
├── DESIGN.md                           # 架构设计与接口契约文档
├── LICENSE                             # MIT License
└── THIRD_PARTY_NOTICES.md              # 第三方开源组件许可声明
```

---

## 🚀 一键安装与快速开始

### 环境要求
- **macOS**：macOS 13+（推荐 Apple Silicon 启用 MLX 本地语音），Xcode Command Line Tools、Go 1.24+、`uv`
- **Windows**：Windows 10/11（x64 / ARM64），Git、Go 1.24+、Node.js 20+（内置 Windows 原生 SAPI 零模型下载发声）
- **可选**：Antigravity / Claude Code / Codex (GPT) / Cursor / WorkBuddy / DSH 等任意 AI Agent

### Windows 终端一行命令一键安装（PowerShell）

```powershell
# 默认全量安装（超级模式：含 voice-engine 与 Kokoro v1.1-zh 本地语音模型）
irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1 | iex

# 可选非聊天极简版（仅展示、互动、换装、多 Agent 联动、气泡与监控；不含 voice-engine/模型/声音素材，免装 uv/Python）
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -Edition lite
```

### macOS 终端一行命令一键安装（推荐）

自动完成：检测环境 → 克隆仓库到 `~/.agy-pet` → 初始化本地离线语音引擎 → 编译守护进程与签名 `AgyPet.app` → 注册 `~/.local/bin/agy-pet` 快捷命令 → 安全合并 Antigravity Hooks → 启动桌宠：

```bash
# 默认全量安装（超级模式：含 voice-engine、本地语音模型、语音识别与声音素材）
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash

# 可选非聊天极简版（极简模式：不含 voice-engine、模型与声音素材，免装 uv/Python，体积最小、资源最省）
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- --lite
```

### 运行时双模式随时切换（超级模式 / 极简模式）

无论安装哪个版本，运行期均可在 **设置中心「运行模式与外观缩放」**、**macOS 菜单栏 / Windows 托盘右键** 或 **命令行** 一键切换：

- **🚀 超级模式（`super`）**：开启全部功能（语音对话、连续聊天、本地 ASR 精转、情感 TTS 播报与 `voice-engine` 服务）。
- **🪶 极简模式（`minimal`）**：立即关闭语音交流并释放 `voice-engine` 进程内存，最大化节省系统资源；同时完整保留角色透明动画、换装、动作常驻/轮播、摸头互动、多 Agent Hook/MCP 联动、气泡提醒、额度倒计时与电脑状态感知。

```bash
agy-pet mode minimal        # 运行中一键切极简模式（立刻释放 voice-engine）
agy-pet mode super          # 运行中一键切回超级模式
./scripts/start.sh --minimal # macOS 以极简模式启动
.\scripts\start.ps1 -Mode minimal  # Windows 以极简模式启动
```

按需定制安装参数（远程使用 `bash -s --` 传参）：

```bash
# 轻量安装：仅下载 Kokoro int8 (~147MB)，跳过大模型与本地 ASR
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- --voice lite --no-stt

# 零模型极速体验（使用 macOS 系统语音，不下载任何语音模型）
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- --voice none --no-stt

# 不自动写入 hooks.json / 自定义安装目录
curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- --dir ~/Applications/agy-pet --no-hooks
```

### 方式二：已克隆仓库本地一键安装

```bash
git clone https://github.com/pengzuhao/agy-pet.git
cd agy-pet
./install.sh
```

> 首次使用语音功能时，macOS 会弹出麦克风与语音识别授权提示。

### 日常管理命令（安装后自带 `agy-pet` CLI）

```bash
agy-pet start      # 启动守护进程与桌面宠物（在 Antigravity 内置终端运行可同步侧边栏直连）
agy-pet stop       # 优雅停止全部服务
agy-pet restart    # 重启服务与桌面宠物
agy-pet status     # 查看守护进程健康状态、LS 直连与 TTS 状态
agy-pet update     # 拉取最新代码并快速重新编译重启（跳过模型重下）
agy-pet uninstall  # 停止服务、安全移除 agy-pet Hooks 与快捷命令（加 --purge 同时清 ~/.config/agy-pet）
```

> 若终端提示 `command not found: agy-pet`，把 `~/.local/bin` 加入 PATH（`export PATH="$HOME/.local/bin:$PATH"`），或直接运行仓库内的 `./scripts/start.sh` / `./scripts/stop.sh` / `./scripts/uninstall.sh`。

### 手动管理 Antigravity Hooks（可选）

`install.sh` 默认已自动备份并安全合并 `~/.gemini/config/hooks.json`（保留你已有的其他 hooks）。如需手动预览、安装或卸载：

```bash
./scripts/install-hooks.sh --dry-run    # 仅预览合并后的 JSON，不改文件
./scripts/install-hooks.sh              # 备份原文件并安装
./scripts/install-hooks.sh --uninstall  # 仅移除 agy-pet 条目，完整保留其他 hooks
```

> **提示**：若希望直接往 Antigravity Desktop App 侧边栏新建可见会话，请在 Antigravity 对话内执行一次 `agy-pet start`（或 `./scripts/start.sh`），Daemon 会在内存中自动同步当前 LS 上下文（绝不落盘、绝不写日志）。

---

## 🔌 作为 Antigravity (AGY) 插件安装（双轨方案）

除了作为独立的 macOS 桌面应用运行，AGY-Pet 也提供完整的 **Antigravity (AGY) 原生插件** 支持，采用清晰的**双轨分发方案**满足直接体验与官方市场上架两种场景：

### 轨 1：仓库直装完整版（立即体验完整 9 角色 145 动作）

在终端执行一行命令即可直接从本仓库安装完整版 AGY 插件：

```bash
agy plugin install https://github.com/pengzuhao/agy-pet
```

- **自动托管 Hooks**：通过根目录 `plugin.json` 与 `hooks.json` 自动接管 `SessionStart` / `PreInvocation` / `PreToolUse` / `PostToolUse` / `PostInvocation` / `Stop` 生命周期，无需手动维护 `~/.gemini/config/hooks.json`。
- **MCP 对话控宠**：内置纯 Go 标准库 stdio MCP Server（`agy-petd --mcp`），可直接在 Antigravity 对话中查询宠物状态、切换 9 位内置角色、设置常驻单动作 / 自选多动作轮播、或启停动作演示。
- **侧边栏 / 全局 MCP App 面板**：提供 Antigravity 原生侧边栏（`aux_pane`）与全局（`global`）交互面板，内置迷你 24fps Stacked-Alpha 透明舞台与角色/动作控制台。
- **macOS 原生悬浮联动**：可从 MCP 工具或侧边栏面板一键拉起/联动本机双 `NSPanel` 全屏置顶悬浮桌宠，兼顾 IDE 内面板与跨桌面沉浸陪伴。

### 轨 2：官方 Marketplace 干净原创版（`DeskPaw Companion`）

面向 Antigravity 官方插件市场审核与轻量化分发，仓库内独立维护了无第三方商标依赖的干净原创插件包，位于 [`marketplace-plugin/`](./marketplace-plugin/)：

- **独立原创品牌**：使用 `DeskPaw Companion`（`desk-paw`）命名与原创极简矢量图标，包体轻量、按需拉取运行组件。
- **严格官方校验**：支持直接通过 Antigravity CLI 严格模式校验：
  ```bash
  agy plugin validate --strict ./marketplace-plugin
  ```
- **GitHub Release 自动化打包**：仓库配置了 Release 工作流，推送 `v*` 标签即可自动构建并打包 macOS `agy-petd`、`AgyPet.app` 与 `desk-paw-plugin.zip`。
- **上架指引与审核清单**：完整的提交表单预填项与品牌/合规注意事项详见 [`docs/MARKETPLACE_SUBMISSION.md`](./docs/MARKETPLACE_SUBMISSION.md)。

---

## 🎨 自定义角色与素材包

- **一键热导入 3D 模型**：打开设置页 → 角色素材包 → 直接拖放或选择 `.vrm` / `.glb` / `.fbx` 文件，自动接入共享 38 套 3D 动捕库。
- **导入社区透明动图包（`.webm` / APNG / WebP / GIF）**：
  ```bash
  ./scripts/convert-pack.sh --input /path/to/webm_dir --pack-id my-pet --name "我的角色" --format hevc
  ```
- **可选 Live2D Cubism 4 支持**：出于许可合规原因，闭源的 `live2dcubismcore.min.js` 未随本仓库分发。如你需要导入 Live2D Cubism 4 模型包，请自行从 Live2D 官网下载 Cubism SDK for Web，并将 `live2dcubismcore.min.js` 放入 `packs/_vendor/`。

---

## 🛠️ 开发与测试

```bash
# 运行 Go Daemon 全量单测
go test -C daemon -count=1 ./...

# 运行语音引擎端到端冒烟与声学 QA（需先完成 setup.sh）
voice-engine/.venv/bin/python voice-engine/test_smoke.py
```

---

## 📄 开源协议与致谢

- 本项目代码采用 **MIT License** 开源，详见 [LICENSE](./LICENSE)。
- 第三方前端渲染库与开源依赖许可详见 [THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)。
- 角色素材包仅供个人桌面学习、交流与非商业展示使用；如需二次分发请遵循对应素材及品牌规范。
