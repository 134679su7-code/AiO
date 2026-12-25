import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/features/comic/comic_image_header.dart';

/// Optional ancestor scope that defers cold (not-yet-cached) cover fetches during
/// short UI animations (e.g. a 220ms ShelfBundle popover morph) so route transitions
/// stay locked at 60/120fps. Covers already in memory (`initialBytes != null`) still
/// paint immediately on frame 0.
class AsyncCoverDeferScope extends InheritedWidget {
  final bool deferColdLoads;

  const AsyncCoverDeferScope({
    super.key,
    required this.deferColdLoads,
    required super.child,
  });

  static bool shouldDefer(BuildContext context) {
    final scope =
        context.dependOnInheritedWidgetOfExactType<AsyncCoverDeferScope>();
    return scope?.deferColdLoads ?? false;
  }

  @override
  bool updateShouldNotify(covariant AsyncCoverDeferScope oldWidget) =>
      deferColdLoads != oldWidget.deferColdLoads;
}

/// Computes optimal `cacheWidth` / `cacheHeight` decode targets for [AsyncCover]:
/// - Aligns both main-shelf posters and compact bundle cards onto a unified `512` bucket
///   so opening a bundle reuses already-decoded GPU textures instead of re-decoding twice.
/// - Protects wide landscape covers (`imgW/imgH > slotW/slotH`) inside portrait `BoxFit.cover`
///   slots by constraining `cacheHeight` instead of `cacheWidth`, eliminating blurriness.
/// - Never upscales beyond the image's native dimensions.
@visibleForTesting
({int? cacheWidth, int? cacheHeight}) computeCoverDecodeDimensions({
  required double logicalWidth,
  required double logicalHeight,
  required double dpr,
  required BoxFit fit,
  Size? imageSize,
}) {
  int quantize(double px) {
    if (px <= 220) return 256;
    if (px <= 580) return 512;
    return 960;
  }

  final safeW = logicalWidth.isFinite && logicalWidth > 0 ? logicalWidth : 160.0;
  final safeH = logicalHeight.isFinite && logicalHeight > 0 ? logicalHeight : 0.0;
  final safeDpr = dpr.isFinite && dpr > 0 ? dpr : 1.0;

  final targetW = quantize(safeW * safeDpr);
  if (imageSize == null || imageSize.width <= 0 || imageSize.height <= 0) {
    return (cacheWidth: targetW, cacheHeight: null);
  }

  if (fit == BoxFit.cover && safeH > 0) {
    final imgRatio = imageSize.width / imageSize.height;
    final slotRatio = safeW / safeH;
    // Wide image cropped into a taller slot: height is the limiting axis under BoxFit.cover.
    if (imgRatio > slotRatio * 1.05) {
      final targetH = quantize(safeH * safeDpr);
      if (imageSize.height <= targetH) {
        return (cacheWidth: null, cacheHeight: null);
      }
      return (cacheWidth: null, cacheHeight: targetH);
    }
  }

  if (imageSize.width <= targetW) {
    return (cacheWidth: null, cacheHeight: null);
  }
  return (cacheWidth: targetW, cacheHeight: null);
}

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
  Size? _headerSize;
  bool _loaded = false;
  bool _fetchStarted = false;
  bool _hadInitialBytes = false;

  @override
  void initState() {
    super.initState();
    _bytes = widget.initialBytes;
    if (_bytes != null) {
      _headerSize = decodeComicImageHeaderSize(_bytes!);
      _loaded = true;
      _hadInitialBytes = true;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_loaded && !_fetchStarted && !AsyncCoverDeferScope.shouldDefer(context)) {
      _fetch();
    }
  }

  @override
  void didUpdateWidget(covariant AsyncCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cacheKey != widget.cacheKey) {
      _bytes = widget.initialBytes;
      _headerSize = _bytes != null ? decodeComicImageHeaderSize(_bytes!) : null;
      _loaded = _bytes != null;
      _hadInitialBytes = _loaded;
      _fetchStarted = false;
      if (!_loaded && !AsyncCoverDeferScope.shouldDefer(context)) {
        _fetch();
      }
    }
  }

  Future<void> _fetch() async {
    _fetchStarted = true;
    final keyAtStart = widget.cacheKey;
    final res = await widget.loader();
    if (!mounted || widget.cacheKey != keyAtStart) return;
    final hdr = res != null ? decodeComicImageHeaderSize(res) : null;
    setState(() {
      _bytes = res;
      _headerSize = hdr;
      _loaded = true;
    });
  }

  Widget _buildImage(
    Uint8List bytes,
    int? cacheWidth,
    int? cacheHeight,
  ) {
    return Image.memory(
      bytes,
      key: ValueKey('img_${widget.cacheKey}_${cacheWidth ?? 0}x${cacheHeight ?? 0}'),
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
      fit: widget.fit,
      width: double.infinity,
      height: double.infinity,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hash = widget.cacheKey.hashCode.abs();
    final hue = (hash % 360).toDouble();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgTop = HSLColor.fromAHSL(
      1,
      hue,
      isDark ? 0.22 : 0.24,
      isDark ? 0.20 : 0.88,
    ).toColor();
    final bgBot = HSLColor.fromAHSL(
      1,
      (hue + 28) % 360,
      isDark ? 0.25 : 0.28,
      isDark ? 0.14 : 0.80,
    ).toColor();

    final dpr = MediaQuery.devicePixelRatioOf(context);

    return ClipRRect(
      borderRadius: widget.borderRadius,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final logicalW = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : constraints.biggest.shortestSide;
          final logicalH = constraints.maxHeight.isFinite
              ? constraints.maxHeight
              : 0.0;
          final dims = computeCoverDecodeDimensions(
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            dpr: dpr,
            fit: widget.fit,
            imageSize: _headerSize,
          );

          // Fast path: already in memory on mount -> skip AnimatedSwitcher overhead
          if (_hadInitialBytes && _bytes != null) {
            return _buildImage(_bytes!, dims.cacheWidth, dims.cacheHeight);
          }

          return AnimatedSwitcher(
            duration: AioMotion.fast,
            child: _bytes != null
                ? _buildImage(_bytes!, dims.cacheWidth, dims.cacheHeight)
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
                                    color:
                                        scheme.onSurface.withValues(alpha: 0.65),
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
