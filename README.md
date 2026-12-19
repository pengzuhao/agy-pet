# AGY-Pet · macOS Gemini 娘原生桌面伴侣

专为 **macOS + Google Antigravity** 打造的轻量原生桌面伴侣：透明置顶在全屏 IDE 之上、零挡点双浮层、9 态高颜值紫发猫耳异色瞳 Gemini 娘、5 套可选性格脾气、5 套本地萌系情感声线、按需内存回收、支持直连 Antigravity App 侧边栏新建可见会话。

## 核心亮点

- **颜值第一 & 无级缩放**：内置 9 态画风统一的 `512×512` 透明 Q 版 Gemini 娘素材包（`packs/gemini-chan/`）；角色支持 `60%–200%` 无级缩放（菜单栏 `S/M/L/XL`、设置页滑块、`⌘+滚轮`）；气泡大小独立可调。
- **双 `NSPanel` 零挡点 + 防社死**：角色与气泡分离，空闲不挡 IDE 点击；全屏 IDE 之上可见，支持黑名单全屏避让与共享屏幕隐身（`sharingType = .none`）。
- **5 套可选性格脾气**：傲娇吃醋猫娘 / 元气粘人小助手 / 温柔治愈大姐姐 / 毒舌吐槽搭子 / 高冷反差学姐；切到 Cursor / Claude / ChatGPT 停留 3 秒触发吃醋哈气彩蛋（内置 15 分钟冷却）。
- **5 套本地萌系声线（按需省内存）**：软萌猫娘 / 元气甜妹 / 傲娇大小姐 / 治愈萝莉 / 慵懒御姐；基于本地 Kokoro-82M v1.1-zh 神经语音 + 7 个瞬发萌音 WAV 音效，平时休眠 `0 MB`，聊完空闲自动卸载释放内存。
- **语音闭环 & 直连 App 侧边栏**：
  - `⌥⌃Space`（一键开关，或点宠物身上的 `💬`）：**连续聊天模式（免每次唤醒）**，开口说完自动断句发送 → 宠物播报完毕自动继续听下一轮（半双工防回声），说“退出聊天 / 先不聊了”或再按一次即可结束；
  - `⌥Space`（按住说话）：本地离线 `SFSpeechRecognizer` 实时转字 → `agy flash_lite` 陪伴脑自动区分闲聊/问进度/派活；
  - `⌥⇧Space`（按住说话）：强制直接通过 Antigravity `ConversationService/CreateConversation` 往 App 侧边栏新建可见任务会话并执行；
  - 说话瞬间硬打断当前播报，杜绝回声。
- **AGY 实时状态 + 额度 + 气泡审批**：官方 Hooks 实时同步思考/读写/跑命令/完成/报错/后台任务；高风险命令气泡内直接点 **Allow / Deny / 交给 IDE**（30s 超时自动回退 `ask`）；原生 `agy usage --json` 查额度。

## 快速开始

### 1. 初始化本地语音引擎（仅首次，Python 3.12）
```bash
./voice-engine/setup.sh
```

### 2. 一键构建并启动
```bash
./scripts/start.sh
```
停止全部服务：
```bash
./scripts/stop.sh
```

### 3. 挂载 AGY 官方 Hooks（开启实时状态、气泡审批与 App 侧边栏直连）
先预览变更（不写文件）：
```bash
./scripts/install-hooks.sh --dry-run
```
确认无误后安装（自动备份原 `~/.gemini/config/hooks.json`，安全合并保留已有 hooks）：
```bash
./scripts/install-hooks.sh
```
随时卸载还原：
```bash
./scripts/install-hooks.sh --uninstall
```

### 4. 导入社区透明 `.webm` 动图包（可选）
```bash
./scripts/convert-pack.sh --input /path/to/webm_dir --pack-id my-pet --name "我的角色" --format hevc
```

## 目录结构

- `DESIGN.md` — 完整架构与接口契约
- `daemon/` — Go 本地核心服务（`127.0.0.1:17388`，纯标准库）
- `app/` — macOS 原生 SwiftPM 浮层壳与玻璃拟态 UI（`app/dist/AgyPet.app`）
- `voice-engine/` — Python 3.12 (`uv`) 按需萌系情感 TTS 服务（`127.0.0.1:17389`）与短 WAV 音效库
- `packs/` — 内置角色素材包、3D 动画库与渲染模块（如需使用外部 Live2D Cubism 4 模型，请自行从 Live2D 官网下载 `live2dcubismcore.min.js` 放入 `packs/_vendor/`）
- `scripts/` — 启动/停止、AGY Hooks 桥接与安装、素材转换脚本

## License

MIT License — 详见 [LICENSE](./LICENSE) 与 [THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)。
