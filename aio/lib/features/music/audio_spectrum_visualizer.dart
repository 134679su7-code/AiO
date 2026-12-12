import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/features/music/music_controller.dart';
import 'package:aio/src/rust/api/models.dart';

/// Real audio-reactive bottom-edge bar spectrum visualizer.
///
/// Automatically computes a lush, uniform bar density from the actual rendered
/// width ([barPitch], [barFillRatio]) and resamples Rust's 24-band logarithmic
/// FFT envelope via smooth Catmull-Rom cubic interpolation at 60/120fps with
/// physical VU-meter attack/release ballistics.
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

  /// Fraction of each pitch slot occupied by the bar (`0.58` -> ~58% bar, 42% crisp gap).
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
    this.barPitch = 8.5,
    this.barFillRatio = 0.60,
    this.maxOpacity = 0.80,
    this.minBarHeight = 3.0,
    this.horizontalPadding = 0.0,
    this.isDark = true,
  });

  /// Smooth Catmull-Rom spline interpolation between 4 evenly spaced samples.
  static double _catmullRom(double p0, double p1, double p2, double p3, double t) {
    final t2 = t * t;
    final t3 = t2 * t;
    return 0.5 *
        ((2.0 * p1) +
            (-p0 + p2) * t +
            (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 +
            (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3);
  }

  /// Pure deterministic resampler from 24-band Rust FFT frames at [posMs] to [barCount]
  /// normalized heights (`0.0..1.0`) with smooth cubic frequency interpolation.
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

    // First interpolate time across the 24 real FFT bands
    final bandVals = List<double>.filled(bands, 0.0);
    for (var b = 0; b < bands; b++) {
      final v0 = data.frames[base0 + b] / 255.0;
      final v1 = data.frames[base1 + b] / 255.0;
      bandVals[b] = v0 + (v1 - v0) * frac;
    }

    // Then resample smoothly across barCount using Catmull-Rom cubic interpolation
    // so dense 80-130 bar arrays flow seamlessly without blocky stair-stepping.
    for (var i = 0; i < barCount; i++) {
      final bandPos = barCount > 1 ? (i * (bands - 1) / (barCount - 1)) : 0.0;
      final b1 = bandPos.floor().clamp(0, bands - 1);
      final t = bandPos - b1;
      if (t < 1e-6) {
        out[i] = bandVals[b1].clamp(0.0, 1.0);
      } else {
        final b0 = (b1 - 1).clamp(0, bands - 1);
        final b2 = (b1 + 1).clamp(0, bands - 1);
        final b3 = (b1 + 2).clamp(0, bands - 1);
        out[i] = _catmullRom(
          bandVals[b0],
          bandVals[b1],
          bandVals[b2],
          bandVals[b3],
          t,
        ).clamp(0.0, 1.0);
      }
    }
    return out;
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
  Duration? _lastTick;
  double _fallbackPhase = 0.0;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    widget.music.isPlayingNotifier.addListener(_syncTickerState);
    widget.music.spectrumRevision.addListener(_syncTickerState);
    _syncTickerState();
  }

  @override
  void didUpdateWidget(covariant AudioSpectrumVisualizer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.music != widget.music) {
      oldWidget.music.isPlayingNotifier.removeListener(_syncTickerState);
      oldWidget.music.spectrumRevision.removeListener(_syncTickerState);
      widget.music.isPlayingNotifier.addListener(_syncTickerState);
      widget.music.spectrumRevision.addListener(_syncTickerState);
    }
    _syncTickerState();
  }

  @override
  void dispose() {
    widget.music.isPlayingNotifier.removeListener(_syncTickerState);
    widget.music.spectrumRevision.removeListener(_syncTickerState);
    _ticker.dispose();
    _paintTick.dispose();
    super.dispose();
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

    final playing = widget.music.isPlaying;
    final spec = widget.music.spectrum;
    final count = _levels.length;

    List<double>? targets;
    if (playing && spec != null && spec.frameCount > 0) {
      targets = AudioSpectrumVisualizer.sampleRealFrame(
        spec,
        widget.music.interpolatedPositionMs,
        count,
      );
    } else if (playing) {
      // Gentle breathing wave while first-time FFT finishes (<300ms) or exotic codec
      _fallbackPhase += dtSec * 3.4;
      final seed = (widget.music.currentTrack?.id.hashCode ?? 17).abs() % 97;
      targets = List<double>.generate(count, (i) {
        final norm = count > 1 ? i / (count - 1) : 0.5;
        final w1 = math.sin(_fallbackPhase * 1.4 + norm * 7.5 + seed * 0.13);
        final w2 = math.sin(_fallbackPhase * 2.5 - norm * 14.0 + seed * 0.29);
        final w3 = math.cos(_fallbackPhase * 0.9 + norm * 4.2);
        final arch = 0.62 + 0.38 * math.sin(norm * math.pi);
        return (((w1 * 0.45 + w2 * 0.35 + w3 * 0.20) * 0.5 + 0.5) * 0.52 * arch)
            .clamp(0.06, 0.58);
      });
    }

    // Frame-rate independent VU-meter attack/release smoothing
    final attackAlpha = 1.0 - math.exp(-dtSec * 28.0);
    final releaseAlpha = 1.0 - math.exp(-dtSec * 9.0);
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
  final Color color;
  final bool rainbow;
  final double barFillRatio;
  final double maxOpacity;
  final double minBarHeight;
  final bool isDark;

  _SpectrumBarsPainter({
    required this.levels,
    required this.color,
    required this.rainbow,
    required this.barFillRatio,
    required this.maxOpacity,
    required this.minBarHeight,
    required this.isDark,
    required super.repaint,
  });

  Color _colorForPosition(double pos) {
    if (!rainbow) return color;
    // Continuous 7-color rainbow sweep across frequency bands:
    // red (0°) -> orange -> gold -> emerald -> cyan -> azure -> violet/magenta (315°)
    final hue = (pos * 315.0) % 360.0;
    return HSLColor.fromAHSL(
      1.0,
      hue,
      isDark ? 0.88 : 0.82,
      isDark ? 0.60 : 0.47,
    ).toColor();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final count = levels.length;
    if (count == 0 || size.width <= 0 || size.height <= 0) return;

    final slotW = size.width / count;
    final barW = (slotW * barFillRatio).clamp(2.4, 6.2);
    final radius = Radius.circular(barW * 0.5);
    final paint = Paint()..style = PaintingStyle.fill;

    for (var i = 0; i < count; i++) {
      final level = levels[i].clamp(0.0, 1.0);
      if (level <= 0.003) continue;

      final pos = count > 1 ? i / (count - 1) : 0.5;
      final edgeDist = math.min(pos, 1.0 - pos);
      final edgeFactor = (edgeDist / 0.05).clamp(0.50, 1.0);

      final barH = (minBarHeight + level * (size.height - minBarHeight))
          .clamp(minBarHeight, size.height);
      final cx = (i + 0.5) * slotW;
      final left = cx - barW * 0.5;
      final top = size.height - barH;
      final rect = Rect.fromLTWH(left, top, barW, barH);

      final baseColor = _colorForPosition(pos);
      final tipColor = isDark
          ? Color.lerp(baseColor, Colors.white, 0.30)!
          : baseColor;

      final tipAlpha =
          (maxOpacity * (0.66 + 0.34 * level) * edgeFactor).clamp(0.0, 1.0);
      final baseAlpha = (tipAlpha * 0.50).clamp(0.0, 1.0);

      paint.shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          tipColor.withValues(alpha: tipAlpha),
          baseColor.withValues(alpha: baseAlpha),
        ],
      ).createShader(rect);

      canvas.drawRRect(
        RRect.fromRectAndCorners(rect, topLeft: radius, topRight: radius),
        paint,
      );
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
        oldDelegate.levels.length != levels.length;
  }
}
