<#
.SYNOPSIS
  启动 AGY-Pet 原生 Windows 后台引擎（agy-petd.exe）与 WPF 桌面伴侣（AgyPet.exe）
.PARAMETER Mode
  可选覆盖启动运行模式：super（全功能含语音）或 minimal（极简省资源模式）
#>

param(
  [ValidateSet("", "super", "minimal")]
  [string]$Mode = ""
)

$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $PSScriptRoot
$RuntimeDir = Join-Path $RootDir ".runtime"
New-Item -ItemType Directory -Force -Path $RuntimeDir | Out-Null

# 1. Locate agy-petd.exe (installed bundle layout or dev repo layout)
$DaemonExe = @(
  (Join-Path $RootDir "bin\agy-petd.exe"),
  (Join-Path $RootDir "daemon\bin\agy-petd.exe")
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $DaemonExe -and (Test-Path (Join-Path $RootDir "daemon\cmd\agy-petd"))) {
  Write-Host "==> 正在编译 agy-petd.exe..." -ForegroundColor Cyan
  Push-Location (Join-Path $RootDir "daemon")
  New-Item -ItemType Directory -Force -Path "bin" | Out-Null
  & go build -o "bin\agy-petd.exe" .\cmd\agy-petd
  if ($LASTEXITCODE -ne 0) { throw "go build agy-petd.exe 失败" }
  Pop-Location
  $DaemonExe = Join-Path $RootDir "daemon\bin\agy-petd.exe"
}

$RepoRootArg = if (Test-Path (Join-Path $RootDir "resources\packs")) {
  Join-Path $RootDir "resources"
} else {
  $RootDir
}

function Get-AgyPetAuthToken {
  $candidates = @()
  if ($env:AGY_PET_AUTH_TOKEN_PATH) { $candidates += $env:AGY_PET_AUTH_TOKEN_PATH }
  if ($env:AGY_PET_DATA_DIR)        { $candidates += (Join-Path $env:AGY_PET_DATA_DIR "auth.token") }
  if ($env:APPDATA)                 { $candidates += (Join-Path $env:APPDATA "agy-pet\auth.token") }
  if ($HOME)                        { $candidates += (Join-Path $HOME ".config\agy-pet\auth.token") }
  foreach ($p in $candidates) {
    if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) {
      try {
        $tok = (Get-Content -LiteralPath $p -Raw -Encoding UTF8).Trim()
        if ($tok) { return $tok }
      } catch {}
    }
  }
  return $null
}

# 2. Start daemon if port 17388 is not already healthy
$Healthy = $false
try {
  $resp = Invoke-RestMethod -Uri "http://127.0.0.1:17388/api/health" -TimeoutSec 2
  if ($resp.ok) { $Healthy = $true }
} catch {}

if (-not $Healthy -and $DaemonExe) {
  Write-Host "==> 启动 agy-petd.exe..." -ForegroundColor Cyan
  $DaemonArgs = @("--repo-root", $RepoRootArg)
  if ($Mode) { $DaemonArgs += @("--mode", $Mode) }
  $DaemonLog = Join-Path $RuntimeDir "daemon.log"
  $DaemonErrLog = Join-Path $RuntimeDir "daemon.err.log"
  $proc = Start-Process -FilePath $DaemonExe `
    -ArgumentList $DaemonArgs `
    -WorkingDirectory $RootDir `
    -WindowStyle Hidden `
    -RedirectStandardOutput $DaemonLog `
    -RedirectStandardError $DaemonErrLog `
    -PassThru
  Set-Content -Path (Join-Path $RuntimeDir "daemon.pid") -Value $proc.Id

  for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Milliseconds 250
    try {
      $check = Invoke-RestMethod -Uri "http://127.0.0.1:17388/api/health" -TimeoutSec 1
      if ($check.ok) { break }
    } catch {}
  }
} elseif ($Healthy -and $Mode) {
  try {
    $authHeaders = @{}
    $authToken = Get-AgyPetAuthToken
    if ($authToken) { $authHeaders["Authorization"] = "Bearer $authToken" }
    Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:17388/api/config" `
      -Headers $authHeaders `
      -ContentType "application/json" `
      -Body (@{ runtimeMode = $Mode } | ConvertTo-Json) `
      -TimeoutSec 2 | Out-Null
  } catch {}
}

if ($env:ANTIGRAVITY_LS_ADDRESS -and $env:ANTIGRAVITY_CSRF_TOKEN) {
  $lsSynced = $false
  if ($DaemonExe) {
    try {
      & $DaemonExe connect-ls | Out-Null
      if ($LASTEXITCODE -eq 0) { $lsSynced = $true }
    } catch {}
  }
  if (-not $lsSynced) {
    try {
      $syncHeaders = @{
        "X-AGY-LS-Address" = $env:ANTIGRAVITY_LS_ADDRESS
        "X-AGY-CSRF-Token" = $env:ANTIGRAVITY_CSRF_TOKEN
      }
      if ($env:ANTIGRAVITY_PROJECT_ID) {
        $syncHeaders["X-AGY-Project-Id"] = $env:ANTIGRAVITY_PROJECT_ID
      }
      $authToken = Get-AgyPetAuthToken
      if ($authToken) {
        $syncHeaders["Authorization"] = "Bearer $authToken"
      }
      Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:17388/api/ls/connect" `
        -Headers $syncHeaders `
        -TimeoutSec 2 | Out-Null
    } catch {}
  }
}

# 3. Locate native WPF AgyPet.exe (bundle layout -> dist -> dotnet build output)
$AppExe = @(
  (Join-Path $RootDir "AgyPet.exe"),
  (Join-Path $RootDir "dist\AgyPet-win-x64\AgyPet.exe"),
  (Join-Path $RootDir "dist\AgyPet-win-arm64\AgyPet.exe"),
  (Join-Path $RootDir "windows-app\bin\Release\net8.0-windows\win-x64\publish\AgyPet.exe"),
  (Join-Path $RootDir "windows-app\bin\Release\net8.0-windows\AgyPet.exe"),
  (Join-Path $RootDir "windows-app\bin\Debug\net8.0-windows\AgyPet.exe")
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $AppExe) {
  $Csproj = Join-Path $RootDir "windows-app\AgyPet.Windows.csproj"
  if ((Test-Path $Csproj) -and (Get-Command dotnet -ErrorAction SilentlyContinue)) {
    Write-Host "==> 正在编译原生 WPF 客户端 AgyPet.exe..." -ForegroundColor Cyan
    & dotnet build $Csproj -c Release
    if ($LASTEXITCODE -ne 0) { throw "dotnet build AgyPet.Windows.csproj 失败" }
    $AppExe = Join-Path $RootDir "windows-app\bin\Release\net8.0-windows\AgyPet.exe"
  }
}

if (-not $AppExe -or -not (Test-Path $AppExe)) {
  throw "未找到 AgyPet.exe，请先运行 .\scripts\build-windows.ps1 或安装预编译版。"
}

Write-Host "==> 启动 AGY-Pet 原生 Windows 桌面伴侣..." -ForegroundColor Cyan
$AppArgs = if ($Mode) { @("--mode", $Mode) } else { @() }
$AppWorkDir = Split-Path -Parent $AppExe
$appProc = Start-Process -FilePath $AppExe `
  -ArgumentList $AppArgs `
  -WorkingDirectory $AppWorkDir `
  -PassThru
Set-Content -Path (Join-Path $RuntimeDir "app.pid") -Value $appProc.Id

Write-Host "[OK] AGY-Pet 已在桌面启动（PID: $($appProc.Id)）。" -ForegroundColor Green
