import 'dart:collection';
import 'dart:io';

import 'package:flutter/services.dart';

import 'package:aio/src/rust/api/vault.dart' as rust_vault;

class PdfDocInfo {
  final int pageCount;
  final double firstWidth;
  final double firstHeight;

  const PdfDocInfo({
    required this.pageCount,
    required this.firstWidth,
    required this.firstHeight,
  });

  double get defaultAspect =>
      (firstWidth > 0 && firstHeight > 0) ? (firstHeight / firstWidth) : 1.414;
}

class PdfRenderedPage {
  final Uint8List bytes;
  final int width;
  final int height;

  const PdfRenderedPage({
    required this.bytes,
    required this.width,
    required this.height,
  });
}

/// Zero-bloat cross-platform native PDF bridge:
/// - Android: system `android.graphics.pdf.PdfRenderer` (0 KB APK overhead)
/// - Windows: Win10/11 system WinRT `Windows.Data.Pdf.PdfDocument` (~0 KB overhead)
class NativePdfService {
  NativePdfService._();
  static final NativePdfService instance = NativePdfService._();

  static const _channel = MethodChannel('com.aio.media.aio/pdf_renderer');

  static const int _maxCachedDocs = 16;
  static const int _maxCachedPages = 18;

  final LinkedHashMap<String, PdfDocInfo> _infoCache = LinkedHashMap();
  final LinkedHashMap<String, PdfRenderedPage> _pageCache = LinkedHashMap();
  final Map<String, Future<PdfRenderedPage?>> _inFlight = {};
  final Map<String, String> _vaultTempPaths = {};

  bool get isSupported => Platform.isAndroid || Platform.isWindows;

  Future<String> _resolveNativePath(String absPath) async {
    if (!absPath.startsWith('aiov://')) return absPath;
    final cached = _vaultTempPaths[absPath];
    if (cached != null && File(cached).existsSync()) {
      return cached;
    }
    final real = await rust_vault.vaultMaterializeTempPdf(blobUri: absPath);
    _vaultTempPaths[absPath] = real;
    return real;
  }

  int _bucketWidth(int rawWidth) {
    final clamped = rawWidth.clamp(200, 2400);
    // Bucket to nearest 120px so slight layout fluctuations reuse cached PNGs
    return ((clamped + 59) ~/ 120) * 120;
  }

  PdfDocInfo? peekInfo(String absPath) => _infoCache[absPath];

  Future<PdfDocInfo> getInfo(String absPath) async {
    final hit = _infoCache.remove(absPath);
    if (hit != null) {
      _infoCache[absPath] = hit;
      return hit;
    }
    if (!isSupported) {
      return const PdfDocInfo(pageCount: 0, firstWidth: 595, firstHeight: 842);
    }
    final realPath = await _resolveNativePath(absPath);
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'getInfo',
      {'path': realPath},
    );
    final info = PdfDocInfo(
      pageCount: (raw?['pageCount'] as num?)?.toInt() ?? 0,
      firstWidth: (raw?['firstWidth'] as num?)?.toDouble() ?? 595.0,
      firstHeight: (raw?['firstHeight'] as num?)?.toDouble() ?? 842.0,
    );
    _infoCache[absPath] = info;
    while (_infoCache.length > _maxCachedDocs) {
      _infoCache.remove(_infoCache.keys.first);
    }
    return info;
  }

  PdfRenderedPage? peekPage(String absPath, int pageIndex, int widthPx) {
    final key = '$absPath|$pageIndex|${_bucketWidth(widthPx)}';
    final hit = _pageCache.remove(key);
    if (hit != null) {
      _pageCache[key] = hit;
    }
    return hit;
  }

  Future<PdfRenderedPage?> renderPage(
    String absPath,
    int pageIndex, {
    required int widthPx,
  }) {
    if (!isSupported || pageIndex < 0) return Future.value(null);
    final bucket = _bucketWidth(widthPx);
    final key = '$absPath|$pageIndex|$bucket';
    final hit = _pageCache.remove(key);
    if (hit != null) {
      _pageCache[key] = hit;
      return Future.value(hit);
    }
    final pending = _inFlight[key];
    if (pending != null) return pending;

    final fut = _doRender(absPath, pageIndex, bucket, key);
    _inFlight[key] = fut;
    return fut;
  }

  Future<PdfRenderedPage?> _doRender(
    String absPath,
    int pageIndex,
    int widthPx,
    String key,
  ) async {
    try {
      final realPath = await _resolveNativePath(absPath);
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'renderPage',
        {
          'path': realPath,
          'pageIndex': pageIndex,
          'width': widthPx,
        },
      );
      final bytes = raw?['bytes'];
      if (bytes is! Uint8List || bytes.isEmpty) return null;
      final page = PdfRenderedPage(
        bytes: bytes,
        width: (raw?['width'] as num?)?.toInt() ?? widthPx,
        height: (raw?['height'] as num?)?.toInt() ?? (widthPx * 1.414).round(),
      );
      _pageCache[key] = page;
      while (_pageCache.length > _maxCachedPages) {
        _pageCache.remove(_pageCache.keys.first);
      }
      return page;
    } catch (_) {
      return null;
    } finally {
      _inFlight.remove(key);
    }
  }

  Future<Uint8List?> renderCover(String absPath) async {
    final page = await renderPage(absPath, 0, widthPx: 420);
    return page?.bytes;
  }

  void evictDocument(String absPath) {
    _infoCache.remove(absPath);
    _pageCache.removeWhere((k, _) => k.startsWith('$absPath|'));
    _vaultTempPaths.remove(absPath);
  }

  void clearVaultCaches() {
    _vaultTempPaths.clear();
    _infoCache.removeWhere((k, _) => k.startsWith('aiov://'));
    _pageCache.removeWhere((k, _) => k.startsWith('aiov://'));
  }
}
