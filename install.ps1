<#
.SYNOPSIS
  AGY-Pet Windows 一键安装脚本（支持 Windows 10 / 11 x64 & ARM64）
.PARAMETER VoiceMode
  auto（默认：检测 uv/Python 时自动配置 Kokoro v1.1-zh int8 ~147MB，失败自动回退到内置 Windows SAPI）
  none（跳过 Python/模型下载，直接使用 agy-petd.exe 内置 Windows SAPI 零下载发声）
.EXAMPLE
  irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1 | iex
#>

param(
  [ValidateSet("auto", "none")]
  [string]$VoiceMode = "auto"
)

$ErrorActionPreference = "Stop"

$RepoUrl = if ($env:AGY_PET_REPO_URL) { $env:AGY_PET_REPO_URL } else { "https://github.com/pengzuhao/agy-pet.git" }
$InstallDir = if ($env:AGY_PET_DIR) { $env:AGY_PET_DIR } else { Join-Path $env:USERPROFILE ".agy-pet" }

function Write-Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "  [OK] $msg" -ForegroundColor Green }
function Write-Warn($msg) { Write-Host "  [WARN] $msg" -ForegroundColor Yellow }

Write-Host "=============================================" -ForegroundColor Magenta
Write-Host "  AGY-Pet Windows 跨平台 & 多 Agent 一键安装" -ForegroundColor Magenta
Write-Host "=============================================" -ForegroundColor Magenta

# 1. Toolchain checks
Write-Step "检查运行环境（Git / Go / Node.js）"
foreach ($cmd in @("git", "go", "node", "npm")) {
  if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
    throw "未找到 $cmd，请先使用 winget 安装（例如：winget install Git.Git GoLang.Go OpenJS.NodeJS.LTS）"
  }
}
Write-Ok "Git / Go / Node.js 均已就绪"

# 2. Clone or update repository
Write-Step "拉取/更新 AGY-Pet 仓库到 $InstallDir"
if (Test-Path (Join-Path $InstallDir ".git")) {
  Push-Location $InstallDir
  git pull --ff-only
  Pop-Location
} else {
  git clone --depth 1 $RepoUrl $InstallDir
}
Write-Ok "源码已同步"

# 3. Build Go daemon (agy-petd.exe)
Write-Step "编译跨平台后台引擎 daemon/bin/agy-petd.exe"
Push-Location (Join-Path $InstallDir "daemon")
New-Item -ItemType Directory -Force -Path "bin" | Out-Null
go build -o "bin\agy-petd.exe" .\cmd\agy-petd
Pop-Location
$DaemonBin = Join-Path $InstallDir "daemon\bin\agy-petd.exe"
Write-Ok "已生成 $DaemonBin（已内建 Windows 原生 SAPI 零依赖语音兜底）"

# 4. Install Electron Windows client dependencies
Write-Step "安装 Windows 桌宠客户端依赖（windows-app）"
Push-Location (Join-Path $InstallDir "windows-app")
npm install --no-audit --no-fund
Pop-Location
Write-Ok "windows-app 依赖安装完成"

# 5. Optional high-quality local neural voice engine (Kokoro v1.1-zh int8 ~147MB) with mirror fallback
Write-Step "配置本地语音引擎（VoiceMode=$VoiceMode）"
if ($VoiceMode -eq "auto") {
  $VoiceDir = Join-Path $InstallDir "voice-engine"
  $VenvPy = Join-Path $VoiceDir ".venv\Scripts\python.exe"
  $ModelsDir = Join-Path $VoiceDir "models"
  $KokoroName = "kokoro-int8-multi-lang-v1_1"
  $KokoroDir = Join-Path $ModelsDir $KokoroName

  $UvCmd = Get-Command uv -ErrorAction SilentlyContinue
  $PyCmd = Get-Command python -ErrorAction SilentlyContinue

  if ($UvCmd -or $PyCmd) {
    try {
      if (-not (Test-Path $VenvPy)) {
        if ($UvCmd) {
          Write-Host "  正在使用 uv 创建 voice-engine/.venv..." -ForegroundColor Gray
          & uv venv --python 3.12 (Join-Path $VoiceDir ".venv")
          & uv pip install --python $VenvPy -r (Join-Path $VoiceDir "pyproject.toml")
        } else {
          Write-Host "  正在使用 python 创建 voice-engine/.venv..." -ForegroundColor Gray
          & python -m venv (Join-Path $VoiceDir ".venv")
          & $VenvPy -m pip install --quiet fastapi uvicorn numpy soundfile scipy sherpa-onnx
        }
      }
      New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null
      if (-not (Test-Path (Join-Path $KokoroDir "model.int8.onnx"))) {
        $Archive = Join-Path $ModelsDir "$KokoroName.tar.bz2"
        $PrimaryUrl = "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/$KokoroName.tar.bz2"
        $MirrorUrl = "https://gh-proxy.com/$PrimaryUrl"
        Write-Host "  正在下载本地中文拟人模型 Kokoro v1.1-zh int8 (~147MB)..." -ForegroundColor Gray
        try {
          Invoke-WebRequest -Uri $PrimaryUrl -OutFile $Archive -UseBasicParsing -TimeoutSec 60
        } catch {
          Write-Warn "GitHub 直连较慢或失败，自动切换镜像下载..."
          Invoke-WebRequest -Uri $MirrorUrl -OutFile $Archive -UseBasicParsing -TimeoutSec 120
        }
        & tar -xjf $Archive -C $ModelsDir
        Remove-Item $Archive -Force -ErrorAction SilentlyContinue
      }
      Write-Ok "本地 Kokoro 神经网络语音引擎已就绪"
    } catch {
      Write-Warn "Kokoro 初始化跳过（$($_.Exception.Message)），将自动使用 agy-petd.exe 内置 Windows SAPI 语音开箱发声"
    }
  } else {
    Write-Ok "未检测到 uv/Python，已自动启用 agy-petd.exe 内置 Windows SAPI（零下载开箱发声）"
  }
} else {
  Write-Ok "已选择零下载模式，使用 agy-petd.exe 内置 Windows SAPI 开箱发声"
}

# 6. Auto-detect installed AI Agents and offer 1-click hook/MCP wiring
Write-Step "扫描本机已安装的 AI Agent（AGY / Claude / Codex / Cursor / WorkBuddy / DSH）"
& $DaemonBin agents

Write-Host "`n可随时一键接入已检测到的 AI Agent，例如：" -ForegroundColor Yellow
Write-Host "  $DaemonBin install-agent --agent claude --agent cursor --agent codex --agent agy --agent workbuddy --agent dsh" -ForegroundColor White
Write-Host "也可以在桌宠右键 ->「🤖 AI Agent 接入管理」里点按钮一键接入/卸载。" -ForegroundColor Gray

# 7. Launch
Write-Step "启动 AGY-Pet 桌面伴侣"
& (Join-Path $InstallDir "scripts\start.ps1")
Write-Ok "安装与启动完成！可在系统托盘右键或悬停桌宠底部栏打开设置中心。"
