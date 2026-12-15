import 'package:material_ui/material_ui.dart';

import 'package:aio/core/theme/aio_theme.dart';

/// Restrained hover scale & subtle highlight wrapper for desktop cards,
/// plus clean right-click context menu support.
class HoverMediaCard extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final void Function(Offset globalPosition)? onSecondaryTap;
  final BorderRadius borderRadius;

  const HoverMediaCard({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.onSecondaryTap,
    this.borderRadius = const BorderRadius.all(Radius.circular(14)),
  });

  @override
  State<HoverMediaCard> createState() => _HoverMediaCardState();
}

class _HoverMediaCardState extends State<HoverMediaCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final content = (widget.onTap != null || widget.onLongPress != null)
        ? InkWell(
            borderRadius: widget.borderRadius,
            onTap: widget.onTap,
            onLongPress: widget.onLongPress,
            child: widget.child,
          )
        : widget.child;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onSecondaryTapDown: widget.onSecondaryTap == null
            ? null
            : (d) => widget.onSecondaryTap!(d.globalPosition),
        child: AnimatedScale(
          scale: _hovered ? 1.02 : 1.0,
          duration: AioMotion.fast,
          curve: AioMotion.smooth,
          child: content,
        ),
      ),
    );
  }
}
