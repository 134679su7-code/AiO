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
  static const _chromeChannel = MethodChannel('com.aio.media.aio/window_chrome');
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

  /// Writes untouched raw image bytes directly into Android MediaStore gallery
  /// (`Pictures/AiO/<fileName>`) without creating plaintext temporary files or transcoding.
  static Future<void> saveImageBytesToGallery(
    Uint8List bytes, {
    required String fileName,
  }) async {
    if (!Platform.isAndroid || bytes.isEmpty) return;
    await _channel.invokeMethod<bool>('saveImageBytesToGallery', {
      'bytes': bytes,
      'fileName': fileName,
    });
  }

  /// Copies an RGBA8888 decoded bitmap directly to the Windows clipboard as standard `CF_DIB`.
  static Future<bool> copyRgbaImageToClipboard({
    required int width,
    required int height,
    required Uint8List rgba,
  }) async {
    if (!Platform.isWindows || width <= 0 || height <= 0 || rgba.isEmpty) {
      return false;
    }
    try {
      final ok = await _chromeChannel.invokeMethod<bool>(
        'copyRgbaImageToClipboard',
        {
          'width': width,
          'height': height,
          'rgba': rgba,
        },
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Initiates a native Windows OLE `DoDragDrop` (`DROPEFFECT_COPY`) for a local file so
  /// users can drag files out of AiO directly onto the Desktop, Explorer, WeChat, etc.
  static Future<bool> startFileDrag(String absPath) async {
    if (!Platform.isWindows || absPath.trim().isEmpty) return false;
    try {
      final ok = await _chromeChannel.invokeMethod<bool>(
        'startFileDrag',
        absPath.trim(),
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> shareFile(String absPath) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<bool>('shareFileWithSystem', absPath);
  }

  /// Opens the native Windows `IFileSaveDialog` and returns ONLY the selected file path
  /// (never loads the file into Dart RAM, safe for multi-GB comics and lossless audio).
  static Future<String?> pickSaveFilePath({
    required String suggestedName,
    String dialogTitle = '导出到…',
    String filterLabel = '文件',
    String extension = '',
  }) async {
    if (!Platform.isWindows) return null;
    try {
      final path = await _chromeChannel.invokeMethod<String>(
        'pickSaveFilePath',
        {
          'dialogTitle': dialogTitle,
          'suggestedName': suggestedName,
          'filterLabel': filterLabel,
          'extension': extension,
        },
      );
      final trimmed = path?.trim();
      return (trimmed != null && trimmed.isNotEmpty) ? trimmed : null;
    } catch (_) {
      return null;
    }
  }

  /// Streams a staged local file into Android's public `Download/AiO/` folder via
  /// MediaStore Downloads (scoped-storage compliant, zero permissions needed) and
  /// optionally deletes the temporary staging file immediately afterward.
  static Future<AndroidDownloadExportResult> exportFileToDownloads({
    required String sourcePath,
    required String fileName,
    bool deleteSource = false,
  }) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('exportFileToDownloads is Android-only');
    }
    final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
      'exportFileToDownloads',
      {
        'sourcePath': sourcePath,
        'fileName': fileName,
        'deleteSource': deleteSource,
      },
    );
    return AndroidDownloadExportResult(
      displayPath: raw?['displayPath']?.toString() ?? 'Download/AiO/$fileName',
      contentUri: raw?['contentUri']?.toString(),
      filePath: raw?['filePath']?.toString(),
      mimeType: raw?['mimeType']?.toString() ?? 'application/octet-stream',
    );
  }

  static Future<void> shareExportedResult(
    AndroidDownloadExportResult exported,
  ) async {
    if (!Platform.isAndroid) return;
    if (exported.contentUri != null && exported.contentUri!.isNotEmpty) {
      await _channel.invokeMethod<bool>('shareContentUri', {
        'uri': exported.contentUri,
        'mimeType': exported.mimeType,
      });
    } else if (exported.filePath != null && exported.filePath!.isNotEmpty) {
      await shareFile(exported.filePath!);
    }
  }
}

class AndroidDownloadExportResult {
  final String displayPath;
  final String? contentUri;
  final String? filePath;
  final String mimeType;

  const AndroidDownloadExportResult({
    required this.displayPath,
    this.contentUri,
    this.filePath,
    required this.mimeType,
  });
}
