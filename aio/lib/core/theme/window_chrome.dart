import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Result of asking the OS credential layer (Windows DPAPI / Android Keystore)
/// to unseal a persisted Vault session blob on app startup.
enum VaultSessionUnsealStatus {
  /// Decryption succeeded and [VaultSessionUnsealResult.bytes] holds a mutable copy.
  ok,

  /// The native MethodChannel is not yet attached or threw a transient platform error.
  /// Callers MUST keep `vault_session.bin` intact and retry later.
  channelUnavailable,

  /// The native handler ran and reported the blob could not be unsealed (e.g. corrupt
  /// file, key cleared, or copied from a different OS user/device).
  failed,
}

class VaultSessionUnsealResult {
  final VaultSessionUnsealStatus status;
  final Uint8List? bytes;

  const VaultSessionUnsealResult.ok(Uint8List data)
      : status = VaultSessionUnsealStatus.ok,
        bytes = data;

  const VaultSessionUnsealResult.channelUnavailable()
      : status = VaultSessionUnsealStatus.channelUnavailable,
        bytes = null;

  const VaultSessionUnsealResult.failed()
      : status = VaultSessionUnsealStatus.failed,
        bytes = null;
}

class _ChromeSpec {
  final bool isDark;
  final Color bg;
  final Color text;
  final Color? border;

  const _ChromeSpec({
    required this.isDark,
    required this.bg,
    required this.text,
    this.border,
  });
}

class _ScopedChrome {
  final Object token;
  _ChromeSpec spec;

  _ScopedChrome(this.token, this.spec);
}

/// Synchronizes Windows 11 DWM native title bar colors seamlessly with the current
/// app theme or active reader canvas, and handles Windows Clipboard History (Win+V)
/// synthetic paste forwarding. Zero-cost no-op on Android.
class WindowChrome {
  static const _channel = MethodChannel('com.aio.media.aio/window_chrome');
  static const _androidChannel = MethodChannel('com.aio.media.aio/device_network');
  static String? _lastSignature;
  static bool? _lastMinimizeToTray;
  static bool? _lastAndroidSecureFlag;
  static bool _immersive = false;
  static bool _initialized = false;
  static _ChromeSpec? _baseSpec;
  static final List<_ScopedChrome> _scopes = [];

  /// Tracks whether the active topmost page is dark so Windows integrated
  /// transparent caption controls automatically pick light/dark icons.
  static final ValueNotifier<bool> isDarkNotifier = ValueNotifier<bool>(true);

  /// Tracks whether the Windows host window is currently maximized.
  static final ValueNotifier<bool> isMaximizedNotifier =
      ValueNotifier<bool>(false);

  /// Tracks whether the Windows host window is currently active/focused.
  static final ValueNotifier<bool> isFocusedNotifier =
      ValueNotifier<bool>(true);

  /// Tracks whether the host window is currently visible and not minimized/hidden to tray.
  /// When `false`, all UI tickers, spectrum bars, karaoke sweeps, and position rebuilds sleep (0% GPU).
  static final ValueNotifier<bool> isRenderActiveNotifier =
      ValueNotifier<bool>(true);

  @visibleForTesting
  static Color? get activeBgColorForTest =>
      _scopes.isNotEmpty ? _scopes.last.spec.bg : _baseSpec?.bg;

  @visibleForTesting
  static void resetScopesForTest() {
    _scopes.clear();
    _baseSpec = null;
    _lastSignature = null;
  }

  static bool get isImmersive => _immersive;
  static Future<void> Function()? _onTrayExit;
  static VoidCallback? _onNetworkChanged;
  static void Function(int timestampUs)? _onFramePacerTick;

  static void setTrayExitHandler(Future<void> Function()? handler) {
    _onTrayExit = handler;
    ensureInitialized();
  }

  static void setNetworkChangedHandler(VoidCallback? handler) {
    _onNetworkChanged = handler;
    ensureInitialized();
  }

  static void setFramePacerTickHandler(
    void Function(int timestampUs)? handler,
  ) {
    _onFramePacerTick = handler;
    ensureInitialized();
  }

  /// Toggles Windows native DWM VBlank-locked 60 FPS frame pacer.
  /// Returns `true` if handled natively by Windows runner, or `false` on
  /// non-Windows / headless widget test environments.
  static Future<bool> setFramePacerActive(bool active) async {
    if (!Platform.isWindows) return false;
    ensureInitialized();
    try {
      final ok = await _channel.invokeMethod<bool>(
        'setFramePacerActive',
        active,
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static void ensureInitialized() {
    if (!Platform.isWindows || _initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'syntheticPaste') {
        final ctx = FocusManager.instance.primaryFocus?.context;
        if (ctx != null && ctx.mounted) {
          Actions.maybeInvoke<PasteTextIntent>(
            ctx,
            const PasteTextIntent(SelectionChangedCause.keyboard),
          );
        }
      } else if (call.method == 'trayExit') {
        try {
          await _onTrayExit?.call();
        } catch (_) {}
        try {
          await _channel.invokeMethod<void>('finishExit');
        } catch (_) {}
      } else if (call.method == 'networkChanged') {
        _onNetworkChanged?.call();
      } else if (call.method == 'windowMaximizedChanged') {
        isMaximizedNotifier.value = call.arguments == true;
      } else if (call.method == 'windowFocusChanged') {
        isFocusedNotifier.value = call.arguments == true;
      } else if (call.method == 'windowRenderActiveChanged') {
        isRenderActiveNotifier.value = call.arguments == true;
      } else if (call.method == 'framePacerTick') {
        final ts = (call.arguments as num?)?.toInt() ?? 0;
        _onFramePacerTick?.call(ts);
      }
    });
    _channel.invokeMethod<bool>('isWindowMaximized').then((v) {
      if (v != null) isMaximizedNotifier.value = v;
    }).catchError((_) {});
  }

  static Future<void> startWindowDrag() async {
    if (!Platform.isWindows) return;
    ensureInitialized();
    try {
      await _channel.invokeMethod<void>('startWindowDrag');
    } catch (_) {}
  }

  static Future<void> minimizeWindow() async {
    if (!Platform.isWindows) return;
    ensureInitialized();
    try {
      await _channel.invokeMethod<void>('windowMinimize');
    } catch (_) {}
  }

  static Future<void> toggleMaximizeWindow() async {
    if (!Platform.isWindows) return;
    ensureInitialized();
    try {
      await _channel.invokeMethod<void>('windowToggleMaximize');
    } catch (_) {}
  }

  static Future<void> closeWindow() async {
    if (!Platform.isWindows) return;
    ensureInitialized();
    try {
      await _channel.invokeMethod<void>('windowClose');
    } catch (_) {}
  }

  static Future<void> syncMinimizeToTray(bool enabled) async {
    if (!Platform.isWindows) return;
    ensureInitialized();
    if (_lastMinimizeToTray == enabled) return;
    _lastMinimizeToTray = enabled;
    try {
      await _channel.invokeMethod<void>('setMinimizeToTray', enabled);
    } catch (_) {}
  }

  static Future<void> prepareExit() async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('prepareExit');
    } catch (_) {}
  }

  static Future<bool> getAutoStart() async {
    if (!Platform.isWindows) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('getAutoStart');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> setAutoStart(bool enabled) async {
    if (!Platform.isWindows) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('setAutoStart', enabled);
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setKeepScreenOn(bool enabled) async {
    try {
      if (Platform.isAndroid) {
        await _androidChannel.invokeMethod<void>('setKeepScreenOn', enabled);
      } else if (Platform.isWindows) {
        await _channel.invokeMethod<void>('setKeepScreenOn', enabled);
      }
    } catch (_) {}
  }

  /// Toggles Android true immersive fullscreen (hides system status & nav bars with swipe-to-peek).
  static Future<void> setImmersive(bool enabled) async {
    if (!Platform.isAndroid) return;
    if (_immersive == enabled) return;
    _immersive = enabled;
    try {
      await SystemChrome.setEnabledSystemUIMode(
        enabled ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      );
      await _androidChannel.invokeMethod<void>('setImmersive', enabled);
    } catch (_) {}
  }

  /// Queries Android's stable physical system bar insets (`getInsetsIgnoringVisibility`)
  /// in logical dp so non-immersive routes keep their exact top/bottom reservations even
  /// while an immersive reader is active on top.
  static Future<EdgeInsets?> getStableSystemBarInsets() async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _androidChannel.invokeMapMethod<String, dynamic>(
        'getStableSystemBarInsets',
      );
      if (raw == null) return null;
      return EdgeInsets.fromLTRB(
        (raw['left'] as num?)?.toDouble() ?? 0.0,
        (raw['top'] as num?)?.toDouble() ?? 0.0,
        (raw['right'] as num?)?.toDouble() ?? 0.0,
        (raw['bottom'] as num?)?.toDouble() ?? 0.0,
      );
    } catch (_) {
      return null;
    }
  }

  /// Returns `({int level, bool charging})` when a hardware battery is present
  /// (Android devices & Windows laptops), or `null` on desktop PCs without battery.
  static Future<({int level, bool charging})?> getBatteryInfo() async {
    try {
      final raw = Platform.isAndroid
          ? await _androidChannel.invokeMapMethod<String, dynamic>('getBatteryInfo')
          : (Platform.isWindows
              ? await _channel.invokeMapMethod<String, dynamic>('getBatteryInfo')
              : null);
      if (raw == null) return null;
      final level = (raw['level'] as num?)?.toInt() ?? -1;
      if (level < 0 || level > 100) return null;
      final charging = raw['charging'] == true;
      return (level: level, charging: charging);
    } catch (_) {
      return null;
    }
  }

  /// Sets Activity-scoped hardware screen brightness on Android (`0.02..1.0`),
  /// or restores system automatic brightness when `value == null` / `< 0`.
  static Future<void> setScreenBrightness(double? value) async {
    if (!Platform.isAndroid) return;
    try {
      await _androidChannel.invokeMethod<void>(
        'setScreenBrightness',
        value == null ? -1.0 : value.clamp(0.02, 1.0),
      );
    } catch (_) {}
  }

  static Future<Map<String, dynamic>?> getAppVersion() async {
    if (!Platform.isWindows) return null;
    try {
      return await _channel.invokeMapMethod<String, dynamic>('getAppVersion');
    } catch (_) {
      return null;
    }
  }

  /// Seals the active 32-byte vault DataKey via OS hardware/user credential protection
  /// (Windows DPAPI or Android Keystore AES/GCM) so an unlocked vault survives OS process kills.
  static Future<Uint8List?> sealVaultSession(Uint8List rawKey) async {
    try {
      Uint8List? sealed;
      if (Platform.isWindows) {
        ensureInitialized();
        sealed = await _channel.invokeMethod<Uint8List>(
          'sealVaultSession',
          rawKey,
        );
      } else if (Platform.isAndroid) {
        sealed = await _androidChannel.invokeMethod<Uint8List>(
          'sealVaultSession',
          rawKey,
        );
      }
      if (sealed != null && sealed.isNotEmpty) {
        return Uint8List.fromList(sealed);
      }
    } catch (_) {}
    return null;
  }

  /// Unseals the OS-protected vault session blob back to a mutable copy of the 32-byte
  /// DataKey on restart, distinguishing transient channel unavailability from real
  /// cryptographic failure so `vault_session.bin` is never wiped prematurely.
  ///
  /// Note: Flutter Engine wraps MethodChannel response buffers in
  /// `UnmodifiableByteDataView`, so copying into a fresh `Uint8List.fromList` is
  /// mandatory before callers attempt in-place zeroing.
  static Future<VaultSessionUnsealResult> unsealVaultSessionDetailed(
    Uint8List sealed,
  ) async {
    try {
      Uint8List? raw;
      if (Platform.isWindows) {
        ensureInitialized();
        raw = await _channel.invokeMethod<Uint8List>(
          'unsealVaultSession',
          sealed,
        );
      } else if (Platform.isAndroid) {
        raw = await _androidChannel.invokeMethod<Uint8List>(
          'unsealVaultSession',
          sealed,
        );
      } else {
        return const VaultSessionUnsealResult.failed();
      }
      if (raw != null && raw.isNotEmpty) {
        return VaultSessionUnsealResult.ok(Uint8List.fromList(raw));
      }
      return const VaultSessionUnsealResult.failed();
    } on MissingPluginException {
      return const VaultSessionUnsealResult.channelUnavailable();
    } on PlatformException {
      return const VaultSessionUnsealResult.channelUnavailable();
    } catch (_) {
      return const VaultSessionUnsealResult.channelUnavailable();
    }
  }

  /// Unseals the OS-protected vault session blob back to a mutable 32-byte DataKey on restart.
  static Future<Uint8List?> unsealVaultSession(Uint8List sealed) async {
    final res = await unsealVaultSessionDetailed(sealed);
    return res.status == VaultSessionUnsealStatus.ok ? res.bytes : null;
  }

  /// Destroys the OS Keystore alias (Android) when the user explicitly clicks 「锁定」.
  static Future<void> clearVaultSession() async {
    try {
      if (Platform.isWindows) {
        ensureInitialized();
        await _channel.invokeMethod<void>('clearVaultSession');
      } else if (Platform.isAndroid) {
        await _androidChannel.invokeMethod<void>('clearVaultSession');
      }
    } catch (_) {}
  }

  static Future<bool> launchWindowsUpdater({
    required String scriptPath,
    required String jobFile,
    required String workDir,
  }) async {
    if (!Platform.isWindows) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('launchUpdater', {
        'scriptPath': scriptPath,
        'jobFile': jobFile,
        'workDir': workDir,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static SystemUiOverlayStyle androidOverlayStyle({required bool isDark}) {
    return SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
      statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarIconBrightness:
          isDark ? Brightness.light : Brightness.dark,
      systemStatusBarContrastEnforced: false,
      systemNavigationBarContrastEnforced: false,
    );
  }

  static Future<void> sync({
    required bool isDark,
    required Color bg,
    required Color text,
    Color? border,
  }) async {
    final b = border ??
        (isDark ? const Color(0xFF272B34) : const Color(0xFFE5E0D6));
    final sig = '$isDark:${bg.toARGB32()}:${text.toARGB32()}:${b.toARGB32()}';
    if (isDarkNotifier.value != isDark) {
      isDarkNotifier.value = isDark;
    }
    if (sig == _lastSignature) return;
    _lastSignature = sig;

    if (Platform.isAndroid) {
      SystemChrome.setSystemUIOverlayStyle(androidOverlayStyle(isDark: isDark));
      try {
        await _androidChannel.invokeMethod<void>('setSystemBars', {
          'isDark': isDark,
          'bg': bg.toARGB32(),
        });
      } catch (_) {}
      return;
    }

    if (!Platform.isWindows) return;
    ensureInitialized();
    try {
      await _channel.invokeMethod<void>('setTitleBar', {
        'isDark': isDark,
        'bg': bg.toARGB32(),
        'text': text.toARGB32(),
        'border': b.toARGB32(),
      });
    } catch (_) {}
  }

  static void _applySpec(_ChromeSpec spec) {
    sync(
      isDark: spec.isDark,
      bg: spec.bg,
      text: spec.text,
      border: spec.border,
    );
  }

  /// Updates the base shell chrome (e.g. AioShell).
  /// Never overwrites an active top-route override such as FullPlayerPage or readers;
  /// instead caches the latest base theme so popping back restores it instantaneously.
  static void setBaseFromTheme(ThemeData theme) {
    final spec = _ChromeSpec(
      isDark: theme.brightness == Brightness.dark,
      bg: theme.scaffoldBackgroundColor,
      text: theme.colorScheme.onSurface,
      border: theme.colorScheme.outlineVariant,
    );
    _baseSpec = spec;
    if (_scopes.isEmpty) {
      _applySpec(spec);
    }
  }

  /// Pushes or updates a route-owned chrome override (FullPlayerPage / Readers).
  /// Applies to native DWM/status bar ONLY when [token] is the topmost active scope.
  static void syncScoped(
    Object token, {
    required bool isDark,
    required Color bg,
    required Color text,
    Color? border,
  }) {
    final spec = _ChromeSpec(
      isDark: isDark,
      bg: bg,
      text: text,
      border: border,
    );
    final idx = _scopes.indexWhere((e) => identical(e.token, token));
    if (idx >= 0) {
      _scopes[idx].spec = spec;
    } else {
      _scopes.add(_ScopedChrome(token, spec));
    }
    if (identical(_scopes.last.token, token)) {
      _applySpec(spec);
    }
  }

  /// Releases a route-owned chrome override and immediately restores the previous
  /// scope (e.g., returning from FullPlayerPage to NovelReaderPage) or base shell.
  /// Idempotent: safe to call from both PopScope and dispose().
  static void popScope(Object token) {
    final idx = _scopes.indexWhere((e) => identical(e.token, token));
    if (idx < 0) return;
    _scopes.removeAt(idx);
    if (_scopes.isNotEmpty) {
      _applySpec(_scopes.last.spec);
    } else if (_baseSpec != null) {
      _applySpec(_baseSpec!);
    }
  }

  /// Toggles Android `WindowManager.LayoutParams.FLAG_SECURE` to protect recents
  /// previews & prevent screenshots while the local Vault is unlocked.
  /// Strict no-op on Windows and deduplicated across rebuilds.
  static Future<void> setAndroidSecureFlag(bool enabled) async {
    if (!Platform.isAndroid) return;
    if (_lastAndroidSecureFlag == enabled) return;
    _lastAndroidSecureFlag = enabled;
    try {
      await _androidChannel.invokeMethod<void>('setSecureFlag', enabled);
    } catch (_) {
      _lastAndroidSecureFlag = null;
    }
  }

  static void syncFromTheme(ThemeData theme) {
    setBaseFromTheme(theme);
  }
}
