<#
.SYNOPSIS
  安全停止 AGY-Pet 原生 Windows 客户端（AgyPet.exe）与后台引擎（agy-petd.exe）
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

Stop-TrackedProcess (Join-Path $RuntimeDir "app.pid") "^AgyPet$|^agy-pet$"
Stop-TrackedProcess (Join-Path $RuntimeDir "daemon.pid") "^agy-petd$"

foreach ($procName in @("AgyPet", "agy-petd")) {
  Get-Process -Name $procName -ErrorAction SilentlyContinue | ForEach-Object {
    Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
    Write-Host "  已停止 $($_.ProcessName) (PID $($_.Id))" -ForegroundColor Yellow
  }
}

Write-Host "[OK] AGY-Pet 已停止。" -ForegroundColor Green
