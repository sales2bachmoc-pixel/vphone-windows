# Fast custom Windows installer build:
# Reuses compiled QEMU + maker binaries from an official release installer, overlays all
# app/ scripts, icons, frames, controls, maker Python scripts, and license notices from
# this repository, and builds a fresh NSIS installer (.exe) plus a portable .zip.
#
# Example:
#   powershell -NoProfile -ExecutionPolicy Bypass -File installer\build-fast.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File installer\build-fast.ps1 -Version 0.6.1 -BaseTag v0.6.1
param(
    [string]$Version,
    [string]$BaseRepo = 'atomsprout/vphone-windows',
    [string]$BaseTag,
    [string]$Makensis = 'C:\Program Files (x86)\NSIS\makensis.exe',
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent $here
$appVersion = (Get-Content -LiteralPath (Join-Path $repo 'app\VERSION') -Raw).Trim()

if (-not $Version) { $Version = $appVersion }
$Version = $Version.TrimStart('v')
if ($Version -notmatch '^\d+\.\d+\.\d+$') {
    throw "Version must be in X.Y.Z format for NSIS VIProductVersion (got '$Version')."
}
if (-not $BaseTag) { $BaseTag = "v$appVersion" }
if (-not $OutDir) { $OutDir = Join-Path $repo 'dist' }

if (-not (Test-Path -LiteralPath $Makensis -PathType Leaf)) {
    $cmd = Get-Command makensis.exe -ErrorAction SilentlyContinue
    if ($cmd) { $Makensis = $cmd.Source }
    else { throw "NSIS not found at '$Makensis'. Install NSIS or pass -Makensis." }
}

$work = Join-Path $repo '_work\fast-build'
$pkg = Join-Path $OutDir "vphone-windows-$Version"
$setup = Join-Path $OutDir "vphone-windows-$Version-setup.exe"
$portableZip = Join-Path $OutDir "vphone-windows-$Version-portable.zip"

foreach ($path in $work, $pkg) {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
}
[void](New-Item -ItemType Directory -Force -Path $work, $OutDir, $pkg)

# 1. Resolve and download the base official Windows setup.exe
$baseVersion = $BaseTag.TrimStart('v')
$assetName = "vphone-windows-$baseVersion-setup.exe"
$baseSetup = Join-Path $work $assetName

if ($BaseTag -eq 'latest') {
    $releaseUrl = "https://api.github.com/repos/$BaseRepo/releases/latest"
    $headers = @{ 'User-Agent' = 'vphone-windows-builder' }
    if ($env:GH_TOKEN) { $headers['Authorization'] = "Bearer $($env:GH_TOKEN)" }
    $rel = Invoke-RestMethod -Uri $releaseUrl -Headers $headers
    $asset = $rel.assets | Where-Object { $_.name -match '^vphone-windows-.*-setup\.exe$' } | Select-Object -First 1
    if (-not $asset) { throw "No setup.exe asset found in latest release of $BaseRepo." }
    $downloadUrl = $asset.browser_download_url
    $baseSetup = Join-Path $work $asset.name
} else {
    $downloadUrl = "https://github.com/$BaseRepo/releases/download/$BaseTag/$assetName"
}

Write-Host "Downloading base installer: $downloadUrl"
$curlExe = Join-Path ([Environment]::SystemDirectory) 'curl.exe'
if (Test-Path -LiteralPath $curlExe -PathType Leaf) {
    & $curlExe -fSL --retry 3 --retry-delay 5 -o $baseSetup $downloadUrl
    if ($LASTEXITCODE -ne 0) { throw "Failed to download $downloadUrl" }
} else {
    Invoke-WebRequest -Uri $downloadUrl -OutFile $baseSetup -UseBasicParsing
}

# 2. Extract base payload (try 7z first; fallback to silent NSIS install + clean uninstall)
$extracted = $false
$sevenZip = Get-Command 7z.exe -ErrorAction SilentlyContinue
if (-not $sevenZip -and (Test-Path -LiteralPath 'C:\Program Files\7-Zip\7z.exe')) {
    $sevenZip = Get-Item -LiteralPath 'C:\Program Files\7-Zip\7z.exe'
}

if ($sevenZip) {
    $sevenZipPath = if ($sevenZip -is [System.IO.FileInfo]) { $sevenZip.FullName } else { $sevenZip.Source }
    Write-Host "Extracting base installer with 7-Zip..."
    & $sevenZipPath x -y "-o$pkg" $baseSetup | Out-Null
    if ($LASTEXITCODE -eq 0 -and
        (Test-Path -LiteralPath (Join-Path $pkg 'bin\qemu-system-aarch64.exe') -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $pkg 'maker\python\python.exe') -PathType Leaf)) {
        $extracted = $true
        foreach ($junk in '$PLUGINSDIR', 'uninstall.exe', '[NSIS].nsi') {
            $junkPath = Join-Path $pkg $junk
            if (Test-Path -LiteralPath $junkPath) { Remove-Item -LiteralPath $junkPath -Recurse -Force }
        }
    } else {
        Write-Host "7-Zip extraction incomplete; falling back to silent NSIS extraction."
        Remove-Item -LiteralPath $pkg -Recurse -Force
        [void](New-Item -ItemType Directory -Force -Path $pkg)
    }
}

if (-not $extracted) {
    Write-Host "Extracting base installer via silent NSIS install..."
    $nsisDir = Join-Path $work 'nsis-extract'
    $proc = Start-Process -FilePath $baseSetup -ArgumentList '/S', "/D=$nsisDir" -Wait -PassThru
    if ($proc.ExitCode -ne 0) { throw "Base installer silent extract exited with $($proc.ExitCode)." }
    try {
        Copy-Item -Path (Join-Path $nsisDir '*') -Destination $pkg -Recurse -Force
        $uninstCopy = Join-Path $pkg 'uninstall.exe'
        if (Test-Path -LiteralPath $uninstCopy) { Remove-Item -LiteralPath $uninstCopy -Force }
    } finally {
        $uninst = Join-Path $nsisDir 'uninstall.exe'
        if (Test-Path -LiteralPath $uninst -PathType Leaf) {
            Start-Process -FilePath $uninst -ArgumentList '/S', "_?=$nsisDir" -Wait | Out-Null
        }
    }
}

foreach ($required in 'bin\qemu-system-aarch64.exe', 'bin\vphone-cli.exe', 'bin\restore.exe', 'maker\python\python.exe', 'share\efi-virtio.rom') {
    if (-not (Test-Path -LiteralPath (Join-Path $pkg $required) -PathType Leaf)) {
        throw "Extracted base package is missing required file: $required"
    }
}

# 3. Overlay repository app/, maker scripts, licenses, and docs
Write-Host "Overlaying repository customizations onto $pkg..."
$appDir = Join-Path $repo 'app'
foreach ($name in 'vphone.cmd', 'vphone.ps1', 'vphone-make.ps1', 'vphone-devices.ps1', 'vphone-glfix.ps1', 'wsl-tools.txt', 'vphone-transfer.ps1', 'vphone-transfer-ui.ps1', 'vphone-ctl.ps1', 'vphone-window-control.cs', 'vphoned.py', 'vphone.ico', 'VERSION') {
    $srcFile = Join-Path $appDir $name
    if (Test-Path -LiteralPath $srcFile -PathType Leaf) {
        Copy-Item -LiteralPath $srcFile -Destination (Join-Path $pkg $name) -Force
    }
}

foreach ($sub in 'controls', 'frames') {
    $srcSub = Join-Path $appDir $sub
    $dstSub = Join-Path $pkg $sub
    if (Test-Path -LiteralPath $srcSub -PathType Container) {
        if (Test-Path -LiteralPath $dstSub) { Remove-Item -LiteralPath $dstSub -Recurse -Force }
        Copy-Item -LiteralPath $srcSub -Destination $dstSub -Recurse -Force
    }
}

# Overlay maker Python scripts and vphone-linux helper scripts
foreach ($py in 'vphone_make.py', 'usbhost.py', 'apfs.py', 'apfsw.py', 'apfsfile.py') {
    $srcPy = Join-Path $repo "maker\$py"
    if (Test-Path -LiteralPath $srcPy -PathType Leaf) {
        Copy-Item -LiteralPath $srcPy -Destination (Join-Path $pkg "maker\$py") -Force
    }
}
foreach ($tool in 'vusb-usbip.py', 'nvram-autoboot.py', 'ssh-ramdisk-trustcache.py', 'display-scale.py', 'skip-launch-images.py', 'cryptex-disk.sh') {
    $srcTool = Join-Path $repo "vphone-linux\tools\$tool"
    if (Test-Path -LiteralPath $srcTool -PathType Leaf) {
        [void](New-Item -ItemType Directory -Force -Path (Join-Path $pkg 'maker\tools'))
        Copy-Item -LiteralPath $srcTool -Destination (Join-Path $pkg "maker\tools\$tool") -Force
    }
}
$makeBundle = Join-Path $repo 'vphone-linux\setup\lib\make-bundle.py'
if (Test-Path -LiteralPath $makeBundle -PathType Leaf) {
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $pkg 'maker\setup\lib'))
    Copy-Item -LiteralPath $makeBundle -Destination (Join-Path $pkg 'maker\setup\lib\make-bundle.py') -Force
}
$compatJson = Join-Path $repo 'vphone-linux\setup\data\compatibility.json'
if (Test-Path -LiteralPath $compatJson -PathType Leaf) {
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $pkg 'maker\setup\data'))
    Copy-Item -LiteralPath $compatJson -Destination (Join-Path $pkg 'maker\setup\data\compatibility.json') -Force
}

Copy-Item -LiteralPath (Join-Path $repo 'LICENSE') -Destination (Join-Path $pkg 'LICENSE') -Force
$notices = @(Get-ChildItem -LiteralPath (Join-Path $repo 'docs') -Recurse -File |
    Where-Object { $_.Name -match '(?i)licen[cs]|copying|notice' })
foreach ($notice in $notices) {
    $relative = $notice.FullName.Substring((Join-Path $repo 'docs').Length).TrimStart('\', '/')
    foreach ($base in 'docs', 'licenses\docs') {
        $dest = Join-Path (Join-Path $pkg $base) $relative
        [void](New-Item -ItemType Directory -Force -Path (Split-Path $dest -Parent))
        Copy-Item -LiteralPath $notice.FullName -Destination $dest -Force
    }
}

Set-Content -LiteralPath (Join-Path $pkg 'VERSION') -Value $Version -Encoding ASCII

# 4. Build NSIS installer
Write-Host "Building NSIS installer: $setup"
& $Makensis /V2 "/DVERSION=$Version" "/DSRC=$pkg" "/DOUT=$setup" (Join-Path $here 'vphone-windows.nsi')
if ($LASTEXITCODE -ne 0) { throw "makensis failed with exit code $LASTEXITCODE." }

# 5. Build portable zip archive
Write-Host "Creating portable zip: $portableZip"
if (Test-Path -LiteralPath $portableZip) { Remove-Item -LiteralPath $portableZip -Force }
Compress-Archive -Path $pkg -DestinationPath $portableZip -CompressionLevel Optimal

# 6. Write SHA256SUMS.txt
$outputs = @(Get-Item -LiteralPath $setup, $portableZip)
$sums = foreach ($item in $outputs) {
    $hash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $($item.Name)"
}
$sumsPath = Join-Path $OutDir 'SHA256SUMS.txt'
Set-Content -LiteralPath $sumsPath -Value $sums -Encoding ASCII

Write-Host "`nBuild outputs:"
foreach ($item in $outputs) {
    Write-Host ('  {0}  ({1:N0} bytes)' -f $item.Name, $item.Length)
}
Write-Host "  SHA256SUMS.txt"
