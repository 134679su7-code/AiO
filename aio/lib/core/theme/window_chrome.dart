import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Synchronizes Windows 11 DWM native title bar colors seamlessly with the current
/// app theme or active reader canvas, and handles Windows Clipboard History (Win+V)
/// synthetic paste forwarding. Zero-cost no-op on Android.
class WindowChrome {
  static const _channel = MethodChannel('com.aio.media.aio/window_chrome');
  static String? _lastSignature;
  static bool? _lastMinimizeToTray;
  static bool _initialized = false;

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
      }
    });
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

  static Future<Map<String, dynamic>?> getAppVersion() async {
    if (!Platform.isWindows) return null;
    try {
      return await _channel.invokeMapMethod<String, dynamic>('getAppVersion');
    } catch (_) {
      return null;
    }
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

  static Future<void> sync({
    required bool isDark,
    required Color bg,
    required Color text,
    Color? border,
  }) async {
    if (!Platform.isWindows) return;
    ensureInitialized();
    final b = border ??
        (isDark ? const Color(0xFF272B34) : const Color(0xFFE5E0D6));
    final sig = '$isDark:${bg.toARGB32()}:${text.toARGB32()}:${b.toARGB32()}';
    if (sig == _lastSignature) return;
    _lastSignature = sig;
    try {
      await _channel.invokeMethod<void>('setTitleBar', {
        'isDark': isDark,
        'bg': bg.toARGB32(),
        'text': text.toARGB32(),
        'border': b.toARGB32(),
      });
    } catch (_) {}
  }

  static void syncFromTheme(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    sync(
      isDark: isDark,
      bg: theme.scaffoldBackgroundColor,
      text: theme.colorScheme.onSurface,
      border: theme.colorScheme.outlineVariant,
    );
  }
}
