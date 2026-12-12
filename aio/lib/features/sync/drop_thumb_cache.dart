import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

/// Persistent lightweight preview thumbnail store (`<configDir>/drop_thumbs/<drop_id>.png`)
/// and lazy missing-file marker store (`<configDir>/drop_deleted_ids.json`) for AiO 互传.
///
/// - Both sender and receiver keep a compact preview thumbnail for every shared image so
///   history cards always render a crisp preview even after share caches or original files
///   are moved or deleted.
/// - Non-image files persist metadata (filename, size, device, time) and only flip to
///   "已删除" lazily when the user tries to open/locate a file that is no longer on disk.
class DropThumbCache {
  static const int _maxThumbDimension = 240;
  static final Set<String> _inFlight = <String>{};
  static final Map<String, bool> _existsMemo = <String, bool>{};

  static String sanitizeDropId(String dropId) {
    return dropId.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_');
  }

  static Directory thumbsDir(String configDir) {
    return Directory('$configDir${Platform.pathSeparator}drop_thumbs');
  }

  static File thumbFile(String configDir, String dropId) {
    final safe = sanitizeDropId(dropId);
    return File(
      '$configDir${Platform.pathSeparator}drop_thumbs${Platform.pathSeparator}$safe.png',
    );
  }

  static String _memoKey(String configDir, String dropId) => '$configDir|$dropId';

  /// Returns the cached thumbnail file if it exists on disk (memoized to avoid repeated stat calls).
  static File? existingThumbFile(String configDir, String dropId) {
    if (configDir.isEmpty || dropId.isEmpty) return null;
    final key = _memoKey(configDir, dropId);
    final file = thumbFile(configDir, dropId);
    final cached = _existsMemo[key];
    if (cached == true) {
      return file;
    }
    if (file.existsSync()) {
      _existsMemo[key] = true;
      return file;
    }
    return null;
  }

  static void forgetThumb(String configDir, {String? dropId}) {
    if (dropId == null || dropId.isEmpty) {
      _existsMemo.removeWhere((k, _) => k.startsWith('$configDir|'));
    } else {
      _existsMemo.remove(_memoKey(configDir, dropId));
    }
  }

  /// Generates and persists a compact PNG preview thumbnail (max side <= 240px)
  /// from [sourcePath] if not already cached. Returns `true` if a new thumbnail was written.
  static Future<bool> ensureThumbnail({
    required String configDir,
    required String dropId,
    required String sourcePath,
  }) async {
    if (configDir.isEmpty || dropId.isEmpty || sourcePath.isEmpty) return false;
    final key = _memoKey(configDir, dropId);
    if (_existsMemo[key] == true) return false;
    final dest = thumbFile(configDir, dropId);
    if (await dest.exists()) {
      _existsMemo[key] = true;
      return false;
    }
    if (_inFlight.contains(key)) return false;
    _inFlight.add(key);

    ui.Codec? codec;
    ui.Image? rawImg;
    ui.Image? scaledImg;
    try {
      final src = File(sourcePath);
      if (!await src.exists()) return false;
      final bytes = await src.readAsBytes();
      if (bytes.isEmpty) return false;

      // Decode downscaled near target size to keep RAM low on huge phone photos
      codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: _maxThumbDimension,
      );
      final frame = await codec.getNextFrame();
      rawImg = frame.image;

      ui.Image toEncode = rawImg;
      // Clamp tall portrait screenshots so height also stays <= 240px
      if (rawImg.width > _maxThumbDimension || rawImg.height > _maxThumbDimension) {
        final scale = _maxThumbDimension /
            (rawImg.width > rawImg.height ? rawImg.width : rawImg.height);
        final outW = (rawImg.width * scale).round().clamp(1, _maxThumbDimension);
        final outH = (rawImg.height * scale).round().clamp(1, _maxThumbDimension);
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        canvas.drawImageRect(
          rawImg,
          ui.Rect.fromLTWH(0, 0, rawImg.width.toDouble(), rawImg.height.toDouble()),
          ui.Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble()),
          ui.Paint()..filterQuality = ui.FilterQuality.medium,
        );
        final pic = recorder.endRecording();
        try {
          scaledImg = await pic.toImage(outW, outH);
          toEncode = scaledImg;
        } finally {
          pic.dispose();
        }
      }

      final pngData = await toEncode.toByteData(format: ui.ImageByteFormat.png);
      if (pngData == null || pngData.lengthInBytes == 0) return false;

      final dir = thumbsDir(configDir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final tmp = File('${dest.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
      await tmp.writeAsBytes(pngData.buffer.asUint8List(), flush: true);
      try {
        await tmp.rename(dest.path);
      } catch (_) {
        await dest.writeAsBytes(pngData.buffer.asUint8List(), flush: true);
        try {
          await tmp.delete();
        } catch (_) {}
      }
      _existsMemo[key] = true;
      return true;
    } catch (_) {
      return false;
    } finally {
      scaledImg?.dispose();
      rawImg?.dispose();
      codec?.dispose();
      _inFlight.remove(key);
    }
  }
}

/// Persists the set of `drop_id`s whose original local file was checked on click
/// and discovered to be deleted/moved (`<configDir>/drop_deleted_ids.json`).
class DropDeletedStore {
  static File _storeFile(String configDir) {
    return File('$configDir${Platform.pathSeparator}drop_deleted_ids.json');
  }

  static Set<String> load(String configDir) {
    if (configDir.isEmpty) return <String>{};
    try {
      final f = _storeFile(configDir);
      if (!f.existsSync()) return <String>{};
      final raw = f.readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.map((e) => e.toString()).where((s) => s.isNotEmpty).toSet();
      }
    } catch (_) {}
    return <String>{};
  }

  static void save(String configDir, Set<String> ids) {
    if (configDir.isEmpty) return;
    try {
      final f = _storeFile(configDir);
      if (!f.parent.existsSync()) {
        f.parent.createSync(recursive: true);
      }
      final jsonStr = jsonEncode(ids.toList(growable: false));
      final tmp = File('${f.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
      tmp.writeAsStringSync(jsonStr, flush: true);
      try {
        tmp.renameSync(f.path);
      } catch (_) {
        f.writeAsStringSync(jsonStr, flush: true);
        try {
          tmp.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }
}
