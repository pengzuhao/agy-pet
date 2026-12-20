# AGY-Pet 素材生成与导入指南

本文介绍如何从零制作 AGY-Pet 的 **24fps 电影级透明视频角色**（原生 Swift Metal 渲染主路线）与 **3D 骨骼模型角色**（懒加载 WebKit 回退路线），以及如何通过设置中心或 HTTP API 一键导入到桌宠中。

---

## 1. 渲染架构与规格总览

| 素材类型 | 渲染引擎 | 核心文件格式 | 推荐规格 | 运行资源占用 |
|---|---|---|---|---|
| **透明视频角色（推荐）** | 原生 Swift `AVPlayer` + `Metal` NV12（0 WebKit） | `videos/*.mp4` + `thumbs/*.png` + `pack.json` | **`512×1024`** 上下拼合（上半 `512×512` RGB + 下半 `512×512` 灰度 Alpha）、`24fps`、H.264 `yuv420p` BT.601 Video Range | 单进程 ~81 MB / ~4.6% CPU |
| **3D 骨骼模型（扩展）** | 懒加载 `WKWebView` + Three.js VRM/GLB/FBX | `.vrm` / `.glb` / `.fbx` | 通用人形骨骼，上限 120 MB | 仅切到 3D 包时按需加载 |

### 上下拼合透明视频（Stacked RGB+Alpha）原理

为避开 macOS 上 HEVC Alpha / WebM VP9 解码兼容与高 CPU 问题，AGY-Pet 采用行业通用的 **Stacked RGB+Alpha** 方案：
- 每一帧为 `512×1024` 竖图：
  - **上半区 `[y: 0..512)`**：角色彩色 RGB 画面（背景已去绿净边）。
  - **下半区 `[y: 512..1024)`**：对应灰度遮罩（纯白 `Y=235` 为完全不透明，纯黑 `Y=16` 为完全透明）。
- Swift 原生 `NativeMetalPetView` 通过 VideoToolbox 硬件解码为原生 NV12（`420YpCbCr8BiPlanarVideoRange`）双平面零拷贝纹理，在 Metal Fragment Shader 中一次性完成 YCbCr→RGB 转换、下半区 Alpha 归零抠透与亚像素对齐。

---

## 2. 24fps 视频角色完整制作管线

### 第一步：准备角色全身锚点图
- 构图：**1:1 正方形全身站姿**，正面微侧，头顶与脚底各留 6–10% 安全边距（避免动作摆手或跺脚出框）。
- 背景：纯色高饱和绿幕（`#00FF00`）或纯白/纯透明背景，避免角色服饰出现大片同色荧光绿。
- 保存静态预览图至 `packs/<pack-id>/preview.png`（推荐 `512×512` RGBA PNG）。

### 第二步：规划 16 动作编舞矩阵
参考仓库内的 [scripts/video_choreography_catalog.json](../scripts/video_choreography_catalog.json)，一套完整角色建议覆盖 16 条动作（每条约 4.5–5 秒）：

| 分组 | 建议动作 ID | 用途 |
|---|---|---|
| **基础与互动** | `idle`, `walk`, `pet`, `poke`, `happy`, `speaking` | 待机呼吸、巡逻走动、摸头、戳身、开心、说话 |
| **工作 6 阶段导演** | `thinking`, `working`, `busy`, `subtask_done`, `all_done`, `error` | 思考、执行单任务、多任务繁忙、单子任务完成、全部完成、报错 |
| **专属人设搞笑梗** | 如 `eat_rice` / `threaten_ban` / `deny_nerf` / `geyou_lie` / `butt_wiggle` / `fan_wave` 等 | 空闲 Fisher-Yates 无重复洗牌轮播 |

使用任意图生视频工具（如 Google Flow / Veo / 可灵 / 即梦等）基于同一张全身锚点图生成纯绿幕原片，放到 `packs/<pack-id>/video_raw/<clip>.mp4`。

### 第三步：绿幕批量抠图与缩略图打包
使用仓库内置抠像脚本将绿幕原片转为 `512×1024` Stacked-Alpha MP4，并截取 `256×256` 透明缩略图：

```bash
# 需已安装 ffmpeg 与 voice-engine/.venv（含 numpy / opencv / pillow）
voice-engine/.venv/bin/python3 scripts/process_greenscreen_video.py \
  --input packs/<pack-id>/video_raw/idle.mp4 \
  --output packs/<pack-id>/videos/idle.mp4
```

### 第四步：零重拍首尾帧对齐 & 活力倍速校准
不同 AI 视频生成的站位偏移、人物缩放与节奏快慢差异，**无需重新生成视频**，直接运行两步校准写入 `pack.json`：

```bash
# 1. 计算每条动作首尾帧质心与脚底基线，写入 clipAlign（Metal Shader 实时亚像素对齐）
voice-engine/.venv/bin/python3 scripts/calibrate_clip_transforms.py

# 2. 按帧间运动能量与动作语义自动标定 1.00x–1.56x 播放倍率，写入 clipSpeeds
voice-engine/.venv/bin/python3 scripts/calibrate_clip_speeds.py

# 3. 激活 pack.json 为 engine: "video"
python3 scripts/activate_video_packs.py --chars <pack-id>
```

---

## 3. 标准 `pack.json` 结构说明

一个最小可用的视频角色目录结构如下：

```text
my-character/
├── pack.json
├── preview.png              # 512×512 透明预览图（可选但强烈建议）
├── videos/
│   ├── idle.mp4             # 必需：512×1024 Stacked RGB+Alpha MP4
│   ├── pet.mp4
│   └── ...
└── thumbs/                  # 可选：256×256 动作缩略图（设置中心画廊展示）
    ├── idle.png
    └── ...
```

最小 `pack.json` 示例：

```json
{
  "id": "custom-star",
  "name": "星奈 · 深夜写码娘",
  "selfName": "星奈",
  "engine": "video",
  "archetype": "moe",
  "emoji": "🌟",
  "tagline": "24fps 电影级透明视频角色",
  "recommendedPersonaId": "tsundere_cat",
  "recommendedVoiceId": "neko_sweet",
  "baseSize": { "width": 512, "height": 512 },
  "anchor": { "bubbleOffsetY": 12 },
  "videos": {
    "idle": "videos/idle.mp4",
    "pet": "videos/pet.mp4",
    "thinking": "videos/thinking.mp4",
    "working": "videos/working.mp4"
  },
  "animations": {
    "idle": ["idle"],
    "pet": ["pet"],
    "thinking": ["thinking"],
    "working": ["working"]
  },
  "dailyIdlePool": ["pet"],
  "motionCatalog": [
    { "id": "idle", "name": "日常待机", "category": "idle", "emoji": "✨" },
    { "id": "pet", "name": "开心摸头", "category": "interact", "emoji": "💕" }
  ],
  "idleThoughts": [
    { "icon": "✨", "text": "星奈正在桌面陪你写代码，别忘了喝口水哦~" }
  ]
}
```

---

## 4. 一键导入方式

### 方式 A：设置中心图形化导入（推荐）
打开 **设置中心 → 角色素材画廊**：
- **导入视频/精灵素材包**：点击 **「📦 导入素材包 / 文件夹 / MP4」**，或直接把 `.zip` 素材包 / 单条 `512×1024` 透明 `.mp4` 拖进虚线框（支持 ZIP 上限 200MB、单条 MP4 上限 50MB、或直接选中包含 `pack.json` 的本地文件夹）。
- **导入 3D 模型**：点击 **「🧊 导入 3D 模型…」** 或拖入 `.vrm` / `.glb` / `.fbx`（上限 120MB），可选配气质与 3D 挂件。
- 导入完成后自动校验文件头与资产完整性、刷新画廊并立即切换；自定义角色支持在卡片右上角点 **「删除」** 一键移除（内置 9 角色受保护不可删）。

### 方式 B：通过本地 HTTP API 导入

```bash
# 导入 .zip 完整素材包或单条 .mp4
curl -X POST http://127.0.0.1:17388/api/packs/import-pack \
  -F "file=@./my-character.zip" \
  -F "name=星奈" \
  -F "archetype=moe" \
  -F "activate=true"

# 导入本地文件夹
curl -X POST http://127.0.0.1:17388/api/packs/import-pack \
  -H "Content-Type: application/json" \
  -d '{"dirPath":"/abs/path/to/my-character","name":"星奈","activate":true}'

# 删除自定义素材包
curl -X DELETE http://127.0.0.1:17388/api/packs/custom-star
```
