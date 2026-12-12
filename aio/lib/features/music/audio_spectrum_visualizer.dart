import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/features/music/music_controller.dart';
import 'package:aio/src/rust/api/models.dart';

/// Real audio-reactive bottom-edge rectangular bar spectrum visualizer.
///
/// Features crisp sharp-cornered vertical bars colored in randomized 7-color
/// rainbow hues (red, orange, yellow, green, cyan, blue, violet — never two
/// identical adjacent bars), driven by Rust's 24-band logarithmic FFT envelope
/// with high-contrast dynamic expansion and snappy VU-meter ballistics.
///
/// Performance guarantees:
/// - Isolated inside [IgnorePointer] + [RepaintBoundary] (0 layout/parent repaints).
/// - Completely stops its [Ticker] once bars settle to 0 after pausing (0% idle CPU).
class AudioSpectrumVisualizer extends StatefulWidget {
  final MusicController music;
  final Color barColor;
  final bool rainbow;
  final double height;

  /// Center-to-center pitch in logical pixels between neighboring bars (controls density).
  final double barPitch;

  /// Fraction of each pitch slot occupied by the bar (`0.60` -> ~60% bar, 40% crisp gap).
  final double barFillRatio;

  final double maxOpacity;
  final double minBarHeight;
  final double horizontalPadding;
  final bool isDark;

  const AudioSpectrumVisualizer({
    super.key,
    required this.music,
    this.barColor = const Color(0xFF0A84FF),
    this.rainbow = true,
    required this.height,
    this.barPitch = 8.4,
    this.barFillRatio = 0.60,
    this.maxOpacity = 0.84,
    this.minBarHeight = 2.0,
    this.horizontalPadding = 0.0,
    this.isDark = true,
  });

  /// Vibrant 7-color rainbow palette (红 / 橙 / 黄 / 绿 / 青 / 蓝 / 紫).
  static const List<Color> rainbowDarkPalette = [
    Color(0xFFFF4D5E), // 红
    Color(0xFFFF8A3D), // 橙
    Color(0xFFFFD43B), // 黄
    Color(0xFF3CE67D), // 绿
    Color(0xFF26E4E4), // 青
    Color(0xFF3B9EFF), // 蓝
    Color(0xFFB36BFF), // 紫
  ];

  static const List<Color> rainbowLightPalette = [
    Color(0xFFE63946), // 红
    Color(0xFFF2741F), // 橙
    Color(0xFFE0A800), // 黄
    Color(0xFF22B55B), // 绿
    Color(0xFF0FAAB8), // 青
    Color(0xFF1E78E6), // 蓝
    Color(0xFF8E44EC), // 紫
  ];

  /// Pure deterministic resampler from 24-band Rust FFT frames at [posMs] to [barCount]
  /// normalized heights (`0.0..1.0`). Directly unit-testable.
  static List<double> sampleRealFrame(
    AudioSpectrumData data,
    int posMs,
    int barCount,
  ) {
    final out = List<double>.filled(barCount, 0.0);
    final bands = data.bands;
    final frameCount = data.frameCount;
    final frameMs = data.frameMs;
    if (bands == 0 || frameCount == 0 || frameMs == 0 || barCount <= 0) {
      return out;
    }
    final expectedLen = frameCount * bands;
    if (data.frames.length < expectedLen) return out;

    final clampedMs = posMs < 0 ? 0 : posMs;
    final exactFrame = clampedMs / frameMs;
    final f0 = exactFrame.floor().clamp(0, frameCount - 1);
    final f1 = (f0 + 1).clamp(0, frameCount - 1);
    final frac = (exactFrame - f0).clamp(0.0, 1.0);

    final base0 = f0 * bands;
    final base1 = f1 * bands;

    final bandVals = List<double>.filled(bands, 0.0);
    for (var b = 0; b < bands; b++) {
      final v0 = data.frames[base0 + b] / 255.0;
      final v1 = data.frames[base1 + b] / 255.0;
      bandVals[b] = v0 + (v1 - v0) * frac;
    }

    for (var i = 0; i < barCount; i++) {
      final bandPos = barCount > 1 ? (i * (bands - 1) / (barCount - 1)) : 0.0;
      final b0 = bandPos.floor().clamp(0, bands - 1);
      final b1 = (b0 + 1).clamp(0, bands - 1);
      final t = bandPos - b0;
      out[i] = (bandVals[b0] + (bandVals[b1] - bandVals[b0]) * t)
          .clamp(0.0, 1.0);
    }
    return out;
  }

  /// Dynamic range expander: pulls valleys deeper and pushes musical peaks taller
  /// with local contrast sharpening so bars bounce energetically instead of hovering flat.
  static List<double> enhanceDynamics(
    List<double> raw, {
    required double phaseSec,
  }) {
    final n = raw.length;
    if (n == 0) return raw;

    // 1. Compute local neighborhood mean (window radius 3) for peak contrast sharpening
    final out = List<double>.filled(n, 0.0);
    for (var i = 0; i < n; i++) {
      final v = raw[i];
      if (v <= 0.01) {
        out[i] = 0.0;
        continue;
      }

      var sum = 0.0;
      var cnt = 0;
      final lo = math.max(0, i - 3);
      final hi = math.min(n - 1, i + 3);
      for (var k = lo; k <= hi; k++) {
        sum += raw[k];
        cnt++;
      }
      final localMean = sum / cnt;

      // Expand contrast around active musical range [0.08 .. 0.74] -> [0 .. 1]
      final stretched = ((v - 0.08) / 0.66).clamp(0.0, 1.0);
      // Power curve (1.42) deepens valleys while making transients punch dramatically to 1.0
      var punchy = math.pow(stretched, 1.42).toDouble();
      // Unsharp-mask local contrast + energetic per-bar micro-variation gated by real energy
      final delta = (v - localMean) * 0.65;
      final flutter = 0.84 +
          0.32 *
              math.sin(phaseSec * (9.0 + (i % 5) * 2.3) + i * 2.17);
      punchy = ((punchy + delta) * flutter).clamp(0.0, 1.0);
      out[i] = punchy;
    }
    return out;
  }

  /// Generates a deterministic randomized 7-color sequence with zero adjacent duplicates.
  static List<int> buildRandomRainbowIndices(int count, int seed) {
    final rng = math.Random(seed);
    final indices = List<int>.filled(count, 0);
    var prev = -1;
    for (var i = 0; i < count; i++) {
      var pick = rng.nextInt(7);
      if (pick == prev) {
        pick = (pick + 1 + rng.nextInt(6)) % 7;
      }
      indices[i] = pick;
      prev = pick;
    }
    return indices;
  }

  @override
  State<AudioSpectrumVisualizer> createState() =>
      _AudioSpectrumVisualizerState();
}

class _AudioSpectrumVisualizerState extends State<AudioSpectrumVisualizer>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final ValueNotifier<int> _paintTick = ValueNotifier<int>(0);
  List<double> _levels = List<double>.filled(48, 0.0);
  List<int> _colorIndices =
      AudioSpectrumVisualizer.buildRandomRainbowIndices(48, 1337);
  String? _lastTrackId;
  Duration? _lastTick;
  double _animTimeSec = 0.0;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    widget.music.isPlayingNotifier.addListener(_syncTickerState);
    widget.music.spectrumRevision.addListener(_syncTickerState);
    widget.music.metaRevision.addListener(_onTrackMetaChanged);
    _onTrackMetaChanged();
    _syncTickerState();
  }

  @override
  void didUpdateWidget(covariant AudioSpectrumVisualizer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.music != widget.music) {
      oldWidget.music.isPlayingNotifier.removeListener(_syncTickerState);
      oldWidget.music.spectrumRevision.removeListener(_syncTickerState);
      oldWidget.music.metaRevision.removeListener(_onTrackMetaChanged);
      widget.music.isPlayingNotifier.addListener(_syncTickerState);
      widget.music.spectrumRevision.addListener(_syncTickerState);
      widget.music.metaRevision.addListener(_onTrackMetaChanged);
      _onTrackMetaChanged();
    }
    _syncTickerState();
  }

  @override
  void dispose() {
    widget.music.isPlayingNotifier.removeListener(_syncTickerState);
    widget.music.spectrumRevision.removeListener(_syncTickerState);
    widget.music.metaRevision.removeListener(_onTrackMetaChanged);
    _ticker.dispose();
    _paintTick.dispose();
    super.dispose();
  }

  void _onTrackMetaChanged() {
    final tid = widget.music.currentTrack?.id;
    if (tid != _lastTrackId) {
      _lastTrackId = tid;
      final seed = (tid?.hashCode ?? 1337) ^ 0x5A3C;
      _colorIndices = AudioSpectrumVisualizer.buildRandomRainbowIndices(
        _levels.length,
        seed,
      );
      _paintTick.value = _paintTick.value + 1;
    }
  }

  void _resizeLevelsIfNeeded(int desiredCount) {
    final targetCount = desiredCount.clamp(24, 160);
    if (_levels.length == targetCount) return;
    final next = List<double>.filled(targetCount, 0.0);
    final oldLen = _levels.length;
    if (oldLen > 0) {
      for (var i = 0; i < targetCount; i++) {
        final srcIdx =
            targetCount > 1 ? (i * (oldLen - 1) ~/ (targetCount - 1)) : 0;
        next[i] = _levels[srcIdx.clamp(0, oldLen - 1)];
      }
    }
    _levels = next;
    final seed = (_lastTrackId?.hashCode ?? 1337) ^ 0x5A3C;
    _colorIndices = AudioSpectrumVisualizer.buildRandomRainbowIndices(
      targetCount,
      seed,
    );
  }

  bool get _hasResidualEnergy {
    for (final v in _levels) {
      if (v > 0.004) return true;
    }
    return false;
  }

  void _syncTickerState() {
    final shouldRun = widget.music.isPlaying || _hasResidualEnergy;
    if (shouldRun && !_ticker.isActive) {
      _lastTick = null;
      _ticker.start();
    } else if (!shouldRun && _ticker.isActive) {
      _ticker.stop();
      _lastTick = null;
    }
  }

  void _onTick(Duration elapsed) {
    final dtSec = _lastTick == null
        ? (1.0 / 60.0)
        : ((elapsed - _lastTick!).inMicroseconds / 1e6).clamp(0.001, 0.05);
    _lastTick = elapsed;
    _animTimeSec += dtSec;

    final playing = widget.music.isPlaying;
    final spec = widget.music.spectrum;
    final count = _levels.length;

    List<double>? targets;
    if (playing && spec != null && spec.frameCount > 0) {
      final raw = AudioSpectrumVisualizer.sampleRealFrame(
        spec,
        widget.music.interpolatedPositionMs,
        count,
      );
      targets = AudioSpectrumVisualizer.enhanceDynamics(
        raw,
        phaseSec: _animTimeSec,
      );
    } else if (playing) {
      // Energetic fallback wave while first-time FFT finishes (<300ms) or exotic codec
      final seed = (widget.music.currentTrack?.id.hashCode ?? 17).abs() % 97;
      targets = List<double>.generate(count, (i) {
        final norm = count > 1 ? i / (count - 1) : 0.5;
        final w1 = math.sin(_animTimeSec * 4.8 + norm * 9.0 + seed * 0.13);
        final w2 = math.sin(_animTimeSec * 8.2 - norm * 18.0 + i * 0.9);
        final w3 = math.cos(_animTimeSec * 2.9 + i * 1.7);
        final combined = ((w1 * 0.45 + w2 * 0.35 + w3 * 0.20) * 0.5 + 0.5);
        return math.pow(combined, 1.5).toDouble().clamp(0.04, 0.78);
      });
    }

    // Snappy hardware-EQ ballistics: instant rise on beats + brisk drop in valleys
    final attackAlpha = 1.0 - math.exp(-dtSec * 42.0);
    final releaseAlpha = 1.0 - math.exp(-dtSec * 15.0);
    var maxLevel = 0.0;

    for (var i = 0; i < count; i++) {
      final target = targets != null ? targets[i] : 0.0;
      final cur = _levels[i];
      final alpha = target >= cur ? attackAlpha : releaseAlpha;
      var next = cur + (target - cur) * alpha;
      if (!playing && next < 0.004) next = 0.0;
      _levels[i] = next;
      if (next > maxLevel) maxLevel = next;
    }

    _paintTick.value = _paintTick.value + 1;

    // Auto-sleep Ticker once smoothly settled to zero on pause (0% idle CPU/GPU)
    if (!playing && maxLevel <= 0.004) {
      _ticker.stop();
      _lastTick = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: RepaintBoundary(
        child: SizedBox(
          height: widget.height,
          width: double.infinity,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: widget.horizontalPadding),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final availW = constraints.maxWidth.isFinite
                    ? constraints.maxWidth
                    : 480.0;
                final desiredBars =
                    (availW / widget.barPitch).round().clamp(24, 160);
                _resizeLevelsIfNeeded(desiredBars);

                return CustomPaint(
                  painter: _SpectrumBarsPainter(
                    levels: _levels,
                    colorIndices: _colorIndices,
                    color: widget.barColor,
                    rainbow: widget.rainbow,
                    barFillRatio: widget.barFillRatio,
                    maxOpacity: widget.maxOpacity,
                    minBarHeight: widget.minBarHeight,
                    isDark: widget.isDark,
                    repaint: _paintTick,
                  ),
                  isComplex: false,
                  willChange: true,
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _SpectrumBarsPainter extends CustomPainter {
  final List<double> levels;
  final List<int> colorIndices;
  final Color color;
  final bool rainbow;
  final double barFillRatio;
  final double maxOpacity;
  final double minBarHeight;
  final bool isDark;

  _SpectrumBarsPainter({
    required this.levels,
    required this.colorIndices,
    required this.color,
    required this.rainbow,
    required this.barFillRatio,
    required this.maxOpacity,
    required this.minBarHeight,
    required this.isDark,
    required super.repaint,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final count = levels.length;
    if (count == 0 || size.width <= 0 || size.height <= 0) return;

    final palette = isDark
        ? AudioSpectrumVisualizer.rainbowDarkPalette
        : AudioSpectrumVisualizer.rainbowLightPalette;
    final slotW = size.width / count;
    final barW = (slotW * barFillRatio).clamp(2.4, 6.2);
    final paint = Paint()..style = PaintingStyle.fill;

    for (var i = 0; i < count; i++) {
      final level = levels[i].clamp(0.0, 1.0);
      if (level <= 0.003) continue;

      final barH = (minBarHeight + level * (size.height - minBarHeight))
          .clamp(minBarHeight, size.height);
      final cx = (i + 0.5) * slotW;
      final left = cx - barW * 0.5;
      final top = size.height - barH;
      final rect = Rect.fromLTWH(left, top, barW, barH);

      final baseColor = rainbow
          ? palette[colorIndices[i % colorIndices.length] % palette.length]
          : color;
      final alpha = (maxOpacity * (0.68 + 0.32 * level)).clamp(0.0, 1.0);
      paint.color = baseColor.withValues(alpha: alpha);

      // Sharp architectural rectangular bars (0px corner radius)
      canvas.drawRect(rect, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _SpectrumBarsPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.rainbow != rainbow ||
        oldDelegate.barFillRatio != barFillRatio ||
        oldDelegate.maxOpacity != maxOpacity ||
        oldDelegate.minBarHeight != minBarHeight ||
        oldDelegate.isDark != isDark ||
        oldDelegate.levels.length != levels.length ||
        oldDelegate.colorIndices != colorIndices;
  }
}
