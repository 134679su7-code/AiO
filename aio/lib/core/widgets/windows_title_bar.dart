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
class WindowsTitleBar extends StatelessWidget {
  static const double kBarHeight = 32.0;

  const WindowsTitleBar({super.key});

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows) return const SizedBox.shrink();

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
            height: kBarHeight,
            child: Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onPanStart: (_) => WindowChrome.startWindowDrag(),
                    onDoubleTap: () => WindowChrome.toggleMaximizeWindow(),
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
                _CaptionButton(
                  tooltip: '最小化',
                  fg: fg,
                  hoverBg: hoverBg,
                  kind: _CaptionIconKind.minimize,
                  onTap: WindowChrome.minimizeWindow,
                ),
                ValueListenableBuilder<bool>(
                  valueListenable: WindowChrome.isMaximizedNotifier,
                  builder: (_, isMax, _) => _CaptionButton(
                    tooltip: isMax ? '向下还原' : '最大化',
                    fg: fg,
                    hoverBg: hoverBg,
                    kind: isMax
                        ? _CaptionIconKind.restore
                        : _CaptionIconKind.maximize,
                    onTap: WindowChrome.toggleMaximizeWindow,
                  ),
                ),
                _CaptionButton(
                  tooltip: '关闭',
                  fg: fg,
                  hoverBg: const Color(0xFFE81123),
                  hoverFg: Colors.white,
                  kind: _CaptionIconKind.close,
                  onTap: WindowChrome.closeWindow,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

enum _CaptionIconKind { minimize, maximize, restore, close }

class _CaptionButton extends StatefulWidget {
  final String tooltip;
  final Color fg;
  final Color hoverBg;
  final Color? hoverFg;
  final _CaptionIconKind kind;
  final VoidCallback onTap;

  const _CaptionButton({
    required this.tooltip,
    required this.fg,
    required this.hoverBg,
    this.hoverFg,
    required this.kind,
    required this.onTap,
  });

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final iconColor =
        (_hovered && widget.hoverFg != null) ? widget.hoverFg! : widget.fg;

    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 650),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 110),
            width: 46,
            height: WindowsTitleBar.kBarHeight,
            color: _hovered ? widget.hoverBg : Colors.transparent,
            child: CustomPaint(
              painter: _Win11CaptionIconPainter(
                kind: widget.kind,
                color: iconColor.withValues(alpha: _hovered ? 1.0 : 0.86),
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
        canvas.drawLine(Offset(cx - 4.8, cy - 4.8), Offset(cx + 4.8, cy + 4.8), paint);
        canvas.drawLine(Offset(cx + 4.8, cy - 4.8), Offset(cx - 4.8, cy + 4.8), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _Win11CaptionIconPainter oldDelegate) {
    return oldDelegate.kind != kind || oldDelegate.color != color;
  }
}
