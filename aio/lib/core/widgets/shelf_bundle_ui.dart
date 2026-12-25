import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/hover_card.dart';

/// Process-lifetime random salt so every app launch reveals a fresh 3×3
/// random cover arrangement for bundles without flickering during scrolling.
final int _bundleSessionSalt = math.Random().nextInt(0x7fffffff);

class BundleGridSlot<T> {
  final T? item;
  final double angleRad;
  final double dx;
  final double dy;

  const BundleGridSlot({
    required this.item,
    this.angleRad = 0,
    this.dx = 0,
    this.dy = 0,
  });
}

/// Deterministically samples up to 9 members into a 3×3 grid with subtle
/// organic randomness (selection, slot placement, micro-tilt, micro-offset).
List<BundleGridSlot<T>> pickBundleGridSlots<T>(
  ShelfBundle bundle,
  List<T> members, {
  int? sessionSalt,
}) {
  final salt = sessionSalt ?? _bundleSessionSalt;
  int hash = 0x811c9dc5;
  for (final code in bundle.id.codeUnits) {
    hash ^= code;
    hash = (hash * 0x01000193) & 0x7fffffff;
  }
  hash ^= (bundle.coverSeed * 2654435761) & 0x7fffffff;
  hash ^= (salt * 2246822519) & 0x7fffffff;
  final rng = math.Random(hash & 0x7fffffff);

  final pool = List<T>.from(members);
  // Fisher-Yates shuffle
  for (var i = pool.length - 1; i > 0; i--) {
    final j = rng.nextInt(i + 1);
    final tmp = pool[i];
    pool[i] = pool[j];
    pool[j] = tmp;
  }
  final picked = pool.length > 9 ? pool.sublist(0, 9) : pool;

  final slots = List<BundleGridSlot<T>>.generate(
    9,
    (_) => const BundleGridSlot(item: null),
  );
  if (picked.isEmpty) return slots;

  final List<int> indices;
  if (picked.length == 1) {
    // Keep single-item bundle balanced near center/upper-middle
    final candidates = [0, 1, 3, 4];
    indices = [candidates[rng.nextInt(candidates.length)]];
  } else {
    indices = List<int>.generate(9, (i) => i);
    for (var i = indices.length - 1; i > 0; i--) {
      final j = rng.nextInt(i + 1);
      final tmp = indices[i];
      indices[i] = indices[j];
      indices[j] = tmp;
    }
  }

  for (var k = 0; k < picked.length; k++) {
    final slotIdx = indices[k];
    // Gentle organic micro-tilt (±1.8°) and micro-offset (±1.0px)
    final angle = (rng.nextDouble() * 2.0 - 1.0) * 0.032;
    final dx = (rng.nextDouble() * 2.0 - 1.0) * 1.0;
    final dy = (rng.nextDouble() * 2.0 - 1.0) * 1.0;
    slots[slotIdx] = BundleGridSlot<T>(
      item: picked[k],
      angleRad: angle,
      dx: dx,
      dy: dy,
    );
  }
  return slots;
}

class BundleCoverSpec {
  final String cacheKey;
  final Uint8List? initialBytes;
  final Future<Uint8List?> Function() loader;
  final String fallbackLabel;
  final IconData fallbackIcon;

  const BundleCoverSpec({
    required this.cacheKey,
    required this.initialBytes,
    required this.loader,
    required this.fallbackLabel,
    required this.fallbackIcon,
  });
}

/// Main-shelf card representing a collapsed ShelfBundle (合集).
/// Displays a 3×3 randomized mini-cover collage by default (or a user-selected
/// single cover) inside a subtle stacked-card silhouette.
class ShelfBundleCard<T> extends StatelessWidget {
  final ShelfBundle bundle;
  final List<T> members;
  final String unitLabel; // '部' or '本'
  final String subtitle;
  final double? progressRatio;
  final String Function(T item) itemIdOf;
  final BundleCoverSpec Function(T item) coverSpecOf;
  final void Function(Rect? sourceRect) onTap;
  final VoidCallback onLongPress;
  final void Function(Offset globalPos) onSecondaryTap;
  final int? sessionSalt;

  const ShelfBundleCard({
    super.key,
    required this.bundle,
    required this.members,
    required this.unitLabel,
    required this.subtitle,
    this.progressRatio,
    required this.itemIdOf,
    required this.coverSpecOf,
    required this.onTap,
    required this.onLongPress,
    required this.onSecondaryTap,
    this.sessionSalt,
  });

  T? _resolveHeroItem() {
    final targetId = bundle.coverItemId;
    if (targetId == null || targetId.isEmpty) return null;
    for (final m in members) {
      if (itemIdOf(m) == targetId) return m;
    }
    return null;
  }

  Rect? _measureCardRect(BuildContext cardCtx) {
    final ro = cardCtx.findRenderObject();
    if (ro is RenderBox && ro.hasSize) {
      return ro.localToGlobal(Offset.zero) & ro.size;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final heroItem = _resolveHeroItem();
    final List<BundleGridSlot<T>> slots = heroItem == null
        ? pickBundleGridSlots<T>(bundle, members, sessionSalt: sessionSalt)
        : const [];

    return HoverMediaCard(
      borderRadius: BorderRadius.circular(14),
      onSecondaryTap: onSecondaryTap,
      child: Builder(
        builder: (cardCtx) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  // Subtle stacked card peek along the top edge
                  Positioned(
                    top: 0,
                    left: 10,
                    right: 10,
                    height: 18,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest.withValues(
                          alpha: isDark ? 0.65 : 0.88,
                        ),
                        borderRadius: BorderRadius.circular(11),
                        border: Border.all(
                          color: scheme.outlineVariant.withValues(
                            alpha: isDark ? 0.45 : 0.55,
                          ),
                          width: 0.8,
                        ),
                      ),
                    ),
                  ),
                  // Main rounded collage container
                  Positioned.fill(
                    top: 5,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: Stack(
                        children: [
                          if (heroItem != null)
                            Positioned.fill(
                              child: _buildFullCover(coverSpecOf(heroItem)),
                            )
                          else
                            Positioned.fill(
                              child: _buildNineGridCollage(context, slots),
                            ),
                          // Top-right bundle count badge
                          Positioned(
                            top: 7,
                            right: 7,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2.5,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.62),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.14),
                                  width: 0.6,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.layers_rounded,
                                    size: 11,
                                    color: Colors.white,
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    '${members.length} $unitLabel',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (progressRatio != null && progressRatio! > 0)
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: LinearProgressIndicator(
                                value: progressRatio!.clamp(0.0, 1.0),
                                minHeight: 3.5,
                                backgroundColor: Colors.black26,
                              ),
                            ),
                          Positioned.fill(
                            child: Material(
                              type: MaterialType.transparency,
                              child: InkWell(
                                key: ValueKey('bundle_card_${bundle.id}'),
                                borderRadius: BorderRadius.circular(14),
                                onTap: () => onTap(_measureCardRect(cardCtx)),
                                onLongPress: onLongPress,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            Material(
              type: MaterialType.transparency,
              child: InkWell(
                key: ValueKey('bundle_info_${bundle.id}'),
                borderRadius: BorderRadius.circular(8),
                onTap: () => onTap(_measureCardRect(cardCtx)),
                onLongPress: onLongPress,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(2, 4, 2, 2),
                  child: SizedBox(
                    width: double.infinity,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          bundle.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 13.5,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFullCover(BundleCoverSpec spec) {
    return AsyncCover(
      cacheKey: spec.cacheKey,
      initialBytes: spec.initialBytes,
      loader: spec.loader,
      fallbackLabel: spec.fallbackLabel,
      fallbackIcon: spec.fallbackIcon,
      borderRadius: BorderRadius.circular(14),
    );
  }

  Widget _buildNineGridCollage(
    BuildContext context,
    List<BundleGridSlot<T>> slots,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (members.isEmpty) {
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              scheme.surfaceContainerHigh,
              scheme.surfaceContainerHighest.withValues(alpha: 0.72),
            ],
          ),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.45),
            width: 0.9,
          ),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.layers_outlined,
                size: 30,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
              ),
              const SizedBox(height: 6),
              Text(
                '空合集',
                style: TextStyle(
                  fontSize: 11.5,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: isDark
              ? [
                  scheme.surfaceContainerHigh.withValues(alpha: 0.92),
                  scheme.surfaceContainer.withValues(alpha: 0.96),
                ]
              : [
                  scheme.surfaceContainerHighest.withValues(alpha: 0.85),
                  scheme.surfaceContainerLow.withValues(alpha: 0.95),
                ],
        ),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: isDark ? 0.45 : 0.6),
          width: 0.9,
        ),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Column(
          children: [
            for (var row = 0; row < 3; row++) ...[
              if (row > 0) const SizedBox(height: 4),
              Expanded(
                child: Row(
                  children: [
                    for (var col = 0; col < 3; col++) ...[
                      if (col > 0) const SizedBox(width: 4),
                      Expanded(
                        child: _buildMiniCell(
                          context,
                          slots[row * 3 + col],
                          isDark: isDark,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildMiniCell(
    BuildContext context,
    BundleGridSlot<T> slot, {
    required bool isDark,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final item = slot.item;
    if (item == null) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.onSurface.withValues(alpha: isDark ? 0.05 : 0.045),
          borderRadius: BorderRadius.circular(5),
        ),
      );
    }
    final spec = coverSpecOf(item);
    return Transform.translate(
      offset: Offset(slot.dx, slot.dy),
      child: Transform.rotate(
        angle: slot.angleRad,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(5),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: isDark ? 0.28 : 0.14),
                blurRadius: 3,
                offset: const Offset(0, 1),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(5),
            child: AsyncCover(
              cacheKey: spec.cacheKey,
              initialBytes: spec.initialBytes,
              loader: spec.loader,
              fallbackLabel: spec.fallbackLabel,
              fallbackIcon: spec.fallbackIcon,
              borderRadius: BorderRadius.circular(5),
              compactFallback: true,
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens a floating glass popover with blurred backdrop behind it, expanding
/// directly from the tapped bundle card's screen position ([sourceRect]) and
/// anchoring smoothly near that card while staying safely inside screen bounds.
/// Pushing as a translucent route ensures opening a reader/detail page returns
/// cleanly right back into this floating popover.
Future<void> showShelfBundlePopover<T>({
  required BuildContext context,
  required AioAppState appState,
  required bool isComic,
  required String bundleId,
  required String unitLabel,
  required List<T> Function() resolveAllItems,
  required List<T> Function(List<T> members) sortMembers,
  required String Function(T item) itemIdOf,
  required String Function(T item) itemTitleOf,
  required String Function(T item) itemSubtitleOf,
  required Widget Function(BuildContext popoverContext, T item)
      compactItemBuilder,
  Rect? sourceRect,
}) async {
  await Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      opaque: false,
      barrierDismissible: true,
      barrierColor: Colors.transparent,
      transitionDuration: const Duration(milliseconds: 220),
      reverseTransitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (routeCtx, animation, secondaryAnimation) {
        return _ShelfBundlePopoverRoute<T>(
          animation: animation,
          appState: appState,
          isComic: isComic,
          bundleId: bundleId,
          unitLabel: unitLabel,
          resolveAllItems: resolveAllItems,
          sortMembers: sortMembers,
          itemIdOf: itemIdOf,
          itemTitleOf: itemTitleOf,
          itemSubtitleOf: itemSubtitleOf,
          compactItemBuilder: compactItemBuilder,
          sourceRect: sourceRect,
        );
      },
    ),
  );
}

class _ShelfBundlePopoverRoute<T> extends StatefulWidget {
  final Animation<double> animation;
  final AioAppState appState;
  final bool isComic;
  final String bundleId;
  final String unitLabel;
  final List<T> Function() resolveAllItems;
  final List<T> Function(List<T> members) sortMembers;
  final String Function(T item) itemIdOf;
  final String Function(T item) itemTitleOf;
  final String Function(T item) itemSubtitleOf;
  final Widget Function(BuildContext popoverContext, T item) compactItemBuilder;
  final Rect? sourceRect;

  const _ShelfBundlePopoverRoute({
    required this.animation,
    required this.appState,
    required this.isComic,
    required this.bundleId,
    required this.unitLabel,
    required this.resolveAllItems,
    required this.sortMembers,
    required this.itemIdOf,
    required this.itemTitleOf,
    required this.itemSubtitleOf,
    required this.compactItemBuilder,
    this.sourceRect,
  });

  @override
  State<_ShelfBundlePopoverRoute<T>> createState() =>
      _ShelfBundlePopoverRouteState<T>();
}

class _ShelfBundlePopoverRouteState<T>
    extends State<_ShelfBundlePopoverRoute<T>> {
  bool _closing = false;
  bool _animationSettled = false;

  @override
  void initState() {
    super.initState();
    // Always start deferred: on frame #0 Flutter's HeroController mounts ModalRoute
    // offstage with kAlwaysCompleteAnimation before the real entrance transition begins.
    widget.animation.addStatusListener(_onAnimStatus);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSettledState();
  }

  @override
  void dispose() {
    widget.animation.removeStatusListener(_onAnimStatus);
    super.dispose();
  }

  void _syncSettledState() {
    if (_animationSettled || !mounted) return;
    final route = ModalRoute.of(context);
    final isOffstage = route?.offstage ?? false;
    if (!isOffstage && widget.animation.status == AnimationStatus.completed) {
      setState(() => _animationSettled = true);
    }
  }

  void _onAnimStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && !_animationSettled && mounted) {
      _syncSettledState();
    }
  }

  void _close() {
    if (_closing || !mounted) return;
    _closing = true;
    Navigator.of(context).maybePop();
  }

  int _popoverColumns(double innerWidth) {
    if (innerWidth >= 620) return 5;
    if (innerWidth >= 460) return 4;
    if (innerWidth >= 285) return 3;
    return 2;
  }

  /// Computes exact popover height from member count so the card can use a fixed
  /// height without `GridView(shrinkWrap: true)` — keeping true lazy viewport
  /// virtualization even when a bundle holds 30–100+ items.
  double _estimatePopoverHeight({
    required double popoverWidth,
    required double maxHeight,
    required int memberCount,
    required bool hasDescription,
  }) {
    final headerH = hasDescription ? 74.0 : 62.0;
    if (memberCount <= 0) {
      return math.min(maxHeight, headerH + 178.0);
    }
    final innerW = math.max(160.0, popoverWidth - 32.0);
    final cols = _popoverColumns(innerW);
    final rows = (memberCount + cols - 1) ~/ cols;
    final tileW = (innerW - (cols - 1) * 11.0) / cols;
    final tileH = tileW / 0.61;
    final gridH = 38.0 + rows * tileH + math.max(0, rows - 1) * 13.0;
    return math.min(maxHeight, headerH + gridH);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;
    final mq = MediaQuery.of(context);
    final screenSize = mq.size;
    final safePad = mq.padding;
    final curved = CurvedAnimation(
      parent: widget.animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );

    final horizontalMargin = screenSize.width >= 600 ? 24.0 : 12.0;
    final maxAllowedWidth =
        math.max(260.0, screenSize.width - safePad.left - safePad.right - horizontalMargin * 2);
    final popoverWidth = math.min(maxAllowedWidth, 720.0);
    final safeTop = safePad.top + 14.0;
    final safeBottom = safePad.bottom + 14.0;
    final usableHeight = math.max(240.0, screenSize.height - safeTop - safeBottom);
    final maxHeight = math.min(usableHeight, screenSize.height * 0.76);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _close,
      },
      child: Focus(
        autofocus: true,
        child: Material(
          type: MaterialType.transparency,
          child: ListenableBuilder(
            listenable: widget.appState,
            builder: (context, _) {
              final bundle = widget.appState.shelfBundleById(
                widget.bundleId,
                isComic: widget.isComic,
              );
              if (bundle == null) {
                WidgetsBinding.instance.addPostFrameCallback((_) => _close());
                return const SizedBox.shrink();
              }

              final allItems = widget.resolveAllItems();
              final byId = <String, T>{
                for (final it in allItems) widget.itemIdOf(it): it,
              };
              final rawMembers = <T>[
                for (final id in bundle.itemIds)
                  if (byId.containsKey(id)) byId[id] as T,
              ];
              final sortedMembers = widget.sortMembers(rawMembers);

              final estHeight = _estimatePopoverHeight(
                popoverWidth: popoverWidth,
                maxHeight: maxHeight,
                memberCount: sortedMembers.length,
                hasDescription: bundle.description.isNotEmpty,
              );

              final minLeft = safePad.left + horizontalMargin;
              final maxLeft = math.max(
                minLeft,
                screenSize.width - safePad.right - horizontalMargin - popoverWidth,
              );
              final minTop = safeTop;
              final maxTop = math.max(
                minTop,
                screenSize.height - safeBottom - estHeight,
              );

              final src = widget.sourceRect;
              final double targetLeft;
              final double targetTop;
              if (src != null) {
                targetLeft = (src.center.dx - popoverWidth / 2)
                    .clamp(minLeft, maxLeft);
                targetTop = (src.center.dy - estHeight / 2)
                    .clamp(minTop, maxTop);
              } else {
                targetLeft = (minLeft + maxLeft) / 2;
                targetTop = (minTop + maxTop) / 2;
              }

              final targetCenter = Offset(
                targetLeft + popoverWidth / 2,
                targetTop + estHeight / 2,
              );
              final startOffset =
                  src != null ? (src.center - targetCenter) : Offset.zero;
              final startScale = src != null
                  ? (src.width / popoverWidth).clamp(0.24, 0.55)
                  : 0.90;

              final popoverCard = RepaintBoundary(
                child: SizedBox(
                  width: popoverWidth,
                  height: sortedMembers.isEmpty ? null : estHeight,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: popoverWidth,
                      minWidth: popoverWidth,
                      maxHeight: maxHeight,
                    ),
                    child: DecoratedBox(
                      key: ValueKey('bundle_popover_${bundle.id}'),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainer.withValues(
                      alpha: isDark ? 0.92 : 0.96,
                    ),
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(
                        alpha: isDark ? 0.52 : 0.65,
                      ),
                      width: 1,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black
                            .withValues(alpha: isDark ? 0.55 : 0.22),
                        blurRadius: 34,
                        spreadRadius: 2,
                        offset: const Offset(0, 14),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(22),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Floating window header
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 14, 10, 10),
                          child: Row(
                            children: [
                              Container(
                                width: 32,
                                height: 32,
                                decoration: BoxDecoration(
                                  color: scheme.primaryContainer
                                      .withValues(alpha: 0.72),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  Icons.layers_rounded,
                                  size: 18,
                                  color: scheme.onPrimaryContainer,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            bundle.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 16.5,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 7,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color:
                                                scheme.surfaceContainerHighest,
                                            borderRadius:
                                                BorderRadius.circular(999),
                                          ),
                                          child: Text(
                                            '${sortedMembers.length} ${widget.unitLabel}',
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: scheme.onSurfaceVariant,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (bundle.description.isNotEmpty) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        bundle.description,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: '添加或管理作品',
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(
                                  Icons.playlist_add_rounded,
                                  size: 20,
                                ),
                                onPressed: () =>
                                    ShelfBundleDialogs.manageItemsInBundle<T>(
                                  context: context,
                                  appState: widget.appState,
                                  isComic: widget.isComic,
                                  bundle: bundle,
                                  allItems: allItems,
                                  unitLabel: widget.unitLabel,
                                  itemIdOf: widget.itemIdOf,
                                  itemTitleOf: widget.itemTitleOf,
                                  itemSubtitleOf: widget.itemSubtitleOf,
                                ),
                              ),
                              if (sortedMembers.length > 1)
                                IconButton(
                                  tooltip: '随机换一批九宫格封面',
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.shuffle_rounded,
                                    size: 18,
                                  ),
                                  onPressed: () async {
                                    await widget.appState
                                        .shuffleShelfBundleCover(
                                      isComic: widget.isComic,
                                      bundleId: bundle.id,
                                    );
                                    if (context.mounted) {
                                      AioToast.show(
                                        context,
                                        '已刷新合集九宫格封面组合',
                                        tone: AioToastTone.success,
                                      );
                                    }
                                  },
                                ),
                              PopupMenuButton<String>(
                                tooltip: '更多操作',
                                icon: const Icon(
                                  Icons.more_horiz_rounded,
                                  size: 20,
                                ),
                                onSelected: (choice) async {
                                  if (choice == 'edit') {
                                    await ShelfBundleDialogs.editBundle<T>(
                                      context: context,
                                      appState: widget.appState,
                                      isComic: widget.isComic,
                                      bundle: bundle,
                                      members: sortedMembers,
                                      itemIdOf: widget.itemIdOf,
                                      itemTitleOf: widget.itemTitleOf,
                                    );
                                  } else if (choice == 'dissolve') {
                                    final ok = await ShelfBundleDialogs
                                        .confirmDissolveBundle(
                                      context: context,
                                      appState: widget.appState,
                                      isComic: widget.isComic,
                                      bundle: bundle,
                                      unitLabel: widget.unitLabel,
                                    );
                                    if (ok && mounted) _close();
                                  }
                                },
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                    value: 'edit',
                                    child: Text('编辑合集与封面…'),
                                  ),
                                  PopupMenuItem(
                                    value: 'dissolve',
                                    child: Text('解散合集（作品放回主书架）'),
                                  ),
                                ],
                              ),
                              IconButton(
                                tooltip: '关闭',
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(
                                  Icons.close_rounded,
                                  size: 20,
                                ),
                                onPressed: _close,
                              ),
                            ],
                          ),
                        ),
                        Divider(
                          height: 1,
                          color: scheme.outlineVariant.withValues(alpha: 0.35),
                        ),
                        // Compact smaller-sized poster grid
                        if (sortedMembers.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 24,
                              vertical: 34,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.layers_outlined,
                                  size: 36,
                                  color: scheme.onSurfaceVariant
                                      .withValues(alpha: 0.5),
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  '这个合集里还没有作品',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(height: 14),
                                FilledButton.icon(
                                  onPressed: () =>
                                      ShelfBundleDialogs.manageItemsInBundle<T>(
                                    context: context,
                                    appState: widget.appState,
                                    isComic: widget.isComic,
                                    bundle: bundle,
                                    allItems: allItems,
                                    unitLabel: widget.unitLabel,
                                    itemIdOf: widget.itemIdOf,
                                    itemTitleOf: widget.itemTitleOf,
                                    itemSubtitleOf: widget.itemSubtitleOf,
                                  ),
                                  icon: const Icon(
                                    Icons.playlist_add_rounded,
                                    size: 18,
                                  ),
                                  label: Text(
                                    '选择${widget.isComic ? '漫画' : '图书'}加入',
                                  ),
                                ),
                              ],
                            ),
                          )
                        else
                          Expanded(
                            child: AsyncCoverDeferScope(
                              deferColdLoads: !_animationSettled,
                              child: LayoutBuilder(
                                builder: (ctx, box) {
                                  final cols = _popoverColumns(box.maxWidth);
                                  return GridView.builder(
                                    // True lazy virtualization (NO shrinkWrap!) so 26–100+ items
                                    // only instantiate visible viewport cards instead of all at once.
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      14,
                                      16,
                                      18,
                                    ),
                                    gridDelegate:
                                        SliverGridDelegateWithFixedCrossAxisCount(
                                      crossAxisCount: cols,
                                      mainAxisSpacing: 13,
                                      crossAxisSpacing: 11,
                                      childAspectRatio: 0.61,
                                    ),
                                    itemCount: sortedMembers.length,
                                    itemBuilder: (itemCtx, idx) =>
                                        widget.compactItemBuilder(
                                      itemCtx,
                                      sortedMembers[idx],
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                ),
                ),
              );

              return AnimatedBuilder(
                animation: curved,
                builder: (context, child) {
                  final t = curved.value.clamp(0.0, 1.0);
                  final sigma = 9.0 * t;
                  final scale = startScale + (1.0 - startScale) * t;
                  final dx = startOffset.dx * (1.0 - t);
                  final dy = startOffset.dy * (1.0 - t);
                  final cardOpacity = (t / 0.35).clamp(0.0, 1.0);
                  final scrim = ColoredBox(
                    color: Colors.black.withValues(
                      alpha: (isDark ? 0.46 : 0.26) * t,
                    ),
                  );
                  final cardWidget = cardOpacity >= 0.999
                      ? child!
                      : Opacity(opacity: cardOpacity, child: child);
                  final morphedCard = (t >= 0.999)
                      ? cardWidget
                      : Transform.translate(
                          offset: Offset(dx, dy),
                          child: Transform.scale(
                            scale: scale,
                            alignment: Alignment.center,
                            child: cardWidget,
                          ),
                        );
                  return Stack(
                    children: [
                      // Blurred full-screen dismissible backdrop (lightweight sigma<=9, no extra Opacity saveLayer)
                      Positioned.fill(
                        child: GestureDetector(
                          key: const ValueKey('bundle_popover_backdrop'),
                          behavior: HitTestBehavior.opaque,
                          onTap: _close,
                          child: sigma > 0.05
                              ? BackdropFilter(
                                  filter: ImageFilter.blur(
                                    sigmaX: sigma,
                                    sigmaY: sigma,
                                    tileMode: TileMode.clamp,
                                  ),
                                  child: scrim,
                                )
                              : scrim,
                        ),
                      ),
                      // Floating window morphing out from the tapped card's exact position
                      Positioned(
                        left: targetLeft,
                        top: targetTop,
                        child: morphedCard,
                      ),
                    ],
                  );
                },
                child: popoverCard,
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Creation, multi-select收纳, edit, cover style & dissolve dialogs for ShelfBundles.
class ShelfBundleDialogs {
  static Future<void> pickBundleForItem<T>({
    required BuildContext context,
    required AioAppState appState,
    required bool isComic,
    required T item,
    required List<T> allItems,
    required String unitLabel,
    required String Function(T item) itemIdOf,
    required String Function(T item) itemTitleOf,
    required String Function(T item) itemSubtitleOf,
  }) async {
    final itemId = itemIdOf(item);
    final itemTitle = itemTitleOf(item);
    final currentBundle = appState.bundleForItem(itemId, isComic: isComic);
    final bundles = List<ShelfBundle>.from(
      appState.shelfBundles(isComic: isComic),
    );

    final action = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: Text(
            currentBundle != null ? '管理所属合集' : '移入合集',
          ),
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '《$itemTitle》',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                if (currentBundle != null) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.secondaryContainer.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.layers_rounded,
                          size: 16,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '当前位于「${currentBundle.name}」',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: () => Navigator.pop(ctx, '__remove__'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          child: const Text('移出合集'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                FilledButton.tonalIcon(
                  onPressed: () => Navigator.pop(ctx, '__create__'),
                  icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                  label: const Text('新建合集并批量收纳…'),
                ),
                if (bundles.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    '或直接收纳到已有合集：',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 240),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: bundles.length,
                      itemBuilder: (_, i) {
                        final b = bundles[i];
                        final isCurrent = currentBundle?.id == b.id;
                        return ListTile(
                          dense: true,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                          leading: Icon(
                            isCurrent
                                ? Icons.check_circle_rounded
                                : Icons.layers_outlined,
                            size: 19,
                            color: isCurrent
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                          ),
                          title: Text(
                            b.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Text(
                            '${b.itemIds.length} $unitLabel',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                          onTap: isCurrent
                              ? null
                              : () => Navigator.pop(ctx, b.id),
                        );
                      },
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );

    if (!context.mounted || action == null) return;
    if (action == '__remove__') {
      await appState.removeItemFromShelfBundle(
        isComic: isComic,
        itemId: itemId,
      );
      if (context.mounted) {
        AioToast.show(
          context,
          '已将《$itemTitle》移回主书架',
          tone: AioToastTone.success,
        );
      }
    } else if (action == '__create__') {
      await createBundleWithMultiPick<T>(
        context: context,
        appState: appState,
        isComic: isComic,
        allItems: allItems,
        unitLabel: unitLabel,
        initialSelectedIds: {itemId},
        itemIdOf: itemIdOf,
        itemTitleOf: itemTitleOf,
        itemSubtitleOf: itemSubtitleOf,
      );
    } else {
      final target = appState.shelfBundleById(action, isComic: isComic);
      await appState.addItemToShelfBundle(
        isComic: isComic,
        bundleId: action,
        itemId: itemId,
      );
      if (context.mounted && target != null) {
        AioToast.show(
          context,
          '已将《$itemTitle》收进「${target.name}」',
          tone: AioToastTone.success,
        );
      }
    }
  }

  /// Creates a new bundle and lets the user batch-check multiple works in one step.
  static Future<ShelfBundle?> createBundleWithMultiPick<T>({
    required BuildContext context,
    required AioAppState appState,
    required bool isComic,
    required List<T> allItems,
    required String unitLabel,
    Set<String> initialSelectedIds = const {},
    required String Function(T item) itemIdOf,
    required String Function(T item) itemTitleOf,
    required String Function(T item) itemSubtitleOf,
  }) async {
    final nameCtrl = TextEditingController();
    final descCtrl = TextEditingController();
    final selected = Set<String>.from(initialSelectedIds);
    String query = '';

    // Pre-sort so initially selected items appear right at the top
    final ordered = List<T>.from(allItems)
      ..sort((a, b) {
        final sa = initialSelectedIds.contains(itemIdOf(a)) ? 0 : 1;
        final sb = initialSelectedIds.contains(itemIdOf(b)) ? 0 : 1;
        if (sa != sb) return sa.compareTo(sb);
        return itemTitleOf(a).compareTo(itemTitleOf(b));
      });

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          final scheme = Theme.of(ctx).colorScheme;
          final filtered = query.isEmpty
              ? ordered
              : ordered.where((it) {
                  final q = query.toLowerCase();
                  return itemTitleOf(it).toLowerCase().contains(q) ||
                      itemSubtitleOf(it).toLowerCase().contains(q);
                }).toList();
          return AlertDialog(
            title: Text('新建${isComic ? '漫画' : '小说'}合集'),
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: nameCtrl,
                    autofocus: true,
                    decoration: InputDecoration(
                      labelText: '合集名称',
                      hintText: isComic
                          ? '例如：某画师短篇集 / 系列作品'
                          : '例如：某作者短篇集 / 三部曲',
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: descCtrl,
                    decoration: const InputDecoration(
                      labelText: '简介或备注（可选）',
                      hintText: '记录画师名、合集说明等',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (ordered.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Text(
                          '顺手勾选要收入的作品（已选 ${selected.length} $unitLabel）',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      onChanged: (v) => setState(() => query = v.trim()),
                      decoration: InputDecoration(
                        hintText: '筛选作品名或作者…',
                        prefixIcon: const Icon(Icons.search_rounded, size: 17),
                        isDense: true,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 220),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: filtered.length,
                        itemBuilder: (_, i) {
                          final it = filtered[i];
                          final id = itemIdOf(it);
                          final checked = selected.contains(id);
                          final other =
                              appState.bundleForItem(id, isComic: isComic);
                          final sub = itemSubtitleOf(it);
                          final subText = other != null
                              ? (sub.isEmpty
                                  ? '当前在「${other.name}」'
                                  : '$sub · 当前在「${other.name}」')
                              : sub;
                          return CheckboxListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            controlAffinity: ListTileControlAffinity.leading,
                            value: checked,
                            title: Text(
                              itemTitleOf(it),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13.5),
                            ),
                            subtitle: subText.isNotEmpty
                                ? Text(
                                    subText,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  )
                                : null,
                            onChanged: (v) => setState(() {
                              if (v == true) {
                                selected.add(id);
                              } else {
                                selected.remove(id);
                              }
                            }),
                          );
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  if (nameCtrl.text.trim().isEmpty) {
                    AioToast.show(
                      ctx,
                      '请先输入合集名称',
                      tone: AioToastTone.warning,
                    );
                    return;
                  }
                  Navigator.pop(ctx, true);
                },
                child: const Text('创建合集'),
              ),
            ],
          );
        },
      ),
    );

    final name = nameCtrl.text.trim();
    final desc = descCtrl.text.trim();
    nameCtrl.dispose();
    descCtrl.dispose();

    if (confirmed != true || name.isEmpty) return null;
    final created = await appState.createShelfBundle(
      isComic: isComic,
      name: name,
      description: desc,
      itemIds: selected,
    );
    if (context.mounted) {
      AioToast.show(
        context,
        selected.isEmpty
            ? '已创建合集「${created.name}」'
            : '已创建合集「${created.name}」（共 ${selected.length} $unitLabel）',
        tone: AioToastTone.success,
      );
    }
    return created;
  }

  /// Multi-select manager for adding/removing works inside an existing bundle.
  static Future<void> manageItemsInBundle<T>({
    required BuildContext context,
    required AioAppState appState,
    required bool isComic,
    required ShelfBundle bundle,
    required List<T> allItems,
    required String unitLabel,
    required String Function(T item) itemIdOf,
    required String Function(T item) itemTitleOf,
    required String Function(T item) itemSubtitleOf,
  }) async {
    final selected = bundle.itemIds.toSet();
    String query = '';
    final ordered = List<T>.from(allItems)
      ..sort((a, b) {
        final sa = selected.contains(itemIdOf(a)) ? 0 : 1;
        final sb = selected.contains(itemIdOf(b)) ? 0 : 1;
        if (sa != sb) return sa.compareTo(sb);
        return itemTitleOf(a).compareTo(itemTitleOf(b));
      });

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          final scheme = Theme.of(ctx).colorScheme;
          final filtered = query.isEmpty
              ? ordered
              : ordered.where((it) {
                  final q = query.toLowerCase();
                  return itemTitleOf(it).toLowerCase().contains(q) ||
                      itemSubtitleOf(it).toLowerCase().contains(q);
                }).toList();
          return AlertDialog(
            title: Text('管理「${bundle.name}」'),
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    onChanged: (v) => setState(() => query = v.trim()),
                    decoration: InputDecoration(
                      hintText: '搜索作品名或作者…',
                      prefixIcon: const Icon(Icons.search_rounded, size: 17),
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 320),
                    child: filtered.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Text(
                                '没有匹配的作品',
                                style:
                                    TextStyle(color: scheme.onSurfaceVariant),
                              ),
                            ),
                          )
                        : ListView.builder(
                            shrinkWrap: true,
                            itemCount: filtered.length,
                            itemBuilder: (_, i) {
                              final it = filtered[i];
                              final id = itemIdOf(it);
                              final checked = selected.contains(id);
                              final other =
                                  appState.bundleForItem(id, isComic: isComic);
                              final inOther =
                                  other != null && other.id != bundle.id;
                              final sub = itemSubtitleOf(it);
                              final subText = inOther
                                  ? (sub.isEmpty
                                      ? '目前在「${other.name}」中，勾选将移入本合集'
                                      : '$sub · 目前在「${other.name}」')
                                  : sub;
                              return CheckboxListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                controlAffinity:
                                    ListTileControlAffinity.leading,
                                value: checked,
                                title: Text(
                                  itemTitleOf(it),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13.5),
                                ),
                                subtitle: subText.isNotEmpty
                                    ? Text(
                                        subText,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      )
                                    : null,
                                onChanged: (v) => setState(() {
                                  if (v == true) {
                                    selected.add(id);
                                  } else {
                                    selected.remove(id);
                                  }
                                }),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text('保存（${selected.length} $unitLabel）'),
              ),
            ],
          );
        },
      ),
    );

    if (ok == true) {
      await appState.setShelfBundleItems(
        isComic: isComic,
        bundleId: bundle.id,
        itemIds: selected,
      );
    }
  }

  /// Edits bundle name, description, and cover mode (3×3 random collage vs single cover).
  static Future<void> editBundle<T>({
    required BuildContext context,
    required AioAppState appState,
    required bool isComic,
    required ShelfBundle bundle,
    required List<T> members,
    required String Function(T item) itemIdOf,
    required String Function(T item) itemTitleOf,
  }) async {
    final nameCtrl = TextEditingController(text: bundle.name);
    final descCtrl = TextEditingController(text: bundle.description);
    String? selectedCoverId = bundle.coverItemId;
    int seed = bundle.coverSeed;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          final scheme = Theme.of(ctx).colorScheme;
          final useSingleCover =
              selectedCoverId != null && selectedCoverId!.isNotEmpty;
          return AlertDialog(
            title: const Text('编辑合集'),
            content: SizedBox(
              width: 400,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: '合集名称',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: descCtrl,
                    decoration: const InputDecoration(
                      labelText: '简介或备注（可选）',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    '书架封面样式',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('3×3 随机九宫格'),
                        selected: !useSingleCover,
                        onSelected: (_) =>
                            setState(() => selectedCoverId = null),
                      ),
                      if (members.isNotEmpty)
                        ChoiceChip(
                          label: const Text('指定单张封面'),
                          selected: useSingleCover,
                          onSelected: (_) => setState(() {
                            selectedCoverId ??= itemIdOf(members.first);
                          }),
                        ),
                    ],
                  ),
                  if (!useSingleCover && members.length > 1) ...[
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: () => setState(() {
                          seed = (seed * 1664525 + 1013904223 + 17) & 0x7fffffff;
                        }),
                        icon: const Icon(Icons.shuffle_rounded, size: 16),
                        label: const Text('随机换一批封面排布'),
                      ),
                    ),
                  ],
                  if (useSingleCover && members.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    DropdownButtonFormField<String>(
                      initialValue: members.any(
                        (m) => itemIdOf(m) == selectedCoverId,
                      )
                          ? selectedCoverId
                          : itemIdOf(members.first),
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: '选择代表封面作品',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        for (final m in members)
                          DropdownMenuItem(
                            value: itemIdOf(m),
                            child: Text(
                              itemTitleOf(m),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (v) => setState(() => selectedCoverId = v),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('保存'),
              ),
            ],
          );
        },
      ),
    );

    final nextName = nameCtrl.text.trim();
    final nextDesc = descCtrl.text.trim();
    nameCtrl.dispose();
    descCtrl.dispose();

    if (ok == true && nextName.isNotEmpty) {
      await appState.updateShelfBundle(
        isComic: isComic,
        bundleId: bundle.id,
        name: nextName,
        description: nextDesc,
        coverItemId: selectedCoverId,
        clearCoverItemId: selectedCoverId == null,
        coverSeed: seed,
      );
    }
  }

  static Future<bool> confirmDissolveBundle({
    required BuildContext context,
    required AioAppState appState,
    required bool isComic,
    required ShelfBundle bundle,
    required String unitLabel,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('解散合集？'),
        content: Text(
          '仅解散合集「${bundle.name}」，其中的 ${bundle.itemIds.length} $unitLabel作品将放回主书架，不会删除任何本地文件或阅读进度。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('解散合集'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await appState.dissolveShelfBundle(
        isComic: isComic,
        bundleId: bundle.id,
      );
      if (context.mounted) {
        AioToast.show(
          context,
          '已解散合集「${bundle.name}」',
          tone: AioToastTone.success,
        );
      }
      return true;
    }
    return false;
  }

  /// Shows right-click or long-press management menu for a ShelfBundle card.
  static Future<void> showBundleMenu<T>({
    required BuildContext context,
    required AioAppState appState,
    required bool isComic,
    required ShelfBundle bundle,
    required List<T> allItems,
    required List<T> members,
    required String unitLabel,
    required String Function(T item) itemIdOf,
    required String Function(T item) itemTitleOf,
    required String Function(T item) itemSubtitleOf,
    required VoidCallback onOpenPopover,
    Offset? globalPos,
  }) async {
    String? choice;
    if (globalPos != null) {
      choice = await showMenu<String>(
        context: context,
        position: RelativeRect.fromLTRB(
          globalPos.dx,
          globalPos.dy,
          globalPos.dx + 1,
          globalPos.dy + 1,
        ),
        items: [
          const PopupMenuItem(value: 'open', child: Text('打开合集')),
          const PopupMenuItem(value: 'manage', child: Text('添加或管理作品…')),
          if (members.length > 1)
            const PopupMenuItem(value: 'shuffle', child: Text('随机换一批九宫格封面')),
          const PopupMenuItem(value: 'edit', child: Text('编辑合集与封面…')),
          const PopupMenuItem(value: 'dissolve', child: Text('解散合集')),
        ],
      );
    } else {
      choice = await showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.layers_rounded),
                title: Text(
                  bundle.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text('合集 · ${members.length} $unitLabel'),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.open_in_new_rounded),
                title: const Text('打开合集'),
                onTap: () => Navigator.pop(ctx, 'open'),
              ),
              ListTile(
                leading: const Icon(Icons.playlist_add_rounded),
                title: const Text('添加或管理作品…'),
                onTap: () => Navigator.pop(ctx, 'manage'),
              ),
              if (members.length > 1)
                ListTile(
                  leading: const Icon(Icons.shuffle_rounded),
                  title: const Text('随机换一批九宫格封面'),
                  onTap: () => Navigator.pop(ctx, 'shuffle'),
                ),
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('编辑合集与封面…'),
                onTap: () => Navigator.pop(ctx, 'edit'),
              ),
              ListTile(
                leading: Icon(
                  Icons.link_off_rounded,
                  color: Theme.of(ctx).colorScheme.error,
                ),
                title: Text(
                  '解散合集（作品放回主书架）',
                  style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                ),
                onTap: () => Navigator.pop(ctx, 'dissolve'),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      );
    }
    if (!context.mounted || choice == null) return;
    if (choice == 'open') {
      onOpenPopover();
    } else if (choice == 'manage') {
      await manageItemsInBundle<T>(
        context: context,
        appState: appState,
        isComic: isComic,
        bundle: bundle,
        allItems: allItems,
        unitLabel: unitLabel,
        itemIdOf: itemIdOf,
        itemTitleOf: itemTitleOf,
        itemSubtitleOf: itemSubtitleOf,
      );
    } else if (choice == 'shuffle') {
      await appState.shuffleShelfBundleCover(
        isComic: isComic,
        bundleId: bundle.id,
      );
    } else if (choice == 'edit') {
      await editBundle<T>(
        context: context,
        appState: appState,
        isComic: isComic,
        bundle: bundle,
        members: members,
        itemIdOf: itemIdOf,
        itemTitleOf: itemTitleOf,
      );
    } else if (choice == 'dissolve') {
      await confirmDissolveBundle(
        context: context,
        appState: appState,
        isComic: isComic,
        bundle: bundle,
        unitLabel: unitLabel,
      );
    }
  }
}

/// Compact "导入后收入合集" selector embedded inside ComicOrganizerView and EpubOrganizerView.
class OrganizerBundlePicker extends StatelessWidget {
  final AioAppState appState;
  final bool isComic;
  final String? selectedBundleId;
  final bool enabled;
  final ValueChanged<String?> onChanged;

  const OrganizerBundlePicker({
    super.key,
    required this.appState,
    required this.isComic,
    required this.selectedBundleId,
    required this.enabled,
    required this.onChanged,
  });

  Future<void> _createQuickBundle(BuildContext context) async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('新建${isComic ? '漫画' : '小说'}合集'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(
            labelText: '合集名称',
            hintText: isComic ? '例如：某画师短篇集' : '例如：某作者短篇集',
            isDense: true,
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (_) {
            if (ctrl.text.trim().isNotEmpty) Navigator.pop(ctx, true);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (ctrl.text.trim().isEmpty) return;
              Navigator.pop(ctx, true);
            },
            child: const Text('创建并选中'),
          ),
        ],
      ),
    );
    final name = ctrl.text.trim();
    ctrl.dispose();
    if (ok == true && name.isNotEmpty) {
      final created = await appState.createShelfBundle(
        isComic: isComic,
        name: name,
      );
      onChanged(created.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bundles = appState.shelfBundles(isComic: isComic);
    final unit = isComic ? '部' : '本';
    final effectiveVal = bundles.any((b) => b.id == selectedBundleId)
        ? selectedBundleId
        : null;

    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        children: [
          Icon(
            Icons.layers_outlined,
            size: 17,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: DropdownButtonFormField<String?>(
              initialValue: effectiveVal,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: '导入后收入合集（可选）',
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 9,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              items: [
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('不收入合集（直接放在主书架）'),
                ),
                for (final b in bundles)
                  DropdownMenuItem<String?>(
                    value: b.id,
                    child: Text(
                      '${b.name}（${b.itemIds.length} $unit）',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: enabled ? onChanged : null,
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton.icon(
            onPressed: enabled ? () => _createQuickBundle(context) : null,
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            ),
            icon: const Icon(Icons.add_rounded, size: 16),
            label: const Text('新建', style: TextStyle(fontSize: 12.5)),
          ),
        ],
      ),
    );
  }
}
