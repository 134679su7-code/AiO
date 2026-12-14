import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/sync.dart';

/// iPhone Duo-inspired two-part circular interconnect & transfer status dial:
///
/// Outer Ring:
/// - **Top Dotted Arc** (cap 5, left-to-right by registration order):
///   Green = device online, Gray = device offline.
/// - **Bottom Progress Arc**:
///   Single continuous arc when only uploading or only downloading;
///   Splits cleanly into two proportional arcs (Left = Upload, Right = Download)
///   weighted by total bytes when both directions are active simultaneously.
///   Arc & arrow color encodes transport route:
///   Emerald Green = P2P Direct, Apple Blue = Server Relay.
///
/// Center Indicator:
/// - Gray dot: No cloud configured (pure local mode)
/// - Red dot: Cloud configured but disconnected / reconnecting / error
/// - Green dot: Connected to cloud & idle
/// - Animated ↑ / ↓ / ↑↓ arrows: Actively uploading / downloading / bidirectional
class SyncRingButton extends StatefulWidget {
  final AioAppState appState;
  final SyncController sync;
  final VoidCallback onTap;
  final double size;

  const SyncRingButton({
    super.key,
    required this.appState,
    required this.sync,
    required this.onTap,
    this.size = 40,
  });

  @override
  State<SyncRingButton> createState() => _SyncRingButtonState();
}

class _SyncRingButtonState extends State<SyncRingButton>
    with SingleTickerProviderStateMixin {
  static const int _maxDeviceDots = 5;
  static const Duration _flowTickInterval = Duration(milliseconds: 33); // ~30 FPS cap
  static const double _flowCycleMs = 1150.0;

  final ValueNotifier<double> _flowPhase = ValueNotifier<double>(0.0);
  Timer? _flowTimer;
  DateTime? _lastFlowTickAt;
  bool _tickerModeEnabled = true;
  late final AnimationController _morphCtrl;

  double _fromUpProgress = 0;
  double _toUpProgress = 0;
  double _fromDownProgress = 0;
  double _toDownProgress = 0;
  double _fromUpShare = 0.5;
  double _toUpShare = 0.5;

  @override
  void initState() {
    super.initState();
    _morphCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
      value: 1.0,
    );
    widget.sync.addListener(_onStateChanged);
    widget.appState.addListener(_onStateChanged);
    WindowChrome.isRenderActiveNotifier.addListener(_syncAnimations);
    _syncAnimations(immediate: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    if (_tickerModeEnabled != enabled) {
      _tickerModeEnabled = enabled;
      _syncAnimations();
    }
  }

  @override
  void didUpdateWidget(covariant SyncRingButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sync != widget.sync) {
      oldWidget.sync.removeListener(_onStateChanged);
      widget.sync.addListener(_onStateChanged);
    }
    if (oldWidget.appState != widget.appState) {
      oldWidget.appState.removeListener(_onStateChanged);
      widget.appState.addListener(_onStateChanged);
    }
    _syncAnimations();
  }

  @override
  void dispose() {
    widget.sync.removeListener(_onStateChanged);
    widget.appState.removeListener(_onStateChanged);
    WindowChrome.isRenderActiveNotifier.removeListener(_syncAnimations);
    _stopFlowTimer();
    _flowPhase.dispose();
    _morphCtrl.dispose();
    super.dispose();
  }

  void _stopFlowTimer() {
    _flowTimer?.cancel();
    _flowTimer = null;
    _lastFlowTickAt = null;
  }

  void _onStateChanged() {
    if (!mounted) return;
    _syncAnimations();
    setState(() {});
  }

  void _syncAnimations({bool immediate = false}) {
    final sync = widget.sync;
    final st = sync.status;
    final isUploading = sync.isEnabled && sync.isUploading;
    final isDownloading = sync.isEnabled && sync.isDownloading;
    final isReconnecting =
        sync.isEnabled && !sync.isOnline && (st.running || st.phase == 'connecting');
    final needsFlow = _tickerModeEnabled &&
        WindowChrome.isRenderActiveNotifier.value &&
        (isUploading || isDownloading || isReconnecting);

    if (needsFlow) {
      if (_flowTimer == null) {
        _lastFlowTickAt = DateTime.now();
        _flowTimer = Timer.periodic(_flowTickInterval, (_) {
          if (!mounted ||
              !_tickerModeEnabled ||
              !WindowChrome.isRenderActiveNotifier.value) {
            _stopFlowTimer();
            return;
          }
          final now = DateTime.now();
          final dtMs = _lastFlowTickAt == null
              ? 33.0
              : now.difference(_lastFlowTickAt!).inMilliseconds.clamp(8, 120).toDouble();
          _lastFlowTickAt = now;
          _flowPhase.value = (_flowPhase.value + dtMs / _flowCycleMs) % 1.0;
        });
      }
    } else if (_flowTimer != null) {
      _stopFlowTimer();
      _flowPhase.value = 0.0;
    }

    final nextUpProg = isUploading ? sync.uploadProgress : 0.0;
    final nextDnProg = isDownloading ? sync.downloadProgress : 0.0;

    final upVol = st.uploadTotalBytes.toDouble();
    final dnVol = st.downloadTotalBytes.toDouble();
    final double nextUpShare;
    if (isUploading && isDownloading) {
      final sum = upVol + dnVol;
      final raw = sum > 0 ? upVol / sum : 0.5;
      nextUpShare = raw.clamp(0.20, 0.80);
    } else if (isUploading) {
      nextUpShare = 1.0;
    } else if (isDownloading) {
      nextUpShare = 0.0;
    } else {
      nextUpShare = 0.5;
    }

    final changed = (nextUpProg - _toUpProgress).abs() > 0.002 ||
        (nextDnProg - _toDownProgress).abs() > 0.002 ||
        (nextUpShare - _toUpShare).abs() > 0.002;

    if (immediate) {
      _fromUpProgress = _toUpProgress = nextUpProg;
      _fromDownProgress = _toDownProgress = nextDnProg;
      _fromUpShare = _toUpShare = nextUpShare;
      _morphCtrl.value = 1.0;
    } else if (changed) {
      final t = Curves.easeOutCubic.transform(_morphCtrl.value);
      _fromUpProgress = _lerp(_fromUpProgress, _toUpProgress, t);
      _fromDownProgress = _lerp(_fromDownProgress, _toDownProgress, t);
      _fromUpShare = _lerp(_fromUpShare, _toUpShare, t);
      _toUpProgress = nextUpProg;
      _toDownProgress = nextDnProg;
      _toUpShare = nextUpShare;
      _morphCtrl.forward(from: 0.0);
    }
  }

  static double _lerp(double a, double b, double t) => a + (b - a) * t;

  /// Returns up to 5 boolean online flags sorted left-to-right by device registration order.
  List<bool> _buildDeviceDots(SyncStatusSnapshot st, bool cloudConnected) {
    final ordered = List<SyncDeviceInfo>.from(st.devices)
      ..sort((a, b) {
        final cmp = a.registeredAtMs.compareTo(b.registeredAtMs);
        if (cmp != 0) return cmp;
        return a.deviceId.compareTo(b.deviceId);
      });

    if (ordered.isEmpty) {
      return [cloudConnected];
    }
    if (ordered.length <= _maxDeviceDots) {
      return ordered.map((d) => cloudConnected && d.online).toList();
    }
    // Cap at 5 dots: first 4 devices in registration order + 5th dot summarizes remaining devices
    final dots = <bool>[
      for (var i = 0; i < _maxDeviceDots - 1; i++)
        cloudConnected && ordered[i].online,
    ];
    final anyRestOnline =
        cloudConnected && ordered.skip(_maxDeviceDots - 1).any((d) => d.online);
    dots.add(anyRestOnline);
    return dots;
  }

  static String _fmtBytesShort(BigInt raw) {
    final b = raw.toInt();
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static String _routeLabel(String kind) {
    if (kind == 'direct') return 'P2P 直连';
    if (kind == 'relay') return '服务器中继';
    return '连接中';
  }

  String _buildTooltip() {
    final sync = widget.sync;
    final st = sync.status;
    if (!sync.isEnabled) {
      return '纯本地模式（未连接私有云）';
    }
    if (!sync.isOnline) {
      return st.lastError != null
          ? '私有云未连接：${st.lastError}'
          : '私有云未连接，正在重连…';
    }
    final up = sync.isUploading;
    final dn = sync.isDownloading;
    if (up || dn) {
      final parts = <String>[];
      if (up) {
        parts.add(
          '上传 ${_fmtBytesShort(st.uploadDoneBytes)}/${_fmtBytesShort(st.uploadTotalBytes)} (${_routeLabel(st.uploadRouteKind)})',
        );
      }
      if (dn) {
        parts.add(
          '下载 ${_fmtBytesShort(st.downloadDoneBytes)}/${_fmtBytesShort(st.downloadTotalBytes)} (${_routeLabel(st.downloadRouteKind)})',
        );
      }
      return parts.join(' · ');
    }
    final totalDevs = st.devices.length;
    final onlineDevs = st.devices.where((d) => d.online).length;
    final pending = sync.totalPendingOffline;
    if (pending > 0) {
      return '私有云在线 · $onlineDevs/$totalDevs 台在线 · $pending 项待源设备上线';
    }
    return totalDevs > 0
        ? '私有云在线 · $onlineDevs/$totalDevs 台设备在线'
        : '私有云在线';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final sync = widget.sync;
    final st = sync.status;

    final cloudEnabled = sync.isEnabled;
    final cloudOnline = cloudEnabled && sync.isOnline;
    final isUploading = cloudEnabled && sync.isUploading;
    final isDownloading = cloudEnabled && sync.isDownloading;
    final isReconnecting =
        cloudEnabled && !cloudOnline && (st.running || st.phase == 'connecting');
    final deviceDots =
        cloudEnabled ? _buildDeviceDots(st, cloudOnline) : const <bool>[];

    return RepaintBoundary(
      child: Tooltip(
        message: _buildTooltip(),
        child: Material(
          color: Colors.transparent,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: widget.onTap,
            child: SizedBox(
              width: widget.size,
              height: widget.size,
              child: AnimatedBuilder(
                animation: Listenable.merge([_flowPhase, _morphCtrl]),
                builder: (context, _) {
                  final mt = Curves.easeOutCubic.transform(_morphCtrl.value);
                  final upProg = _lerp(_fromUpProgress, _toUpProgress, mt);
                  final dnProg = _lerp(_fromDownProgress, _toDownProgress, mt);
                  final upShare = _lerp(_fromUpShare, _toUpShare, mt);

                  return CustomPaint(
                    painter: _SyncRingPainter(
                      isDark: isDark,
                      surfaceColor: scheme.surface,
                      trackColor: scheme.outlineVariant.withValues(
                        alpha: isDark ? 0.55 : 0.72,
                      ),
                      cloudEnabled: cloudEnabled,
                      cloudOnline: cloudOnline,
                      isReconnecting: isReconnecting,
                      isUploading: isUploading,
                      isDownloading: isDownloading,
                      uploadProgress: upProg,
                      downloadProgress: dnProg,
                      uploadShare: upShare,
                      uploadRouteKind: st.uploadRouteKind,
                      downloadRouteKind: st.downloadRouteKind,
                      deviceDots: deviceDots,
                      flowPhase: _flowPhase.value,
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class SyncRingDialGeometry {
  final double dotStepDeg;
  final double firstDotDeg;
  final double arcStartDeg;
  final double arcSweepMagnitudeDeg;
  final double arcSplitGapDeg;
  final double dotRadius;
  final double clearGapDeg;
  final double dotHalfDeg;
  final double capHalfDeg;

  const SyncRingDialGeometry({
    required this.dotStepDeg,
    required this.firstDotDeg,
    required this.arcStartDeg,
    required this.arcSweepMagnitudeDeg,
    required this.arcSplitGapDeg,
    required this.dotRadius,
    required this.clearGapDeg,
    required this.dotHalfDeg,
    required this.capHalfDeg,
  });

  /// Computes top-dot and bottom-arc angles so that the visual edge-to-edge
  /// clear gap is identical between dot↔dot, dot↔arc, and upload↔download arcs.
  static SyncRingDialGeometry compute({
    required int dotCount,
    required double radius,
    required double dialSize,
    required double strokeWidth,
  }) {
    const radToDeg = 180.0 / math.pi;
    // Matches the crisp clear spacing of the top device dots (~13.75° edge-to-edge).
    const clearGapDeg = 0.24 * radToDeg;
    final dotRadius = dialSize >= 40 ? 2.0 : 1.8;
    final capRadius = strokeWidth / 2.0;

    final safeR = math.max(radius, 4.0);
    final dotHalfDeg = (dotRadius / safeR) * radToDeg;
    final capHalfDeg = (capRadius / safeR) * radToDeg;

    final dotStepDeg = clearGapDeg + 2.0 * dotHalfDeg;
    final dotToArcDeg = clearGapDeg + dotHalfDeg + capHalfDeg;
    final arcSplitGapDeg = clearGapDeg + 2.0 * capHalfDeg;

    if (dotCount <= 0) {
      return SyncRingDialGeometry(
        dotStepDeg: dotStepDeg,
        firstDotDeg: -90.0,
        arcStartDeg: 270.0,
        arcSweepMagnitudeDeg: 360.0,
        arcSplitGapDeg: arcSplitGapDeg,
        dotRadius: dotRadius,
        clearGapDeg: clearGapDeg,
        dotHalfDeg: dotHalfDeg,
        capHalfDeg: capHalfDeg,
      );
    }

    final dotsSpanDeg = (dotCount - 1) * dotStepDeg;
    final firstDotDeg = -90.0 - dotsSpanDeg / 2.0;
    final topOpeningDeg = dotsSpanDeg + 2.0 * dotToArcDeg;
    final arcSweepMagnitudeDeg = (360.0 - topOpeningDeg).clamp(120.0, 340.0);
    // Counter-clockwise left endpoint of bottom arc, expressed in positive [0, 360) deg.
    final arcStartDeg = (firstDotDeg - dotToArcDeg) + 360.0;

    return SyncRingDialGeometry(
      dotStepDeg: dotStepDeg,
      firstDotDeg: firstDotDeg,
      arcStartDeg: arcStartDeg,
      arcSweepMagnitudeDeg: arcSweepMagnitudeDeg,
      arcSplitGapDeg: arcSplitGapDeg,
      dotRadius: dotRadius,
      clearGapDeg: clearGapDeg,
      dotHalfDeg: dotHalfDeg,
      capHalfDeg: capHalfDeg,
    );
  }
}

class _SyncRingPainter extends CustomPainter {
  final bool isDark;
  final Color surfaceColor;
  final Color trackColor;
  final bool cloudEnabled;
  final bool cloudOnline;
  final bool isReconnecting;
  final bool isUploading;
  final bool isDownloading;
  final double uploadProgress;
  final double downloadProgress;
  final double uploadShare;
  final String uploadRouteKind;
  final String downloadRouteKind;
  final List<bool> deviceDots;
  final double flowPhase;

  const _SyncRingPainter({
    required this.isDark,
    required this.surfaceColor,
    required this.trackColor,
    required this.cloudEnabled,
    required this.cloudOnline,
    required this.isReconnecting,
    required this.isUploading,
    required this.isDownloading,
    required this.uploadProgress,
    required this.downloadProgress,
    required this.uploadShare,
    required this.uploadRouteKind,
    required this.downloadRouteKind,
    required this.deviceDots,
    required this.flowPhase,
  });

  static double _deg(double d) => d * math.pi / 180.0;

  Color get _greenColor =>
      isDark ? const Color(0xFF30D158) : const Color(0xFF28B94E);
  Color get _blueColor => const Color(0xFF0A84FF);
  Color get _probingColor =>
      isDark ? const Color(0xFF64D2FF) : const Color(0xFF32ADE6);
  Color get _redColor =>
      isDark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30);
  Color get _grayCenterColor =>
      isDark ? const Color(0xFF8E8E93) : const Color(0xFF98989D);
  Color get _grayDotColor =>
      isDark ? const Color(0xFF5A5A60) : const Color(0xFFBCBCC2);

  Color _routeColor(String kind) {
    if (kind == 'direct') return _greenColor;
    if (kind == 'relay') return _blueColor;
    return _probingColor;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final ringStroke = size.width >= 40 ? 2.4 : 2.15;
    final radius = (size.shortestSide / 2) - ringStroke - 0.8;

    // Subtle circular dial backing
    canvas.drawCircle(
      center,
      radius - ringStroke * 0.4,
      Paint()..color = surfaceColor.withValues(alpha: isDark ? 0.88 : 0.94),
    );

    if (!cloudEnabled) {
      // Pure local mode: understated continuous gray ring + centered gray dot
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4
          ..color = trackColor.withValues(alpha: isDark ? 0.72 : 0.85),
      );
      _drawCenterDot(canvas, center, size.shortestSide * 0.115, _grayCenterColor);
      return;
    }

    final geom = SyncRingDialGeometry.compute(
      dotCount: deviceDots.length,
      radius: radius,
      dialSize: size.shortestSide,
      strokeWidth: ringStroke,
    );

    // 1. TOP ZONE: Device online/offline dotted arc (left-to-right by registration order, max 5)
    _drawTopDeviceDots(canvas, center, radius, geom);

    // 2. BOTTOM ZONE: Dual-segment proportional transfer progress arc
    // Dynamically reaches up to meet the outermost dots with the exact same visual clear gap.
    _drawBottomProgressArc(canvas, center, radius, ringStroke, geom);

    // 3. CENTER ZONE: Animated transfer arrows OR live status dot
    if (isUploading || isDownloading) {
      _drawAnimatedArrows(canvas, center, radius - ringStroke - 1.6);
    } else if (cloudOnline) {
      _drawCenterDot(
        canvas,
        center,
        size.shortestSide * 0.118,
        _greenColor,
        glow: true,
      );
    } else {
      final pulse = isReconnecting
          ? 0.90 + 0.16 * (0.5 + 0.5 * math.sin(flowPhase * math.pi * 2))
          : 1.0;
      _drawCenterDot(
        canvas,
        center,
        size.shortestSide * 0.118 * pulse,
        _redColor,
        glow: isReconnecting,
      );
    }
  }

  void _drawTopDeviceDots(
    Canvas canvas,
    Offset center,
    double radius,
    SyncRingDialGeometry geom,
  ) {
    final count = deviceDots.length;
    if (count == 0) return;

    final dotRadius = geom.dotRadius;

    for (var i = 0; i < count; i++) {
      final angle = _deg(geom.firstDotDeg + i * geom.dotStepDeg);
      final pos = Offset(
        center.dx + radius * math.cos(angle),
        center.dy + radius * math.sin(angle),
      );
      final online = deviceDots[i];
      if (online) {
        canvas.drawCircle(
          pos,
          dotRadius + 1.1,
          Paint()..color = _greenColor.withValues(alpha: 0.22),
        );
      }
      canvas.drawCircle(
        pos,
        dotRadius,
        Paint()..color = online ? _greenColor : _grayDotColor,
      );
    }
  }

  void _drawBottomProgressArc(
    Canvas canvas,
    Offset center,
    double radius,
    double strokeWidth,
    SyncRingDialGeometry geom,
  ) {
    final startDeg = geom.arcStartDeg;
    final sweepMag = geom.arcSweepMagnitudeDeg;
    final totalSweepDeg = -sweepMag;
    final rect = Rect.fromCircle(center: center, radius: radius);

    final trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..color = trackColor;

    // Disconnected state: subtle bottom track + gentle red sweep while reconnecting
    if (!cloudOnline && !isUploading && !isDownloading) {
      canvas.drawArc(
        rect,
        _deg(startDeg),
        _deg(totalSweepDeg),
        false,
        trackPaint..color = _redColor.withValues(alpha: isDark ? 0.24 : 0.20),
      );
      if (isReconnecting) {
        // Ping-pong smooth scanner arc across the bottom trough
        final wave = 0.5 - 0.5 * math.cos(flowPhase * math.pi * 2);
        final segDeg = math.min(46.0, sweepMag * 0.35);
        final travelDeg = sweepMag - segDeg;
        final segStart = startDeg - travelDeg * wave;
        canvas.drawArc(
          rect,
          _deg(segStart),
          _deg(-segDeg),
          false,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeWidth
            ..strokeCap = StrokeCap.round
            ..color = _redColor.withValues(alpha: 0.85),
        );
      }
      return;
    }

    // Idle online state: clean quiet bottom arc
    if (!isUploading && !isDownloading) {
      canvas.drawArc(
        rect,
        _deg(startDeg),
        _deg(totalSweepDeg),
        false,
        trackPaint,
      );
      return;
    }

    // Active single-direction transfer: one continuous bottom arc
    if (isUploading != isDownloading) {
      canvas.drawArc(
        rect,
        _deg(startDeg),
        _deg(totalSweepDeg),
        false,
        trackPaint,
      );
      final prog = (isUploading ? uploadProgress : downloadProgress).clamp(0.05, 1.0);
      final routeColor =
          _routeColor(isUploading ? uploadRouteKind : downloadRouteKind);
      canvas.drawArc(
        rect,
        _deg(startDeg),
        _deg(totalSweepDeg * prog),
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth
          ..strokeCap = StrokeCap.round
          ..color = routeColor,
      );
      return;
    }

    // Active bidirectional transfer: two proportional segments separated by the same visual clear gap
    // Left = Upload (↑), Right = Download (↓)
    final gapDeg = geom.arcSplitGapDeg;
    final usableDeg = math.max(20.0, sweepMag - gapDeg);
    final upSpanDeg = usableDeg * uploadShare;
    final dnSpanDeg = usableDeg * (1.0 - uploadShare);

    final upStartDeg = startDeg;
    final dnStartDeg = startDeg - upSpanDeg - gapDeg;

    // Upload trough + progress fill (Left segment)
    canvas.drawArc(
      rect,
      _deg(upStartDeg),
      _deg(-upSpanDeg),
      false,
      trackPaint,
    );
    final upFill = uploadProgress.clamp(0.08, 1.0);
    canvas.drawArc(
      rect,
      _deg(upStartDeg),
      _deg(-upSpanDeg * upFill),
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..color = _routeColor(uploadRouteKind),
    );

    // Download trough + progress fill (Right segment)
    canvas.drawArc(
      rect,
      _deg(dnStartDeg),
      _deg(-dnSpanDeg),
      false,
      trackPaint,
    );
    final dnFill = downloadProgress.clamp(0.08, 1.0);
    canvas.drawArc(
      rect,
      _deg(dnStartDeg),
      _deg(-dnSpanDeg * dnFill),
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..color = _routeColor(downloadRouteKind),
    );
  }

  void _drawCenterDot(
    Canvas canvas,
    Offset center,
    double radius,
    Color color, {
    bool glow = false,
  }) {
    if (glow) {
      canvas.drawCircle(
        center,
        radius + 2.4,
        Paint()..color = color.withValues(alpha: 0.22),
      );
    }
    canvas.drawCircle(center, radius, Paint()..color = color);
  }

  void _drawAnimatedArrows(Canvas canvas, Offset center, double clipRadius) {
    canvas.save();
    canvas.clipPath(
      Path()..addOval(Rect.fromCircle(center: center, radius: clipRadius)),
    );

    final travel = clipRadius * 1.45;
    final dual = isUploading && isDownloading;
    final arrowHalfHeight = dual ? clipRadius * 0.36 : clipRadius * 0.42;
    final arrowWing = dual ? clipRadius * 0.22 : clipRadius * 0.28;
    final strokeW = dual ? 1.75 : 2.0;

    if (dual) {
      // Left: Upload ↑ (glides upward), Right: Download ↓ (glides downward)
      final xOffset = clipRadius * 0.31;
      _drawConveyorArrow(
        canvas,
        Offset(center.dx - xOffset, center.dy),
        upward: true,
        travel: travel,
        halfH: arrowHalfHeight,
        wing: arrowWing,
        strokeWidth: strokeW,
        color: _routeColor(uploadRouteKind),
      );
      _drawConveyorArrow(
        canvas,
        Offset(center.dx + xOffset, center.dy),
        upward: false,
        travel: travel,
        halfH: arrowHalfHeight,
        wing: arrowWing,
        strokeWidth: strokeW,
        color: _routeColor(downloadRouteKind),
      );
    } else if (isUploading) {
      _drawConveyorArrow(
        canvas,
        center,
        upward: true,
        travel: travel,
        halfH: arrowHalfHeight,
        wing: arrowWing,
        strokeWidth: strokeW,
        color: _routeColor(uploadRouteKind),
      );
    } else {
      _drawConveyorArrow(
        canvas,
        center,
        upward: false,
        travel: travel,
        halfH: arrowHalfHeight,
        wing: arrowWing,
        strokeWidth: strokeW,
        color: _routeColor(downloadRouteKind),
      );
    }

    canvas.restore();
  }

  /// Draws a seamless dual-phase conveyor arrow gliding smoothly inside the clipped center.
  void _drawConveyorArrow(
    Canvas canvas,
    Offset origin, {
    required bool upward,
    required double travel,
    required double halfH,
    required double wing,
    required double strokeWidth,
    required Color color,
  }) {
    final dir = upward ? -1.0 : 1.0;
    for (final offsetPhase in [flowPhase, flowPhase - 1.0]) {
      // Map phase in [-0.5, 0.5] to vertical travel around center
      final norm = offsetPhase + 0.5; // [0..1] for primary, [-1..0] for incoming
      final dy = (norm - 0.5) * travel * dir;
      final distRatio = (dy.abs() / (travel * 0.65)).clamp(0.0, 1.0);
      final alpha = (1.0 - distRatio * distRatio).clamp(0.0, 1.0);
      if (alpha <= 0.02) continue;

      final p = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = color.withValues(alpha: alpha);

      final c = Offset(origin.dx, origin.dy + dy);
      // Shaft
      canvas.drawLine(
        Offset(c.dx, c.dy - halfH),
        Offset(c.dx, c.dy + halfH),
        p,
      );
      // Arrowhead
      final tipY = upward ? c.dy - halfH : c.dy + halfH;
      final wingY = upward ? tipY + wing : tipY - wing;
      final head = Path()
        ..moveTo(c.dx - wing, wingY)
        ..lineTo(c.dx, tipY)
        ..lineTo(c.dx + wing, wingY);
      canvas.drawPath(head, p);
    }
  }

  @override
  bool shouldRepaint(covariant _SyncRingPainter old) {
    return old.isDark != isDark ||
        old.cloudEnabled != cloudEnabled ||
        old.cloudOnline != cloudOnline ||
        old.isReconnecting != isReconnecting ||
        old.isUploading != isUploading ||
        old.isDownloading != isDownloading ||
        old.uploadProgress != uploadProgress ||
        old.downloadProgress != downloadProgress ||
        old.uploadShare != uploadShare ||
        old.uploadRouteKind != uploadRouteKind ||
        old.downloadRouteKind != downloadRouteKind ||
        old.flowPhase != flowPhase ||
        !_listEquals(old.deviceDots, deviceDots);
  }

  static bool _listEquals(List<bool> a, List<bool> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
