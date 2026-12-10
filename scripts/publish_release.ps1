param(
    [string]$Notes = "AiO release update",
    [string]$WinSourceDir = "",
    [switch]$UploadToGitHub
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$pubspecPath = Join-Path $repoRoot "aio\pubspec.yaml"
$distDir = Join-Path $repoRoot "dist"
$winDir = Join-Path $distDir "AiO-Windows"
$apkPath = Join-Path $distDir "AiO-Android-arm64.apk"
$winZipPath = Join-Path $distDir "AiO-Windows-portable.zip"
$manifestPath = Join-Path $distDir "latest.json"

$verLine = (Get-Content $pubspecPath | Select-String -Pattern '^version:\s*(.+)$' | Select-Object -First 1).Matches.Groups[1].Value.Trim()
$parts = $verLine -split '\+'
$versionName = $parts[0]
$versionCode = if ($parts.Length -gt 1) { [int]$parts[1] } else { 1 }
$tagName = "v$versionName+$versionCode"

Write-Host "Packaging AiO release $tagName ..." -ForegroundColor Cyan

# Package clean Windows portable zip (strictly excluding user's Library/ and config/)
$srcWin = if ($WinSourceDir -and (Test-Path $WinSourceDir)) { $WinSourceDir } else { $winDir }
if (Test-Path $srcWin) {
    $stageDir = Join-Path $env:TEMP ("aio_win_stage_" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
    try {
        Copy-Item -Force "$srcWin\*.exe" $stageDir
        Copy-Item -Force "$srcWin\*.dll" $stageDir
        Copy-Item -Recurse -Force "$srcWin\data" (Join-Path $stageDir "data")
        if (Test-Path $winZipPath) { Remove-Item -Force $winZipPath }
        Compress-Archive -Path "$stageDir\*" -DestinationPath $winZipPath -CompressionLevel Optimal
    } finally {
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $stageDir
    }
}

$androidInfo = $null
if (Test-Path $apkPath) {
    $apkFile = Get-Item $apkPath
    $apkHash = (Get-FileHash -Algorithm SHA256 $apkPath).Hash.ToLowerInvariant()
    $androidInfo = @{
        asset_name = $apkFile.Name
        size_bytes = $apkFile.Length
        sha256     = $apkHash
    }
}

$windowsInfo = $null
if (Test-Path $winZipPath) {
    $zipFile = Get-Item $winZipPath
    $zipHash = (Get-FileHash -Algorithm SHA256 $winZipPath).Hash.ToLowerInvariant()
    $windowsInfo = @{
        asset_name = $zipFile.Name
        size_bytes = $zipFile.Length
        sha256     = $zipHash
    }
}

$manifest = [ordered]@{
    version_name    = $versionName
    version_code    = $versionCode
    notes           = $Notes
    published_at_ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    android         = $androidInfo
    windows         = $windowsInfo
}

$jsonText = $manifest | ConvertTo-Json -Depth 4
[System.IO.File]::WriteAllText($manifestPath, $jsonText, [System.Text.UTF8Encoding]::new($false))
Write-Host "Generated manifest: $manifestPath" -ForegroundColor Green

if ($UploadToGitHub) {
    $gh = Get-Command gh -ErrorAction SilentlyContinue
    if (-not $gh) {
        throw "GitHub CLI (gh) not found. Install gh or upload dist/latest.json, AiO-Android-arm64.apk, AiO-Windows-portable.zip manually to GitHub Release $tagName."
    }
    $assets = @($manifestPath)
    if (Test-Path $apkPath) { $assets += $apkPath }
    if (Test-Path $winZipPath) { $assets += $winZipPath }
    & gh release create $tagName @assets --title "AiO $tagName" --notes $Notes
}
