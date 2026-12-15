import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/theme/frame_pacer.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/src/rust/api/models.dart';

/// Audio-reactive dynamic bar spectrum visualizer driven by real FFT envelopes
/// precomputed in Rust (`AudioSpectrumData`, 24 log-spaced bands @ 50ms/frame).
///
/// Performance-engineered for silky 60 FPS across 60/120/240Hz multi-monitor setups:
/// - Driven by unified [AioFramePacer] (native Windows `DwmFlush()` VBlank lock at
///   exact 60.000 FPS with ZERO 120/240Hz empty Flutter frames & ZERO OS timer judder).
/// - Auto-sleeps completely (0% CPU/GPU) when paused & settled, covered by another
///   route (`TickerMode`), or when minimized / hidden to tray.
/// - Precomputes rainbow colors & edge attenuation once per layout and paints solid
///   rounded bars (ZERO per-bar `LinearGradient` shader allocations) wrapped in a
///   single tiny strip-sized vertical alpha fade (`BlendMode.dstIn`) so bar tips glow
///   vibrantly while the base fades cleanly behind transport buttons and lyrics.
class AudioSpectrumVisualizer extends StatefulWidget {
  final MusicController music;
  final Color barColor;
  final bool rainbow;
  final double height;
  final double barPitch;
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
    this.height = 68,
    this.barPitch = 8.5,
    this.barFillRatio = 0.60,
    this.maxOpacity = 0.80,
    this.minBarHeight = 3.0,
    this.horizontalPadding = 0.0,
    this.isDark = true,
  });

  static double _catmullRom(double p0, double p1, double p2, double p3, double t) {
    final t2 = t * t;
    final t3 = t2 * t;
    return 0.5 *
        ((2.0 * p1) +
            (-p0 + p2) * t +
            (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 +
            (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3);
  }

  /// Pure deterministic resampler exposed for unit tests.
  /// Interpolates temporally between adjacent 50ms FFT frames and spatially across
  /// the 24 log-spaced frequency bands into [barCount] smooth visual columns (`0..1`).
  static List<double> sampleRealFrame(
    AudioSpectrumData spec,
    int positionMs,
    int barCount,
  ) {
    final out = List<double>.filled(barCount, 0.0);
    if (barCount <= 0 || spec.bands <= 0 || spec.frameCount <= 0) return out;
    final bands = spec.bands;
    final frameMs = spec.frameMs > 0 ? spec.frameMs : 50;
    final maxFrame = spec.frameCount - 1;
    final exactFrame = (positionMs <= 0 ? 0.0 : positionMs / frameMs)
        .clamp(0.0, maxFrame.toDouble());
    final f0 = exactFrame.floor();
    final f1 = math.min(maxFrame, f0 + 1);
    final frac = exactFrame - f0;

    final base0 = f0 * bands;
    final base1 = f1 * bands;
    final bytes = spec.frames;
    if (base1 + bands > bytes.length) return out;

    final bandVals = List<double>.filled(bands, 0.0);
    for (var b = 0; b < bands; b++) {
      final v0 = bytes[base0 + b] / 255.0;
      final v1 = bytes[base1 + b] / 255.0;
      bandVals[b] = v0 + (v1 - v0) * frac;
    }

    if (bands == 1) {
      for (var i = 0; i < barCount; i++) {
        out[i] = bandVals[0].clamp(0.0, 1.0);
      }
      return out;
    }

    for (var i = 0; i < barCount; i++) {
      final norm = barCount > 1 ? i / (barCount - 1) : 0.0;
      final bandPos = norm * (bands - 1);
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

class _AudioSpectrumVisualizerState extends State<AudioSpectrumVisualizer> {
  static const _verticalFadeGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [
      Color(0xFFFFFFFF), // 100% vibrant glowing tip
      Color(0xDCFFFFFF), // 86% upper body
      Color(0x6BFFFFFF), // 42% gentle fade at base so transport buttons stay crisp
    ],
    stops: [0.0, 0.42, 1.0],
  );

  bool _tickerModeEnabled = true;
  bool _pacerSubscribed = false;
  int? _lastTickUs;

  final ValueNotifier<int> _paintTick = ValueNotifier<int>(0);
  List<double> _levels = List<double>.filled(48, 0.0);
  double _fallbackPhase = 0.0;

  // Cached per-bar palette & edge factors so paint() allocates ZERO HSL/Gradient objects
  List<Color> _cachedColors = const [];
  List<double> _cachedEdges = const [];
  int _paletteCount = -1;
  bool _paletteRainbow = false;
  bool _paletteDark = true;
  int _paletteBaseArgb = 0;

  @override
  void initState() {
    super.initState();
    widget.music.isPlayingNotifier.addListener(_syncPacerState);
    widget.music.spectrumRevision.addListener(_syncPacerState);
    WindowChrome.isRenderActiveNotifier.addListener(_syncPacerState);
    _syncPacerState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    if (enabled != _tickerModeEnabled) {
      _tickerModeEnabled = enabled;
      _syncPacerState();
    }
  }

  @override
  void didUpdateWidget(covariant AudioSpectrumVisualizer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.music != widget.music) {
      oldWidget.music.isPlayingNotifier.removeListener(_syncPacerState);
      oldWidget.music.spectrumRevision.removeListener(_syncPacerState);
      widget.music.isPlayingNotifier.addListener(_syncPacerState);
      widget.music.spectrumRevision.addListener(_syncPacerState);
    }
    _syncPacerState();
  }

  @override
  void dispose() {
    widget.music.isPlayingNotifier.removeListener(_syncPacerState);
    widget.music.spectrumRevision.removeListener(_syncPacerState);
    WindowChrome.isRenderActiveNotifier.removeListener(_syncPacerState);
    _setPacerSubscribed(false);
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

  void _ensurePaletteCached(int count) {
    final baseArgb = widget.barColor.toARGB32();
    if (_paletteCount == count &&
        _paletteRainbow == widget.rainbow &&
        _paletteDark == widget.isDark &&
        _paletteBaseArgb == baseArgb) {
      return;
    }
    _paletteCount = count;
    _paletteRainbow = widget.rainbow;
    _paletteDark = widget.isDark;
    _paletteBaseArgb = baseArgb;

    final colors = List<Color>.filled(count, widget.barColor);
    final edges = List<double>.filled(count, 1.0);
    for (var i = 0; i < count; i++) {
      final pos = count > 1 ? i / (count - 1) : 0.5;
      final edgeDist = math.min(pos, 1.0 - pos);
      edges[i] = (edgeDist / 0.05).clamp(0.50, 1.0);

      if (widget.rainbow) {
        final hue = (pos * 315.0) % 360.0;
        final base = HSLColor.fromAHSL(
          1.0,
          hue,
          widget.isDark ? 0.88 : 0.82,
          widget.isDark ? 0.60 : 0.47,
        ).toColor();
        colors[i] = widget.isDark ? Color.lerp(base, Colors.white, 0.22)! : base;
      } else {
        colors[i] = widget.isDark
            ? Color.lerp(widget.barColor, Colors.white, 0.22)!
            : widget.barColor;
      }
    }
    _cachedColors = colors;
    _cachedEdges = edges;
  }

  bool get _hasResidualEnergy {
    for (final v in _levels) {
      if (v > 0.004) return true;
    }
    return false;
  }

  void _setPacerSubscribed(bool active) {
    if (active == _pacerSubscribed) return;
    _pacerSubscribed = active;
    if (active) {
      _lastTickUs = null;
      AioFramePacer.instance.addListener(_onPacerTick);
    } else {
      AioFramePacer.instance.removeListener(_onPacerTick);
      _lastTickUs = null;
    }
  }

  void _syncPacerState() {
    final shouldRun = _tickerModeEnabled &&
        WindowChrome.isRenderActiveNotifier.value &&
        (widget.music.isPlaying || _hasResidualEnergy);
    _setPacerSubscribed(shouldRun);
  }

  void _onPacerTick(int timestampUs) {
    if (!_tickerModeEnabled || !WindowChrome.isRenderActiveNotifier.value) {
      _setPacerSubscribed(false);
      return;
    }

    final dtSec = _lastTickUs == null
        ? (1.0 / 60.0)
        : ((timestampUs - _lastTickUs!) / 1e6).clamp(0.004, 0.05);
    _lastTickUs = timestampUs;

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
      _fallbackPhase += dtSec * 3.4;
      final seed = (widget.music.currentTrack?.id.hashCode ?? 17).abs() % 97;
      targets = List<double>.generate(count, (i) {
        final norm = count > 1 ? i / (count - 1) : 0.5;
        final w1 = math.sin(_fallbackPhase * 1.4 + norm * 7.5 + seed * 0.13);
        final w2 = math.sin(_fallbackPhase * 2.5 - norm * 14.0 + seed * 0.29);
        final w3 = math.cos(_fallbackPhase * 0.9 + norm * 4.2);
        final arch = 0.62 + 0.38 * math.sin(norm * math.pi);
        return (((w1 * 0.45 + w2 * 0.35 + w3 * 0.20) * 0.5 + 0.5) *
                0.52 *
                arch)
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

    // Auto-sleep once smoothly settled to zero on pause (0% idle CPU/GPU)
    if (!playing && maxLevel <= 0.004) {
      _setPacerSubscribed(false);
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
                _ensurePaletteCached(_levels.length);

                return ShaderMask(
                  shaderCallback: (rect) =>
                      _verticalFadeGradient.createShader(rect),
                  blendMode: BlendMode.dstIn,
                  child: CustomPaint(
                    painter: _SpectrumBarsPainter(
                      levels: _levels,
                      colors: _cachedColors,
                      edgeFactors: _cachedEdges,
                      barFillRatio: widget.barFillRatio,
                      maxOpacity: widget.maxOpacity,
                      minBarHeight: widget.minBarHeight,
                      repaint: _paintTick,
                    ),
                    isComplex: false,
                    willChange: true,
                  ),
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
  final List<Color> colors;
  final List<double> edgeFactors;
  final double barFillRatio;
  final double maxOpacity;
  final double minBarHeight;

  _SpectrumBarsPainter({
    required this.levels,
    required this.colors,
    required this.edgeFactors,
    required this.barFillRatio,
    required this.maxOpacity,
    required this.minBarHeight,
    required super.repaint,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final count = levels.length;
    if (count == 0 ||
        colors.length < count ||
        edgeFactors.length < count ||
        size.width <= 0 ||
        size.height <= 0) {
      return;
    }

    final slotW = size.width / count;
    final barW = (slotW * barFillRatio).clamp(2.4, 6.2);
    final radius = Radius.circular(barW * 0.5);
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

      final alpha = (maxOpacity * (0.64 + 0.36 * level) * edgeFactors[i])
          .clamp(0.0, 1.0);
      paint.color = colors[i].withValues(alpha: alpha);

      canvas.drawRRect(
        RRect.fromRectAndCorners(rect, topLeft: radius, topRight: radius),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SpectrumBarsPainter oldDelegate) {
    return !identical(oldDelegate.colors, colors) ||
        oldDelegate.barFillRatio != barFillRatio ||
        oldDelegate.maxOpacity != maxOpacity ||
        oldDelegate.minBarHeight != minBarHeight ||
        oldDelegate.levels.length != levels.length;
  }
}
