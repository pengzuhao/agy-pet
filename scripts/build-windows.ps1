<#
.SYNOPSIS
  构建 AGY-Pet 原生 Windows 自包含安装包（C# .NET 8 WPF + WebView2 + Go agy-petd.exe，零 Node.js / 零 Electron）
.PARAMETER Version
  发布版本号（例如 0.2.0 或 v0.2.0），默认 0.2.0
.PARAMETER Runtime
  .NET RID 目标架构：win-x64（默认）或 win-arm64
.PARAMETER OutDir
  输出目录（默认 dist）
.PARAMETER SkipZip
  仅组装目录 dist/AgyPet-<Runtime>/，跳过 zip 压缩
.EXAMPLE
  .\scripts\build-windows.ps1 -Version 0.2.0
#>

param(
  [string]$Version = "0.2.0",
  [ValidateSet("win-x64", "win-arm64")]
  [string]$Runtime = "win-x64",
  [string]$OutDir = "dist",
  [switch]$SkipZip
)

$ErrorActionPreference = "Stop"

$CleanVersion = $Version.Trim().TrimStart("v", "V")
if (-not $CleanVersion) { $CleanVersion = "0.2.0" }

$RepoRoot = Split-Path -Parent $PSScriptRoot
$OutRoot = if ([System.IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $RepoRoot $OutDir }
$BundleName = "AgyPet-$Runtime"
$BundleDir = Join-Path $OutRoot $BundleName
$ZipName = "AgyPet-v$CleanVersion-$Runtime.zip"
$ZipPath = Join-Path $OutRoot $ZipName

function Write-Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "  [OK] $msg" -ForegroundColor Green }

Write-Host "=========================================================" -ForegroundColor Magenta
Write-Host "  AGY-Pet Native Windows Builder (v$CleanVersion / $Runtime)" -ForegroundColor Magenta
Write-Host "=========================================================" -ForegroundColor Magenta

# 1. Toolchain checks (Go + .NET 8 SDK only — zero Node.js)
Write-Step "检查编译工具链（Go + .NET 8 SDK）"
foreach ($cmd in @("go", "dotnet")) {
  if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
    throw "未找到 $cmd，请先安装对应 SDK（Go 1.22+ 与 .NET 8 SDK）。"
  }
}
Write-Ok "工具链检查通过"

# 2. Clean staging directory
Write-Step "准备构建目录 $BundleDir"
New-Item -ItemType Directory -Force -Path $OutRoot | Out-Null
if (Test-Path $BundleDir) {
  Remove-Item -Recurse -Force $BundleDir
}
New-Item -ItemType Directory -Force -Path $BundleDir | Out-Null
$BinDir = Join-Path $BundleDir "bin"
$ResourcesDir = Join-Path $BundleDir "resources"
New-Item -ItemType Directory -Force -Path $BinDir, $ResourcesDir | Out-Null

# 3. Build Go daemon (agy-petd.exe)
Write-Step "编译 Go 后台引擎 bin\agy-petd.exe"
$GoArch = if ($Runtime -eq "win-arm64") { "arm64" } else { "amd64" }
$PrevGOOS = $env:GOOS
$PrevGOARCH = $env:GOARCH
$PrevCGO = $env:CGO_ENABLED
try {
  $env:GOOS = "windows"
  $env:GOARCH = $GoArch
  $env:CGO_ENABLED = "0"
  Push-Location (Join-Path $RepoRoot "daemon")
  & go build -trimpath -ldflags "-s -w" -o (Join-Path $BinDir "agy-petd.exe") .\cmd\agy-petd
  if ($LASTEXITCODE -ne 0) {
    throw "go build agy-petd.exe 失败（退出码 $LASTEXITCODE）"
  }
  Pop-Location
} finally {
  $env:GOOS = $PrevGOOS
  $env:GOARCH = $PrevGOARCH
  $env:CGO_ENABLED = $PrevCGO
}
$StandaloneDaemonOut = Join-Path $OutRoot "agy-petd-windows-$GoArch.exe"
Copy-Item -Path (Join-Path $BinDir "agy-petd.exe") -Destination $StandaloneDaemonOut -Force
Write-Ok "已生成 $(Join-Path $BinDir 'agy-petd.exe') 与 $StandaloneDaemonOut"

# 4. Publish self-contained .NET 8 WPF + WebView2 desktop app
Write-Step "发布自包含 C# .NET 8 WPF 应用（AgyPet.exe）"
$CsprojPath = Join-Path $RepoRoot "windows-app\AgyPet.Windows.csproj"
& dotnet publish $CsprojPath `
  -c Release `
  -r $Runtime `
  --self-contained true `
  -p:Version=$CleanVersion `
  -o $BundleDir
if ($LASTEXITCODE -ne 0) {
  throw "dotnet publish 失败（退出码 $LASTEXITCODE）"
}
if (-not (Test-Path (Join-Path $BundleDir "AgyPet.exe"))) {
  throw "未在输出目录找到 AgyPet.exe"
}
Write-Ok "AgyPet.exe 自包含发布完成"

# 5. Copy shared web resources (pet.html + settings.html)
Write-Step "打包共享前端资源 resources\web\"
$WebSrc = Join-Path $RepoRoot "app\Sources\AgyPetApp\Resources\web"
$WebDst = Join-Path $ResourcesDir "web"
if (-not (Test-Path (Join-Path $WebSrc "pet.html"))) {
  throw "未找到共享前端资源目录：$WebSrc"
}
Copy-Item -Path $WebSrc -Destination $WebDst -Recurse -Force
Write-Ok "已复制 resources\web\"

# 6. Copy built-in character pack (dafeiyu) + online catalog.json
Write-Step "打包内置默认角色 resources\packs\dafeiyu\ 与 catalog.json"
$PacksSrc = Join-Path $RepoRoot "packs"
$PacksDst = Join-Path $ResourcesDir "packs"
New-Item -ItemType Directory -Force -Path $PacksDst | Out-Null

$DafeiyuSrc = Join-Path $PacksSrc "dafeiyu"
if (-not (Test-Path $DafeiyuSrc)) {
  throw "未找到默认角色目录：$DafeiyuSrc"
}
Copy-Item -Path $DafeiyuSrc -Destination (Join-Path $PacksDst "dafeiyu") -Recurse -Force

$CatalogSrc = Join-Path $PacksSrc "catalog.json"
if (Test-Path $CatalogSrc) {
  Copy-Item -Path $CatalogSrc -Destination (Join-Path $PacksDst "catalog.json") -Force
}
Write-Ok "已复制 dafeiyu 与 catalog.json"

# 7. Copy lightweight voice-engine sources + public refs/ and cues/ (strictly exclude .venv/, models/, and non-public voices)
Write-Step "打包轻量语音引擎脚本与公开音色资源 resources\voice-engine\（排除 .venv、模型权重与私有音色）"
$VoiceSrc = Join-Path $RepoRoot "voice-engine"
$VoiceDst = Join-Path $ResourcesDir "voice-engine"
New-Item -ItemType Directory -Force -Path $VoiceDst | Out-Null

$AllowedVoiceFiles = @(
  "server.py",
  "speaker_gate.py",
  "stt.py",
  "turn_detect.py",
  "voices.json",
  "pyproject.toml",
  "uv.lock",
  "README.md",
  "build_voice_refs.py"
)
foreach ($f in $AllowedVoiceFiles) {
  $srcFile = Join-Path $VoiceSrc $f
  if (Test-Path $srcFile) {
    Copy-Item -Path $srcFile -Destination (Join-Path $VoiceDst $f) -Force
  }
}

# Build strict allowlist of public voice IDs from public voice-engine\voices.json (never reads voices.local.json)
$PublicVoiceIds = @()
$VoicesJsonPath = Join-Path $VoiceSrc "voices.json"
if (Test-Path $VoicesJsonPath) {
  $VoicesMeta = Get-Content -Path $VoicesJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
  foreach ($v in $VoicesMeta.voices) {
    if ($v.id) { $PublicVoiceIds += ([string]$v.id).Trim() }
    if ($v.aliases) {
      foreach ($a in $v.aliases) {
        if ($a) { $PublicVoiceIds += ([string]$a).Trim() }
      }
    }
  }
}
$PublicVoiceIds = $PublicVoiceIds | Where-Object { $_ } | Select-Object -Unique

$RefsSrc = Join-Path $VoiceSrc "refs"
$RefsDst = Join-Path $VoiceDst "refs"
if ((Test-Path $RefsSrc) -and ($PublicVoiceIds.Count -gt 0)) {
  New-Item -ItemType Directory -Force -Path $RefsDst | Out-Null
  foreach ($vid in $PublicVoiceIds) {
    $refWav = Join-Path $RefsSrc "$vid.wav"
    if (Test-Path $refWav) {
      Copy-Item -Path $refWav -Destination (Join-Path $RefsDst "$vid.wav") -Force
    }
  }
}

$CuesSrc = Join-Path $VoiceSrc "cues"
$CuesDst = Join-Path $VoiceDst "cues"
if (Test-Path $CuesSrc) {
  New-Item -ItemType Directory -Force -Path $CuesDst | Out-Null
  Get-ChildItem -Path $CuesSrc -Filter "*.wav" -File | ForEach-Object {
    Copy-Item -Path $_.FullName -Destination (Join-Path $CuesDst $_.Name) -Force
  }
  foreach ($vid in $PublicVoiceIds) {
    $cueDirSrc = Join-Path $CuesSrc $vid
    if (Test-Path $cueDirSrc -PathType Container) {
      $cueDirDst = Join-Path $CuesDst $vid
      New-Item -ItemType Directory -Force -Path $cueDirDst | Out-Null
      Get-ChildItem -Path $cueDirSrc -Filter "*.wav" -File | ForEach-Object {
        Copy-Item -Path $_.FullName -Destination (Join-Path $cueDirDst $_.Name) -Force
      }
    }
  }
}
Write-Ok "已复制轻量 voice-engine 源码与 $($PublicVoiceIds.Count) 组公开 refs/ + cues/（零 .venv / 零模型权重 / 零私有音色）"

# 8. Copy helper start/stop scripts into bundle
$ScriptsDst = Join-Path $BundleDir "scripts"
New-Item -ItemType Directory -Force -Path $ScriptsDst | Out-Null
foreach ($s in @("start.ps1", "stop.ps1")) {
  $srcScript = Join-Path $RepoRoot "scripts\$s"
  if (Test-Path $srcScript) {
    Copy-Item -Path $srcScript -Destination (Join-Path $ScriptsDst $s) -Force
  }
}

# 9. Create ZIP archive
if (-not $SkipZip) {
  Write-Step "压缩发布包 $ZipPath"
  if (Test-Path $ZipPath) {
    Remove-Item -Force $ZipPath
  }
  Compress-Archive -Path $BundleDir -DestinationPath $ZipPath -CompressionLevel Optimal
  $zipSizeMB = [Math]::Round((Get-Item $ZipPath).Length / 1MB, 2)
  $hash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
  Write-Ok "已生成 $ZipPath (${zipSizeMB} MB)"
  Write-Host "  SHA256: $hash" -ForegroundColor Gray
}

Write-Host "`n[DONE] Windows 原生自包含构建完成：$BundleDir" -ForegroundColor Green
