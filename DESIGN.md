# AGY-Pet · macOS Gemini 娘原生桌面伴侣技术设计（Shared Contract）

> 本文件为所有并行 Worker 的唯一接口契约（Single Source of Truth）。修改任何 HTTP 路径、JSON 字段或素材/人格/声线 ID 前须保持与本契约一致。

## 1. 产品目标与核心体验

- **颜值第一（无敌可爱美丽）**：高颜值二次元 Q 版紫发猫耳粉金异瞳 Gemini 娘，支持透明背景多表情立绘 + 动效（呼吸、浮空、星光粒子、摸头爱心、开口脉动）+ 透明动图（APNG / WebP / HEVC-Alpha）热插拔素材包。
- **人物与气泡大小无级可调**：角色尺寸支持 `60% – 200%`（默认 `100%` ≈ `180×180pt`），支持快捷档位 `S (75%) / M (100%) / L (135%) / XL (170%)`、设置滑块与宠物上滚轮缩放；气泡字体/宽度随之自适应。
- **声音萌萌哒且多种可选**：内置 5 种萌系声线预设 + 情绪语气参数，按需拉起本地 Python 3.12 TTS 服务（空闲 5 分钟自动卸载释放内存），搭配瞬发短 WAV 情绪音效（哈气/哼/喵/笑/提示）零延迟反馈。
- **性格脾气多种可选**：内置 5 种性格预设，联动陪伴脑 System Prompt、气泡台词库、吃醋强度与默认 TTS 语气。
- **AGY 深度集成**：
  - 官方 `~/.gemini/config/hooks.json` 实时同步 8 种状态（`idle` / `thinking` / `working` / `speaking` / `approval` / `happy` / `jealous` / `error` / `sleeping`）。
  - 高风险 `PreToolUse` 在气泡内直接弹出 **Allow / Deny / 交给 IDE**（默认 30s 倒计时，超时回退 `ask`）。
  - 官方 `agy usage --json` 实时额度展示。
  - **支持直接往 Antigravity Desktop App 侧边栏新建可见会话**（通过 Hook 运行时捕获 `ANTIGRAVITY_LS_ADDRESS`、`ANTIGRAVITY_CSRF_TOKEN`、`ANTIGRAVITY_PROJECT_ID` 至 Daemon 内存态，调用 `product.v1.ConversationService/CreateConversation`；未捕获时平滑降级为 `agy` CLI 后台执行）。
- **macOS 原生浮层体验**：
  - 双 `NSPanel` 分离架构（`PetPanel` 仅包角色，`BubblePanel` 仅在有气泡/审批/额度时显示），**零挡点 IDE**。
  - 支持全屏 IDE 之上可见（`.canJoinAllSpaces` + `.fullScreenAuxiliary`），黑名单全屏应用（播放器/游戏/Keynote）自动隐藏；支持「防社死开关」`sharingType = .none`（录屏/腾讯会议/飞书共享屏幕完全隐身）。

---

## 2. 进程架构与端口约定

| 组件 | 路径 | 监听地址 | 职责 |
| :--- | :--- | :--- | :--- |
| **Swift 原生壳 (`AgyPetApp`)** | `app/` | 无（客户端） | 双 `NSPanel`、透明 `WKWebView`、菜单栏、设置窗、`⌥Space`/`⌥⇧Space` 全局快捷键、离线 `SFSpeechRecognizer`、硬打断音频播放器、`NSWorkspace` 前台监控 |
| **Go 本地核心 (`agy-petd`)** | `daemon/` | `127.0.0.1:17388` | Hook 接收与防自回环过滤、状态机、审批挂起、SSE 广播、`agy usage --json`、`ConversationService/CreateConversation`、常驻 `agy flash_lite` 陪伴脑 + 按句流式切分、TTS 进程按需托管 |
| **本地语音引擎 (`voice-engine`)** | `voice-engine/` | `127.0.0.1:17389` | Python 3.12 (`uv`) 按需启动的本地萌系情感 TTS 服务 + 短 WAV 情绪音效库 |
| **素材包 (`packs/`)** | `packs/gemini-chan/` | 静态资源 | 透明 PNG / APNG / WebP / HEVC-Alpha 角色包，由 Go Daemon `/packs/...` 静态暴露给 `WKWebView` |

---

## 3. 核心枚举与 ID 契约

### 3.1 宠物状态 (`PetState`)
`idle` | `thinking` | `working` | `speaking` | `approval` | `happy` | `jealous` | `error` | `sleeping`

### 3.2 内置性格预设 (`personaId`)
1. `tsundere_cat` — **傲娇吃醋猫娘**（默认：紫发异瞳小傲娇，看到用 Cursor/ChatGPT 会炸毛哈气，嘴硬心软）
2. `genki_helper` — **元气粘人小助手**（元气满满、疯狂夸夸、积极汇报进度）
3. `gentle_sister` — **温柔治愈大姐姐**（轻声细语、关心别熬夜、报错时温柔安慰）
4. `sarcastic_buddy` — **毒舌吐槽搭子**（精准犀利但不失可爱的程序员毒舌风格）
5. `kuudere_senpai` — **高冷反差学姐**（平时简短冷静，夸她或完成大任务时突然害羞反差萌）

### 3.3 内置萌系声线预设 (`voiceId`)
1. `neko_sweet` — **软萌猫娘**（默认，甜美带一点娇俏猫系尾音）
2. `genki_girl` — **元气甜妹**（清亮活泼、语速略快）
3. `ojou_tsun` — **傲娇大小姐**（清脆带点小骄傲的语调）
4. `healing_loli` — **治愈萝莉**（软糯轻柔、超萌贴贴感）
5. `lazy_oneesan` — **慵懒御姐**（温柔低沉带点磁性反差）

### 3.4 情绪语气标签 (`emotion`)
`neutral` | `happy` | `tsundere` | `jealous` | `shy` | `worried` | `sleepy`

### 3.5 瞬发短 WAV 音效 (`cue`)
`hiss`（吃醋哈气）| `hm`（傲娇轻哼）| `meow`（摸头喵声）| `happy`（任务完成欢呼）| `alert`（需要审批）| `error`（委屈报错）| `listen`（开始录音提示）

---

## 4. Go Daemon HTTP & SSE 接口契约 (`http://127.0.0.1:17388`)

### 4.1 状态与事件流
- `GET /api/health` → `{"ok": true, "version": "0.1.0", "lsConnected": true, "ttsStatus": "sleeping|starting|ready"}`
- `GET /api/state` → 返回完整当前快照：
  ```json
  {
    "state": "idle",
    "bubble": {
      "id": "b-123",
      "text": "主人，随时可以叫我哦~",
      "emotion": "neutral",
      "ttlMs": 5000,
      "kind": "status"
    },
    "approval": null,
    "quota": {
      "updatedAt": "2026-12-18T18:30:00Z",
      "summary": "充足",
      "items": [{"label": "5h 窗口", "percent": 92, "resetAt": "22:00"}]
    },
    "activeSessions": [],
    "config": { "...Config..." }
  }
  ```
- `GET /api/events` — **SSE 事件流**（`text/event-stream`），推送事件类型：
  - `state`：完整状态更新
  - `bubble`：`{"id","text","emotion","ttlMs","kind"}`
  - `approval_request`：`{"requestId","toolName","summary","command","timeoutSec","conversationId"}`
  - `approval_resolved`：`{"requestId","decision"}`
  - `audio_play`：`{"id","url","cue","text","emotion","interrupt"}`（Swift 侧按顺序播放 WAV/音频并驱动口型脉动）
  - `audio_stop`：`{"reason":"barge_in"}`
  - `quota`：最新额度数据
  - `config`：最新配置（含 `scale`、`personaId`、`voiceId`、`packId`、`antiScreenshare` 等）

### 4.2 配置与交互控制
- `GET /api/config` / `POST /api/config`（局部 merge 更新）：
  ```json
  {
    "packId": "gemini-chan",
    "scale": 1.0,
    "bubbleScale": 1.0,
    "personaId": "tsundere_cat",
    "voiceId": "neko_sweet",
    "ttsEnabled": true,
    "ttsIdleUnloadSec": 300,
    "jealousyEnabled": true,
    "jealousyCooldownSec": 900,
    "antiScreenshare": true,
    "hideOnFullscreenApps": ["com.apple.iWork.Keynote", "com.colliderli.iina", "org.videolan.vlc"],
    "approvalTimeoutSec": 30,
    "highRiskTools": ["run_command"],
    "highRiskPatterns": ["git push", "kubectl delete", "rm -rf /", "drop table"]
  }
  ```
- `GET /api/personas` → 返回 5 套性格定义
- `GET /api/voices` → 返回 5 套萌系声线定义
- `GET /api/packs` → 扫描 `packs/*/pack.json` 返回可用素材包列表
- `GET /packs/<packId>/<relPath>` → 静态提供素材文件（防路径穿越）
- `GET /audio/<id>.wav` → 提供 Daemon 缓存的刚合成 TTS 音频或短音效 WAV

### 4.3 语音对话、派活与互动动作
- `POST /api/voice/input`：
  ```json
  {
    "text": "帮我给 daemon 模块补个单测",
    "mode": "auto",
    "target": "app_sidebar"
  }
  ```
  - `mode`: `"auto"`（`⌥Space`，陪伴脑自动判断闲聊/问进度/派活）或 `"dispatch"`（`⌥⇧Space`，强制派活）
  - `target`: `"app_sidebar"`（优先调用 `ConversationService/CreateConversation` 往 Antigravity App 侧边栏新建可见会话，不可用时自动降级 CLI）或 `"cli"`
  - 响应：`{"ok": true, "route": "chat|dispatch_app|dispatch_cli", "conversationId": "..."}`
- `POST /api/voice/barge-in` → 中断当前正在生成/播放的回复，立即广播 `audio_stop`
- `POST /api/voice/audition` → `{"voiceId":"neko_sweet","emotion":"tsundere","text":"哼，才不是特意来陪你写代码的呢~"}` 试听声音
- `POST /api/interact` → `{"action": "pet|poke|double_click|jealous", "appName": "Cursor", "count": 1}`
- `POST /api/approval/:requestId` → `{"decision": "allow|deny|ask"}`
- `POST /api/quota/refresh` → 立即刷新 `agy usage --json`

### 4.4 AGY Hook 接入端点（供 `scripts/hook-bridge.sh` 调用）
- `POST /api/hooks/:event`（`SessionStart` | `PreInvocation` | `PreToolUse` | `PostToolUse` | `PostInvocation` | `Stop`）
- Request Header 可携带运行时桌面端上下文（**仅存 Daemon 内存，绝不落盘、绝不写日志**）：
  - `X-AGY-LS-Address`（来自 `ANTIGRAVITY_LS_ADDRESS`）
  - `X-AGY-CSRF-Token`（来自 `ANTIGRAVITY_CSRF_TOKEN`）
  - `X-AGY-Project-Id`（来自 `ANTIGRAVITY_PROJECT_ID`）
- Body 为 AGY Hook 原始 stdin JSON；Response 为严格合法的 AGY Hook stdout JSON（如 `{}` 或 `{"decision":"allow|deny|ask"}`）。

### 4.5 受控 macOS 电脑控制、本地微信联系人与 Peekaboo 代理（默认关闭）
- **Config 新增字段**（均默认安全关闭）：
  - `controlEnabled`（默认 `false`）、`controlPeekabooEnabled`（默认 `false`）、`controlMsgAutoSend`（默认 `false`）、`controlMsgRateLimitPerMin`（默认 `6`，范围 `1..30`）
  - `controlPolicies`：`open_app` / `close_app` / `close_tab` / `open_url` / `web_search` / `send_message` / `desktop_read` / `desktop_act`（取值 `allow` | `confirm` | `deny`）
  - `controlAppAllowlist` / `controlAppDenylist` / `controlDomainDenylist`
- **控制与审计接口**：
  - `GET /api/control/status` → 返回控制总开关、Peekaboo 开关、策略映射、支持的应用列表、审计条数与联系人计数
  - `POST /api/control/execute` → 执行或挂起确认卡（`open_app` / `close_app` / `close_tab` / `open_url` / `web_search` / `send_message`），需确认时返回 `202 Accepted` + `approvalRequestId`
  - `POST /api/control/desktop/execute` → 同步代理 Peekaboo 原语（`desktop_list` / `desktop_see` / `desktop_click` / `desktop_type` / `desktop_hotkey` / `desktop_menu`），写操作挂起等待悬浮确认卡
  - `POST /api/control/permissions/check` → 检测平台支持度及辅助功能 / 自动化 / Peekaboo 权限状态
  - `GET /api/control/history` → 返回最近 50 条已脱敏控制审计记录（持久化至 `~/.config/agy-pet/control_audit.jsonl`）
- **本地微信联系人接口**（持久化至 `~/.config/agy-pet/wechat_contacts.json`，`0600` 权限）：
  - `GET /api/control/contacts` / `POST /api/control/contacts` / `POST /api/control/contacts/import` / `DELETE /api/control/contacts/{id}`
  - `POST /api/control/contacts/resolve` → 预览同音字/多音字/模糊拼音/歧义核对结果

---

## 5. 本地 TTS 引擎接口契约 (`http://127.0.0.1:17389`)

- `GET /health` → `{"ok": true, "backend": "mlx|kokoro|sherpa|say", "modelLoaded": true}`
- `GET /voices` → 返回 5 套声线列表
- `POST /synthesize`：
  - Request: `{"text": "主人辛苦啦~", "voiceId": "neko_sweet", "emotion": "happy", "speed": 1.0}`
  - Response: `200 OK` + `audio/wav` 二进制流（Header 附 `X-TTS-Backend`, `X-TTS-Duration-Ms`）
- `POST /shutdown` → 优雅退出释放全部模型内存

---

## 6. 素材包规范 (`packs/<packId>/pack.json`)

```json
{
  "id": "gemini-chan",
  "name": "Gemini 猫娘 · 星穹Q版",
  "author": "agy-pet",
  "defaultScale": 1.0,
  "baseSize": { "width": 180, "height": 180 },
  "anchor": { "bubbleOffsetY": -12 },
  "states": {
    "idle":     { "asset": "sprites/idle.png",     "type": "image", "motion": "breathe" },
    "thinking": { "asset": "sprites/thinking.png", "type": "image", "motion": "tilt" },
    "working":  { "asset": "sprites/working.png",  "type": "image", "motion": "bounce" },
    "speaking": { "asset": "sprites/speaking.png", "type": "image", "motion": "talk" },
    "approval": { "asset": "sprites/approval.png", "type": "image", "motion": "alert" },
    "happy":    { "asset": "sprites/happy.png",    "type": "image", "motion": "jump" },
    "jealous":  { "asset": "sprites/jealous.png",  "type": "image", "motion": "shake" },
    "error":    { "asset": "sprites/error.png",    "type": "image", "motion": "droop" },
    "sleeping": { "asset": "sprites/sleeping.png", "type": "image", "motion": "sleep" }
  }
}
```
> `type` 支持 `"image"`（透明 PNG / WebP / APNG / GIF）与 `"video"`（macOS 原生 HEVC-Alpha `.mov`）。
