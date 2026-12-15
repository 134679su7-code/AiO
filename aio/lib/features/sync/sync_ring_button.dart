import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/frame_pacer.dart';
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
  static const double _flowCycleUs = 1150000.0;

  final ValueNotifier<double> _flowPhase = ValueNotifier<double>(0.0);
  bool _tickerModeEnabled = true;
  bool _pacerSubscribed = false;
  int? _lastFlowUs;
  late final AnimationController _morphCtrl;

  double _fromUpProgress = 0;
  double _toUpProgress = 0;
  double _fromDownProgress = 0;
  double _toDownProgress = 0;
  double _fromVaultUpProgress = 0;
  double _toVaultUpProgress = 0;
  double _fromVaultDownProgress = 0;
  double _toVaultDownProgress = 0;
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
    if (enabled != _tickerModeEnabled) {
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
    _setPacerSubscribed(false);
    _flowPhase.dispose();
    _morphCtrl.dispose();
    super.dispose();
  }

  void _setPacerSubscribed(bool active) {
    if (active == _pacerSubscribed) return;
    _pacerSubscribed = active;
    if (active) {
      _lastFlowUs = null;
      AioFramePacer.instance.addListener(_onFlowTick);
    } else {
      AioFramePacer.instance.removeListener(_onFlowTick);
      _lastFlowUs = null;
    }
  }

  void _onFlowTick(int timestampUs) {
    if (!_tickerModeEnabled || !WindowChrome.isRenderActiveNotifier.value) {
      _setPacerSubscribed(false);
      return;
    }
    final dtUs = _lastFlowUs == null
        ? 16667.0
        : (timestampUs - _lastFlowUs!).clamp(4000, 100000).toDouble();
    _lastFlowUs = timestampUs;
    _flowPhase.value = (_flowPhase.value + dtUs / _flowCycleUs) % 1.0;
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
    final isVaultUploading = sync.isEnabled && sync.isVaultUploading;
    final isVaultDownloading = sync.isEnabled && sync.isVaultDownloading;
    final hasAnyUpload = isUploading || isVaultUploading;
    final hasAnyDownload = isDownloading || isVaultDownloading;
    final isReconnecting =
        sync.isEnabled && !sync.isOnline && (st.running || st.phase == 'connecting');
    final needsFlow = _tickerModeEnabled &&
        WindowChrome.isRenderActiveNotifier.value &&
        (hasAnyUpload || hasAnyDownload || isReconnecting);

    if (needsFlow) {
      _setPacerSubscribed(true);
    } else {
      if (_pacerSubscribed) {
        _setPacerSubscribed(false);
        _flowPhase.value = 0.0;
      }
    }

    final nextUpProg = isUploading ? sync.uploadProgress : 0.0;
    final nextDnProg = isDownloading ? sync.downloadProgress : 0.0;
    final nextVaultUpProg = isVaultUploading ? sync.vaultUploadProgress : 0.0;
    final nextVaultDnProg = isVaultDownloading ? sync.vaultDownloadProgress : 0.0;

    final upVol = (isUploading ? st.uploadTotalBytes.toDouble() : 0.0) +
        (isVaultUploading ? st.vaultUploadTotalBytes.toDouble() : 0.0);
    final dnVol = (isDownloading ? st.downloadTotalBytes.toDouble() : 0.0) +
        (isVaultDownloading ? st.vaultDownloadTotalBytes.toDouble() : 0.0);
    final double nextUpShare;
    if (hasAnyUpload && hasAnyDownload) {
      final sum = upVol + dnVol;
      final raw = sum > 0 ? upVol / sum : 0.5;
      nextUpShare = raw.clamp(0.20, 0.80);
    } else if (hasAnyUpload) {
      nextUpShare = 1.0;
    } else if (hasAnyDownload) {
      nextUpShare = 0.0;
    } else {
      nextUpShare = 0.5;
    }

    final changed = (nextUpProg - _toUpProgress).abs() > 0.002 ||
        (nextDnProg - _toDownProgress).abs() > 0.002 ||
        (nextVaultUpProg - _toVaultUpProgress).abs() > 0.002 ||
        (nextVaultDnProg - _toVaultDownProgress).abs() > 0.002 ||
        (nextUpShare - _toUpShare).abs() > 0.002;

    if (immediate) {
      _fromUpProgress = _toUpProgress = nextUpProg;
      _fromDownProgress = _toDownProgress = nextDnProg;
      _fromVaultUpProgress = _toVaultUpProgress = nextVaultUpProg;
      _fromVaultDownProgress = _toVaultDownProgress = nextVaultDnProg;
      _fromUpShare = _toUpShare = nextUpShare;
      _morphCtrl.value = 1.0;
    } else if (changed) {
      final t = Curves.easeOutCubic.transform(_morphCtrl.value);
      _fromUpProgress = _lerp(_fromUpProgress, _toUpProgress, t);
      _fromDownProgress = _lerp(_fromDownProgress, _toDownProgress, t);
      _fromVaultUpProgress = _lerp(_fromVaultUpProgress, _toVaultUpProgress, t);
      _fromVaultDownProgress = _lerp(_fromVaultDownProgress, _toVaultDownProgress, t);
      _fromUpShare = _lerp(_fromUpShare, _toUpShare, t);
      _toUpProgress = nextUpProg;
      _toDownProgress = nextDnProg;
      _toVaultUpProgress = nextVaultUpProg;
      _toVaultDownProgress = nextVaultDnProg;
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
    final showVaultText = widget.appState.isVaultUnlocked;
    final vUp = showVaultText && sync.isVaultUploading;
    final vDn = showVaultText && sync.isVaultDownloading;
    if (up || dn || vUp || vDn) {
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
      if (vUp) {
        parts.add('静默上传 ${(sync.vaultUploadProgress * 100).round()}%');
      }
      if (vDn) {
        parts.add('静默下载 ${(sync.vaultDownloadProgress * 100).round()}%');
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
    final isVaultUploading = cloudEnabled && sync.isVaultUploading;
    final isVaultDownloading = cloudEnabled && sync.isVaultDownloading;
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
                  final vUpProg =
                      _lerp(_fromVaultUpProgress, _toVaultUpProgress, mt);
                  final vDnProg =
                      _lerp(_fromVaultDownProgress, _toVaultDownProgress, mt);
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
                      isVaultUploading: isVaultUploading,
                      isVaultDownloading: isVaultDownloading,
                      uploadProgress: upProg,
                      downloadProgress: dnProg,
                      vaultUploadProgress: vUpProg,
                      vaultDownloadProgress: vDnProg,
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
  final bool isVaultUploading;
  final bool isVaultDownloading;
  final double uploadProgress;
  final double downloadProgress;
  final double vaultUploadProgress;
  final double vaultDownloadProgress;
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
    required this.isVaultUploading,
    required this.isVaultDownloading,
    required this.uploadProgress,
    required this.downloadProgress,
    required this.vaultUploadProgress,
    required this.vaultDownloadProgress,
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
  Color get _vaultAmberColor =>
      isDark ? const Color(0xFFFFB340) : const Color(0xFFD97706);
  Color get _redColor =>
      isDark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30);
  Color get _grayCenterColor =>
      isDark ? const Color(0xFF8E8E93) : const Color(0xFF98989D);
  Color get _grayDotColor =>
      isDark ? const Color(0xFF5A5A60) : const Color(0xFFBCBCC2);

  bool get _hasAnyUpload => isUploading || isVaultUploading;
  bool get _hasAnyDownload => isDownloading || isVaultDownloading;
  bool get _hasSameDirConcurrent =>
      (isUploading && isVaultUploading) || (isDownloading && isVaultDownloading);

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

    // 3. CENTER ZONE: Animated transfer arrows / amber double-chevrons OR live status dot
    if (_hasAnyUpload || _hasAnyDownload) {
      final clipInset = _hasSameDirConcurrent ? 3.8 : 1.6;
      _drawAnimatedArrows(canvas, center, radius - ringStroke - clipInset);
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

  void _drawDirectionalSegment({
    required Canvas canvas,
    required Rect outerRect,
    required Rect innerRect,
    required double startDeg,
    required double spanDeg,
    required double outerStroke,
    required double innerStroke,
    required Paint trackPaint,
    required bool hasNormal,
    required double normalProgress,
    required Color normalColor,
    required bool hasVault,
    required double vaultProgress,
    required double minFill,
  }) {
    canvas.drawArc(
      outerRect,
      _deg(startDeg),
      _deg(-spanDeg),
      false,
      trackPaint,
    );

    if (hasNormal) {
      final fill = normalProgress.clamp(minFill, 1.0);
      canvas.drawArc(
        outerRect,
        _deg(startDeg),
        _deg(-spanDeg * fill),
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = outerStroke
          ..strokeCap = StrokeCap.round
          ..color = normalColor,
      );
      if (hasVault) {
        // Same-direction simultaneous normal + silent vault transfer:
        // draw a crisp concentric inner amber-gold micro-arc in parallel!
        canvas.drawArc(
          innerRect,
          _deg(startDeg),
          _deg(-spanDeg),
          false,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = innerStroke
            ..strokeCap = StrokeCap.round
            ..color = _vaultAmberColor.withValues(alpha: isDark ? 0.22 : 0.20),
        );
        final vFill = vaultProgress.clamp(0.08, 1.0);
        canvas.drawArc(
          innerRect,
          _deg(startDeg),
          _deg(-spanDeg * vFill),
          false,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = innerStroke
            ..strokeCap = StrokeCap.round
            ..color = _vaultAmberColor,
        );
      }
    } else if (hasVault) {
      // Pure silent vault transfer on this direction: warm amber-gold outer arc!
      final vFill = vaultProgress.clamp(minFill, 1.0);
      canvas.drawArc(
        outerRect,
        _deg(startDeg),
        _deg(-spanDeg * vFill),
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = outerStroke
          ..strokeCap = StrokeCap.round
          ..color = _vaultAmberColor,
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
    final innerStroke = (strokeWidth * 0.64).clamp(1.3, 1.65);
    final innerRadius = math.max(6.0, radius - strokeWidth - 1.4);
    final innerRect = Rect.fromCircle(center: center, radius: innerRadius);

    final trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..color = trackColor;

    // Disconnected state: subtle bottom track + gentle red sweep while reconnecting
    if (!cloudOnline && !_hasAnyUpload && !_hasAnyDownload) {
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
    if (!_hasAnyUpload && !_hasAnyDownload) {
      canvas.drawArc(
        rect,
        _deg(startDeg),
        _deg(totalSweepDeg),
        false,
        trackPaint,
      );
      return;
    }

    // Active single-direction transfer (normal, pure vault, or same-direction concurrent)
    if (_hasAnyUpload != _hasAnyDownload) {
      if (_hasAnyUpload) {
        _drawDirectionalSegment(
          canvas: canvas,
          outerRect: rect,
          innerRect: innerRect,
          startDeg: startDeg,
          spanDeg: sweepMag,
          outerStroke: strokeWidth,
          innerStroke: innerStroke,
          trackPaint: trackPaint,
          hasNormal: isUploading,
          normalProgress: uploadProgress,
          normalColor: _routeColor(uploadRouteKind),
          hasVault: isVaultUploading,
          vaultProgress: vaultUploadProgress,
          minFill: 0.05,
        );
      } else {
        _drawDirectionalSegment(
          canvas: canvas,
          outerRect: rect,
          innerRect: innerRect,
          startDeg: startDeg,
          spanDeg: sweepMag,
          outerStroke: strokeWidth,
          innerStroke: innerStroke,
          trackPaint: trackPaint,
          hasNormal: isDownloading,
          normalProgress: downloadProgress,
          normalColor: _routeColor(downloadRouteKind),
          hasVault: isVaultDownloading,
          vaultProgress: vaultDownloadProgress,
          minFill: 0.05,
        );
      }
      return;
    }

    // Active bidirectional transfer: two proportional segments separated by the same visual clear gap
    // Left = Upload (↑ / ⌃), Right = Download (↓ / ⌄)
    final gapDeg = geom.arcSplitGapDeg;
    final usableDeg = math.max(20.0, sweepMag - gapDeg);
    final upSpanDeg = usableDeg * uploadShare;
    final dnSpanDeg = usableDeg * (1.0 - uploadShare);

    final upStartDeg = startDeg;
    final dnStartDeg = startDeg - upSpanDeg - gapDeg;

    _drawDirectionalSegment(
      canvas: canvas,
      outerRect: rect,
      innerRect: innerRect,
      startDeg: upStartDeg,
      spanDeg: upSpanDeg,
      outerStroke: strokeWidth,
      innerStroke: innerStroke,
      trackPaint: trackPaint,
      hasNormal: isUploading,
      normalProgress: uploadProgress,
      normalColor: _routeColor(uploadRouteKind),
      hasVault: isVaultUploading,
      vaultProgress: vaultUploadProgress,
      minFill: 0.08,
    );

    _drawDirectionalSegment(
      canvas: canvas,
      outerRect: rect,
      innerRect: innerRect,
      startDeg: dnStartDeg,
      spanDeg: dnSpanDeg,
      outerStroke: strokeWidth,
      innerStroke: innerStroke,
      trackPaint: trackPaint,
      hasNormal: isDownloading,
      normalProgress: downloadProgress,
      normalColor: _routeColor(downloadRouteKind),
      hasVault: isVaultDownloading,
      vaultProgress: vaultDownloadProgress,
      minFill: 0.08,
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
    final safeClip = math.max(5.5, clipRadius);
    canvas.save();
    canvas.clipPath(
      Path()..addOval(Rect.fromCircle(center: center, radius: safeClip)),
    );

    final travel = safeClip * 1.45;
    final dual = _hasAnyUpload && _hasAnyDownload;
    final arrowHalfHeight = dual ? safeClip * 0.36 : safeClip * 0.42;
    final arrowWing = dual ? safeClip * 0.22 : safeClip * 0.28;
    final strokeW = dual ? 1.7 : 1.95;

    if (dual) {
      // Left: Upload (↑ normal / ⌃ vault), Right: Download (↓ normal / ⌄ vault)
      final xOffset = safeClip * 0.31;
      _drawDirectionGlyph(
        canvas,
        Offset(center.dx - xOffset, center.dy),
        upward: true,
        hasNormal: isUploading,
        normalColor: _routeColor(uploadRouteKind),
        hasVault: isVaultUploading,
        travel: travel,
        halfH: arrowHalfHeight,
        wing: arrowWing,
        strokeWidth: strokeW,
        haloRadius: safeClip * 0.40,
      );
      _drawDirectionGlyph(
        canvas,
        Offset(center.dx + xOffset, center.dy),
        upward: false,
        hasNormal: isDownloading,
        normalColor: _routeColor(downloadRouteKind),
        hasVault: isVaultDownloading,
        travel: travel,
        halfH: arrowHalfHeight,
        wing: arrowWing,
        strokeWidth: strokeW,
        haloRadius: safeClip * 0.40,
      );
    } else if (_hasAnyUpload) {
      _drawDirectionGlyph(
        canvas,
        center,
        upward: true,
        hasNormal: isUploading,
        normalColor: _routeColor(uploadRouteKind),
        hasVault: isVaultUploading,
        travel: travel,
        halfH: arrowHalfHeight,
        wing: arrowWing,
        strokeWidth: strokeW,
        haloRadius: safeClip * 0.56,
      );
    } else {
      _drawDirectionGlyph(
        canvas,
        center,
        upward: false,
        hasNormal: isDownloading,
        normalColor: _routeColor(downloadRouteKind),
        hasVault: isVaultDownloading,
        travel: travel,
        halfH: arrowHalfHeight,
        wing: arrowWing,
        strokeWidth: strokeW,
        haloRadius: safeClip * 0.56,
      );
    }

    canvas.restore();
  }

  void _drawDirectionGlyph(
    Canvas canvas,
    Offset origin, {
    required bool upward,
    required bool hasNormal,
    required Color normalColor,
    required bool hasVault,
    required double travel,
    required double halfH,
    required double wing,
    required double strokeWidth,
    required double haloRadius,
  }) {
    if (hasNormal && hasVault) {
      // Same-direction concurrent: gentle amber breathing core halo behind normal arrow
      final breath = 0.5 + 0.5 * math.sin(flowPhase * math.pi * 2);
      canvas.drawCircle(
        origin,
        haloRadius * (0.90 + 0.12 * breath),
        Paint()
          ..color = _vaultAmberColor.withValues(
            alpha: (isDark ? 0.16 : 0.14) + 0.14 * breath,
          ),
      );
      _drawConveyorArrow(
        canvas,
        origin,
        upward: upward,
        travel: travel,
        halfH: halfH,
        wing: wing,
        strokeWidth: strokeWidth,
        color: normalColor,
      );
    } else if (hasNormal) {
      _drawConveyorArrow(
        canvas,
        origin,
        upward: upward,
        travel: travel,
        halfH: halfH,
        wing: wing,
        strokeWidth: strokeWidth,
        color: normalColor,
      );
    } else if (hasVault) {
      _drawConveyorDoubleChevron(
        canvas,
        origin,
        upward: upward,
        travel: travel,
        wing: wing * 1.06,
        strokeWidth: strokeWidth * 0.94,
        color: _vaultAmberColor,
      );
    }
  }

  /// Draws a bespoke warm amber-gold double-chevron (`⌃` / `⌄`) conveyor animation
  /// reserved exclusively for silent Vault transfers so the owner can tell at a glance
  /// that a silent encrypted transfer is running (never mistaken for a stuck sync bug).
  void _drawConveyorDoubleChevron(
    Canvas canvas,
    Offset origin, {
    required bool upward,
    required double travel,
    required double wing,
    required double strokeWidth,
    required Color color,
  }) {
    final dir = upward ? -1.0 : 1.0;
    final breath = 0.80 + 0.20 * (0.5 + 0.5 * math.sin(flowPhase * math.pi * 2));
    final pairGap = wing * 0.96;

    for (final offsetPhase in [flowPhase, flowPhase - 1.0]) {
      final norm = offsetPhase + 0.5;
      final dy = (norm - 0.5) * travel * dir;
      final distRatio = (dy.abs() / (travel * 0.65)).clamp(0.0, 1.0);
      final baseAlpha = (1.0 - distRatio * distRatio).clamp(0.0, 1.0) * breath;
      if (baseAlpha <= 0.02) continue;

      final leadTipY = origin.dy + dy + (upward ? -pairGap * 0.5 : pairGap * 0.5);
      final trailTipY = leadTipY - dir * pairGap;

      for (final (tipY, mult) in [(leadTipY, 1.0), (trailTipY, 0.56)]) {
        final wingY = upward ? tipY + wing : tipY - wing;
        final path = Path()
          ..moveTo(origin.dx - wing, wingY)
          ..lineTo(origin.dx, tipY)
          ..lineTo(origin.dx + wing, wingY);
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeWidth
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..color = color.withValues(alpha: (baseAlpha * mult).clamp(0.0, 1.0)),
        );
      }
    }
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
        old.isVaultUploading != isVaultUploading ||
        old.isVaultDownloading != isVaultDownloading ||
        old.uploadProgress != uploadProgress ||
        old.downloadProgress != downloadProgress ||
        old.vaultUploadProgress != vaultUploadProgress ||
        old.vaultDownloadProgress != vaultDownloadProgress ||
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
