<#
.SYNOPSIS
  启动 AGY-Pet Windows 后台引擎（agy-petd.exe）与桌面伴侣客户端（windows-app）
.PARAMETER Mode
  可选覆盖启动运行模式：super（全功能）或 minimal（极简模式，关闭语音与语音引擎省资源）
#>

param(
  [ValidateSet("", "super", "minimal")]
  [string]$Mode = ""
)

$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $PSScriptRoot
$RuntimeDir = Join-Path $RootDir ".runtime"
New-Item -ItemType Directory -Force -Path $RuntimeDir | Out-Null

$DaemonExe = Join-Path $RootDir "daemon\bin\agy-petd.exe"
if (-not (Test-Path $DaemonExe)) {
  Write-Host "==> 正在编译 agy-petd.exe..." -ForegroundColor Cyan
  Push-Location (Join-Path $RootDir "daemon")
  New-Item -ItemType Directory -Force -Path "bin" | Out-Null
  go build -o "bin\agy-petd.exe" .\cmd\agy-petd
  Pop-Location
}

# Start daemon if port 17388 is not already healthy
$Healthy = $false
try {
  $resp = Invoke-RestMethod -Uri "http://127.0.0.1:17388/api/health" -TimeoutSec 2
  if ($resp.ok) { $Healthy = $true }
} catch {}

if (-not $Healthy) {
  Write-Host "==> 启动 agy-petd.exe..." -ForegroundColor Cyan
  $DaemonArgs = @("--repo-root", $RootDir)
  if ($Mode) { $DaemonArgs += @("--mode", $Mode) }
  $DaemonLog = Join-Path $RuntimeDir "daemon.log"
  $proc = Start-Process -FilePath $DaemonExe `
    -ArgumentList $DaemonArgs `
    -WorkingDirectory $RootDir `
    -WindowStyle Hidden `
    -RedirectStandardOutput $DaemonLog `
    -RedirectStandardError (Join-Path $RuntimeDir "daemon.err.log") `
    -PassThru
  Set-Content -Path (Join-Path $RuntimeDir "daemon.pid") -Value $proc.Id
  Start-Sleep -Milliseconds 600
} elseif ($Mode) {
  try {
    Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:17388/api/config" `
      -ContentType "application/json" `
      -Body (@{ runtimeMode = $Mode } | ConvertTo-Json) `
      -TimeoutSec 2 | Out-Null
  } catch {}
}

if ($env:ANTIGRAVITY_LS_ADDRESS -and $env:ANTIGRAVITY_CSRF_TOKEN) {
  try {
    & $DaemonExe connect-ls | Out-Null
  } catch {}
}

Write-Host "==> 启动 AGY-Pet Windows 桌面伴侣..." -ForegroundColor Cyan
$WinAppDir = Join-Path $RootDir "windows-app"
if (-not (Test-Path (Join-Path $WinAppDir "node_modules"))) {
  Push-Location $WinAppDir
  npm install --no-audit --no-fund
  Pop-Location
}

$ElectronCmd = Join-Path $WinAppDir "node_modules\.bin\electron.cmd"
$appProc = Start-Process -FilePath $ElectronCmd `
  -ArgumentList @(".") `
  -WorkingDirectory $WinAppDir `
  -WindowStyle Hidden `
  -PassThru
Set-Content -Path (Join-Path $RuntimeDir "app.pid") -Value $appProc.Id

Write-Host "[OK] AGY-Pet 已在桌面启动（PID: $($appProc.Id)）。" -ForegroundColor Green
