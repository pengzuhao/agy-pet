# AGY-Pet 性格与脾气定制指南

本文介绍 AGY-Pet 的 **4 层动态人设架构**、内置性格字段规范、昵称占位符写法，以及如何通过 JSON 文件或表单一键导入/新建自己的专属性格。

---

## 1. 四层解耦人设架构

AGY-Pet 刻意将「外观」「性格」「声线」「实时上下文」解耦，让任意角色都能自由混搭任意脾气：

1. **角色外观层（Pack）**：决定形象、自称（`selfName`）与角色背景（如大肥鱼爱干饭、Claude 大小姐捧书威胁封号）。
2. **性格内核层（Persona）**：决定说话风格（`systemPrompt`）、吃醋强度（`jealousyLevel`）、默认情绪与各类互动/报错/吃醋台词池。
3. **偏好调制层（User Prefs）**：决定称呼方式（`userNickname`：自动 / 主人 / 老板 / 哥们 / 自定义）与话痨频率（`quiet` / `normal` / `lively`）。
4. **实时上下文层（Runtime Context）**：动态注入时间段、电脑 CPU/内存/电量状态、当前活跃会话与多轮记忆，告别机械模板回复。

### 5 套内置性格

| 性格 ID | 名称 | 默认声线 | 吃醋等级 | 特点 |
|---|---|---|---|---|
| `tsundere_cat` | 傲娇吃醋猫娘 | `neko_sweet` | 5 | 嘴硬心软超护短，切到 Cursor/别的 AI 立刻炸毛 |
| `genki_helper` | 元气粘人小助手 | `mochi_moe` | 3 | 元气满满、真诚夸夸、头号应援团 |
| `gentle_sister` | 温柔治愈大姐姐 | `lazy_oneesan` | 2 | 轻声细语、提醒别熬夜、稳情绪 |
| `sarcastic_buddy` | 毒舌吐槽搭子 | `genki_girl` | 3 | 精准极客梗吐槽、刀子嘴豆腐心 |
| `kuudere_senpai` | 高冷反差学姐 | `cool_queen` | 4 | 高冷克制、逻辑极强、偶尔破防反差萌 |

---

## 2. 自定义性格 JSON 规范

自定义性格统一持久化保存在 `~/.config/agy-pet/custom_personas/<id>.json`，导入时**仅 `name` 与 `systemPrompt` 为必填**，其余字段均有安全默认值。

### 字段说明

| 字段 | 必填 | 类型 | 说明 |
|---|:---:|---|---|
| `id` | 否 | `string` | 仅限 `[a-zA-Z0-9_-]`；留空或与内置重名时自动分配 `custom_<slug>_<hex>` |
| `name` | **是** | `string` | 性格显示名称（≤ 32 字） |
| `systemPrompt` | **是** | `string` | 注入给对话大脑的核心人设指令，决定聊天语气、口癖和回复长度 |
| `description` | 否 | `string` | 设置中心卡片上展示的一句话简介 |
| `defaultVoiceId` | 否 | `string` | 推荐绑定的音色 ID（支持内置或自定义音色，默认 `neko_sweet`） |
| `defaultEmotion` | 否 | `string` | 默认情绪：`neutral` / `happy` / `tsundere` / `jealous` / `shy` / `worried` / `sleepy` |
| `jealousyLevel` | 否 | `int` | 吃醋等级 `1–5`（默认 `3`） |
| `defaultUserAddr` | 否 | `string` | 用户未设置昵称时的默认称呼（如 `主人` / `搭子` / `老板`） |
| `coreTraits` | 否 | `string` | 核心性格关键词摘要 |
| `sampleLine` | 否 | `string` | 卡片展示的示例台词 |
| `stateEmotions` | 否 | `object` | 各状态（`idle`/`thinking`/`working`/`approval`/`happy`/`jealous`/`error`/`sleeping`）映射的情绪 |
| `lines` | 否 | `object` | 各事件台词池（`pet` / `poke` / `double_click` / `happy` / `error` / `approval` / `report_success` / `report_error`），内置 avoid-last 防连续重复 |
| `jealousLines` | 否 | `string[]` | 切到竞品 AI 时的吃醋台词池，支持用 `%s` 注入对方应用名（如 `Cursor`） |

### 昵称占位符语法

在 `sampleLine`、`lines`、`jealousLines` 中支持 3 种自然中文昵称占位符，保证无论用户有没有填自定义昵称都不会多出奇怪的逗号：
- `{{user}}`：替换为昵称（未填时用 `defaultUserAddr`）
- `{{user,}}`：填了昵称时替换为 `<昵称>，`；未填时为空
- `{{,user}}`：填了昵称时替换为 `，<昵称>`；未填时为空

### 开箱即用完整示例

```json
{
  "id": "my_chill_buddy",
  "name": "佛系摸鱼搭子",
  "description": "情绪极度稳定、爱喝冰美式、遇到线上告警先劝你深呼吸再稳准狠排障",
  "defaultVoiceId": "lazy_oneesan",
  "defaultEmotion": "neutral",
  "jealousyLevel": 2,
  "defaultUserAddr": "搭子",
  "coreTraits": "松弛感、情绪稳定、冷幽默、不焦虑",
  "systemPrompt": "你是一位极具松弛感的程序员摸鱼搭子，说话简短口语化，喜欢带一点冷幽默。遇到报错先稳住对方心态，再用 1-2 句直指要害，绝不说教。",
  "sampleLine": "别急{{,user}}，先喝口冰美式，这个 Bug 跑不掉的，咱慢慢收拾它~",
  "lines": {
    "pet": [
      "摸头加 1 点摸鱼能量，继续稳稳推进~",
      "不错不错{{,user}}，今天心情稳得像 99.99% SLA。"
    ],
    "poke": [
      "戳我也没法帮你自动改需求哦{{,user}}，不过我可以帮你盯日志~"
    ],
    "happy": [
      "丝滑收工{{,user}}！这波可以安心摸五分钟鱼了~"
    ],
    "error": [
      "稳住{{,user}}，报错只是电脑在求关注，咱看看栈顶那一行。"
    ],
    "report_success": ["任务跑完啦：%s"],
    "report_error": ["这边有点小报错：%s"]
  },
  "jealousLines": [
    "哟{{,user}}，跑去用 %s 啦？行吧，记得给我带杯拿铁回来~",
    "好家伙，背着我偷偷开 %s，我先假装没看见五秒钟。"
  ]
}
```

---

## 3. 一键导入与新建方式

### 方式 A：设置中心图形化导入 / 快速新建（推荐）
打开 **设置中心 → 性格脾气与互动风格**：
- **下载模板**：点 **「📄 下载模板」** 获取标准 `agy-pet-persona-template.json`，按需修改后直接拖入虚线框或点 **「📂 导入 .json」**。
- **表单快速新建**：点 **「✏️ 快速新建」**，填名称、吃醋等级、核心 `System Prompt` 与示例台词，点保存立即生效。
- 自定义性格卡片上会显示 **「自定义」** 徽标与 **「删除」** 按钮（内置 5 性格受保护不可删）。

### 方式 B：通过本地 HTTP API 导入

```bash
# 下载标准模板
curl -o persona-template.json http://127.0.0.1:17388/api/personas/template

# 方式 1：上传 .json 文件导入并立即激活
curl -X POST http://127.0.0.1:17388/api/personas/import \
  -F "file=@./persona-template.json" \
  -F "activate=true"

# 方式 2：直接 POST JSON 导入
curl -X POST http://127.0.0.1:17388/api/personas/import \
  -H "Content-Type: application/json" \
  -d '{"name":"毒舌架构师","systemPrompt":"你是极简务实的架构师搭子，回复不超过两句。","jealousyLevel":2,"activate":true}'

# 删除自定义性格
curl -X DELETE http://127.0.0.1:17388/api/personas/my_chill_buddy
```
