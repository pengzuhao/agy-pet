<#
.SYNOPSIS
  AGY-Pet Windows 一键安装脚本（原生 C# .NET 8 WPF + WebView2，零 Node.js / 零 Electron / 零运行环境预装）
.PARAMETER Edition
  lite（默认：免装 Python/uv/Node.js，即装即用，支持展示、互动、切换角色、多 Agent 联动、气泡与审批）
  full（全量模式：安装后自动触发本地语音引擎按需部署并以「超级模式」启动）
.PARAMETER FromSource
  从 GitHub 源码本地编译（仅需 Git + Go + .NET 8 SDK，无需 Node.js）
.PARAMETER Version
  指定 GitHub Release 版本（默认 latest，例如 v0.2.0）
.PARAMETER InstallDir
  自定义安装目录（预编译版默认 %LOCALAPPDATA%\AgyPet；源码编译默认 %USERPROFILE%\.agy-pet）
.PARAMETER NoShortcut
  跳过创建开始菜单与桌面快捷方式
.PARAMETER NoLaunch
  安装完成后不自动启动
.EXAMPLE
  # 默认一键下载预编译原生客户端（零依赖，无需 Go / Node / Python / .NET）
  irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1 | iex

  # 安装全量版（启用超级模式并自动拉起本地语音引擎配置）
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -Edition full

  # 从源码编译安装（Go + .NET 8 SDK）
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.ps1))) -FromSource
#>

param(
  [ValidateSet("lite", "full")]
  [string]$Edition = "lite",
  [switch]$FromSource,
  [string]$Version = "latest",
  [string]$InstallDir = "",
  [switch]$NoShortcut,
  [switch]$NoLaunch
)

$ErrorActionPreference = "Stop"

$RepoOwner = if ($env:AGY_PET_REPO_OWNER) { $env:AGY_PET_REPO_OWNER } else { "pengzuhao" }
$RepoName  = if ($env:AGY_PET_REPO_NAME)  { $env:AGY_PET_REPO_NAME }  else { "agy-pet" }
$RepoUrl   = if ($env:AGY_PET_REPO_URL)   { $env:AGY_PET_REPO_URL }   else { "https://github.com/$RepoOwner/$RepoName.git" }

function Write-Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "  [OK] $msg" -ForegroundColor Green }
function Write-Warn($msg) { Write-Host "  [WARN] $msg" -ForegroundColor Yellow }

function New-AppShortcut($lnkPath, $targetExe, $workingDir, $args) {
  try {
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($lnkPath)
    $sc.TargetPath = $targetExe
    $sc.WorkingDirectory = $workingDir
    if ($args) { $sc.Arguments = $args }
    $sc.Description = "AGY-Pet 桌面伴侣"
    $sc.Save()
    return $true
  } catch {
    return $false
  }
}

function Create-Shortcuts($appExe, $workDir, $targetMode) {
  if ($NoShortcut) { return }
  Write-Step "创建开始菜单与桌面快捷方式"
  $launchArgs = if ($targetMode) { "--mode $targetMode" } else { "" }

  $startMenuDir = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"
  if (Test-Path $startMenuDir) {
    $smLnk = Join-Path $startMenuDir "AGY-Pet.lnk"
    if (New-AppShortcut $smLnk $appExe $workDir $launchArgs) {
      Write-Ok "已创建开始菜单快捷方式：$smLnk"
    }
  }

  $desktopDir = [Environment]::GetFolderPath("Desktop")
  if ($desktopDir -and (Test-Path $desktopDir)) {
    $dtLnk = Join-Path $desktopDir "AGY-Pet.lnk"
    if (New-AppShortcut $dtLnk $appExe $workDir $launchArgs) {
      Write-Ok "已创建桌面快捷方式：$dtLnk"
    }
  }
}

function Stop-RunningAgyPet {
  foreach ($procName in @("AgyPet", "agy-petd")) {
    Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  }
  Start-Sleep -Milliseconds 300
}

Write-Host "======================================================" -ForegroundColor Magenta
Write-Host "  AGY-Pet Windows 原生桌宠一键安装 ($Edition)" -ForegroundColor Magenta
Write-Host "======================================================" -ForegroundColor Magenta

$TargetMode = if ($Edition -eq "full") { "super" } else { "minimal" }
$Arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "win-arm64" } else { "win-x64" }

if ($FromSource) {
  # --- Source Build Path (Go + .NET 8 SDK; ZERO Node.js / ZERO Electron) ---
  $SrcDir = if ($InstallDir) { $InstallDir } elseif ($env:AGY_PET_DIR) { $env:AGY_PET_DIR } else { Join-Path $env:USERPROFILE ".agy-pet" }

  Write-Step "检查源码编译环境（Git + Go + .NET 8 SDK，无需 Node.js）"
  foreach ($cmd in @("git", "go", "dotnet")) {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
      throw "未找到 $cmd，请先安装（例如：winget install Git.Git GoLang.Go Microsoft.DotNet.SDK.8）"
    }
  }
  Write-Ok "编译环境检查通过"

  Write-Step "拉取/更新 AGY-Pet 源码到 $SrcDir"
  if (Test-Path (Join-Path $SrcDir ".git")) {
    Push-Location $SrcDir
    git pull --ff-only
    Pop-Location
  } else {
    git clone --depth 1 $RepoUrl $SrcDir
  }
  Write-Ok "源码已同步"

  Stop-RunningAgyPet

  Write-Step "构建原生 Windows 客户端与后台引擎"
  & (Join-Path $SrcDir "scripts\build-windows.ps1") -Runtime $Arch -SkipZip

  $BundleDir = Join-Path $SrcDir "dist\AgyPet-$Arch"
  $AppExe = Join-Path $BundleDir "AgyPet.exe"
  $DaemonExe = Join-Path $BundleDir "bin\agy-petd.exe"

  Create-Shortcuts $AppExe $BundleDir $TargetMode

  if (Test-Path $DaemonExe) {
    Write-Step "扫描本机已安装的 AI Agent"
    & $DaemonExe agents
  }

  if (-not $NoLaunch) {
    Write-Step "启动 AGY-Pet（运行模式：$TargetMode）"
    & (Join-Path $SrcDir "scripts\start.ps1") -Mode $TargetMode
  }
} else {
  # --- Prebuilt Release Path (ZERO Node.js, ZERO Python, ZERO Go, ZERO .NET SDK required) ---
  $TargetDir = if ($InstallDir) { $InstallDir } elseif ($env:AGY_PET_DIR) { $env:AGY_PET_DIR } else { Join-Path $env:LOCALAPPDATA "AgyPet" }

  Write-Step "查询 GitHub Release 预编译安装包（$Version / $Arch）"
  $ApiUrl = if ($Version -eq "latest") {
    "https://api.github.com/repos/$RepoOwner/$RepoName/releases/latest"
  } else {
    $Tag = if ($Version.StartsWith("v")) { $Version } else { "v$Version" }
    "https://api.github.com/repos/$RepoOwner/$RepoName/releases/tags/$Tag"
  }

  $Headers = @{ "User-Agent" = "AGY-Pet-Installer"; "Accept" = "application/vnd.github+json" }
  $Release = $null
  try {
    $Release = Invoke-RestMethod -Uri $ApiUrl -Headers $Headers -TimeoutSec 20
  } catch {
    throw "无法获取 GitHub Release 信息（$ApiUrl）：$($_.Exception.Message)。如需本地源码编译请追加 -FromSource 参数。"
  }

  $Asset = $Release.assets | Where-Object { $_.name -like "AgyPet-*-$Arch.zip" } | Select-Object -First 1
  if (-not $Asset -and $Arch -ne "win-x64") {
    $Asset = $Release.assets | Where-Object { $_.name -like "AgyPet-*-win-x64.zip" } | Select-Object -First 1
  }
  if (-not $Asset) {
    throw "Release $($Release.tag_name) 中未找到 Windows 预编译包（AgyPet-*-win-x64.zip）。如需本地编译请运行：.\install.ps1 -FromSource"
  }

  $TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("agy-pet-install-" + [Guid]::NewGuid().ToString("N"))
  $ZipFile = Join-Path $TempRoot $Asset.name
  $ExtractDir = Join-Path $TempRoot "extract"
  New-Item -ItemType Directory -Force -Path $TempRoot, $ExtractDir | Out-Null

  try {
    Write-Step "下载 $($Asset.name)（$([Math]::Round($Asset.size / 1MB, 1)) MB）"
    Invoke-WebRequest -Uri $Asset.browser_download_url -OutFile $ZipFile -UseBasicParsing
    Write-Ok "下载完成"

    Write-Step "解压安装到 $TargetDir"
    Expand-Archive -Path $ZipFile -DestinationPath $ExtractDir -Force

    $InnerDir = Get-ChildItem -Path $ExtractDir -Directory | Where-Object { Test-Path (Join-Path $_.FullName "AgyPet.exe") } | Select-Object -First 1
    $PayloadRoot = if ($InnerDir) { $InnerDir.FullName } else { $ExtractDir }
    if (-not (Test-Path (Join-Path $PayloadRoot "AgyPet.exe"))) {
      throw "压缩包结构异常：未找到 AgyPet.exe"
    }

    Stop-RunningAgyPet

    if (Test-Path $TargetDir) {
      Remove-Item -Recurse -Force $TargetDir
    }
    New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null
    Copy-Item -Path (Join-Path $PayloadRoot "*") -Destination $TargetDir -Recurse -Force
    Write-Ok "已安装到 $TargetDir"
  } finally {
    Remove-Item -Recurse -Force $TempRoot -ErrorAction SilentlyContinue
  }

  $AppExe = Join-Path $TargetDir "AgyPet.exe"
  $DaemonExe = Join-Path $TargetDir "bin\agy-petd.exe"

  Create-Shortcuts $AppExe $TargetDir $TargetMode

  if (Test-Path $DaemonExe) {
    Write-Step "扫描本机已安装的 AI Agent（AGY / Claude / Codex / Cursor / WorkBuddy / DSH）"
    & $DaemonExe agents
  }

  if (-not $NoLaunch) {
    Write-Step "启动 AGY-Pet 桌面伴侣（运行模式：$TargetMode）"
    Start-Process -FilePath $AppExe -ArgumentList @("--mode", $TargetMode) -WorkingDirectory $TargetDir

    if ($Edition -eq "full") {
      Write-Step "已选择 full 全量版：正在等待后台引擎就绪并触发本地语音引擎部署"
      for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 400
        try {
          $h = Invoke-RestMethod -Uri "http://127.0.0.1:17388/api/health" -TimeoutSec 2
          if ($h.ok) {
            try {
              Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:17388/api/voice/setup" -ContentType "application/json" -Body "{}" -TimeoutSec 5 | Out-Null
              Write-Ok "已触发本地语音引擎后台一键部署（可在托盘菜单查看进度）"
            } catch {
              Write-Warn "暂未触发自动语音部署，可在系统托盘右键 ->「语音引擎」随时一键安装"
            }
            break
          }
        } catch {}
      }
    }
  }
}

Write-Host "`n[OK] 安装完成！双击桌面「AGY-Pet」图标或在系统托盘右键即可切换角色、接入 AI Agent 或切换「超级模式 / 极简模式」。" -ForegroundColor Green
