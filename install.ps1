<#
.SYNOPSIS
  AGY-Pet Windows 一键安装脚本（支持 Windows 10 / 11 x64 & ARM64）
.EXAMPLE
  irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1 | iex
#>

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
Write-Ok "已生成 $DaemonBin"

# 4. Install Electron Windows client dependencies
Write-Step "安装 Windows 桌宠客户端依赖（windows-app）"
Push-Location (Join-Path $InstallDir "windows-app")
npm install --no-audit --no-fund
Pop-Location
Write-Ok "windows-app 依赖安装完成"

# 5. Optional Python voice-engine setup (Windows SAPI works out of the box with 0 downloads!)
Write-Step "检查语音引擎（Windows 原生 SAPI 零下载可用）"
if (Get-Command uv -ErrorAction SilentlyContinue) {
  Write-Host "  检测到 uv，如需启用本地高情感 TTS，可运行：cd $InstallDir\voice-engine && uv venv && uv pip install fastapi uvicorn numpy soundfile"
} else {
  Write-Ok "已启用 Windows 原生 SAPI 语音保底（零模型下载）"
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
