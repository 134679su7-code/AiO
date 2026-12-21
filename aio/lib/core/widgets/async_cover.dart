import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/theme/aio_theme.dart';

class AsyncCover extends StatefulWidget {
  final String cacheKey;
  final Uint8List? initialBytes;
  final Future<Uint8List?> Function() loader;
  final String fallbackLabel;
  final IconData fallbackIcon;
  final BorderRadius borderRadius;
  final BoxFit fit;
  final bool compactFallback;

  const AsyncCover({
    super.key,
    required this.cacheKey,
    required this.initialBytes,
    required this.loader,
    required this.fallbackLabel,
    required this.fallbackIcon,
    this.borderRadius = const BorderRadius.all(Radius.circular(12)),
    this.fit = BoxFit.cover,
    this.compactFallback = false,
  });

  @override
  State<AsyncCover> createState() => _AsyncCoverState();
}

class _AsyncCoverState extends State<AsyncCover> {
  Uint8List? _bytes;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _bytes = widget.initialBytes;
    if (_bytes != null) {
      _loaded = true;
    } else {
      _fetch();
    }
  }

  @override
  void didUpdateWidget(covariant AsyncCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cacheKey != widget.cacheKey) {
      _bytes = widget.initialBytes;
      _loaded = _bytes != null;
      if (!_loaded) {
        _fetch();
      }
    }
  }

  Future<void> _fetch() async {
    final res = await widget.loader();
    if (!mounted) return;
    setState(() {
      _bytes = res;
      _loaded = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hash = widget.cacheKey.hashCode.abs();
    final hue = (hash % 360).toDouble();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgTop = HSLColor.fromAHSL(1, hue, isDark ? 0.22 : 0.24, isDark ? 0.20 : 0.88).toColor();
    final bgBot = HSLColor.fromAHSL(1, (hue + 28) % 360, isDark ? 0.25 : 0.28, isDark ? 0.14 : 0.80).toColor();

    final dpr = MediaQuery.devicePixelRatioOf(context);

    return ClipRRect(
      borderRadius: widget.borderRadius,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final logicalW = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : constraints.biggest.shortestSide;
          final physW = logicalW.isFinite && logicalW > 0 ? logicalW * dpr : 256.0;
          // Quantize decode buckets so thumbnails (48dp) never decode 3000x3000 (36MB)
          // textures while full-player covers (380dp) stay razor-sharp on HiDPI displays.
          final int decodeWidth;
          if (physW <= 128) {
            decodeWidth = 128;
          } else if (physW <= 256) {
            decodeWidth = 256;
          } else if (physW <= 512) {
            decodeWidth = 512;
          } else {
            decodeWidth = 960;
          }

          return AnimatedSwitcher(
            duration: AioMotion.fast,
            child: _bytes != null
                ? Image.memory(
                    _bytes!,
                    key: ValueKey('img_${widget.cacheKey}_$decodeWidth'),
                    cacheWidth: decodeWidth,
                    fit: widget.fit,
                    width: double.infinity,
                    height: double.infinity,
                    gaplessPlayback: true,
                    filterQuality: FilterQuality.medium,
                  )
                : Container(
                    key: ValueKey('ph_${widget.cacheKey}'),
                    width: double.infinity,
                    height: double.infinity,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [bgTop, bgBot],
                      ),
                    ),
                    child: Builder(
                      builder: (_) {
                        final shortest = constraints.biggest.shortestSide;
                        final isTiny = widget.compactFallback || shortest < 52;
                        final pad = isTiny ? 3.0 : 10.0;
                        final iconSize = isTiny
                            ? (shortest * 0.45).clamp(11.0, 18.0)
                            : 26.0;
                        final showLabel = !widget.compactFallback &&
                            widget.fallbackLabel.isNotEmpty &&
                            shortest >= 64;
                        return Padding(
                          padding: EdgeInsets.all(pad),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                widget.fallbackIcon,
                                size: iconSize,
                                color: scheme.onSurface.withValues(alpha: 0.45),
                              ),
                              if (showLabel) ...[
                                const SizedBox(height: 6),
                                Text(
                                  widget.fallbackLabel,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w500,
                                    color: scheme.onSurface.withValues(alpha: 0.65),
                                    height: 1.25,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        );
                      },
                    ),
                  ),
          );
        },
      ),
    );
  }
}
