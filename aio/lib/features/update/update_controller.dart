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
  static const int fallbackVersionCode = 44;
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
  readyToInstall,
  installing,
  error,
}

class UpdateController extends ChangeNotifier with WidgetsBindingObserver {
  static const _channel = MethodChannel('com.aio.media.aio/app_updater');
  static const Duration _resumeCheckCooldown = Duration(minutes: 10);
  static const Duration _periodicCheckInterval = Duration(minutes: 30);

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
  String? downloadedFilePath;
  int? downloadedVersionCode;

  /// Fired once per version when a new release finishes auto-downloading and SHA-256 verification.
  void Function(AvailableUpdateInfo info)? onUpdateReadyToInstall;

  bool _versionLoaded = false;
  bool _observerRegistered = false;
  bool _installWhenDownloadFinishes = false;
  bool _disposed = false;
  int? _notifiedReadyVersionCode;
  DateTime? _lastAutoCheckAt;
  Timer? _periodicCheckTimer;

  UpdateController(this.appState);

  String get currentVersionDisplay => 'v$currentVersionName+$currentVersionCode';
  bool get hasUpdate =>
      availableUpdate != null &&
      availableUpdate!.versionCode > currentVersionCode;
  bool get isReadyToInstall =>
      phase == UpdatePhase.readyToInstall &&
      hasUpdate &&
      downloadedFilePath != null &&
      downloadedVersionCode == availableUpdate?.versionCode;
  bool get willAutoInstall => _installWhenDownloadFinishes;
  double get downloadRatio =>
      totalBytes > 0 ? (downloadedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
  bool get isDownloading =>
      phase == UpdatePhase.downloading ||
      phase == UpdatePhase.verifying ||
      phase == UpdatePhase.installing;

  void _notifySafe() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> initAfterFirstFrame() async {
    if (!_observerRegistered) {
      WidgetsBinding.instance.addObserver(this);
      _observerRegistered = true;
    }
    await _loadInstalledVersion();
    unawaited(_cleanupStaleInstallers());
    // Strictly respect manual opt-in: never make network calls unless user connected private cloud.
    if (appState.device.syncEnabled && appState.device.hasCloudConfig) {
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (!_disposed &&
            appState.device.syncEnabled &&
            appState.device.hasCloudConfig) {
          _lastAutoCheckAt = DateTime.now();
          checkForUpdate(silent: true, autoDownload: true);
        }
      });
    }
    _periodicCheckTimer?.cancel();
    _periodicCheckTimer = Timer.periodic(_periodicCheckInterval, (_) {
      if (_disposed) return;
      if (appState.device.syncEnabled &&
          appState.device.hasCloudConfig &&
          !isDownloading) {
        _lastAutoCheckAt = DateTime.now();
        checkForUpdate(silent: true, autoDownload: true);
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed || state != AppLifecycleState.resumed) return;
    if (!appState.device.syncEnabled || !appState.device.hasCloudConfig) return;
    if (isDownloading) return;
    final now = DateTime.now();
    if (_lastAutoCheckAt != null &&
        now.difference(_lastAutoCheckAt!) < _resumeCheckCooldown) {
      return;
    }
    _lastAutoCheckAt = now;
    checkForUpdate(silent: true, autoDownload: true);
  }

  @override
  void dispose() {
    _disposed = true;
    _periodicCheckTimer?.cancel();
    _periodicCheckTimer = null;
    if (_observerRegistered) {
      WidgetsBinding.instance.removeObserver(this);
      _observerRegistered = false;
    }
    super.dispose();
  }

  Future<Directory> _resolveUpdateDir() async {
    if (Platform.isAndroid) {
      final cacheRoot = await getTemporaryDirectory();
      return Directory('${cacheRoot.path}${Platform.pathSeparator}updates');
    }
    final cfg = appState.configDirPath;
    if (cfg.isNotEmpty) {
      return Directory('$cfg${Platform.pathSeparator}update');
    }
    final tempRoot = await getTemporaryDirectory();
    return Directory('${tempRoot.path}${Platform.pathSeparator}aio_updates');
  }

  Future<File> _resolveInstallerFile(AvailableUpdateInfo update) async {
    final targetDir = await _resolveUpdateDir();
    final fileName = Platform.isAndroid
        ? 'AiO-${update.versionCode}.apk'
        : 'AiO-Windows-${update.versionCode}.zip';
    return File('${targetDir.path}${Platform.pathSeparator}$fileName');
  }

  Future<void> _cleanupStaleInstallers() async {
    try {
      final dir = await _resolveUpdateDir();
      if (!dir.existsSync()) return;
      final now = DateTime.now();
      final reg = RegExp(r'^AiO(?:-(?:Windows))?-(\d+)\.(?:apk|zip)$');
      for (final entity in dir.listSync()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isNotEmpty
            ? entity.uri.pathSegments.last
            : '';
        if (name.endsWith('.part')) {
          final age = now.difference(entity.lastModifiedSync());
          if (age > const Duration(hours: 1)) {
            await entity.delete().catchError((_) => entity);
          }
          continue;
        }
        final m = reg.firstMatch(name);
        if (m != null) {
          final ver = int.tryParse(m.group(1) ?? '') ?? 0;
          if (ver > 0 && ver <= currentVersionCode) {
            await entity.delete().catchError((_) => entity);
          }
        }
      }
    } catch (_) {}
  }

  Future<bool> _verifyFileSha256(File file, String? expectedSha) async {
    if (!await file.exists()) return false;
    final trimmed = expectedSha?.trim() ?? '';
    if (trimmed.isEmpty) {
      return (await file.length()) > 0;
    }
    try {
      final actualSha = await rust_sync.computeFileSha256(absPath: file.path);
      return actualSha.toLowerCase() == trimmed.toLowerCase();
    } catch (_) {
      return false;
    }
  }

  void _emitReadyToInstallOnce(AvailableUpdateInfo update) {
    if (_notifiedReadyVersionCode == update.versionCode) return;
    _notifiedReadyVersionCode = update.versionCode;
    onUpdateReadyToInstall?.call(update);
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
        _notifySafe();
      }
    } catch (_) {}
  }

  Future<void> checkForUpdate({
    bool silent = false,
    bool forceRefresh = false,
    bool autoDownload = true,
  }) async {
    await _loadInstalledVersion();
    final d = appState.device;
    if (!d.syncEnabled || !d.hasCloudConfig) {
      if (!silent) {
        phase = UpdatePhase.error;
        statusMessage = '请先在上方连接你的私有云服务器，再检查更新';
        _notifySafe();
      }
      return;
    }
    if (isDownloading) return;

    if (!silent) {
      phase = UpdatePhase.checking;
      statusMessage = '正在通过私有云检查更新…';
      _notifySafe();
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
          _notifySafe();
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
          _notifySafe();
        }
        return;
      }
      if (!hasRelease) {
        availableUpdate = null;
        downloadedFilePath = null;
        downloadedVersionCode = null;
        if (!silent) {
          phase = UpdatePhase.upToDate;
          statusMessage = '当前已是最新版本（$currentVersionDisplay）';
          _notifySafe();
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
        final nextUpdate = AvailableUpdateInfo(
          tagName: tagName,
          versionName: remoteName,
          versionCode: remoteCode,
          notes: notes,
          assetName: (assetMap['asset_name'] as String?) ?? '',
          sizeBytes: (assetMap['size_bytes'] as num?)?.toInt() ?? 0,
          sha256: assetMap['sha256'] as String?,
        );
        availableUpdate = nextUpdate;

        // Reuse already-downloaded & SHA-256-verified installer if present on disk
        final cachedFile = await _resolveInstallerFile(nextUpdate);
        if (await cachedFile.exists() &&
            await _verifyFileSha256(cachedFile, nextUpdate.sha256)) {
          downloadedFilePath = cachedFile.path;
          downloadedVersionCode = nextUpdate.versionCode;
          phase = UpdatePhase.readyToInstall;
          statusMessage = Platform.isWindows
              ? '已自动下载并校验完成，点击立即重启更新'
              : '已自动下载并校验完成，点击立即安装';
          _notifySafe();
          _emitReadyToInstallOnce(nextUpdate);
          return;
        }

        final sizeMb = nextUpdate.sizeBytes > 0
            ? ' · ${(nextUpdate.sizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
            : '';
        phase = UpdatePhase.available;
        statusMessage = '当前 $currentVersionDisplay$sizeMb';
        _notifySafe();

        if (autoDownload && !_disposed) {
          unawaited(_downloadPackage(installAfter: false));
        }
      } else {
        availableUpdate = null;
        downloadedFilePath = null;
        downloadedVersionCode = null;
        if (!silent) {
          phase = UpdatePhase.upToDate;
          statusMessage = '当前已是最新版本（$currentVersionDisplay）';
          _notifySafe();
        }
      }
    } catch (e) {
      if (!silent) {
        phase = UpdatePhase.error;
        statusMessage = '检查更新失败：${e.toString().replaceFirst('Exception: ', '')}';
        _notifySafe();
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<void> downloadAndInstall() async {
    await _downloadPackage(installAfter: true);
  }

  Future<void> _downloadPackage({required bool installAfter}) async {
    final update = availableUpdate;
    final d = appState.device;
    if (update == null || !d.hasCloudConfig) return;

    // If a silent background download is already running and user tapped "Update/Install",
    // mark it to launch installation immediately as soon as download + SHA-256 finishes.
    if (phase == UpdatePhase.downloading || phase == UpdatePhase.verifying) {
      if (installAfter && !_installWhenDownloadFinishes) {
        _installWhenDownloadFinishes = true;
        statusMessage = '正在下载，完成后将自动安装…';
        _notifySafe();
      }
      return;
    }
    if (phase == UpdatePhase.installing) return;

    // Fast path: already downloaded & verified on disk -> install immediately in 0s!
    if (isReadyToInstall && downloadedFilePath != null) {
      final readyFile = File(downloadedFilePath!);
      if (await readyFile.exists()) {
        if (installAfter) {
          await _installDownloadedFile(readyFile, update);
        }
        return;
      }
      downloadedFilePath = null;
      downloadedVersionCode = null;
    }

    _installWhenDownloadFinishes = installAfter;
    phase = UpdatePhase.downloading;
    downloadedBytes = 0;
    totalBytes = update.sizeBytes;
    speedBps = 0;
    statusMessage = installAfter
        ? '正在通过私有云加速下载…'
        : '检测到新版本，正在后台自动下载…';
    _notifySafe();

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

      destFile = await _resolveInstallerFile(update);
      final targetDir = destFile.parent;
      if (!targetDir.existsSync()) {
        await targetDir.create(recursive: true);
      }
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
          _notifySafe();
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
      _notifySafe();

      if (serverSha != null && serverSha.trim().isNotEmpty) {
        final actualSha =
            await rust_sync.computeFileSha256(absPath: destFile.path);
        if (actualSha.toLowerCase() != serverSha.trim().toLowerCase()) {
          await destFile.delete();
          throw Exception('安装包 SHA-256 校验失败，已自动删除');
        }
      }

      downloadedFilePath = destFile.path;
      downloadedVersionCode = update.versionCode;

      if (_installWhenDownloadFinishes) {
        _installWhenDownloadFinishes = false;
        await _installDownloadedFile(destFile, update);
      } else {
        phase = UpdatePhase.readyToInstall;
        speedBps = 0;
        statusMessage = Platform.isWindows
            ? '已自动下载并校验完成，点击立即重启更新'
            : '已自动下载并校验完成，点击立即安装';
        _notifySafe();
        _emitReadyToInstallOnce(update);
      }
    } catch (e) {
      _installWhenDownloadFinishes = false;
      phase = UpdatePhase.error;
      speedBps = 0;
      statusMessage = '更新失败：${e.toString().replaceFirst('Exception: ', '')}';
      _notifySafe();
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _installDownloadedFile(
    File destFile,
    AvailableUpdateInfo update,
  ) async {
    phase = UpdatePhase.installing;
    speedBps = 0;
    statusMessage = Platform.isAndroid
        ? '正在唤起系统安装器…'
        : '正在应用便携版热更新并重启…';
    _notifySafe();

    try {
      if (Platform.isAndroid) {
        await _channel.invokeMethod<bool>('installApk', destFile.path);
        // Keep readyToInstall state so tapping again installs instantaneously without re-downloading
        downloadedFilePath = destFile.path;
        downloadedVersionCode = update.versionCode;
        phase = UpdatePhase.readyToInstall;
        statusMessage = '已调起安装器，请在系统界面点击「更新」';
        _notifySafe();
      } else if (Platform.isWindows) {
        await _applyWindowsPortableUpdate(destFile);
      }
    } catch (e) {
      phase = UpdatePhase.error;
      statusMessage = '安装失败：${e.toString().replaceFirst('Exception: ', '')}';
      _notifySafe();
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
