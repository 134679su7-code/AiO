import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/models.dart';
import 'package:aio/src/rust/api/sync.dart';

/// Pure single-line parser for the Quick Drop `::passphrase` unlock command.
/// Multi-line text (e.g. Markdown notes or code snippets) and `#` headings are NEVER intercepted.
class VaultPassphraseParser {
  static String? extractUnlockPassphrase(String rawText) {
    if (rawText.contains('\n') || rawText.contains('\r')) return null;
    final trimmed = rawText.trim();
    if (!trimmed.startsWith('::')) return null;
    final pass = trimmed.substring(2).trim();
    if (pass.isEmpty) return null;
    return pass;
  }
}

/// Computes boundary-safe satellite center coordinates around [ballCenter] inside [safeRect].
/// - In the open interior of the viewport, fans satellites symmetrically above the ball
///   so a user's thumb/hand never obscures them.
/// - Near any screen edge or corner, automatically rotates the fan toward the open interior
///   so every satellite remains 100% visible without clipping.
@visibleForTesting
List<Offset> computeVaultSatelliteCenters({
  required Offset ballCenter,
  required Rect safeRect,
  required int count,
  double radius = 74.0,
  double itemHalfW = 30.0,
  double itemHalfH = 34.0,
}) {
  if (count <= 0) return const [];
  final clampLeft = safeRect.left + itemHalfW;
  final clampRight = math.max(clampLeft, safeRect.right - itemHalfW);
  final clampTop = safeRect.top + itemHalfH;
  final clampBottom = math.max(clampTop, safeRect.bottom - itemHalfH);

  Offset clampPoint(Offset p) => Offset(
        p.dx.clamp(clampLeft, clampRight),
        p.dy.clamp(clampTop, clampBottom),
      );

  List<Offset> fanAt(double centerAngle, double stepRad) {
    final start = centerAngle - stepRad * (count - 1) / 2.0;
    return List<Offset>.generate(count, (i) {
      final a = start + i * stepRad;
      return Offset(
        ballCenter.dx + math.cos(a) * radius,
        ballCenter.dy + math.sin(a) * radius,
      );
    });
  }

  bool allInside(List<Offset> pts) {
    for (final p in pts) {
      if (p.dx < clampLeft ||
          p.dx > clampRight ||
          p.dy < clampTop ||
          p.dy > clampBottom) {
        return false;
      }
    }
    return true;
  }

  double angleDiff(double a, double b) {
    var d = (a - b) % (2 * math.pi);
    if (d > math.pi) d -= 2 * math.pi;
    if (d < -math.pi) d += 2 * math.pi;
    return d.abs();
  }

  // 1. Prefer a clean upward fan (-90 deg) when it fits completely inside safeRect
  const defaultStep = 56.0 * math.pi / 180.0;
  final upFan = fanAt(-math.pi / 2.0, defaultStep);
  if (allInside(upFan)) {
    return upFan;
  }

  // 2. Near an edge or corner: search 36 candidate base angles around the ball and pick
  //    the fully in-bounds arc closest to the inward direction toward viewport center.
  final inwardAngle = math.atan2(
    safeRect.center.dy - ballCenter.dy,
    safeRect.center.dx - ballCenter.dx,
  );
  for (final stepDeg in const [54.0, 46.0, 40.0]) {
    final stepRad = stepDeg * math.pi / 180.0;
    List<Offset>? best;
    double bestScore = double.infinity;
    for (var k = 0; k < 36; k++) {
      final candAngle = -math.pi + (2 * math.pi * k / 36.0);
      final pts = fanAt(candAngle, stepRad);
      if (!allInside(pts)) continue;
      // Favor inward-facing arcs, with a slight tie-break toward upper half (better thumb visibility)
      final score = angleDiff(candAngle, inwardAngle) +
          0.12 * angleDiff(candAngle, -math.pi / 2.0);
      if (score < bestScore) {
        bestScore = score;
        best = pts;
      }
    }
    if (best != null) return best;
  }

  // 3. Absolute fallback on tiny viewports: fan inward and strictly clamp inside safeRect
  return fanAt(inwardAngle, 44.0 * math.pi / 180.0).map(clampPoint).toList();
}

class _VaultSatelliteSpec {
  final String id;
  final IconData icon;
  final String label;
  final bool highlighted;
  final VoidCallback onTap;

  const _VaultSatelliteSpec({
    required this.id,
    required this.icon,
    required this.label,
    required this.onTap,
    this.highlighted = false,
  });
}

/// Global free-floating Vault control ball displayed ONLY while the Local Encrypted Vault
/// is unlocked (replaces the legacy top banner so zero vertical chrome is consumed and
/// instant 1-tap locking works from inside readers, details, and every shelf).
///
/// Platform-native ergonomics:
/// - Free drag anywhere inside the viewport — NEVER auto-snaps to screen edges; persists
///   normalized `(vaultBallX, vaultBallY)` locally per device.
/// - Single tap / left-click on the ball: instant 1-tap Vault lock & silent return to public shelf.
/// - Windows desktop: right-click expands a radial satellite menu right around the ball (no long-press).
/// - Android mobile/tablet: long-press expands the radial satellite menu around the ball
///   (including inline privacy guard toggle).
class VaultFloatingBall extends StatefulWidget {
  static const double kBallSize = 44.0;
  static const double kEdgeMargin = 8.0;
  static const double kSatelliteSize = 42.0;

  final AioAppState appState;
  final MusicController music;
  final GlobalKey<NavigatorState> navigatorKey;
  final double topBoundaryInset;
  @visibleForTesting
  final bool? isDesktopOverride;
  @visibleForTesting
  final Future<void> Function()? onQuickLockOverride;

  const VaultFloatingBall({
    super.key,
    required this.appState,
    required this.music,
    required this.navigatorKey,
    this.topBoundaryInset = 0.0,
    this.isDesktopOverride,
    this.onQuickLockOverride,
  });

  @override
  State<VaultFloatingBall> createState() => _VaultFloatingBallState();
}

class _VaultFloatingBallState extends State<VaultFloatingBall>
    with SingleTickerProviderStateMixin {
  late final AnimationController _menuAnim;
  late final Animation<double> _menuScale;
  late double _xRatio;
  late double _yRatio;
  bool _dragging = false;
  bool _hovered = false;
  bool _pressed = false;
  bool _busy = false;
  bool _menuOpen = false;
  double _dragLeft = 0.0;
  double _dragTop = 0.0;

  bool get _isDesktop =>
      widget.isDesktopOverride ??
      (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  BuildContext? get _navContext => widget.navigatorKey.currentContext;

  @override
  void initState() {
    super.initState();
    _menuAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 210),
      reverseDuration: const Duration(milliseconds: 150),
    );
    _menuScale = CurvedAnimation(
      parent: _menuAnim,
      curve: Curves.easeOutBack,
      reverseCurve: Curves.easeInCubic,
    );
    _xRatio = widget.appState.device.vaultBallX.clamp(0.0, 1.0);
    _yRatio = widget.appState.device.vaultBallY.clamp(0.0, 1.0);
    widget.appState.addListener(_syncFromDevice);
  }

  @override
  void didUpdateWidget(covariant VaultFloatingBall oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.appState != widget.appState) {
      oldWidget.appState.removeListener(_syncFromDevice);
      widget.appState.addListener(_syncFromDevice);
      _syncFromDevice();
    }
  }

  @override
  void dispose() {
    widget.appState.removeListener(_syncFromDevice);
    _menuAnim.dispose();
    super.dispose();
  }

  void _syncFromDevice() {
    if (!mounted) return;
    if (_dragging) return;
    final nx = widget.appState.device.vaultBallX.clamp(0.0, 1.0);
    final ny = widget.appState.device.vaultBallY.clamp(0.0, 1.0);
    if ((nx - _xRatio).abs() > 0.0005 || (ny - _yRatio).abs() > 0.0005) {
      setState(() {
        _xRatio = nx;
        _yRatio = ny;
      });
    } else if (_menuOpen) {
      // Refresh satellite states (e.g. Android privacy guard toggle) immediately
      setState(() {});
    }
  }

  Rect _safeRect(BuildContext context) {
    final mq = MediaQuery.of(context);
    final size = mq.size;
    final pad = mq.padding;
    final topPad = math.max(pad.top, widget.topBoundaryInset);
    return Rect.fromLTRB(
      pad.left + VaultFloatingBall.kEdgeMargin,
      topPad + VaultFloatingBall.kEdgeMargin,
      math.max(
        pad.left + VaultFloatingBall.kEdgeMargin,
        size.width - pad.right - VaultFloatingBall.kEdgeMargin,
      ),
      math.max(
        topPad + VaultFloatingBall.kEdgeMargin,
        size.height - pad.bottom - VaultFloatingBall.kEdgeMargin,
      ),
    );
  }

  ({double minX, double maxX, double minY, double maxY}) _playfieldBounds(
    Rect safe,
  ) {
    final minX = safe.left;
    final maxX = math.max(minX, safe.right - VaultFloatingBall.kBallSize);
    final minY = safe.top;
    final maxY = math.max(minY, safe.bottom - VaultFloatingBall.kBallSize);
    return (minX: minX, maxX: maxX, minY: minY, maxY: maxY);
  }

  void _openMenu({bool haptic = false}) {
    if (_busy || _dragging) return;
    if (_menuOpen) return;
    if (haptic) {
      HapticFeedback.mediumImpact();
    }
    setState(() => _menuOpen = true);
    _menuAnim.forward(from: 0.0);
  }

  void _toggleMenuDesktop() {
    if (_busy || _dragging) return;
    if (_menuOpen) {
      _closeMenu();
    } else {
      _openMenu(haptic: false);
    }
  }

  void _closeMenu() {
    if (!_menuOpen) return;
    setState(() => _menuOpen = false);
    _menuAnim.reverse();
  }

  Future<void> _lockNow() async {
    if (_busy || _dragging) return;
    if (_menuOpen) {
      _closeMenu();
    }
    if (widget.onQuickLockOverride != null) {
      await widget.onQuickLockOverride!();
      return;
    }
    setState(() => _busy = true);
    try {
      if (!_isDesktop) {
        HapticFeedback.lightImpact();
      }
      widget.navigatorKey.currentState?.popUntil((route) => route.isFirst);
      await widget.appState.lockVault(music: widget.music);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importDirect() async {
    _closeMenu();
    final navCtx = _navContext;
    if (_busy || navCtx == null || !navCtx.mounted) return;
    List<String> paths = const [];

    if (_isDesktop) {
      final mode = await showDialog<String>(
        context: navCtx,
        builder: (ctx) => AlertDialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: const Text('直接加密导入隐私空间'),
          content: const Text(
            '选择本地文件或漫画/音乐文件夹，将直接加密写入本机保险柜（不经过公开书库、不参与同步）。\n也可以直接拖拽文件/文件夹到窗口中。',
            style: TextStyle(fontSize: 13.5, height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            OutlinedButton.icon(
              onPressed: () => Navigator.pop(ctx, 'dir'),
              icon: const Icon(Icons.folder_outlined, size: 17),
              label: const Text('选择文件夹'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(ctx, 'files'),
              icon: const Icon(Icons.insert_drive_file_outlined, size: 17),
              label: const Text('选择文件'),
            ),
          ],
        ),
      );
      if (mode == null || !mounted) return;
      if (mode == 'dir') {
        // ignore: deprecated_member_use
        final dir = await FilePicker.getDirectoryPath(
          dialogTitle: '选择要加密导入的漫画或媒体文件夹',
        );
        if (dir != null && dir.isNotEmpty) {
          paths = [dir];
        }
      } else {
        final picked = await FilePicker.pickFiles(
          dialogTitle: '选择要加密导入的文件',
        );
        paths = picked
            .map((f) => f.path ?? '')
            .where((p) => p.isNotEmpty)
            .toList();
      }
    } else {
      final picked = await FilePicker.pickFiles(
        dialogTitle: '选择要加密导入的文件',
      );
      paths = picked
          .map((f) => f.path ?? '')
          .where((p) => p.isNotEmpty)
          .toList();
    }

    if (paths.isEmpty || !mounted) return;
    setState(() => _busy = true);
    try {
      final summary = await widget.appState.importPathsToVault(
        paths,
        moveFiles: false,
      );
      final toastCtx = _navContext;
      if (!mounted || toastCtx == null || !toastCtx.mounted) return;
      final parts = <String>[];
      if (summary.importedNovels > 0) parts.add('${summary.importedNovels} 图书');
      if (summary.importedComics > 0) parts.add('${summary.importedComics} 漫画');
      if (summary.importedMusic > 0) parts.add('${summary.importedMusic} 音乐');
      AioToast.show(
        toastCtx,
        parts.isEmpty ? '未识别到可加密导入的媒体文件' : '已加密导入隐私空间：${parts.join(' · ')}',
        tone: parts.isEmpty ? AioToastTone.warning : AioToastTone.success,
      );
    } catch (e) {
      final toastCtx = _navContext;
      if (mounted && toastCtx != null && toastCtx.mounted) {
        AioToast.show(toastCtx, '导入失败：$e', tone: AioToastTone.error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openMoveFromPublic() async {
    _closeMenu();
    final navCtx = _navContext;
    if (_busy || navCtx == null || !navCtx.mounted) return;
    await VaultMoveFromPublicSheet.show(navCtx, widget.appState);
  }

  Future<void> _toggleAndroidPrivacyGuard() async {
    final d = widget.appState.device;
    final next = !d.vaultPrivacyGuard;
    await widget.appState.updateDevice(d.copyWith(vaultPrivacyGuard: next));
    if (mounted) setState(() {});
    final toastCtx = _navContext;
    if (!mounted || toastCtx == null || !toastCtx.mounted) return;
    AioToast.show(
      toastCtx,
      next ? '已开启防窥保护（多任务隐身·防截屏）' : '已临时关闭防窥保护（允许系统截屏）',
      icon: next ? Icons.verified_user_rounded : Icons.gpp_maybe_outlined,
      duration: const Duration(milliseconds: 1800),
    );
  }

  void _handlePanStart(DragStartDetails details) {
    if (_menuOpen) {
      _closeMenu();
    }
    final bounds = _playfieldBounds(_safeRect(context));
    final curLeft = bounds.minX + (bounds.maxX - bounds.minX) * _xRatio;
    final curTop = bounds.minY + (bounds.maxY - bounds.minY) * _yRatio;
    setState(() {
      _dragging = true;
      _pressed = false;
      _dragLeft = curLeft;
      _dragTop = curTop;
    });
  }

  void _handlePanUpdate(DragUpdateDetails details) {
    if (!_dragging) return;
    final bounds = _playfieldBounds(_safeRect(context));
    setState(() {
      _dragLeft = (_dragLeft + details.delta.dx).clamp(bounds.minX, bounds.maxX);
      _dragTop = (_dragTop + details.delta.dy).clamp(bounds.minY, bounds.maxY);
    });
  }

  void _finishDrag() {
    if (!_dragging) return;
    final bounds = _playfieldBounds(_safeRect(context));
    final spanX = bounds.maxX - bounds.minX;
    final spanY = bounds.maxY - bounds.minY;
    final nextX =
        spanX > 0 ? ((_dragLeft - bounds.minX) / spanX).clamp(0.0, 1.0) : _xRatio;
    final nextY =
        spanY > 0 ? ((_dragTop - bounds.minY) / spanY).clamp(0.0, 1.0) : _yRatio;
    setState(() {
      _dragging = false;
      _xRatio = nextX;
      _yRatio = nextY;
    });
    widget.appState.updateDevice(
      widget.appState.device.copyWith(vaultBallX: nextX, vaultBallY: nextY),
    );
  }

  List<_VaultSatelliteSpec> _buildSatellites() {
    final guardOn = widget.appState.device.vaultPrivacyGuard;
    return [
      _VaultSatelliteSpec(
        id: 'import',
        icon: Icons.add_circle_outline_rounded,
        label: '导入',
        onTap: _importDirect,
      ),
      _VaultSatelliteSpec(
        id: 'move',
        icon: Icons.drive_file_move_outlined,
        label: '移入',
        onTap: _openMoveFromPublic,
      ),
      if (!_isDesktop)
        _VaultSatelliteSpec(
          id: 'privacy',
          icon: guardOn
              ? Icons.verified_user_rounded
              : Icons.gpp_maybe_outlined,
          label: guardOn ? '防窥开' : '防窥关',
          highlighted: guardOn,
          onTap: _toggleAndroidPrivacyGuard,
        ),
    ];
  }

  Widget _buildSatelliteButton({
    required _VaultSatelliteSpec spec,
    required bool isDark,
    required Color accent,
    required Color fill,
    required Color fg,
  }) {
    final borderCol = spec.highlighted
        ? accent.withValues(alpha: 0.85)
        : (isDark ? Colors.white24 : Colors.black12);
    final iconCol = spec.highlighted ? accent : fg;
    final labelBg = isDark
        ? const Color(0xD81B1814)
        : const Color(0xEBFFFFFF);

    return Material(
      color: Colors.transparent,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: spec.onTap,
            customBorder: const CircleBorder(),
            child: Ink(
              width: VaultFloatingBall.kSatelliteSize,
              height: VaultFloatingBall.kSatelliteSize,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: fill,
                border: Border.all(color: borderCol, width: 1.15),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: isDark ? 0.38 : 0.14),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Center(
                child: Icon(spec.icon, size: 19, color: iconCol),
              ),
            ),
          ),
          const SizedBox(height: 3),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
            decoration: BoxDecoration(
              color: labelBg,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: isDark ? Colors.white12 : Colors.black12,
                width: 0.6,
              ),
            ),
            child: Text(
              spec.label,
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 10.5,
                height: 1.15,
                fontWeight: FontWeight.w600,
                color: spec.highlighted ? accent : fg,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final safe = _safeRect(context);
    final bounds = _playfieldBounds(safe);
    final left = _dragging
        ? _dragLeft.clamp(bounds.minX, bounds.maxX)
        : bounds.minX + (bounds.maxX - bounds.minX) * _xRatio;
    final top = _dragging
        ? _dragTop.clamp(bounds.minY, bounds.maxY)
        : bounds.minY + (bounds.maxY - bounds.minY) * _yRatio;
    final ballCenter = Offset(
      left + VaultFloatingBall.kBallSize / 2.0,
      top + VaultFloatingBall.kBallSize / 2.0,
    );

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? const Color(0xFFFFB340) : const Color(0xFFB25E00);
    final fill = isDark
        ? const Color(0xEA241C12)
        : const Color(0xF5FFF8EC);
    final satFill = isDark
        ? const Color(0xF21F1D1A)
        : const Color(0xF8FFFFFF);
    final satFg = isDark ? const Color(0xFFF2ECE2) : const Color(0xFF2B2620);

    final active = _dragging || _hovered || _pressed || _busy || _menuOpen;
    final opacity = active ? 1.0 : 0.72;
    final scale = _dragging ? 1.07 : (_pressed ? 0.93 : 1.0);

    final satellites = _buildSatellites();
    final satTargets = computeVaultSatelliteCenters(
      ballCenter: ballCenter,
      safeRect: safe,
      count: satellites.length,
    );

    return Positioned.fill(
      child: AnimatedBuilder(
        animation: _menuAnim,
        builder: (context, _) {
          final showSatellites = _menuOpen || _menuAnim.value > 0.001;
          final rawT = _menuAnim.value.clamp(0.0, 1.0);
          final springT = _menuScale.value;

          return Stack(
            clipBehavior: Clip.none,
            children: [
              // Transparent outside-tap dismiss layer active ONLY while radial menu is open
              if (_menuOpen)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: _closeMenu,
                    onSecondaryTap: _closeMenu,
                    child: ColoredBox(
                      color: Colors.black.withValues(
                        alpha: (isDark ? 0.22 : 0.08) * rawT,
                      ),
                    ),
                  ),
                ),

              // Orbiting satellite action buttons radiating smoothly from the ball center
              if (showSatellites)
                for (var i = 0; i < satellites.length; i++)
                  Builder(
                    builder: (_) {
                      final target = satTargets[i];
                      final cx = ballCenter.dx +
                          (target.dx - ballCenter.dx) * springT;
                      final cy = ballCenter.dy +
                          (target.dy - ballCenter.dy) * springT;
                      const satBoxW = 60.0;
                      const satBoxH = 62.0;
                      return Positioned(
                        left: cx - satBoxW / 2.0,
                        top: cy - VaultFloatingBall.kSatelliteSize / 2.0,
                        width: satBoxW,
                        height: satBoxH,
                        child: IgnorePointer(
                          ignoring: !_menuOpen,
                          child: Opacity(
                            opacity: rawT,
                            child: Transform.scale(
                              scale: (0.45 + 0.55 * springT).clamp(0.0, 1.15),
                              alignment: Alignment.topCenter,
                              child: _buildSatelliteButton(
                                spec: satellites[i],
                                isDark: isDark,
                                accent: accent,
                                fill: satFill,
                                fg: satFg,
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),

              // Center floating ball (always above satellites; tap = instant lock)
              Positioned(
                left: left,
                top: top,
                child: MouseRegion(
                  cursor: _dragging
                      ? SystemMouseCursors.grabbing
                      : SystemMouseCursors.click,
                  onEnter: (_) => setState(() => _hovered = true),
                  onExit: (_) => setState(() => _hovered = false),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapDown: (_) => setState(() => _pressed = true),
                    onTapUp: (_) => setState(() => _pressed = false),
                    onTapCancel: () => setState(() => _pressed = false),
                    onTap: _lockNow,
                    onPanStart: _handlePanStart,
                    onPanUpdate: _handlePanUpdate,
                    onPanEnd: (_) => _finishDrag(),
                    onPanCancel: _finishDrag,
                    onSecondaryTapUp:
                        _isDesktop ? (_) => _toggleMenuDesktop() : null,
                    onLongPress:
                        _isDesktop ? () {} : () => _openMenu(haptic: true),
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 160),
                      opacity: opacity,
                      child: AnimatedScale(
                        duration: const Duration(milliseconds: 130),
                        scale: scale,
                        child: Container(
                          width: VaultFloatingBall.kBallSize,
                          height: VaultFloatingBall.kBallSize,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: fill,
                            border: Border.all(
                              color:
                                  accent.withValues(alpha: active ? 0.90 : 0.52),
                              width: _menuOpen ? 1.6 : 1.25,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(
                                  alpha: isDark ? 0.42 : 0.16,
                                ),
                                blurRadius: active ? 14 : 9,
                                offset: const Offset(0, 3),
                              ),
                              if (active)
                                BoxShadow(
                                  color: accent.withValues(
                                    alpha: isDark ? 0.30 : 0.22,
                                  ),
                                  blurRadius: 14,
                                  spreadRadius: 0.5,
                                ),
                            ],
                          ),
                          alignment: Alignment.center,
                          child: _busy
                              ? SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: accent,
                                  ),
                                )
                              : Icon(
                                  Icons.lock_open_rounded,
                                  size: 19,
                                  color: accent,
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Modal picker to move/copy existing Public Library works directly into the Local Encrypted Vault.
class VaultMoveFromPublicSheet extends StatefulWidget {
  final AioAppState appState;

  const VaultMoveFromPublicSheet({super.key, required this.appState});

  static Future<void> show(BuildContext context, AioAppState appState) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => VaultMoveFromPublicSheet(appState: appState),
    );
  }

  @override
  State<VaultMoveFromPublicSheet> createState() =>
      _VaultMoveFromPublicSheetState();
}

class _VaultMoveFromPublicSheetState extends State<VaultMoveFromPublicSheet> {
  int _cat = 0; // 0: novels, 1: comics, 2: music
  final Set<String> _selectedPaths = {};
  bool _removeFromPublic = true;
  bool _moving = false;

  String _comicSourcePath(ComicSeries s) {
    final root = widget.appState.resolvedLibraryRootPath;
    if (root.isNotEmpty) {
      final relAbs =
          '$root${Platform.pathSeparator}${s.relPath.replaceAll('/', Platform.pathSeparator)}';
      if (Directory(relAbs).existsSync() || File(relAbs).existsSync()) {
        return relAbs;
      }
    }
    return s.volumes.isNotEmpty ? s.volumes.first.absPath : s.coverVolumePath;
  }

  Future<void> _executeMove() async {
    if (_selectedPaths.isEmpty || _moving) return;
    setState(() => _moving = true);
    try {
      final summary = await widget.appState.importPathsToVault(
        _selectedPaths.toList(),
        moveFiles: _removeFromPublic,
      );
      if (!mounted) return;
      Navigator.pop(context);
      final parts = <String>[];
      if (summary.importedNovels > 0) parts.add('${summary.importedNovels} 图书');
      if (summary.importedComics > 0) parts.add('${summary.importedComics} 漫画');
      if (summary.importedMusic > 0) parts.add('${summary.importedMusic} 音乐');
      final verb = _removeFromPublic ? '已加密移入隐私空间' : '已加密复制到隐私空间';
      AioToast.show(
        context,
        parts.isEmpty ? '没有可移入的项目' : '$verb：${parts.join(' · ')}',
        tone: parts.isEmpty ? AioToastTone.warning : AioToastTone.success,
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '移入失败：$e', tone: AioToastTone.error);
      }
    } finally {
      if (mounted) setState(() => _moving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final novels = widget.appState.publicNovels;
    final comics = widget.appState.publicComics;
    final tracks = widget.appState.publicTracks;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.92,
      builder: (ctx, scrollCtrl) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 16, 10),
            child: Row(
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '从公开书库移入隐私空间',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      SizedBox(height: 2),
                      Text(
                        '勾选已有作品加密存入本机保险柜',
                        style: TextStyle(fontSize: 12.5),
                      ),
                    ],
                  ),
                ),
                FilledButton(
                  onPressed:
                      (_selectedPaths.isEmpty || _moving) ? null : _executeMove,
                  child: _moving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : Text('移入 (${_selectedPaths.length})'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                ChoiceChip(
                  label: Text('图书 (${novels.length})'),
                  selected: _cat == 0,
                  onSelected: (_) => setState(() => _cat = 0),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: Text('漫画 (${comics.length})'),
                  selected: _cat == 1,
                  onSelected: (_) => setState(() => _cat = 1),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: Text('音乐 (${tracks.length})'),
                  selected: _cat == 2,
                  onSelected: (_) => setState(() => _cat = 2),
                ),
              ],
            ),
          ),
          CheckboxListTile(
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _removeFromPublic,
            onChanged: _moving
                ? null
                : (v) => setState(() => _removeFromPublic = v ?? true),
            title: const Text(
              '同时从公开书库及其他已同步设备移除',
              style: TextStyle(fontSize: 13),
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: _cat == 0
                ? _buildList(
                    scrollCtrl,
                    scheme,
                    novels
                        .map((n) => (
                              path: n.absPath,
                              title: n.title,
                              sub: '${n.author} · ${n.format.toUpperCase()}',
                              icon: Icons.menu_book_outlined,
                            ))
                        .toList(),
                  )
                : _cat == 1
                    ? _buildList(
                        scrollCtrl,
                        scheme,
                        comics
                            .map((c) => (
                                  path: _comicSourcePath(c),
                                  title: c.title,
                                  sub: '${c.volumes.length} 话${c.author.isNotEmpty ? ' · ${c.author}' : ''}',
                                  icon: Icons.auto_stories_outlined,
                                ))
                            .toList(),
                      )
                    : _buildList(
                        scrollCtrl,
                        scheme,
                        tracks
                            .map((t) => (
                                  path: t.absPath,
                                  title: t.title,
                                  sub: '${t.artist} · ${t.format.toUpperCase()}',
                                  icon: Icons.music_note_outlined,
                                ))
                            .toList(),
                      ),
          ),
        ],
      ),
    );
  }

  Widget _buildList(
    ScrollController ctrl,
    ColorScheme scheme,
    List<({String path, String title, String sub, IconData icon})> items,
  ) {
    if (items.isEmpty) {
      return Center(
        child: Text(
          '公开书库中暂无此类作品',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      controller: ctrl,
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 24),
      itemCount: items.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (_, i) {
        final it = items[i];
        final checked = _selectedPaths.contains(it.path);
        return CheckboxListTile(
          value: checked,
          onChanged: _moving
              ? null
              : (v) {
                  setState(() {
                    if (v == true) {
                      _selectedPaths.add(it.path);
                    } else {
                      _selectedPaths.remove(it.path);
                    }
                  });
                },
          secondary: Icon(it.icon, color: scheme.onSurfaceVariant, size: 20),
          title: Text(
            it.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14),
          ),
          subtitle: Text(
            it.sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        );
      },
    );
  }
}

/// Settings card for initializing, changing passphrase, or destroying the local Vault.
class VaultSettingsCard extends StatelessWidget {
  final AioAppState appState;
  final MusicController? music;

  const VaultSettingsCard({
    super.key,
    required this.appState,
    this.music,
  });

  Future<void> _showSetupDialog(BuildContext context) async {
    final p1 = TextEditingController();
    final p2 = TextEditingController();
    String? err;
    bool busy = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: const Row(
            children: [
              Icon(Icons.enhanced_encryption_outlined, size: 22),
              SizedBox(width: 8),
              Text('初始化本机隐私保险柜', style: TextStyle(fontSize: 17)),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '隐私空间文件采用 XChaCha20-Poly1305 本地真加密，绝不参与多端同步。\n'
                  '请牢记密码——忘记密码将无法找回已加密的文件。\n\n'
                  '开启方式：在「互传」输入框发送  ::你的密码\n'
                  '关闭方式：点击隐私空间顶部的「锁定」按钮',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.55,
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: p1,
                  obscureText: true,
                  autofocus: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '设置密码（至少 4 位）',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: p2,
                  obscureText: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '再次确认密码',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                if (err != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    err!,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: Theme.of(ctx).colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () async {
                      final a = p1.text.trim();
                      final b = p2.text.trim();
                      if (a.length < 4) {
                        setModal(() => err = '密码长度至少需要 4 位');
                        return;
                      }
                      if (a != b) {
                        setModal(() => err = '两次输入的密码不一致');
                        return;
                      }
                      setModal(() {
                        busy = true;
                        err = null;
                      });
                      try {
                        await appState.setupVault(a);
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (context.mounted) {
                          AioToast.show(
                            context,
                            '隐私保险柜已创建并解锁（发送 ::密码 可随时开启）',
                            tone: AioToastTone.success,
                            duration: const Duration(milliseconds: 2800),
                          );
                        }
                      } catch (e) {
                        setModal(() {
                          busy = false;
                          err = e.toString().replaceFirst('Exception: ', '');
                        });
                      }
                    },
              child: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Text('创建并开启'),
            ),
          ],
        ),
      ),
    );
    p1.dispose();
    p2.dispose();
  }

  Future<void> _showChangePassphraseDialog(BuildContext context) async {
    final oldCtrl = TextEditingController();
    final new1 = TextEditingController();
    final new2 = TextEditingController();
    String? err;
    bool busy = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: const Text('修改保险柜密码', style: TextStyle(fontSize: 17)),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: oldCtrl,
                  obscureText: true,
                  autofocus: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '原密码',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: new1,
                  obscureText: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '新密码（至少 4 位）',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: new2,
                  obscureText: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '确认新密码',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                if (err != null) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      err!,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: Theme.of(ctx).colorScheme.error,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () async {
                      final o = oldCtrl.text.trim();
                      final a = new1.text.trim();
                      final b = new2.text.trim();
                      if (a.length < 4) {
                        setModal(() => err = '新密码长度至少需要 4 位');
                        return;
                      }
                      if (a != b) {
                        setModal(() => err = '两次输入的新密码不一致');
                        return;
                      }
                      setModal(() {
                        busy = true;
                        err = null;
                      });
                      try {
                        await appState.changeVaultPassphrase(o, a);
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (context.mounted) {
                          AioToast.show(
                            context,
                            '保险柜密码已修改',
                            tone: AioToastTone.success,
                          );
                        }
                      } catch (e) {
                        setModal(() {
                          busy = false;
                          err = e.toString().replaceFirst('Exception: ', '');
                        });
                      }
                    },
              child: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Text('确认修改'),
            ),
          ],
        ),
      ),
    );
    oldCtrl.dispose();
    new1.dispose();
    new2.dispose();
  }

  Future<void> _showDestroyDialog(BuildContext context) async {
    final passCtrl = TextEditingController();
    String? err;
    bool busy = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) {
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
            title: Text(
              '永久销毁隐私保险柜？',
              style: TextStyle(fontSize: 17, color: scheme.error),
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '此操作将永久删除本机保险柜内的所有加密图书、漫画、音乐和阅读进度，无法恢复。如需保留请先「移出到公开书库」。',
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: passCtrl,
                    obscureText: true,
                    autofocus: true,
                    enabled: !busy,
                    decoration: const InputDecoration(
                      labelText: '输入当前保险柜密码以确认',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      err!,
                      style: TextStyle(fontSize: 12.5, color: scheme.error),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: scheme.error,
                  foregroundColor: scheme.onError,
                ),
                onPressed: busy
                    ? null
                    : () async {
                        setModal(() {
                          busy = true;
                          err = null;
                        });
                        try {
                          await appState.destroyVault(
                            passCtrl.text.trim(),
                            music: music,
                          );
                          if (ctx.mounted) Navigator.pop(ctx);
                          if (context.mounted) {
                            AioToast.show(context, '本机隐私保险柜已销毁');
                          }
                        } catch (e) {
                          setModal(() {
                            busy = false;
                            err = e.toString().replaceFirst('Exception: ', '');
                          });
                        }
                      },
                child: busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('确认销毁'),
              ),
            ],
          );
        },
      ),
    );
    passCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final configured = appState.isVaultConfigured;
    final unlocked = appState.isVaultUnlocked;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  unlocked
                      ? Icons.lock_open_rounded
                      : Icons.enhanced_encryption_outlined,
                  color: scheme.primary,
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    '本机隐私保险柜',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    configured ? (unlocked ? '已开启' : '已配置') : '未配置',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: unlocked ? scheme.primary : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              configured
                  ? '本地加密存储，绝不参与多端同步。在「互传」输入框发送 ::密码 开启，点击顶部「锁定」关闭。'
                  : '加密存放仅本机可见的图书、漫画与音乐，不参与多端同步，不在外部留明文文件。',
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                if (!configured)
                  FilledButton.icon(
                    onPressed: () => _showSetupDialog(context),
                    icon: const Icon(Icons.key_rounded, size: 17),
                    label: const Text('初始化隐私保险柜'),
                  )
                else ...[
                  FilledButton.tonalIcon(
                    onPressed: () => _showChangePassphraseDialog(context),
                    icon: const Icon(Icons.password_rounded, size: 17),
                    label: const Text('修改密码'),
                  ),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: scheme.error,
                      side: BorderSide(
                        color: scheme.error.withValues(alpha: 0.5),
                      ),
                    ),
                    onPressed: () => _showDestroyDialog(context),
                    icon: const Icon(Icons.delete_forever_outlined, size: 17),
                    label: const Text('销毁保险柜'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Device picker sheet for silent Vault-to-Vault encrypted transfer (Scheme A).
/// Always requires explicit selection of target device(s); never writes drop history or public library.
class VaultSendDeviceSheet extends StatefulWidget {
  final SyncController sync;
  final String category;
  final String itemId;
  final String displayTitle;

  const VaultSendDeviceSheet({
    super.key,
    required this.sync,
    required this.category,
    required this.itemId,
    required this.displayTitle,
  });

  static Future<void> show(
    BuildContext context, {
    required SyncController sync,
    required String category,
    required String itemId,
    required String displayTitle,
  }) async {
    if (!sync.isEnabled || !sync.isRunning) {
      AioToast.show(
        context,
        '请先在「设置」中连接私有云后再使用隐私互传',
        tone: AioToastTone.warning,
      );
      return;
    }
    if (sync.otherDevices.isEmpty) {
      AioToast.show(
        context,
        '暂无其他已配对设备，请先配对目标设备',
        tone: AioToastTone.warning,
      );
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => VaultSendDeviceSheet(
        sync: sync,
        category: category,
        itemId: itemId,
        displayTitle: displayTitle,
      ),
    );
  }

  @override
  State<VaultSendDeviceSheet> createState() => _VaultSendDeviceSheetState();
}

class _VaultSendDeviceSheetState extends State<VaultSendDeviceSheet> {
  final Set<String> _selectedIds = {};
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    // Pre-select the single peer if only one other device exists (still visible & editable).
    final others = widget.sync.otherDevices;
    if (others.length == 1) {
      _selectedIds.add(others.first.deviceId);
    }
  }

  IconData _deviceIcon(String type) {
    switch (type) {
      case 'pc':
        return Icons.laptop_windows_rounded;
      case 'tablet':
        return Icons.tablet_android_rounded;
      default:
        return Icons.phone_android_rounded;
    }
  }

  Future<void> _send() async {
    if (_sending || _selectedIds.isEmpty) return;
    setState(() => _sending = true);
    try {
      await widget.sync.sendVaultItem(
        category: widget.category,
        itemId: widget.itemId,
        targetDeviceIds: _selectedIds.toList(),
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      AioToast.show(
        context,
        '已发起静默隐私互传（留意左下角琥珀金圆环进度）',
        tone: AioToastTone.success,
        icon: Icons.enhanced_encryption_outlined,
        duration: const Duration(milliseconds: 2600),
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          '发起失败：${e.toString().replaceFirst('Exception: ', '')}',
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amber = isDark ? const Color(0xFFFFB340) : const Color(0xFFD97706);

    return AnimatedBuilder(
      animation: widget.sync,
      builder: (context, _) {
        final devices = widget.sync.otherDevices;
        final validIds = devices.map((d) => d.deviceId).toSet();
        _selectedIds.removeWhere((id) => !validIds.contains(id));

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.enhanced_encryption_outlined, color: amber, size: 20),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '隐私互传给其他设备',
                        style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '《${widget.displayTitle}》将直发至所选设备的隐私空间：不经公开书库、不留互传记录；对方锁定时也可静默封箱暂存，解锁后自动入库。',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: devices.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 6),
                    itemBuilder: (ctx, i) {
                      final SyncDeviceInfo dev = devices[i];
                      final selected = _selectedIds.contains(dev.deviceId);
                      return InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: _sending
                            ? null
                            : () {
                                setState(() {
                                  if (selected) {
                                    _selectedIds.remove(dev.deviceId);
                                  } else {
                                    _selectedIds.add(dev.deviceId);
                                  }
                                });
                              },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            color: selected
                                ? amber.withValues(alpha: isDark ? 0.14 : 0.10)
                                : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                            border: Border.all(
                              color: selected
                                  ? amber.withValues(alpha: 0.65)
                                  : scheme.outlineVariant.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                _deviceIcon(dev.deviceType),
                                size: 20,
                                color: selected ? amber : scheme.onSurfaceVariant,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      dev.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Row(
                                      children: [
                                        Container(
                                          width: 7,
                                          height: 7,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: dev.online
                                                ? const Color(0xFF30D158)
                                                : scheme.outline,
                                          ),
                                        ),
                                        const SizedBox(width: 5),
                                        Text(
                                          dev.online ? '在线 · 立即静默直传' : '离线 · 对方上线后自动直传',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: scheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              Checkbox(
                                value: selected,
                                activeColor: amber,
                                onChanged: _sending
                                    ? null
                                    : (v) {
                                        setState(() {
                                          if (v == true) {
                                            _selectedIds.add(dev.deviceId);
                                          } else {
                                            _selectedIds.remove(dev.deviceId);
                                          }
                                        });
                                      },
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _sending ? null : () => Navigator.of(context).pop(),
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: amber,
                        foregroundColor: isDark ? const Color(0xFF1A1200) : Colors.white,
                      ),
                      onPressed:
                          (_sending || _selectedIds.isEmpty) ? null : _send,
                      icon: _sending
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.send_rounded, size: 17),
                      label: Text(
                        _sending
                            ? '加密打包中…'
                            : (_selectedIds.isEmpty
                                ? '请选择目标设备'
                                : '静默发送（${_selectedIds.length} 台）'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
