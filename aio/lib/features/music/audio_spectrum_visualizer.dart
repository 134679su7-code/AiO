import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/features/music/music_controller.dart';
import 'package:aio/src/rust/api/models.dart';

/// Real audio-reactive bottom-edge bar spectrum visualizer.
///
/// Renders smooth, pill-topped vertical bars anchored to the bottom edge of
/// [FullPlayerPage] and [MiniPlayerBar], driven by Rust's 24-band logarithmic
/// FFT envelope ([AudioSpectrumData]) at 60/120fps with physical VU-meter
/// attack/release ballistics.
///
/// Performance guarantees:
/// - Isolated inside [IgnorePointer] + [RepaintBoundary] (0 layout/parent repaints).
/// - Completely stops its [Ticker] once bars settle to 0 after pausing (0% idle CPU).
/// - Smoothly transitions from a gentle, low-amplitude waiting pulse while a track's
///   spectrum is first being analyzed (<300ms) or for exotic unsupported codecs.
class AudioSpectrumVisualizer extends StatefulWidget {
  final MusicController music;
  final Color barColor;
  final double height;
  final int barCount;
  final double maxOpacity;
  final double minBarHeight;
  final double horizontalPadding;

  const AudioSpectrumVisualizer({
    super.key,
    required this.music,
    required this.barColor,
    required this.height,
    this.barCount = 36,
    this.maxOpacity = 0.26,
    this.minBarHeight = 2.0,
    this.horizontalPadding = 0.0,
  });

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

    for (var i = 0; i < barCount; i++) {
      final bandPos =
          barCount > 1 ? (i * (bands - 1) / (barCount - 1)) : 0.0;
      final b0 = bandPos.floor().clamp(0, bands - 1);
      final b1 = (b0 + 1).clamp(0, bands - 1);
      final bFrac = bandPos - b0;

      final v00 = data.frames[base0 + b0] / 255.0;
      final v01 = data.frames[base0 + b1] / 255.0;
      final v0 = v00 + (v01 - v00) * bFrac;

      final v10 = data.frames[base1 + b0] / 255.0;
      final v11 = data.frames[base1 + b1] / 255.0;
      final v1 = v10 + (v11 - v10) * bFrac;

      out[i] = (v0 + (v1 - v0) * frac).clamp(0.0, 1.0);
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
  late List<double> _levels;
  Duration? _lastTick;
  double _fallbackPhase = 0.0;

  @override
  void initState() {
    super.initState();
    _levels = List<double>.filled(widget.barCount, 0.0);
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
    if (oldWidget.barCount != widget.barCount) {
      final next = List<double>.filled(widget.barCount, 0.0);
      final oldLen = _levels.length;
      if (oldLen > 0) {
        for (var i = 0; i < widget.barCount; i++) {
          final srcIdx =
              widget.barCount > 1 ? (i * (oldLen - 1) ~/ (widget.barCount - 1)) : 0;
          next[i] = _levels[srcIdx.clamp(0, oldLen - 1)];
        }
      }
      _levels = next;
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
      // Gentle restrained breathing pulse while the first-time FFT finishes (<300ms)
      // or for exotic codecs symphonia doesn't decode.
      _fallbackPhase += dtSec * 3.1;
      final seed = (widget.music.currentTrack?.id.hashCode ?? 17).abs() % 97;
      targets = List<double>.generate(count, (i) {
        final norm = count > 1 ? i / (count - 1) : 0.5;
        final w1 = math.sin(_fallbackPhase * 1.4 + norm * 6.2 + seed * 0.13);
        final w2 = math.sin(_fallbackPhase * 2.3 - norm * 11.4 + seed * 0.29);
        final w3 = math.cos(_fallbackPhase * 0.85 + norm * 3.8);
        final arch = 0.55 + 0.45 * math.sin(norm * math.pi);
        return (((w1 * 0.45 + w2 * 0.35 + w3 * 0.20) * 0.5 + 0.5) * 0.42 * arch)
            .clamp(0.04, 0.48);
      });
    }

    // Frame-rate independent VU-meter attack/release smoothing
    final attackAlpha = 1.0 - math.exp(-dtSec * 26.0);
    final releaseAlpha = 1.0 - math.exp(-dtSec * 8.5);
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
            child: CustomPaint(
              painter: _SpectrumBarsPainter(
                levels: _levels,
                color: widget.barColor,
                maxOpacity: widget.maxOpacity,
                minBarHeight: widget.minBarHeight,
                repaint: _paintTick,
              ),
              isComplex: false,
              willChange: true,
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
  final double maxOpacity;
  final double minBarHeight;

  _SpectrumBarsPainter({
    required this.levels,
    required this.color,
    required this.maxOpacity,
    required this.minBarHeight,
    required super.repaint,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final count = levels.length;
    if (count == 0 || size.width <= 0 || size.height <= 0) return;

    // Compute crisp, evenly spaced slender pill bars across the full width
    final slotW = size.width / count;
    final barW = (slotW * 0.46).clamp(2.2, 6.0);
    final radius = Radius.circular(barW * 0.5);
    final paint = Paint()..style = PaintingStyle.fill;

    for (var i = 0; i < count; i++) {
      final level = levels[i].clamp(0.0, 1.0);
      if (level <= 0.003) continue;

      // Subtle edge taper so the outer corners blend gracefully into window/card edges
      final pos = count > 1 ? i / (count - 1) : 0.5;
      final edgeDist = math.min(pos, 1.0 - pos);
      final edgeFactor = (edgeDist / 0.12).clamp(0.28, 1.0);

      final barH = (minBarHeight + level * (size.height - minBarHeight))
          .clamp(minBarHeight, size.height);
      final cx = (i + 0.5) * slotW;
      final left = cx - barW * 0.5;
      final top = size.height - barH;
      final rect = Rect.fromLTWH(left, top, barW, barH);

      final tipAlpha =
          (maxOpacity * (0.45 + 0.55 * level) * edgeFactor).clamp(0.0, 1.0);
      final baseAlpha = (tipAlpha * 0.24).clamp(0.0, 1.0);

      paint.shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          color.withValues(alpha: tipAlpha),
          color.withValues(alpha: baseAlpha),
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
        oldDelegate.maxOpacity != maxOpacity ||
        oldDelegate.minBarHeight != minBarHeight ||
        oldDelegate.levels.length != levels.length;
  }
}
