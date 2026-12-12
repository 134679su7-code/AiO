import 'dart:collection';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

/// Fast, zero-dependency dominant accent color extractor for album covers.
/// Downscales any cover image to 24x24 RGBA (~576 pixels, <2ms) and computes
/// a restrained, tasteful ambient hue for dark/light player backdrops.
class CoverAmbientColor {
  static final LinkedHashMap<String, Color?> _cache = LinkedHashMap();
  static const int _maxCache = 96;

  static Color? peek(String cacheKey) => _cache[cacheKey];

  static Future<Color?> extract(String cacheKey, Uint8List? bytes) async {
    if (_cache.containsKey(cacheKey)) return _cache[cacheKey];
    if (bytes == null || bytes.isEmpty) {
      _put(cacheKey, null);
      return null;
    }
    try {
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: 24,
        targetHeight: 24,
      );
      final frame = await codec.getNextFrame();
      final img = frame.image;
      final byteData = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      img.dispose();
      codec.dispose();
      if (byteData == null) {
        _put(cacheKey, null);
        return null;
      }
      final color = extractFromRgba(byteData.buffer.asUint8List());
      _put(cacheKey, color);
      return color;
    } catch (_) {
      _put(cacheKey, null);
      return null;
    }
  }

  static void _put(String key, Color? color) {
    _cache.remove(key);
    _cache[key] = color;
    while (_cache.length > _maxCache) {
      _cache.remove(_cache.keys.first);
    }
  }

  /// Pure-Dart RGBA bucket scorer (also directly unit-testable without codecs).
  /// Groups pixels into 12 hue buckets weighted by saturation and pleasant mid-tone
  /// luminance so washed-out whites and pure blacks never hijack the player tint.
  static Color? extractFromRgba(Uint8List rgba) {
    if (rgba.length < 4) return null;
    final bucketWeight = List<double>.filled(12, 0.0);
    final bucketR = List<double>.filled(12, 0.0);
    final bucketG = List<double>.filled(12, 0.0);
    final bucketB = List<double>.filled(12, 0.0);

    double fallbackR = 0, fallbackG = 0, fallbackB = 0, fallbackCount = 0;

    for (int i = 0; i + 3 < rgba.length; i += 4) {
      final a = rgba[i + 3];
      if (a < 180) continue;
      final r = rgba[i];
      final g = rgba[i + 1];
      final b = rgba[i + 2];

      fallbackR += r;
      fallbackG += g;
      fallbackB += b;
      fallbackCount += 1;

      final hsl = HSLColor.fromColor(Color.fromARGB(255, r, g, b));
      if (hsl.saturation < 0.14 || hsl.lightness < 0.09 || hsl.lightness > 0.91) {
        continue;
      }
      final lumWeight = 1.0 - (hsl.lightness - 0.5).abs() * 1.4;
      final w = (0.35 + hsl.saturation * 1.65) * lumWeight.clamp(0.2, 1.0);
      final bin = ((hsl.hue % 360.0) / 30.0).floor().clamp(0, 11);
      bucketWeight[bin] += w;
      bucketR[bin] += r * w;
      bucketG[bin] += g * w;
      bucketB[bin] += b * w;
    }

    int bestBin = -1;
    double bestW = 0.0;
    for (int i = 0; i < 12; i++) {
      if (bucketWeight[i] > bestW) {
        bestW = bucketWeight[i];
        bestBin = i;
      }
    }

    if (bestBin >= 0 && bestW > 0.5) {
      final r = (bucketR[bestBin] / bestW).round().clamp(0, 255);
      final g = (bucketG[bestBin] / bestW).round().clamp(0, 255);
      final b = (bucketB[bestBin] / bestW).round().clamp(0, 255);
      return Color.fromARGB(255, r, g, b);
    }

    if (fallbackCount > 0) {
      return Color.fromARGB(
        255,
        (fallbackR / fallbackCount).round().clamp(0, 255),
        (fallbackG / fallbackCount).round().clamp(0, 255),
        (fallbackB / fallbackCount).round().clamp(0, 255),
      );
    }
    return null;
  }

  /// Produces a restrained, eye-friendly ambient gradient tint from [seed] that
  /// never compromises text contrast in either dark or light mode.
  static List<Color> buildBackdropGradient({
    required Color? seed,
    required Color baseSurface,
    required Brightness brightness,
  }) {
    if (seed == null) {
      return [baseSurface, baseSurface];
    }
    final hsl = HSLColor.fromColor(seed);
    if (brightness == Brightness.dark) {
      final topTint = hsl
          .withSaturation((hsl.saturation * 0.58).clamp(0.14, 0.44))
          .withLightness(0.17)
          .toColor();
      final midTint = Color.lerp(baseSurface, topTint, 0.45)!;
      return [topTint, midTint, baseSurface];
    } else {
      final topTint = hsl
          .withSaturation((hsl.saturation * 0.42).clamp(0.10, 0.34))
          .withLightness(0.91)
          .toColor();
      final midTint = Color.lerp(baseSurface, topTint, 0.42)!;
      return [topTint, midTint, baseSurface];
    }
  }
}
