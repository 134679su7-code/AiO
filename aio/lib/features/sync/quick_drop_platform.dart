import 'dart:io';

import 'package:flutter/services.dart';

class QuickDropIncomingShare {
  final String? text;
  final List<String> files;

  const QuickDropIncomingShare({
    this.text,
    this.files = const [],
  });

  bool get isEmpty =>
      (text == null || text!.trim().isEmpty) && files.isEmpty;
}

/// Cross-platform native bridge for AiO 互传:
/// - Android: receives `ACTION_SEND` / `ACTION_SEND_MULTIPLE` shares, saves images to MediaStore gallery,
///   opens received files via FileProvider chooser, and forwards files via system share sheet.
/// - Windows: opens received files with the default app or reveals them selected in File Explorer.
class QuickDropPlatform {
  static const _channel = MethodChannel('com.aio.media.aio/share_drop');
  static void Function(QuickDropIncomingShare)? _onShare;

  static Future<void> init(
    void Function(QuickDropIncomingShare share) onShareReceived,
  ) async {
    _onShare = onShareReceived;
    if (!Platform.isAndroid) return;

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onShareReceived') {
        final parsed = _parsePayload(call.arguments);
        if (parsed != null && !parsed.isEmpty) {
          _onShare?.call(parsed);
        }
      }
    });

    try {
      final pending = await _channel.invokeMethod<dynamic>('consumePendingShare');
      final parsed = _parsePayload(pending);
      if (parsed != null && !parsed.isEmpty) {
        _onShare?.call(parsed);
      }
    } catch (_) {}
  }

  static void dispose() {
    _onShare = null;
    if (Platform.isAndroid) {
      _channel.setMethodCallHandler(null);
    }
  }

  static QuickDropIncomingShare? _parsePayload(dynamic raw) {
    if (raw is! Map) return null;
    final text = raw['text']?.toString().trim();
    final filesRaw = raw['files'];
    final files = <String>[];
    if (filesRaw is List) {
      for (final item in filesRaw) {
        final s = item?.toString().trim() ?? '';
        if (s.isNotEmpty) files.add(s);
      }
    }
    return QuickDropIncomingShare(
      text: (text != null && text.isNotEmpty) ? text : null,
      files: files,
    );
  }

  static Future<void> openFile(String absPath) async {
    if (absPath.trim().isEmpty) return;
    if (Platform.isWindows) {
      await Process.run('cmd', ['/c', 'start', '', absPath], runInShell: false);
    } else if (Platform.isAndroid) {
      await _channel.invokeMethod<bool>('openFileWithSystem', absPath);
    }
  }

  static Future<void> revealInFolder(String absPath) async {
    if (absPath.trim().isEmpty) return;
    if (Platform.isWindows) {
      final norm = absPath.replaceAll('/', '\\');
      if (File(norm).existsSync()) {
        await Process.run('explorer.exe', ['/select,', norm]);
      } else {
        final parent = File(norm).parent.path;
        if (Directory(parent).existsSync()) {
          await Process.run('explorer.exe', [parent]);
        }
      }
    }
  }

  static Future<void> saveImageToGallery(String absPath) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<bool>('saveImageToGallery', absPath);
  }

  static Future<void> shareFile(String absPath) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<bool>('shareFileWithSystem', absPath);
  }
}
