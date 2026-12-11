import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/src/rust/api/sync.dart' as rust_sync;

class AioAppVersion {
  static const String fallbackVersionName = '1.0.0';
  static const int fallbackVersionCode = 19;
}

class AvailableUpdateInfo {
  final String tagName;
  final String versionName;
  final int versionCode;
  final String notes;
  final String assetName;
  final int sizeBytes;
  final String? sha256;

  const AvailableUpdateInfo({
    required this.tagName,
    required this.versionName,
    required this.versionCode,
    required this.notes,
    required this.assetName,
    required this.sizeBytes,
    this.sha256,
  });

  String get displayVersion => 'v$versionName+$versionCode';
}

enum UpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  verifying,
  installing,
  error,
}

class UpdateController extends ChangeNotifier {
  static const _channel = MethodChannel('com.aio.media.aio/app_updater');

  final AioAppState appState;

  String currentVersionName = AioAppVersion.fallbackVersionName;
  int currentVersionCode = AioAppVersion.fallbackVersionCode;

  UpdatePhase phase = UpdatePhase.idle;
  AvailableUpdateInfo? availableUpdate;
  bool proxyConfigured = true;
  String? statusMessage;
  int downloadedBytes = 0;
  int totalBytes = 0;
  int speedBps = 0;
  bool _versionLoaded = false;

  UpdateController(this.appState);

  String get currentVersionDisplay => 'v$currentVersionName+$currentVersionCode';
  bool get hasUpdate =>
      availableUpdate != null &&
      availableUpdate!.versionCode > currentVersionCode;
  double get downloadRatio =>
      totalBytes > 0 ? (downloadedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
  bool get isDownloading =>
      phase == UpdatePhase.downloading ||
      phase == UpdatePhase.verifying ||
      phase == UpdatePhase.installing;

  Future<void> initAfterFirstFrame() async {
    await _loadInstalledVersion();
    // Strictly respect manual opt-in: never make network calls unless user connected private cloud.
    if (appState.device.syncEnabled && appState.device.hasCloudConfig) {
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (appState.device.syncEnabled && appState.device.hasCloudConfig) {
          checkForUpdate(silent: true);
        }
      });
    }
  }

  Future<void> _loadInstalledVersion() async {
    if (_versionLoaded) return;
    _versionLoaded = true;
    try {
      final Map<String, dynamic>? map;
      if (Platform.isAndroid) {
        map = await _channel.invokeMapMethod<String, dynamic>('getAppVersion');
      } else if (Platform.isWindows) {
        map = await WindowChrome.getAppVersion();
      } else {
        map = null;
      }
      if (map != null) {
        currentVersionName =
            (map['versionName'] as String?) ?? currentVersionName;
        currentVersionCode =
            (map['versionCode'] as num?)?.toInt() ?? currentVersionCode;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> checkForUpdate({
    bool silent = false,
    bool forceRefresh = false,
  }) async {
    await _loadInstalledVersion();
    final d = appState.device;
    if (!d.syncEnabled || !d.hasCloudConfig) {
      if (!silent) {
        phase = UpdatePhase.error;
        statusMessage = '请先在上方连接你的私有云服务器，再检查更新';
        notifyListeners();
      }
      return;
    }
    if (isDownloading) return;

    if (!silent) {
      phase = UpdatePhase.checking;
      statusMessage = '正在通过私有云检查更新…';
      notifyListeners();
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final token = rust_sync.syncDeriveAuthToken(familyKey: d.familyKey);
      final base = d.syncServerUrl.trim().replaceAll(RegExp(r'/+$'), '');
      final uri = Uri.parse(
        '$base/api/v1/update/latest${forceRefresh ? '?refresh=1' : ''}',
      );
      final req = await client.getUrl(uri);
      req.headers.set('Authorization', 'Bearer $token');
      final resp = await req.close().timeout(const Duration(seconds: 12));
      final body = await resp.transform(utf8.decoder).join();

      if (resp.statusCode == 404) {
        proxyConfigured = false;
        if (!silent) {
          phase = UpdatePhase.error;
          statusMessage = '你的私有云服务端尚未升级到支持更新代理的版本';
          notifyListeners();
        }
        return;
      }
      if (resp.statusCode != 200) {
        throw Exception('服务器返回 HTTP ${resp.statusCode}');
      }

      final json = jsonDecode(body) as Map<String, dynamic>;
      proxyConfigured = (json['configured'] as bool?) ?? false;
      final hasRelease = (json['has_release'] as bool?) ?? false;
      if (!proxyConfigured) {
        if (!silent) {
          phase = UpdatePhase.idle;
          statusMessage = '服务端未配置 AIO_GITHUB_REPO 更新源';
          notifyListeners();
        }
        return;
      }
      if (!hasRelease) {
        availableUpdate = null;
        if (!silent) {
          phase = UpdatePhase.upToDate;
          statusMessage = '当前已是最新版本（$currentVersionDisplay）';
          notifyListeners();
        }
        return;
      }

      final platformKey = Platform.isAndroid ? 'android' : 'windows';
      final assetMap = json[platformKey] as Map<String, dynamic>?;
      final remoteCode = (json['version_code'] as num?)?.toInt() ?? 0;
      final remoteName = (json['version_name'] as String?) ?? '';
      final tagName = (json['tag_name'] as String?) ?? 'v$remoteName';
      final notes = (json['notes'] as String?) ?? '';

      if (assetMap != null && remoteCode > currentVersionCode) {
        availableUpdate = AvailableUpdateInfo(
          tagName: tagName,
          versionName: remoteName,
          versionCode: remoteCode,
          notes: notes,
          assetName: (assetMap['asset_name'] as String?) ?? '',
          sizeBytes: (assetMap['size_bytes'] as num?)?.toInt() ?? 0,
          sha256: assetMap['sha256'] as String?,
        );
        final sizeMb = availableUpdate!.sizeBytes > 0
            ? ' · ${(availableUpdate!.sizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
            : '';
        phase = UpdatePhase.available;
        statusMessage = '当前 $currentVersionDisplay$sizeMb';
        notifyListeners();
      } else {
        availableUpdate = null;
        if (!silent) {
          phase = UpdatePhase.upToDate;
          statusMessage = '当前已是最新版本（$currentVersionDisplay）';
          notifyListeners();
        }
      }
    } catch (e) {
      if (!silent) {
        phase = UpdatePhase.error;
        statusMessage = '检查更新失败：${e.toString().replaceFirst('Exception: ', '')}';
        notifyListeners();
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<void> downloadAndInstall() async {
    final update = availableUpdate;
    final d = appState.device;
    if (update == null || !d.hasCloudConfig || isDownloading) return;

    phase = UpdatePhase.downloading;
    downloadedBytes = 0;
    totalBytes = update.sizeBytes;
    speedBps = 0;
    statusMessage = '正在通过私有云加速下载…';
    notifyListeners();

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    File? destFile;
    try {
      final token = rust_sync.syncDeriveAuthToken(familyKey: d.familyKey);
      final base = d.syncServerUrl.trim().replaceAll(RegExp(r'/+$'), '');
      final platformKey = Platform.isAndroid ? 'android' : 'windows';
      final uri = Uri.parse('$base/api/v1/update/download/$platformKey');

      final req = await client.getUrl(uri);
      req.headers.set('Authorization', 'Bearer $token');
      final resp = await req.close().timeout(const Duration(seconds: 60));
      if (resp.statusCode != 200) {
        final errText = await resp.transform(utf8.decoder).join();
        throw Exception(errText.isNotEmpty ? errText : 'HTTP ${resp.statusCode}');
      }

      if (resp.contentLength > 0) {
        totalBytes = resp.contentLength;
      }
      final serverSha = resp.headers.value('x-aio-sha256') ?? update.sha256;

      final Directory targetDir;
      final String fileName;
      if (Platform.isAndroid) {
        final cacheRoot = await getTemporaryDirectory();
        targetDir = Directory('${cacheRoot.path}${Platform.pathSeparator}updates');
        fileName = 'AiO-${update.versionCode}.apk';
      } else {
        targetDir = Directory(
          '${appState.configDirPath}${Platform.pathSeparator}update',
        );
        fileName = 'AiO-Windows-${update.versionCode}.zip';
      }
      if (!targetDir.existsSync()) {
        await targetDir.create(recursive: true);
      }
      destFile = File('${targetDir.path}${Platform.pathSeparator}$fileName');
      final tmpFile = File('${destFile.path}.part');
      final sink = tmpFile.openWrite();

      final startedAt = DateTime.now();
      var lastEmit = startedAt;
      var lastEmitBytes = 0;

      await for (final chunk in resp) {
        sink.add(chunk);
        downloadedBytes += chunk.length;
        final now = DateTime.now();
        final dtMs = now.difference(lastEmit).inMilliseconds;
        if (dtMs >= 160) {
          final delta = downloadedBytes - lastEmitBytes;
          speedBps = (delta * 1000) ~/ dtMs;
          lastEmit = now;
          lastEmitBytes = downloadedBytes;
          notifyListeners();
        }
      }
      await sink.flush();
      await sink.close();

      if (await destFile.exists()) {
        await destFile.delete();
      }
      await tmpFile.rename(destFile.path);

      // SHA-256 verification via Rust
      phase = UpdatePhase.verifying;
      speedBps = 0;
      statusMessage = '正在校验安装包完整性 (SHA-256)…';
      notifyListeners();

      if (serverSha != null && serverSha.trim().isNotEmpty) {
        final actualSha =
            await rust_sync.computeFileSha256(absPath: destFile.path);
        if (actualSha.toLowerCase() != serverSha.trim().toLowerCase()) {
          await destFile.delete();
          throw Exception('安装包 SHA-256 校验失败，已自动删除');
        }
      }

      phase = UpdatePhase.installing;
      statusMessage = Platform.isAndroid
          ? '正在唤起系统安装器…'
          : '正在应用便携版热更新并重启…';
      notifyListeners();

      if (Platform.isAndroid) {
        await _channel.invokeMethod<bool>('installApk', destFile.path);
        phase = UpdatePhase.available;
        statusMessage = '已调起安装器，请在系统界面点击「更新」';
        notifyListeners();
      } else if (Platform.isWindows) {
        await _applyWindowsPortableUpdate(destFile);
      }
    } catch (e) {
      phase = UpdatePhase.error;
      speedBps = 0;
      statusMessage = '更新失败：${e.toString().replaceFirst('Exception: ', '')}';
      notifyListeners();
    } finally {
      client.close(force: true);
    }
  }

  /// Launches a detached PowerShell updater that waits for current `aio.exe` to exit,
  /// replaces ONLY `aio.exe`, `*.dll`, and `data/` (never touching `Library/` or `config/`),
  /// and cleanly restarts the updated app.
  Future<void> _applyWindowsPortableUpdate(File zipFile) async {
    final exeFile = File(Platform.resolvedExecutable);
    final appDir = exeFile.parent.path;
    final updateDir = zipFile.parent.path;
    final logPath = '$updateDir${Platform.pathSeparator}last_update.log';

    final tempBase = Platform.environment['TEMP'] ?? Directory.systemTemp.path;
    final helperDir = Directory('$tempBase${Platform.pathSeparator}aio_updater');
    if (!helperDir.existsSync()) {
      await helperDir.create(recursive: true);
    }
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final jobFile =
        File('${helperDir.path}${Platform.pathSeparator}job_$stamp.json');
    final scriptFile =
        File('${helperDir.path}${Platform.pathSeparator}apply_update.ps1');

    await jobFile.writeAsString(
      jsonEncode({
        'targetPid': pid,
        'zipPath': zipFile.path,
        'appDir': appDir,
        'logPath': logPath,
      }),
      flush: true,
    );

    const ps = r'''
param([string]$JobFile)
$ErrorActionPreference = 'Stop'
$raw = [System.IO.File]::ReadAllText($JobFile, [System.Text.Encoding]::UTF8)
$job = $raw | ConvertFrom-Json
$TargetPid = [int]$job.targetPid
$ZipPath = [string]$job.zipPath
$AppDir = [string]$job.appDir
$LogPath = [string]$job.logPath

function Write-Log([string]$msg) {
    try {
        $line = "[$(Get-Date -Format 'HH:mm:ss')] $msg`r`n"
        [System.IO.File]::AppendAllText($LogPath, $line, [System.Text.Encoding]::UTF8)
    } catch {}
}

Write-Log "Updater started for PID=$TargetPid AppDir=$AppDir"
for ($i = 0; $i -lt 60; $i++) {
    if (-not (Get-Process -Id $TargetPid -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 500
}
Start-Sleep -Milliseconds 400

$stage = Join-Path $env:TEMP ("aio_apply_" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $stage | Out-Null
try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $stage)
    Write-Log "Extracted zip to $stage"

    $binFiles = Get-ChildItem -LiteralPath $stage -File | Where-Object {
        $_.Extension -ieq '.exe' -or $_.Extension -ieq '.dll'
    }
    # If migrating from legacy lowercase `aio.exe` to `AiO.exe`, delete old casing first (NTFS is case-insensitive)
    if ($binFiles | Where-Object { $_.Name -ceq 'AiO.exe' }) {
        Get-ChildItem -LiteralPath $AppDir -File | Where-Object { $_.Name -ceq 'aio.exe' } | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($f in $binFiles) {
        $dest = Join-Path $AppDir $f.Name
        for ($try = 0; $try -lt 10; $try++) {
            try {
                Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
                break
            } catch {
                if ($try -eq 9) { throw }
                Start-Sleep -Milliseconds 300
            }
        }
    }
    Write-Log "Updated $($binFiles.Count) binary files"

    $newData = Join-Path $stage "data"
    if (Test-Path -LiteralPath $newData) {
        $oldData = Join-Path $AppDir "data"
        if (Test-Path -LiteralPath $oldData) {
            for ($try = 0; $try -lt 10; $try++) {
                try {
                    Remove-Item -LiteralPath $oldData -Recurse -Force
                    break
                } catch {
                    if ($try -eq 9) { throw }
                    Start-Sleep -Milliseconds 300
                }
            }
        }
        Copy-Item -LiteralPath $newData -Destination $oldData -Recurse -Force
        Write-Log "Updated data directory"
    }

    $exe = Join-Path $AppDir "AiO.exe"
    if (-not (Test-Path -LiteralPath $exe)) {
        $exe = Join-Path $AppDir "aio.exe"
    }
    Write-Log "Relaunching $exe"
    Start-Process -FilePath $exe -WorkingDirectory $AppDir
} catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    throw
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $ZipPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $JobFile -Force -ErrorAction SilentlyContinue
}
''';

    await scriptFile.writeAsString(ps, flush: true);
    await WindowChrome.prepareExit();
    // Prefer native Win32 ShellExecuteW(SW_HIDE) so detached PowerShell starts with
    // clean OS handles and zero console flash; fall back to `cmd /c start` if needed.
    final launched = await WindowChrome.launchWindowsUpdater(
      scriptPath: scriptFile.path,
      jobFile: jobFile.path,
      workDir: helperDir.path,
    );
    if (!launched) {
      await Process.start(
        'cmd.exe',
        [
          '/c',
          'start',
          '""',
          '/b',
          'powershell.exe',
          '-NoProfile',
          '-NonInteractive',
          '-InputFormat',
          'None',
          '-ExecutionPolicy',
          'Bypass',
          '-WindowStyle',
          'Hidden',
          '-File',
          scriptFile.path,
          '-JobFile',
          jobFile.path,
        ],
        mode: ProcessStartMode.detached,
        workingDirectory: helperDir.path,
      );
    }
    exit(0);
  }
}
