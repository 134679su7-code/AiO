import 'dart:io';

import 'package:material_ui/material_ui.dart';

/// Subtle desktop-only left/right hover edge arrows for horizontal paged reading.
///
/// Stays completely invisible (opacity 0) during normal reading so the canvas stays
/// distraction-free; fades in smoothly only when the mouse pointer moves near the
/// left or right edge of the viewport. Automatically hidden on mobile/touch or in
/// continuous vertical scroll / webtoon modes.
class DesktopEdgeTurnArrows extends StatelessWidget {
  final bool enabled;
  final bool isDark;
  final VoidCallback onLeftTap;
  final VoidCallback onRightTap;
  final String leftTooltip;
  final String rightTooltip;

  const DesktopEdgeTurnArrows({
    super.key,
    required this.enabled,
    required this.isDark,
    required this.onLeftTap,
    required this.onRightTap,
    this.leftTooltip = '上一页',
    this.rightTooltip = '下一页',
  });

  static bool get _isDesktop =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  @override
  Widget build(BuildContext context) {
    if (!enabled || !_isDesktop) {
      return const SizedBox.shrink();
    }
    return Positioned.fill(
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _EdgeArrowHotzone(
            alignment: Alignment.centerLeft,
            icon: Icons.chevron_left_rounded,
            tooltip: leftTooltip,
            isDark: isDark,
            onTap: onLeftTap,
          ),
          _EdgeArrowHotzone(
            alignment: Alignment.centerRight,
            icon: Icons.chevron_right_rounded,
            tooltip: rightTooltip,
            isDark: isDark,
            onTap: onRightTap,
          ),
        ],
      ),
    );
  }
}

class _EdgeArrowHotzone extends StatefulWidget {
  final Alignment alignment;
  final IconData icon;
  final String tooltip;
  final bool isDark;
  final VoidCallback onTap;

  const _EdgeArrowHotzone({
    required this.alignment,
    required this.icon,
    required this.tooltip,
    required this.isDark,
    required this.onTap,
  });

  @override
  State<_EdgeArrowHotzone> createState() => _EdgeArrowHotzoneState();
}

class _EdgeArrowHotzoneState extends State<_EdgeArrowHotzone> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.isDark
        ? Colors.black.withValues(alpha: 0.48)
        : Colors.white.withValues(alpha: 0.78);
    final fg = widget.isDark ? Colors.white : const Color(0xFF1F2329);
    final border = widget.isDark
        ? Colors.white.withValues(alpha: 0.14)
        : Colors.black.withValues(alpha: 0.10);

    return MouseRegion(
      opaque: false,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: SizedBox(
        width: 74,
        height: double.infinity,
        child: Align(
          alignment: widget.alignment,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: IgnorePointer(
              ignoring: !_hovered,
              child: AnimatedOpacity(
                opacity: _hovered ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                child: Tooltip(
                  message: widget.tooltip,
                  child: Material(
                    color: bg,
                    shape: CircleBorder(side: BorderSide(color: border)),
                    elevation: 2,
                    shadowColor: Colors.black.withValues(alpha: 0.22),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: widget.onTap,
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Icon(widget.icon, size: 28, color: fg),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
