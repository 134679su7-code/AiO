import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/aio_brand_icon.dart';

/// 100% transparent integrated Windows 11 caption overlay (`32px` tall).
///
/// Sits cleanly at `y = 0` above the Flutter Navigator while every page's real
/// background (ambient cover gradient, paper reading texture, comic canvas,
/// modal scrim) bleeds seamlessly underneath all the way to the top edge of
/// the window — eliminating DWM caption seams and color mismatches permanently.
///
/// IMPORTANT: Mounted inside `MaterialApp.builder` (above `Navigator`/`Overlay`),
/// so widgets here MUST NOT use `Tooltip` or anything that calls `Overlay.of`.
class WindowsTitleBar extends StatefulWidget {
  static const double kBarHeight = 32.0;

  /// Optional test hook so widget tests can mount the bar on any platform.
  final bool forceVisibleForTest;

  const WindowsTitleBar({
    super.key,
    this.forceVisibleForTest = false,
  });

  @override
  State<WindowsTitleBar> createState() => _WindowsTitleBarState();
}

class _WindowsTitleBarState extends State<WindowsTitleBar> {
  _CaptionIconKind? _hoveredKind;

  @override
  void initState() {
    super.initState();
    WindowChrome.isFocusedNotifier.addListener(_onWindowFocusChanged);
    WindowChrome.isMaximizedNotifier.addListener(_onWindowStateChanged);
  }

  @override
  void dispose() {
    WindowChrome.isFocusedNotifier.removeListener(_onWindowFocusChanged);
    WindowChrome.isMaximizedNotifier.removeListener(_onWindowStateChanged);
    super.dispose();
  }

  void _onWindowFocusChanged() {
    if (!WindowChrome.isFocusedNotifier.value) {
      _setHovered(null);
    }
  }

  void _onWindowStateChanged() {
    _setHovered(null);
  }

  void _setHovered(_CaptionIconKind? kind) {
    if (_hoveredKind == kind || !mounted) return;
    setState(() => _hoveredKind = kind);
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.forceVisibleForTest && !Platform.isWindows) {
      return const SizedBox.shrink();
    }

    return ValueListenableBuilder<bool>(
      valueListenable: WindowChrome.isDarkNotifier,
      builder: (context, isDark, _) {
        final fg = isDark ? const Color(0xFFEDEBE4) : const Color(0xFF1B1B1E);
        final hoverBg = isDark
            ? Colors.white.withValues(alpha: 0.10)
            : Colors.black.withValues(alpha: 0.07);

        return Material(
          type: MaterialType.transparency,
          child: SizedBox(
            height: WindowsTitleBar.kBarHeight,
            child: MouseRegion(
              onExit: (_) => _setHovered(null),
              child: Row(
                children: [
                  Expanded(
                    child: MouseRegion(
                      onEnter: (_) => _setHovered(null),
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onPanStart: (_) {
                          _setHovered(null);
                          WindowChrome.startWindowDrag();
                        },
                        onDoubleTap: () {
                          _setHovered(null);
                          WindowChrome.toggleMaximizeWindow();
                        },
                        child: Padding(
                          padding: const EdgeInsets.only(left: 12),
                          child: Row(
                            children: [
                              const AioBrandIcon(size: 14),
                              const SizedBox(width: 7),
                              Text(
                                'AiO',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: fg.withValues(alpha: 0.78),
                                  letterSpacing: 0.2,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  _CaptionButton(
                    semanticLabel: '最小化',
                    fg: fg,
                    hoverBg: hoverBg,
                    kind: _CaptionIconKind.minimize,
                    hovered: _hoveredKind == _CaptionIconKind.minimize,
                    onHoverChanged: (v) {
                      if (v) {
                        _setHovered(_CaptionIconKind.minimize);
                      } else if (_hoveredKind == _CaptionIconKind.minimize) {
                        _setHovered(null);
                      }
                    },
                    onTap: () {
                      _setHovered(null);
                      WindowChrome.minimizeWindow();
                    },
                  ),
                  ValueListenableBuilder<bool>(
                    valueListenable: WindowChrome.isMaximizedNotifier,
                    builder: (_, isMax, _) {
                      final kind = isMax
                          ? _CaptionIconKind.restore
                          : _CaptionIconKind.maximize;
                      final hovered =
                          _hoveredKind == _CaptionIconKind.maximize ||
                              _hoveredKind == _CaptionIconKind.restore;
                      return _CaptionButton(
                        semanticLabel: isMax ? '向下还原' : '最大化',
                        fg: fg,
                        hoverBg: hoverBg,
                        kind: kind,
                        hovered: hovered,
                        onHoverChanged: (v) {
                          if (v) {
                            _setHovered(kind);
                          } else if (_hoveredKind ==
                                  _CaptionIconKind.maximize ||
                              _hoveredKind == _CaptionIconKind.restore) {
                            _setHovered(null);
                          }
                        },
                        onTap: () {
                          _setHovered(null);
                          WindowChrome.toggleMaximizeWindow();
                        },
                      );
                    },
                  ),
                  _CaptionButton(
                    semanticLabel: '关闭',
                    fg: fg,
                    hoverBg: const Color(0xFFE81123),
                    hoverFg: Colors.white,
                    kind: _CaptionIconKind.close,
                    hovered: _hoveredKind == _CaptionIconKind.close,
                    onHoverChanged: (v) {
                      if (v) {
                        _setHovered(_CaptionIconKind.close);
                      } else if (_hoveredKind == _CaptionIconKind.close) {
                        _setHovered(null);
                      }
                    },
                    onTap: () {
                      _setHovered(null);
                      WindowChrome.closeWindow();
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

enum _CaptionIconKind { minimize, maximize, restore, close }

class _CaptionButton extends StatelessWidget {
  final String semanticLabel;
  final Color fg;
  final Color hoverBg;
  final Color? hoverFg;
  final _CaptionIconKind kind;
  final bool hovered;
  final ValueChanged<bool> onHoverChanged;
  final VoidCallback onTap;

  const _CaptionButton({
    required this.semanticLabel,
    required this.fg,
    required this.hoverBg,
    this.hoverFg,
    required this.kind,
    required this.hovered,
    required this.onHoverChanged,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final iconColor = (hovered && hoverFg != null) ? hoverFg! : fg;

    return Semantics(
      label: semanticLabel,
      button: true,
      child: MouseRegion(
        onEnter: (_) => onHoverChanged(true),
        onExit: (_) => onHoverChanged(false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 110),
            width: 46,
            height: WindowsTitleBar.kBarHeight,
            color: hovered ? hoverBg : Colors.transparent,
            child: CustomPaint(
              painter: _Win11CaptionIconPainter(
                kind: kind,
                color: iconColor.withValues(alpha: hovered ? 1.0 : 0.86),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Win11CaptionIconPainter extends CustomPainter {
  final _CaptionIconKind kind;
  final Color color;

  const _Win11CaptionIconPainter({
    required this.kind,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.05
      ..strokeCap = StrokeCap.square
      ..isAntiAlias = kind == _CaptionIconKind.close;

    switch (kind) {
      case _CaptionIconKind.minimize:
        canvas.drawLine(Offset(cx - 5, cy), Offset(cx + 5, cy), paint);
      case _CaptionIconKind.maximize:
        canvas.drawRect(
          Rect.fromCenter(center: Offset(cx, cy), width: 9.5, height: 9.5),
          paint,
        );
      case _CaptionIconKind.restore:
        // Front square (bottom-left)
        final front = Rect.fromLTWH(cx - 5, cy - 3, 8, 8);
        canvas.drawRect(front, paint);
        // Back square visible top & right edges
        final path = Path()
          ..moveTo(cx - 3, cy - 3)
          ..lineTo(cx - 3, cy - 5)
          ..lineTo(cx + 5, cy - 5)
          ..lineTo(cx + 5, cy + 3)
          ..lineTo(cx + 3, cy + 3);
        canvas.drawPath(path, paint);
      case _CaptionIconKind.close:
        canvas.drawLine(
          Offset(cx - 4.8, cy - 4.8),
          Offset(cx + 4.8, cy + 4.8),
          paint,
        );
        canvas.drawLine(
          Offset(cx + 4.8, cy - 4.8),
          Offset(cx - 4.8, cy + 4.8),
          paint,
        );
    }
  }

  @override
  bool shouldRepaint(covariant _Win11CaptionIconPainter oldDelegate) {
    return oldDelegate.kind != kind || oldDelegate.color != color;
  }
}
