<#
.SYNOPSIS
  安全停止 AGY-Pet Windows 客户端与后台引擎（校验进程名，绝不误杀其他进程）
#>

$RootDir = Split-Path -Parent $PSScriptRoot
$RuntimeDir = Join-Path $RootDir ".runtime"

function Stop-TrackedProcess($pidFile, $expectedPattern) {
  if (-not (Test-Path $pidFile)) { return }
  $rawPid = (Get-Content $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1).Trim()
  if ($rawPid -match '^\d+$') {
    $p = Get-Process -Id ([int]$rawPid) -ErrorAction SilentlyContinue
    if ($p -and ($p.ProcessName -match $expectedPattern)) {
      Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
      Write-Host "  已停止 $($p.ProcessName) (PID $($p.Id))" -ForegroundColor Yellow
    }
  }
  Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
}

Stop-TrackedProcess (Join-Path $RuntimeDir "app.pid") "electron|agy-pet"
Stop-TrackedProcess (Join-Path $RuntimeDir "daemon.pid") "agy-petd"
Get-Process -Name "agy-petd" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

Write-Host "[OK] AGY-Pet 已停止。" -ForegroundColor Green
