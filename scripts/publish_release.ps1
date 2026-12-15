param(
    [string]$Notes = "AiO release update",
    [string]$NotesFile = "",
    [string]$WinSourceDir = "",
    [string]$ApkSourcePath = "",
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

if ($NotesFile -and (Test-Path $NotesFile)) {
    $Notes = [System.IO.File]::ReadAllText($NotesFile, [System.Text.Encoding]::UTF8).Trim()
}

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
$defaultBuiltApk = Join-Path $repoRoot "aio\build\app\outputs\flutter-apk\app-release.apk"
$srcApk = if ($ApkSourcePath -and (Test-Path $ApkSourcePath)) {
    $ApkSourcePath
} elseif (Test-Path $defaultBuiltApk) {
    $defaultBuiltApk
} else {
    ""
}
if ($srcApk) {
    New-Item -ItemType Directory -Force -Path $distDir | Out-Null
    Copy-Item -LiteralPath $srcApk -Destination $apkPath -Force
    Write-Host "Synced fresh APK: $srcApk -> $apkPath" -ForegroundColor DarkCyan
}
if (Test-Path $apkPath) {
    # Guard against ever uploading a stale APK whose embedded versionCode != pubspec versionCode
    $sdkRoot = if ($env:ANDROID_HOME) { $env:ANDROID_HOME } else { "D:\DevTools\Android\Sdk" }
    $aapt2 = Get-ChildItem -Path (Join-Path $sdkRoot "build-tools") -Recurse -Filter "aapt2.exe" -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if ($aapt2) {
        $badging = & $aapt2.FullName dump badging $apkPath 2>$null | Select-Object -First 1
        if ($badging -match "versionCode='(\d+)'") {
            $apkCode = [int]$Matches[1]
            if ($apkCode -ne $versionCode) {
                throw "APK versionCode ($apkCode) does NOT match pubspec.yaml versionCode ($versionCode)! Aborting release."
            }
            Write-Host "Verified APK embedded versionCode=$apkCode matches pubspec" -ForegroundColor Green
        }
    }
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
    $remoteUrl = (git -C $repoRoot remote get-url origin).Trim()
    if ($remoteUrl -notmatch 'github\.com[:/]([^/]+/[^/.]+?)(?:\.git)?$') {
        throw "Unable to parse GitHub owner/repo from origin remote: $remoteUrl"
    }
    $repoSlug = $Matches[1]

    $gh = Get-Command gh -ErrorAction SilentlyContinue
    if ($gh) {
        $assets = @($manifestPath)
        if (Test-Path $apkPath) { $assets += $apkPath }
        if (Test-Path $winZipPath) { $assets += $winZipPath }
        & gh release create $tagName @assets --title "AiO $tagName" --notes $Notes
        return
    }

    # Zero-dependency fallback: reuse Git Credential Manager token via standard `git credential fill`
    $pyScript = @'
import json, os, subprocess, sys, urllib.request, urllib.error, urllib.parse

repo_root, repo, tag, manifest_path, apk_path, zip_path = sys.argv[1:7]
p = subprocess.run(
    ['git', 'credential', 'fill'],
    input='protocol=https\nhost=github.com\n\n',
    text=True, capture_output=True, cwd=repo_root
)
token = None
for line in p.stdout.splitlines():
    if line.startswith('password='):
        token = line.split('=', 1)[1].strip()
        break
if not token:
    raise RuntimeError('No GitHub credential found via git credential fill')

with open(manifest_path, 'r', encoding='utf-8') as f:
    mf = json.load(f)

headers = {
    'Authorization': 'Bearer ' + token,
    'Accept': 'application/vnd.github+json',
    'User-Agent': 'AiO-Release-Publisher',
    'X-GitHub-Api-Version': '2022-11-28',
}

def api_req(method, url, body=None, content_type='application/json'):
    h = dict(headers)
    if body is not None:
        h['Content-Type'] = content_type
    req = urllib.request.Request(url, data=body, headers=h, method=method)
    with urllib.request.urlopen(req, timeout=300) as resp:
        return json.loads(resp.read().decode('utf-8'))

try:
    release = api_req('GET', f'https://api.github.com/repos/{repo}/releases/tags/{urllib.parse.quote(tag)}')
except urllib.error.HTTPError as e:
    if e.code != 404:
        raise
    body = json.dumps({
        'tag_name': tag,
        'target_commitish': 'main',
        'name': f'AiO {tag}',
        'body': mf.get('notes', ''),
        'draft': False,
        'prerelease': False,
    }).encode('utf-8')
    release = api_req('POST', f'https://api.github.com/repos/{repo}/releases', body=body)

upload_base = release['upload_url'].split('{', 1)[0]
existing = {a['name']: a['id'] for a in release.get('assets', [])}
candidates = [
    (manifest_path, 'latest.json', 'application/json'),
    (apk_path, 'AiO-Android-arm64.apk', 'application/vnd.android.package-archive'),
    (zip_path, 'AiO-Windows-portable.zip', 'application/zip'),
]
for path, name, ctype in candidates:
    if not os.path.isfile(path):
        continue
    if name in existing:
        req = urllib.request.Request(
            f'https://api.github.com/repos/{repo}/releases/assets/{existing[name]}',
            headers=headers, method='DELETE'
        )
        urllib.request.urlopen(req, timeout=60).read()
    upload_url = f'{upload_base}?name={urllib.parse.quote(name)}'
    curl_ok = False
    try:
        r = subprocess.run(
            [
                'curl.exe', '--http1.1', '-fSL', '--connect-timeout', '20', '--speed-time', '30', '--speed-limit', '10240', '--retry', '3', '--retry-delay', '3',
                '-X', 'POST',
                '-H', f'Authorization: Bearer {token}',
                '-H', 'Accept: application/vnd.github+json',
                '-H', f'Content-Type: {ctype}',
                '--data-binary', f'@{path}',
                upload_url,
            ],
            capture_output=True, text=True, timeout=360
        )
        if r.returncode == 0:
            res = json.loads(r.stdout)
            curl_ok = True
        else:
            print(f'curl upload failed ({r.returncode}), falling back to urllib: {r.stderr.strip()}', flush=True)
    except Exception as ex:
        print(f'curl unavailable ({ex}), falling back to urllib', flush=True)
    if not curl_ok:
        with open(path, 'rb') as f:
            data = f.read()
        res = api_req('POST', upload_url, body=data, content_type=ctype)
    print(f'Uploaded {name}: {res["size"]} bytes ({res["state"]})', flush=True)
print('Published:', release['html_url'], flush=True)
'@
    $pyScript | & python - $repoRoot $repoSlug $tagName $manifestPath $apkPath $winZipPath
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
