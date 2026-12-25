import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/features/sync/drop_thumb_cache.dart';
import 'package:aio/src/rust/api/sync.dart' as rust_sync;

class SyncController extends ChangeNotifier with WidgetsBindingObserver {
  static const _netChannel = MethodChannel('com.aio.media.aio/device_network');
  static const int _mobileLargeThresholdBytes = 5 * 1024 * 1024; // 5 MB

  final AioAppState appState;

  rust_sync.SyncStatusSnapshot status = rust_sync.SyncStatusSnapshot(
    running: false,
    phase: 'disconnected',
    wsConnected: false,
    nodeId: '',
    irohSecretKeyHex: '',
    activeTransfer: null,
    lastError: null,
    warning: null,
    lastSyncMs: 0,
    devices: const [],
    pendingOfflineItems: const [],
    transferTasks: const [],
    dropItems: const [],
    latestIncomingDropSeq: BigInt.zero,
    libraryChangedSeq: BigInt.zero,
    remoteStateRevision: BigInt.zero,
    remoteStateJson: null,
    activeDownloadCount: 0,
    activeUploadCount: 0,
    downloadDoneBytes: BigInt.zero,
    downloadTotalBytes: BigInt.zero,
    downloadRouteKind: '',
    uploadDoneBytes: BigInt.zero,
    uploadTotalBytes: BigInt.zero,
    uploadRouteKind: '',
    vaultIncomingSeq: BigInt.zero,
    vaultActiveDownloadCount: 0,
    vaultActiveUploadCount: 0,
    vaultDownloadDoneBytes: BigInt.zero,
    vaultDownloadTotalBytes: BigInt.zero,
    vaultUploadDoneBytes: BigInt.zero,
    vaultUploadTotalBytes: BigInt.zero,
  );

  Timer? _pollTimer;
  Duration _pollInterval = const Duration(seconds: 2);
  DateTime? _fastPollUntil;
  Timer? _pushDebounce;
  BigInt _lastLibrarySeq = BigInt.zero;
  BigInt _lastIncomingDropSeq = BigInt.zero;
  BigInt _lastVaultIncomingSeq = BigInt.zero;
  int _lastAppliedRemoteRev = 0;
  bool _busy = false;
  bool _suppressScanTrigger = false;
  bool _observerRegistered = false;
  int _lastMaxAutoPullBytes = 0;
  bool _reconcilingAutoName = false;
  DateTime? _lastNetEventAt;
  DateTime? _pausedAt;
  DateTime? _lastSyncShelfScanAt;
  bool _hasPendingGlobalStatePush = false;
  bool _wasWsConnected = false;
  String? _lastKeepAliveSig;
  DateTime? _lastKeepAlivePushAt;
  String? revokedNotice;
  final Set<String> _deletedDropIds = <String>{};
  bool _disposed = false;

  /// Fired whenever a brand-new incoming Quick Drop (text, image, or file) completes.
  void Function(rust_sync.DropTransferItem item)? onIncomingDropReceived;

  /// Fired ONLY when the local Vault is unlocked and a silent Vault transfer just arrived.
  void Function()? onVaultIncomingReceived;

  /// Increments ONLY when [status.running] or [status.pendingOfflineItems] actually
  /// changes, preventing NovelTab/ComicTab/MusicTab from rebuilding on 320ms transfer ticks.
  final ValueNotifier<int> pendingRevision = ValueNotifier<int>(0);

  SyncController(this.appState) {
    appState.onGlobalStateChanged = _schedulePushGlobalState;
    appState.onItemsDeleted = _handleLocalDelete;
    appState.onLibraryScanned = _handleLibraryScanned;
  }

  bool get isBusy => _busy;
  bool get isEnabled => appState.device.syncEnabled;
  bool get isRunning => status.running;
  bool get isOnline => status.running && status.wsConnected;
  int get totalPendingOffline => status.pendingOfflineItems.length;
  int get otherOnlineDevices =>
      status.devices.where((d) => !d.isSelf && d.online).length;
  List<rust_sync.SyncDeviceInfo> get otherDevices {
    final list = status.devices.where((d) => !d.isSelf).toList()
      ..sort((a, b) {
        final c = a.registeredAtMs.compareTo(b.registeredAtMs);
        if (c != 0) return c;
        return a.deviceId.compareTo(b.deviceId);
      });
    return list;
  }

  List<rust_sync.SyncTransferItem> get transferTasks => status.transferTasks;
  List<rust_sync.DropTransferItem> get dropItems => status.dropItems;
  bool isDropFileDeleted(String dropId) => _deletedDropIds.contains(dropId);
  File? dropThumbFile(String dropId) =>
      DropThumbCache.existingThumbFile(appState.configDirPath, dropId);

  void markDropFileDeleted(String dropId) {
    if (dropId.isEmpty) return;
    if (_deletedDropIds.add(dropId)) {
      DropDeletedStore.save(appState.configDirPath, _deletedDropIds);
      notifyListeners();
    }
  }

  void unmarkDropFileDeleted(String dropId) {
    if (dropId.isEmpty) return;
    if (_deletedDropIds.remove(dropId)) {
      DropDeletedStore.save(appState.configDirPath, _deletedDropIds);
      notifyListeners();
    }
  }

  /// Lazily verifies whether the local file referenced by [item] still exists on disk.
  /// If missing, immediately updates its persisted state to "已删除" and returns `false`.
  bool verifyDropFileExistsOrMarkDeleted(
    rust_sync.DropTransferItem item,
  ) {
    final path = item.localPath;
    if (path == null || path.isEmpty) {
      markDropFileDeleted(item.dropId);
      return false;
    }
    final exists = File(path).existsSync();
    if (exists) {
      unmarkDropFileDeleted(item.dropId);
      return true;
    }
    markDropFileDeleted(item.dropId);
    return false;
  }

  void _scheduleDropThumbnails(List<rust_sync.DropTransferItem> items) {
    final configDir = appState.configDirPath;
    if (configDir.isEmpty || items.isEmpty) return;
    for (final item in items) {
      if (item.kind != 'image') continue;
      final path = item.localPath;
      if (path == null || path.isEmpty) continue;
      if (DropThumbCache.existingThumbFile(configDir, item.dropId) != null) {
        continue;
      }
      unawaited(
        DropThumbCache.ensureThumbnail(
          configDir: configDir,
          dropId: item.dropId,
          sourcePath: path,
        ).then((created) {
          if (created && !_disposed) {
            notifyListeners();
          }
        }),
      );
    }
  }

  /// Immediately reconciles disk + Rust global Quick Drop history into [status]
  /// so opening `互联中心` never renders stale or missing records.
  void refreshDropHistoryNow() {
    final configDir = appState.configDirPath;
    try {
      if (configDir.isNotEmpty) {
        rust_sync.syncLoadDropHistory(configDir: configDir);
      }
      final next = rust_sync.syncGetStatus();
      _applyStatus(next);
      _scheduleDropThumbnails(next.dropItems);
      notifyListeners();
    } catch (_) {}
  }
  int get activeDropCount => status.dropItems
      .where((d) => d.state == 'waiting' || d.state == 'transferring')
      .length;
  bool get isDownloading => status.activeDownloadCount > 0;
  bool get isUploading => status.activeUploadCount > 0;
  bool get isVaultDownloading => status.vaultActiveDownloadCount > 0;
  bool get isVaultUploading => status.vaultActiveUploadCount > 0;
  double get downloadProgress {
    final total = status.downloadTotalBytes.toDouble();
    if (total <= 0) return 0.0;
    return (status.downloadDoneBytes.toDouble() / total).clamp(0.0, 1.0);
  }

  double get uploadProgress {
    final total = status.uploadTotalBytes.toDouble();
    if (total <= 0) return 0.0;
    return (status.uploadDoneBytes.toDouble() / total).clamp(0.0, 1.0);
  }

  double get vaultDownloadProgress {
    final total = status.vaultDownloadTotalBytes.toDouble();
    if (total <= 0) return 0.0;
    return (status.vaultDownloadDoneBytes.toDouble() / total).clamp(0.0, 1.0);
  }

  double get vaultUploadProgress {
    final total = status.vaultUploadTotalBytes.toDouble();
    if (total <= 0) return 0.0;
    return (status.vaultUploadDoneBytes.toDouble() / total).clamp(0.0, 1.0);
  }

  int get activeTransferCount => status.transferTasks
      .where((t) =>
          t.state == 'downloading' ||
          t.state == 'uploading' ||
          t.state == 'queued')
      .length;
  rust_sync.SyncTransferItem? get currentDownloadingTask {
    for (final t in status.transferTasks) {
      if (t.state == 'downloading') return t;
    }
    return null;
  }

  rust_sync.SyncTransferItem? get currentUploadingTask {
    for (final t in status.transferTasks) {
      if (t.state == 'uploading') return t;
    }
    return null;
  }

  List<rust_sync.PendingOfflineItem> pendingForCategory(String category) {
    if (!status.running) return const [];
    return status.pendingOfflineItems
        .where((item) => item.category == category)
        .toList();
  }

  /// Auto-derives default relay URL (`:18444`) from a coordinator URL (`:18443`).
  static String deriveDefaultRelayUrl(String serverUrl) {
    final trimmed = serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return '';
    final normalized =
        trimmed.startsWith('http://') || trimmed.startsWith('https://')
            ? trimmed
            : 'http://$trimmed';
    final uri = Uri.tryParse(normalized);
    if (uri == null || uri.host.isEmpty) return '';
    final scheme = uri.scheme.isEmpty ? 'http' : uri.scheme;
    if (uri.hasPort && uri.port == 18443) {
      return '$scheme://${uri.host}:18444';
    }
    return '$scheme://${uri.host}:18444';
  }

  static String normalizeServerUrl(String raw) {
    final trimmed = raw.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    return 'http://$trimmed';
  }

  /// Called silently AFTER frame #1 paints.
  /// Strictly respects manual opt-in: does NOTHING unless user already connected cloud sync.
  Future<void> initAfterFirstFrame() async {
    if (!_observerRegistered) {
      WidgetsBinding.instance.addObserver(this);
      _observerRegistered = true;
    }
    if (Platform.isAndroid) {
      _netChannel.setMethodCallHandler((call) async {
        if (call.method == 'networkChanged') {
          await _handleNetworkChanged();
        } else if (call.method == 'systemWake') {
          await _handleSystemWake();
        }
      });
    } else if (Platform.isWindows) {
      WindowChrome.setNetworkChangedHandler(() {
        _handleNetworkChanged();
      });
      WindowChrome.setTrayExitHandler(() async {
        if (status.running) {
          await rust_sync.syncStop().catchError((_) => false);
        }
      });
    }
    if (appState.device.deviceType.isEmpty) {
      await _detectAndApplyDeviceType();
    } else {
      unawaited(_detectAndApplyDeviceType());
    }
    _lastAppliedRemoteRev = appState.device.lastAppliedStateRevision;
    // Preload persisted Quick Drop history & lazy deleted-file markers so records work offline too
    if (appState.configDirPath.isNotEmpty) {
      _deletedDropIds
        ..clear()
        ..addAll(DropDeletedStore.load(appState.configDirPath));
      try {
        rust_sync.syncLoadDropHistory(configDir: appState.configDirPath);
        final snap = rust_sync.syncGetStatus();
        _applyStatus(snap);
        _scheduleDropThumbnails(snap.dropItems);
        notifyListeners();
      } catch (_) {}
    }
    if (appState.device.syncEnabled && appState.device.hasCloudConfig) {
      await _startEngine();
    }
  }

  Future<void> _detectAndApplyDeviceType() async {
    String detected = Platform.isWindows ? 'pc' : 'phone';
    if (Platform.isAndroid) {
      try {
        final raw = await _netChannel.invokeMethod<String>('getDeviceType');
        if (raw == 'tablet' || raw == 'phone') {
          detected = raw!;
        }
      } catch (_) {}
    }
    final d = appState.device;
    final needTypeUpdate = d.deviceType != detected;
    final needNameUpgrade = !d.deviceNameCustomized &&
        DeviceSettings.isAutoGeneratedName(d.deviceName) &&
        !d.deviceName.startsWith(
          detected == 'pc' ? '电脑' : (detected == 'tablet' ? '平板' : '手机'),
        );
    if (needTypeUpdate || needNameUpgrade) {
      await appState.updateDevice(
        d.copyWith(
          deviceType: detected,
          deviceName: needNameUpgrade
              ? DeviceSettings.defaultAutoNameForType(detected)
              : d.deviceName,
        ),
      );
    }
  }

  Future<void> _handleNetworkChanged() async {
    if (!appState.device.syncEnabled || !appState.device.hasCloudConfig) return;
    final now = DateTime.now();
    if (_lastNetEventAt != null &&
        now.difference(_lastNetEventAt!) < const Duration(milliseconds: 900)) {
      return;
    }
    _lastNetEventAt = now;

    if (!status.running) {
      await _startEngine();
      return;
    }
    final desiredLimit = await _computeMaxAutoPullBytes();
    if (desiredLimit != _lastMaxAutoPullBytes) {
      await _startEngine();
    } else {
      rust_sync.syncNetworkChanged();
      _boostStartupPolling();
      _pollOnce();
    }
  }

  Future<void> _handleSystemWake() async {
    if (!Platform.isAndroid) return;
    if (!appState.device.syncEnabled || !appState.device.hasCloudConfig) return;
    if (!status.running) {
      await _startEngine();
      return;
    }
    // Only kick network reset when the socket actually dropped during Doze/screen-off;
    // never disrupt an already healthy WebSocket connection.
    if (!status.wsConnected) {
      await _handleNetworkChanged();
    }
  }

  /// Immediately pushes the current Android foreground keep-alive service state.
  void syncKeepAliveState({bool force = true}) {
    _syncAndroidKeepAlive(force: force);
  }

  void _syncAndroidKeepAlive({bool force = false}) {
    if (!Platform.isAndroid) return;
    final shouldRun = status.running &&
        appState.device.syncEnabled &&
        appState.device.androidBackgroundKeepAlive;

    if (!shouldRun) {
      if (!force && _lastKeepAliveSig == 'off') return;
      _lastKeepAliveSig = 'off';
      _lastKeepAlivePushAt = DateTime.now();
      unawaited(
        _netChannel.invokeMethod<void>('updateSyncKeepAlive', {
          'enabled': false,
          'title': 'AiO',
          'text': '',
          'transferring': false,
        }).catchError((_) {}),
      );
      return;
    }

    final hasPublicDropTransfer =
        status.dropItems.any((d) => d.state == 'transferring');
    final hasPublicTransfer =
        isDownloading || isUploading || hasPublicDropTransfer;
    // Keep WakeLock/WifiLock active during silent Vault transfers too,
    // while keeping notification text 100% neutral (never mentioning Vault).
    final transferring =
        hasPublicTransfer || isVaultDownloading || isVaultUploading;

    final String text;
    if (isDownloading) {
      final pct = (downloadProgress * 100).round().clamp(0, 100);
      text = pct > 0 ? '正在同步下载… $pct%' : '正在同步下载…';
    } else if (isUploading) {
      final pct = (uploadProgress * 100).round().clamp(0, 100);
      text = pct > 0 ? '正在同步上传… $pct%' : '正在同步上传…';
    } else if (hasPublicDropTransfer) {
      text = '正在跨端传输文件…';
    } else if (status.wsConnected) {
      final peers = otherOnlineDevices;
      text = peers > 0 ? '云同步已连接 · $peers 台设备在线' : '云同步已连接';
    } else {
      text = '云同步连接中…';
    }

    final sig = 'on|$transferring|$text';
    if (!force && sig == _lastKeepAliveSig) return;

    // Throttle rapidly changing progress-percentage notification updates to >=1.2s
    // while letting discrete state changes (on/off, transferring, online/reconnecting) flush immediately.
    final prevWasSameTransferState = _lastKeepAliveSig != null &&
        _lastKeepAliveSig!.startsWith('on|$transferring|');
    if (!force &&
        hasPublicTransfer &&
        prevWasSameTransferState &&
        _lastKeepAlivePushAt != null &&
        DateTime.now().difference(_lastKeepAlivePushAt!) <
            const Duration(milliseconds: 1200)) {
      return;
    }

    _lastKeepAliveSig = sig;
    _lastKeepAlivePushAt = DateTime.now();
    unawaited(
      _netChannel.invokeMethod<void>('updateSyncKeepAlive', {
        'enabled': true,
        'title': 'AiO',
        'text': text,
        'transferring': transferring,
      }).catchError((_) {}),
    );
  }

  /// Renames this device locally and pushes the updated name to the coordinator in-place.
  /// Passing an empty string restores automatic sequential naming (e.g. 电脑 1 / 手机 1 / 平板 1).
  Future<void> renameSelfDevice(String rawName) async {
    final trimmed = rawName.trim();
    final d = appState.device;
    final bool customized;
    final String nextName;
    if (trimmed.isEmpty) {
      customized = false;
      nextName = _computeAutoNameForSelf(status.devices, d.effectiveDeviceType);
    } else {
      customized = true;
      nextName = trimmed;
    }
    await appState.updateDevice(
      d.copyWith(
        deviceName: nextName,
        deviceNameCustomized: customized,
      ),
    );
    if (status.running) {
      try {
        await rust_sync.syncUpdateDeviceName(name: nextName);
        status = rust_sync.syncGetStatus();
      } catch (_) {}
    }
    notifyListeners();
  }

  String _computeAutoNameForSelf(
    List<rust_sync.SyncDeviceInfo> devices,
    String selfType,
  ) {
    final sameType = devices
        .where((dev) => dev.deviceType == selfType)
        .toList()
      ..sort((a, b) {
        final c = a.registeredAtMs.compareTo(b.registeredAtMs);
        if (c != 0) return c;
        return a.deviceId.compareTo(b.deviceId);
      });
    final idx = sameType.indexWhere((dev) => dev.isSelf);
    final ordinal = idx >= 0 ? idx + 1 : 1;
    return DeviceSettings.defaultAutoNameForType(selfType, index: ordinal);
  }

  Future<void> _reconcileAutoDeviceName(
    List<rust_sync.SyncDeviceInfo> devices,
  ) async {
    if (_reconcilingAutoName) return;
    final d = appState.device;
    if (d.deviceNameCustomized || devices.isEmpty) return;
    final selfExists = devices.any((dev) => dev.isSelf);
    if (!selfExists) return;
    final desired = _computeAutoNameForSelf(devices, d.effectiveDeviceType);
    if (desired == d.deviceName) return;

    _reconcilingAutoName = true;
    try {
      await appState.updateDevice(
        appState.device.copyWith(
          deviceName: desired,
          deviceNameCustomized: false,
        ),
      );
      if (status.running) {
        await rust_sync.syncUpdateDeviceName(name: desired);
      }
    } catch (_) {
    } finally {
      _reconcilingAutoName = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _pausedAt = DateTime.now();
    } else if (state == AppLifecycleState.resumed &&
        appState.device.syncEnabled &&
        appState.device.hasCloudConfig) {
      _handleAppResumed();
    } else if (state == AppLifecycleState.detached && status.running) {
      rust_sync.syncStop().catchError((_) => false);
      _stopAndroidKeepAliveNow();
    }
  }

  void _stopAndroidKeepAliveNow() {
    if (!Platform.isAndroid) return;
    _lastKeepAliveSig = 'off';
    _lastKeepAlivePushAt = DateTime.now();
    unawaited(
      _netChannel.invokeMethod<void>('updateSyncKeepAlive', {
        'enabled': false,
        'title': 'AiO',
        'text': '',
        'transferring': false,
      }).catchError((_) {}),
    );
  }

  Future<void> _handleAppResumed() async {
    final bgDuration =
        _pausedAt != null ? DateTime.now().difference(_pausedAt!) : Duration.zero;
    _pausedAt = null;
    final desiredLimit = await _computeMaxAutoPullBytes();
    if (status.running && desiredLimit != _lastMaxAutoPullBytes) {
      await _startEngine();
    } else if (status.running) {
      if (Platform.isAndroid &&
          (!status.wsConnected || bgDuration >= const Duration(seconds: 10))) {
        // Android Doze/background sleep frequently drops NAT & relay sockets silently;
        // reset HTTP/QUIC pools & refresh iroh relay immediately on resume.
        rust_sync.syncNetworkChanged();
        _boostStartupPolling();
        refreshDropHistoryNow();
        _pollOnce();
      } else {
        triggerNow();
      }
      _syncAndroidKeepAlive(force: true);
    } else {
      await _startEngine();
    }
  }

  Future<int> _computeMaxAutoPullBytes() async {
    if (!Platform.isAndroid || !appState.device.wifiOnlyLargeSync) return 0;
    try {
      final metered = await _netChannel.invokeMethod<bool>('isMetered');
      return metered == true ? _mobileLargeThresholdBytes : 0;
    } catch (_) {
      return 0;
    }
  }

  Future<rust_sync.ServerHealthInfo> testServer(
    String serverUrl,
    String relayUrl,
  ) {
    final s = normalizeServerUrl(serverUrl);
    final r = relayUrl.trim().isEmpty
        ? deriveDefaultRelayUrl(s)
        : normalizeServerUrl(relayUrl);
    return rust_sync.syncTestServer(serverUrl: s, relayUrl: r);
  }

  /// Connects this device manually to a private AiO coordinator + relay.
  /// Generates a brand new 256-bit E2EE family key if none is provided.
  Future<void> connectManual({
    required String serverUrl,
    String? relayUrl,
    String? familyKey,
  }) async {
    final s = normalizeServerUrl(serverUrl);
    final r = (relayUrl == null || relayUrl.trim().isEmpty)
        ? deriveDefaultRelayUrl(s)
        : normalizeServerUrl(relayUrl);
    if (s.isEmpty || r.isEmpty) {
      throw Exception('请输入有效的服务器地址');
    }

    _busy = true;
    revokedNotice = null;
    notifyListeners();
    try {
      final health = await rust_sync.syncTestServer(serverUrl: s, relayUrl: r);
      if (!health.coordinatorOk) {
        throw Exception(health.message);
      }

      final key = (familyKey != null && familyKey.trim().isNotEmpty)
          ? familyKey.trim()
          : rust_sync.syncGenerateFamilyKey();

      final prevDevice = appState.device;
      await appState.updateDevice(
        prevDevice.copyWith(
          syncEnabled: true,
          syncServerUrl: s,
          syncRelayUrl: r,
          familyKey: key,
        ),
      );

      try {
        await _startEngine(forceRejoin: true);
      } catch (_) {
        // Roll back syncEnabled cleanly so the badge never gets stuck in "重连中"
        await appState.updateDevice(
          appState.device.copyWith(syncEnabled: false),
        );
        rethrow;
      }
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Joins an existing device's private cloud using an `aio://pair?...` code.
  Future<void> connectWithPairingCode(String pairingUri) async {
    final bundle = rust_sync.syncParsePairingUri(uri: pairingUri.trim());
    await connectManual(
      serverUrl: bundle.serverUrl,
      relayUrl: bundle.relayUrl,
      familyKey: bundle.familyKey,
    );
  }

  String buildPairingUri() {
    final d = appState.device;
    if (!d.hasCloudConfig) return '';
    return rust_sync.syncBuildPairingUri(
      serverUrl: d.syncServerUrl,
      relayUrl: d.syncRelayUrl,
      familyKey: d.familyKey,
    );
  }

  /// Removes a paired device (e.g., an abandoned portable PC install) from the cloud room.
  Future<void> removeDevice(String deviceId) async {
    await rust_sync.syncRemoveDevice(deviceId: deviceId);
    status = rust_sync.syncGetStatus();
    notifyListeners();
  }

  /// Cleanly disconnects from the private cloud and returns to 100% pure local mode.
  /// When [forgetConfig] is true, also deregisters this device from the coordinator room.
  Future<void> disconnect({bool forgetConfig = false}) async {
    _busy = true;
    notifyListeners();
    try {
      _pollTimer?.cancel();
      _pollTimer = null;
      _fastPollUntil = null;
      _pushDebounce?.cancel();
      _pushDebounce = null;
      if (forgetConfig &&
          status.running &&
          appState.device.deviceId.isNotEmpty) {
        try {
          await rust_sync.syncRemoveDevice(deviceId: appState.device.deviceId);
        } catch (_) {}
      }
      await rust_sync.syncStop();
      _applyStatus(rust_sync.syncGetStatus());
      await appState.updateDevice(
        appState.device.copyWith(
          syncEnabled: false,
          syncServerUrl: forgetConfig ? '' : appState.device.syncServerUrl,
          syncRelayUrl: forgetConfig ? '' : appState.device.syncRelayUrl,
          familyKey: forgetConfig ? '' : appState.device.familyKey,
        ),
      );
      _syncAndroidKeepAlive(force: true);
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Re-applies sync engine settings when user toggles categories, device name, or library path.
  Future<void> reloadIfRunning() async {
    if (!appState.device.syncEnabled || !appState.device.hasCloudConfig) return;
    await _startEngine();
  }

  void triggerNow() {
    if (!status.running) {
      refreshDropHistoryNow();
      return;
    }
    rust_sync.syncTriggerNow();
    if (!status.wsConnected) {
      _boostStartupPolling();
    }
    refreshDropHistoryNow();
    _pollOnce();
  }

  void clearCompletedTransfers() {
    rust_sync.syncClearCompleted();
    status = rust_sync.syncGetStatus();
    notifyListeners();
  }

  Future<rust_sync.DropTransferItem> sendDropText({
    required List<String> targetDeviceIds,
    required String text,
  }) async {
    final item = await rust_sync.syncDropSendText(
      targetDeviceIds: targetDeviceIds,
      text: text,
    );
    _applyStatus(rust_sync.syncGetStatus());
    notifyListeners();
    return item;
  }

  Future<List<rust_sync.DropTransferItem>> sendDropFiles({
    required List<String> targetDeviceIds,
    required List<String> absPaths,
  }) async {
    final items = await rust_sync.syncDropSendFiles(
      targetDeviceIds: targetDeviceIds,
      absPaths: absPaths,
    );
    // Persist sender-side lightweight image preview thumbnails right away while source/cache files exist
    final configDir = appState.configDirPath;
    if (configDir.isNotEmpty) {
      final thumbJobs = <Future<bool>>[];
      for (final item in items) {
        if (item.kind == 'image' &&
            item.localPath != null &&
            item.localPath!.isNotEmpty) {
          thumbJobs.add(
            DropThumbCache.ensureThumbnail(
              configDir: configDir,
              dropId: item.dropId,
              sourcePath: item.localPath!,
            ),
          );
        }
      }
      if (thumbJobs.isNotEmpty) {
        await Future.wait(thumbJobs);
      }
    }
    _applyStatus(rust_sync.syncGetStatus());
    notifyListeners();
    return items;
  }

  Future<void> sendVaultItem({
    required String category,
    required String itemId,
    required List<String> targetDeviceIds,
  }) async {
    await rust_sync.syncVaultDropSend(
      category: category,
      itemId: itemId,
      targetDeviceIds: targetDeviceIds,
    );
    if (status.running) {
      _startPolling(const Duration(milliseconds: 320));
    }
    await _pollOnce();
  }

  Future<void> cancelDrop(String dropId) async {
    await rust_sync.syncDropCancel(dropId: dropId);
    DropThumbCache.forgetThumb(appState.configDirPath, dropId: dropId);
    if (_deletedDropIds.remove(dropId)) {
      DropDeletedStore.save(appState.configDirPath, _deletedDropIds);
    }
    _applyStatus(rust_sync.syncGetStatus());
    notifyListeners();
  }

  void clearDropHistory({String? dropId}) {
    rust_sync.syncDropClearHistory(
      configDir: appState.configDirPath,
      dropId: dropId,
    );
    final next = rust_sync.syncGetStatus();
    DropThumbCache.forgetThumb(appState.configDirPath, dropId: dropId);
    if (dropId != null && dropId.isNotEmpty) {
      if (_deletedDropIds.remove(dropId)) {
        DropDeletedStore.save(appState.configDirPath, _deletedDropIds);
      }
    } else {
      final remainingIds = next.dropItems.map((e) => e.dropId).toSet();
      final before = _deletedDropIds.length;
      _deletedDropIds.retainAll(remainingIds);
      if (_deletedDropIds.length != before) {
        DropDeletedStore.save(appState.configDirPath, _deletedDropIds);
      }
    }
    _applyStatus(next);
    notifyListeners();
  }

  Future<void> _startEngine({bool forceRejoin = false}) async {
    final d = appState.device;
    final g = appState.global;
    final libRoot = appState.resolvedLibraryRootPath;
    final configDir = appState.configDirPath;
    if (libRoot.isEmpty || configDir.isEmpty || !d.hasCloudConfig) return;

    final maxPullBytes = await _computeMaxAutoPullBytes();
    _lastMaxAutoPullBytes = maxPullBytes;

    final snap = await rust_sync.syncStart(
      config: rust_sync.SyncStartConfig(
        deviceId: d.deviceId,
        deviceName: d.deviceName,
        deviceType: d.effectiveDeviceType,
        irohSecretKeyHex: d.irohSecretKeyHex,
        serverUrl: d.syncServerUrl,
        relayUrl: d.syncRelayUrl,
        familyKey: d.familyKey,
        libraryRoot: libRoot,
        configDir: configDir,
        subscribedCategories: d.subscribedCategories,
        syncDeleteEnabled: g.syncDeleteEnabled,
        useLocalTrash: g.useLocalTrash,
        lastAppliedStateRevision: BigInt.from(d.lastAppliedStateRevision),
        maxAutoPullBytes: BigInt.from(maxPullBytes),
        forceRejoin: forceRejoin,
      ),
    );

    _applyStatus(snap);
    _lastLibrarySeq = snap.libraryChangedSeq;
    _lastIncomingDropSeq = snap.latestIncomingDropSeq;
    _lastVaultIncomingSeq = snap.vaultIncomingSeq;
    _scheduleDropThumbnails(snap.dropItems);

    // Persist newly generated stable Ed25519 iroh identity key locally
    if (snap.irohSecretKeyHex.isNotEmpty &&
        snap.irohSecretKeyHex != d.irohSecretKeyHex) {
      await appState.updateDevice(
        appState.device.copyWith(irohSecretKeyHex: snap.irohSecretKeyHex),
      );
    }

    _boostStartupPolling();
    _syncAndroidKeepAlive(force: true);
    notifyListeners();
  }

  /// Temporarily polls at 120ms right after engine start or reconnect so the UI reflects
  /// coordinator registration & WebSocket readiness within ~100-200ms instead of waiting 2s.
  void _boostStartupPolling([Duration window = const Duration(seconds: 6)]) {
    _fastPollUntil = DateTime.now().add(window);
    _startPolling(const Duration(milliseconds: 120));
  }

  void _startPolling([Duration interval = const Duration(seconds: 2)]) {
    if (_pollTimer != null && _pollInterval == interval) return;
    _pollTimer?.cancel();
    _pollInterval = interval;
    _pollTimer = Timer.periodic(interval, (_) => _pollOnce());
  }

  Future<void> _pollOnce() async {
    if (_disposed) return;
    late final rust_sync.SyncStatusSnapshot next;
    try {
      next = rust_sync.syncGetStatus();
    } catch (_) {
      return;
    }
    final dropsChanged = _dropsChanged(status.dropItems, next.dropItems);
    final changed = next.running != status.running ||
        next.phase != status.phase ||
        next.wsConnected != status.wsConnected ||
        next.activeTransfer != status.activeTransfer ||
        next.lastError != status.lastError ||
        next.warning != status.warning ||
        next.lastSyncMs != status.lastSyncMs ||
        next.devices.length != status.devices.length ||
        next.pendingOfflineItems.length != status.pendingOfflineItems.length ||
        next.libraryChangedSeq != status.libraryChangedSeq ||
        next.latestIncomingDropSeq != status.latestIncomingDropSeq ||
        next.remoteStateRevision != status.remoteStateRevision ||
        next.activeDownloadCount != status.activeDownloadCount ||
        next.activeUploadCount != status.activeUploadCount ||
        next.downloadDoneBytes != status.downloadDoneBytes ||
        next.downloadTotalBytes != status.downloadTotalBytes ||
        next.downloadRouteKind != status.downloadRouteKind ||
        next.uploadDoneBytes != status.uploadDoneBytes ||
        next.uploadTotalBytes != status.uploadTotalBytes ||
        next.uploadRouteKind != status.uploadRouteKind ||
        next.vaultIncomingSeq != status.vaultIncomingSeq ||
        next.vaultActiveDownloadCount != status.vaultActiveDownloadCount ||
        next.vaultActiveUploadCount != status.vaultActiveUploadCount ||
        next.vaultDownloadDoneBytes != status.vaultDownloadDoneBytes ||
        next.vaultDownloadTotalBytes != status.vaultDownloadTotalBytes ||
        next.vaultUploadDoneBytes != status.vaultUploadDoneBytes ||
        next.vaultUploadTotalBytes != status.vaultUploadTotalBytes ||
        _devicesStateChanged(status.devices, next.devices) ||
        _transfersChanged(status.transferTasks, next.transferTasks) ||
        dropsChanged;

    _applyStatus(next);

    // Notify listeners IMMEDIATELY before any async scan/merge/callback so UI never stalls or drops updates!
    if (changed) {
      notifyListeners();
    }
    if (dropsChanged || next.latestIncomingDropSeq > _lastIncomingDropSeq) {
      _scheduleDropThumbnails(next.dropItems);
    }

    // If this device was revoked/deregistered by another device, shut down cleanly without zombie reconnect
    if (next.phase == 'revoked' && appState.device.syncEnabled) {
      _pollTimer?.cancel();
      _pollTimer = null;
      _fastPollUntil = null;
      _pushDebounce?.cancel();
      _pushDebounce = null;
      revokedNotice = next.lastError ?? '本机已被其他设备注销';
      await appState.updateDevice(
        appState.device.copyWith(syncEnabled: false),
      );
      _syncAndroidKeepAlive(force: true);
      if (!_disposed) notifyListeners();
      return;
    }

    _syncAndroidKeepAlive();

    // Adaptive polling:
    // - 120ms during initial startup/reconnect burst so green ring & devices appear instantly
    // - 400ms while still disconnected/reconnecting after the initial burst
    // - 320ms during active uploads/downloads for smooth progress ring
    // - 2s once connected & idle
    if (next.running) {
      final hasActiveDropTransfer =
          next.dropItems.any((d) => d.state == 'transferring');
      final hasActiveTraffic = next.phase == 'syncing' ||
          next.activeDownloadCount > 0 ||
          next.activeUploadCount > 0 ||
          next.vaultActiveDownloadCount > 0 ||
          next.vaultActiveUploadCount > 0 ||
          hasActiveDropTransfer;
      final isConnecting = next.phase == 'connecting' || !next.wsConnected;
      final inFastWindow = _fastPollUntil != null &&
          DateTime.now().isBefore(_fastPollUntil!);
      final stillHydrating =
          isConnecting || (inFastWindow && next.devices.isEmpty);
      if (!stillHydrating && next.wsConnected && next.devices.isNotEmpty) {
        _fastPollUntil = null;
      }
      final Duration desired;
      if (stillHydrating && inFastWindow) {
        desired = const Duration(milliseconds: 120);
      } else if (isConnecting) {
        desired = const Duration(milliseconds: 400);
      } else if (hasActiveTraffic) {
        desired = const Duration(milliseconds: 320);
      } else {
        desired = const Duration(seconds: 2);
      }
      if (_pollInterval != desired) {
        _startPolling(desired);
      }
    }

    // 0. If a brand-new incoming Quick Drop finished arriving, fire non-blocking toast callback
    if (next.latestIncomingDropSeq > _lastIncomingDropSeq) {
      _lastIncomingDropSeq = next.latestIncomingDropSeq;
      rust_sync.DropTransferItem? newestIncoming;
      for (final item in next.dropItems) {
        if (item.direction == 'incoming' && item.state == 'completed') {
          if (newestIncoming == null ||
              item.updatedAtMs > newestIncoming.updatedAtMs) {
            newestIncoming = item;
          }
        }
      }
      if (newestIncoming != null) {
        try {
          onIncomingDropReceived?.call(newestIncoming);
        } catch (_) {}
      }
    }

    // 0b. If a silent Vault transfer arrived while Vault is unlocked, refresh Vault shelf quietly
    if (next.vaultIncomingSeq > _lastVaultIncomingSeq) {
      _lastVaultIncomingSeq = next.vaultIncomingSeq;
      if (appState.isVaultUnlocked) {
        try {
          await appState.refreshVaultLibrary();
          onVaultIncomingReceived?.call();
        } catch (_) {}
      }
    }

    // 1. If files were pulled or deleted by sync, silently refresh the local shelf.
    //    During large bulk downloads (e.g. a 900-chapter comic), throttle shelf rescans to at
    //    most once every 3s so we never thrash disk or wipe cover caches 900 times, then flush
    //    immediately the instant the download batch completes.
    if (next.libraryChangedSeq > _lastLibrarySeq) {
      final now = DateTime.now();
      final bulkDownloading = next.activeDownloadCount > 0;
      final due = !bulkDownloading ||
          _lastSyncShelfScanAt == null ||
          now.difference(_lastSyncShelfScanAt!) >= const Duration(seconds: 3);
      if (due) {
        _lastLibrarySeq = next.libraryChangedSeq;
        _lastSyncShelfScanAt = now;
        _suppressScanTrigger = true;
        try {
          if (!bulkDownloading) {
            appState.clearCoverMemoryCache();
          }
          await appState.scanLibrary(silent: true);
        } catch (_) {
        } finally {
          _suppressScanTrigger = false;
        }
      }
    }

    // 1b. If a previous global-state push failed while offline/reconnecting, retry immediately
    //     once the WebSocket coordinator connection comes back online.
    final reconnected = next.wsConnected && !_wasWsConnected;
    _wasWsConnected = next.wsConnected;
    if (reconnected && _hasPendingGlobalStatePush) {
      _schedulePushGlobalState();
    }

    // 2. If newer global settings / progress / playlists arrived from another device, merge cleanly
    final remoteRev = next.remoteStateRevision.toInt();
    if (remoteRev > _lastAppliedRemoteRev && next.remoteStateJson != null) {
      _lastAppliedRemoteRev = remoteRev;
      try {
        await appState.mergeRemoteGlobalSyncBundleJson(
          next.remoteStateJson!,
          remoteRev,
        );
      } catch (_) {}
    }

    // 3. Auto-number device name by type & registration order (电脑 1 / 手机 1 / 平板 1 / 平板 2) unless user customized it
    if (next.devices.isNotEmpty && !appState.device.deviceNameCustomized) {
      unawaited(_reconcileAutoDeviceName(next.devices));
    }
  }

  bool _dropsChanged(
    List<rust_sync.DropTransferItem> a,
    List<rust_sync.DropTransferItem> b,
  ) {
    if (a.length != b.length) return true;
    for (var i = 0; i < a.length; i++) {
      if (a[i].dropId != b[i].dropId ||
          a[i].direction != b[i].direction ||
          a[i].title != b[i].title ||
          a[i].localPath != b[i].localPath ||
          a[i].state != b[i].state ||
          a[i].transferredBytes != b[i].transferredBytes ||
          a[i].totalBytes != b[i].totalBytes ||
          a[i].speedBps != b[i].speedBps ||
          a[i].routeKind != b[i].routeKind ||
          a[i].ackedDeviceIds.length != b[i].ackedDeviceIds.length ||
          a[i].targetDeviceNames.length != b[i].targetDeviceNames.length ||
          a[i].error != b[i].error ||
          a[i].updatedAtMs != b[i].updatedAtMs) {
        return true;
      }
    }
    return false;
  }

  bool _transfersChanged(
    List<rust_sync.SyncTransferItem> a,
    List<rust_sync.SyncTransferItem> b,
  ) {
    if (a.length != b.length) return true;
    for (var i = 0; i < a.length; i++) {
      if (a[i].itemId != b[i].itemId ||
          a[i].direction != b[i].direction ||
          a[i].state != b[i].state ||
          a[i].transferredBytes != b[i].transferredBytes ||
          a[i].totalBytes != b[i].totalBytes ||
          a[i].speedBps != b[i].speedBps ||
          a[i].routeKind != b[i].routeKind ||
          a[i].error != b[i].error) {
        return true;
      }
    }
    return false;
  }

  void _applyStatus(rust_sync.SyncStatusSnapshot next) {
    final pendingChanged = next.running != status.running ||
        _pendingItemsChanged(status.pendingOfflineItems, next.pendingOfflineItems);
    status = next;
    if (pendingChanged) {
      pendingRevision.value = pendingRevision.value + 1;
    }
  }

  bool _pendingItemsChanged(
    List<rust_sync.PendingOfflineItem> a,
    List<rust_sync.PendingOfflineItem> b,
  ) {
    if (a.length != b.length) return true;
    for (var i = 0; i < a.length; i++) {
      if (a[i].relPath != b[i].relPath ||
          a[i].category != b[i].category ||
          a[i].sizeBytes != b[i].sizeBytes) {
        return true;
      }
    }
    return false;
  }

  bool _devicesStateChanged(
    List<rust_sync.SyncDeviceInfo> a,
    List<rust_sync.SyncDeviceInfo> b,
  ) {
    if (a.length != b.length) return true;
    for (var i = 0; i < a.length; i++) {
      if (a[i].deviceId != b[i].deviceId ||
          a[i].deviceType != b[i].deviceType ||
          a[i].online != b[i].online ||
          a[i].registeredAtMs != b[i].registeredAtMs ||
          a[i].name != b[i].name) {
        return true;
      }
    }
    return false;
  }

  void _schedulePushGlobalState() {
    _hasPendingGlobalStatePush = true;
    if (!status.running) return;
    _pushDebounce?.cancel();
    _pushDebounce = Timer(const Duration(milliseconds: 1200), () async {
      if (!status.running) return;
      try {
        final bundle = appState.exportGlobalSyncBundleJson();
        final newRev = await rust_sync.syncPushGlobalState(
          jsonPayload: bundle,
          knownRevision: BigInt.from(appState.device.lastAppliedStateRevision),
        );
        _hasPendingGlobalStatePush = false;
        final revInt = newRev.toInt();
        if (revInt > _lastAppliedRemoteRev) {
          _lastAppliedRemoteRev = revInt;
        }
        if (revInt > appState.device.lastAppliedStateRevision) {
          await appState.updateDevice(
            appState.device.copyWith(lastAppliedStateRevision: revInt),
          );
        }
      } catch (_) {
        // `_hasPendingGlobalStatePush` stays true -> automatically retried upon reconnect
      }
    });
  }

  Future<void> _handleLocalDelete(List<String> relPaths) async {
    if (!status.running || relPaths.isEmpty) return;
    try {
      await rust_sync.syncEmitDelete(relPaths: relPaths);
    } catch (_) {}
  }

  void _handleLibraryScanned() {
    if (_suppressScanTrigger || !status.running) return;
    rust_sync.syncTriggerNow();
  }

  @override
  void dispose() {
    _disposed = true;
    if (Platform.isAndroid) {
      _stopAndroidKeepAliveNow();
      _netChannel.setMethodCallHandler(null);
    } else if (Platform.isWindows) {
      WindowChrome.setNetworkChangedHandler(null);
      WindowChrome.setTrayExitHandler(null);
    }
    if (_observerRegistered) {
      WidgetsBinding.instance.removeObserver(this);
      _observerRegistered = false;
    }
    _pollTimer?.cancel();
    _pushDebounce?.cancel();
    pendingRevision.dispose();
    super.dispose();
  }
}
