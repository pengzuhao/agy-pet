<#
.SYNOPSIS
  AGY-Pet Windows 一键安装脚本（支持 Windows 10 / 11 x64 & ARM64）
.PARAMETER Edition
  full（默认全量版：含 voice-engine 及 Kokoro v1.1-zh 模型，默认以「超级模式」运行）
  lite（非聊天版：仅包含展示、互动、切换、多 Agent 联动、气泡与监控；不下载 voice-engine/模型/声音素材，免装 uv/Python，默认以「极简模式」运行）
.EXAMPLE
  # 全量安装（默认）
  irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1 | iex

  # 非聊天极简版安装
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -Edition lite
#>

param(
  [ValidateSet("full", "lite")]
  [string]$Edition = "full"
)

$ErrorActionPreference = "Stop"

$RepoUrl = if ($env:AGY_PET_REPO_URL) { $env:AGY_PET_REPO_URL } else { "https://github.com/pengzuhao/agy-pet.git" }
$InstallDir = if ($env:AGY_PET_DIR) { $env:AGY_PET_DIR } else { Join-Path $env:USERPROFILE ".agy-pet" }

function Write-Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "  [OK] $msg" -ForegroundColor Green }

Write-Host "=============================================" -ForegroundColor Magenta
Write-Host "  AGY-Pet Windows 跨平台 & 多 Agent 一键安装 ($Edition)" -ForegroundColor Magenta
Write-Host "=============================================" -ForegroundColor Magenta

# 1. Toolchain checks
Write-Step "检查运行环境"
foreach ($cmd in @("git", "go", "node", "npm")) {
  if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
    throw "未找到 $cmd，请先使用 winget 安装（例如：winget install Git.Git GoLang.Go OpenJS.NodeJS.LTS）"
  }
}
$UvCmd = Get-Command uv -ErrorAction SilentlyContinue
$PyCmd = Get-Command python -ErrorAction SilentlyContinue
if ($Edition -eq "full" -and -not $UvCmd -and -not $PyCmd) {
  throw "全量版需要 uv 或 Python 3.12（winget install astral-sh.uv）；如不需要语音功能可加 -Edition lite 安装非聊天极简版"
}
Write-Ok "运行环境检查通过"

# 2. Clone or update repository
Write-Step "拉取/更新 AGY-Pet 仓库到 $InstallDir"
if (Test-Path (Join-Path $InstallDir ".git")) {
  Push-Location $InstallDir
  git pull --ff-only
  Pop-Location
} else {
  if ($Edition -eq "lite") {
    Write-Host "  以非聊天极简模式稀疏克隆（跳过 voice-engine、模型与声音素材）..." -ForegroundColor Gray
    git clone --depth 1 --filter=blob:none --no-checkout $RepoUrl $InstallDir
    Push-Location $InstallDir
    git sparse-checkout init --no-cone
    git sparse-checkout set "/*" "!/voice-engine/"
    git checkout
    Pop-Location
  } else {
    git clone --depth 1 $RepoUrl $InstallDir
  }
}
Write-Ok "源码已同步"

# 3. Build Go daemon (agy-petd.exe)
Write-Step "编译跨平台后台引擎 daemon/bin/agy-petd.exe"
Push-Location (Join-Path $InstallDir "daemon")
New-Item -ItemType Directory -Force -Path "bin" | Out-Null
go build -o "bin\agy-petd.exe" .\cmd\agy-petd
Pop-Location
$DaemonBin = Join-Path $InstallDir "daemon\bin\agy-petd.exe"
Write-Ok "已生成 $DaemonBin"

# 4. Install Electron Windows client dependencies
Write-Step "安装 Windows 桌宠客户端依赖（windows-app）"
Push-Location (Join-Path $InstallDir "windows-app")
npm install --no-audit --no-fund
Pop-Location
Write-Ok "windows-app 依赖安装完成"

# 5. Setup local neural voice-engine (full edition only)
if ($Edition -eq "full") {
  Write-Step "初始化本地语音引擎并下载 Kokoro v1.1-zh int8 模型 (~147MB)"
  $VoiceDir = Join-Path $InstallDir "voice-engine"
  $VenvPy = Join-Path $VoiceDir ".venv\Scripts\python.exe"
  $ModelsDir = Join-Path $VoiceDir "models"
  $KokoroName = "kokoro-int8-multi-lang-v1_1"
  $KokoroDir = Join-Path $ModelsDir $KokoroName

  if (-not (Test-Path $VenvPy)) {
    if ($UvCmd) {
      & uv venv --python 3.12 (Join-Path $VoiceDir ".venv")
      & uv pip install --python $VenvPy -r (Join-Path $VoiceDir "pyproject.toml")
    } else {
      & python -m venv (Join-Path $VoiceDir ".venv")
      & $VenvPy -m pip install --quiet fastapi uvicorn numpy soundfile scipy sherpa-onnx
    }
  }

  New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null
  if (-not (Test-Path (Join-Path $KokoroDir "model.int8.onnx"))) {
    $Archive = Join-Path $ModelsDir "$KokoroName.tar.bz2"
    $ModelUrl = "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/$KokoroName.tar.bz2"
    Invoke-WebRequest -Uri $ModelUrl -OutFile $Archive -UseBasicParsing
    & tar -xjf $Archive -C $ModelsDir
    Remove-Item $Archive -Force -ErrorAction SilentlyContinue
  }
  Write-Ok "本地神经网络语音模型已就绪"
} else {
  Write-Ok "非聊天极简版：已跳过 voice-engine、语音模型与声音素材（零语音进程占用）"
}

# 6. Auto-detect installed AI Agents
Write-Step "扫描本机已安装的 AI Agent（AGY / Claude / Codex / Cursor / WorkBuddy / DSH）"
& $DaemonBin agents

Write-Host "`n可随时一键接入已检测到的 AI Agent，例如：" -ForegroundColor Yellow
Write-Host "  $DaemonBin install-agent --agent claude --agent cursor --agent codex --agent agy --agent workbuddy --agent dsh" -ForegroundColor White
Write-Host "也可以在桌宠右键 ->「🤖 AI Agent 接入管理」里点按钮一键接入/卸载。" -ForegroundColor Gray

# 7. Launch
$TargetMode = if ($Edition -eq "lite") { "minimal" } else { "super" }
Write-Step "启动 AGY-Pet 桌面伴侣（运行模式：$TargetMode）"
& (Join-Path $InstallDir "scripts\start.ps1") -Mode $TargetMode
Write-Ok "安装与启动完成！可在系统托盘右键或设置中心随时切换「超级模式 / 极简模式」。"
