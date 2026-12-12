import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

enum AioToastTone {
  neutral,
  success,
  warning,
  error,
}

/// Minimalist non-blocking floating toast card anchored at bottom-center.
/// Replaces Flutter's full-width bottom SnackBar across AiO.
class AioToast {
  static OverlayEntry? _activeEntry;
  static VoidCallback? _activeCancel;

  static void show(
    BuildContext context,
    String message, {
    Duration duration = const Duration(milliseconds: 2000),
    AioToastTone tone = AioToastTone.neutral,
    IconData? icon,
    String? actionLabel,
    VoidCallback? onTap,
  }) {
    final trimmed = message.trim();
    if (trimmed.isEmpty) return;

    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;

    dismiss();

    final brightness = Theme.of(context).brightness;
    late final OverlayEntry entry;
    final key = GlobalKey<_AioToastOverlayState>();

    entry = OverlayEntry(
      builder: (ctx) => _AioToastOverlay(
        key: key,
        message: trimmed,
        duration: duration,
        tone: tone,
        icon: icon,
        actionLabel: actionLabel,
        onTap: onTap,
        brightness: brightness,
        onFinished: () {
          if (_activeEntry == entry) {
            _activeEntry = null;
            _activeCancel = null;
          }
          if (entry.mounted) {
            entry.remove();
          }
        },
      ),
    );

    _activeEntry = entry;
    _activeCancel = () {
      key.currentState?.cancelImmediately();
    };
    overlay.insert(entry);
  }

  static void dismiss() {
    _activeCancel?.call();
    _activeCancel = null;
    final entry = _activeEntry;
    _activeEntry = null;
    if (entry != null && entry.mounted) {
      entry.remove();
    }
  }
}

class _AioToastOverlay extends StatefulWidget {
  final String message;
  final Duration duration;
  final AioToastTone tone;
  final IconData? icon;
  final String? actionLabel;
  final VoidCallback? onTap;
  final Brightness brightness;
  final VoidCallback onFinished;

  const _AioToastOverlay({
    super.key,
    required this.message,
    required this.duration,
    required this.tone,
    required this.icon,
    required this.actionLabel,
    required this.onTap,
    required this.brightness,
    required this.onFinished,
  });

  @override
  State<_AioToastOverlay> createState() => _AioToastOverlayState();
}

class _AioToastOverlayState extends State<_AioToastOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _opacity;
  late final Animation<Offset> _slide;
  late final Animation<double> _scale;
  Timer? _timer;
  bool _dismissing = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      reverseDuration: const Duration(milliseconds: 170),
    );
    final curved = CurvedAnimation(
      parent: _ctrl,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _opacity = curved;
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.24),
      end: Offset.zero,
    ).animate(curved);
    _scale = Tween<double>(begin: 0.96, end: 1.0).animate(curved);

    _ctrl.forward();
    _timer = Timer(widget.duration, _beginDismiss);
  }

  void cancelImmediately() {
    _timer?.cancel();
    _dismissing = true;
  }

  Future<void> _beginDismiss() async {
    if (_dismissing || !mounted) return;
    _dismissing = true;
    try {
      await _ctrl.reverse();
    } catch (_) {}
    widget.onFinished();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _ctrl.dispose();
    super.dispose();
  }

  IconData? _resolvedIcon() {
    if (widget.icon != null) return widget.icon;
    return switch (widget.tone) {
      AioToastTone.neutral => null,
      AioToastTone.success => Icons.check_circle_outline_rounded,
      AioToastTone.warning => Icons.info_outline_rounded,
      AioToastTone.error => Icons.error_outline_rounded,
    };
  }

  Color _resolvedAccent(bool isDark) {
    return switch (widget.tone) {
      AioToastTone.neutral =>
        isDark ? const Color(0xFF9EA3B0) : const Color(0xFF6B6F78),
      AioToastTone.success =>
        isDark ? const Color(0xFF34D399) : const Color(0xFF16A34A),
      AioToastTone.warning =>
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706),
      AioToastTone.error =>
        isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626),
    };
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final isDark = widget.brightness == Brightness.dark;
    final hasKeyboard = media.viewInsets.bottom > 0;
    final isCompactWidth = media.size.width < 720;

    final bottomOffset = hasKeyboard
        ? media.viewInsets.bottom + 20.0
        : media.viewPadding.bottom + (isCompactWidth ? 84.0 : 44.0);

    final maxCardWidth = math.min(media.size.width - 48.0, 360.0);
    final bgColor =
        isDark ? const Color(0xF020232C) : const Color(0xF7FFFFFF);
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : const Color(0xFFE3DED4);
    final textColor =
        isDark ? const Color(0xFFF2F0EA) : const Color(0xFF1B1B1E);
    final shadowColor = isDark
        ? Colors.black.withValues(alpha: 0.36)
        : Colors.black.withValues(alpha: 0.10);

    final iconData = _resolvedIcon();
    final accentColor = _resolvedAccent(isDark);

    final interactive = widget.onTap != null;
    final card = Material(
      color: Colors.transparent,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: math.max(140.0, maxCardWidth),
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: borderColor, width: 1),
            boxShadow: [
              BoxShadow(
                color: shadowColor,
                blurRadius: 20,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: interactive
                ? () {
                    final cb = widget.onTap;
                    AioToast.dismiss();
                    cb?.call();
                  }
                : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 10,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (iconData != null) ...[
                    Icon(iconData, size: 16, color: accentColor),
                    const SizedBox(width: 8),
                  ],
                  Flexible(
                    child: Text(
                      widget.message,
                      textAlign: iconData == null && !interactive
                          ? TextAlign.center
                          : TextAlign.start,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: textColor,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        height: 1.35,
                      ),
                    ),
                  ),
                  if (interactive) ...[
                    const SizedBox(width: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0A84FF).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        widget.actionLabel ?? '查看',
                        style: const TextStyle(
                          color: Color(0xFF0A84FF),
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return Positioned(
      left: 24,
      right: 24,
      bottom: bottomOffset,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: IgnorePointer(
          ignoring: !interactive,
          child: FadeTransition(
            opacity: _opacity,
            child: SlideTransition(
              position: _slide,
              child: ScaleTransition(
                scale: _scale,
                child: card,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
