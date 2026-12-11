import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/theme/window_chrome.dart';

/// Caches each orientation's non-immersive system bar insets (status bar + navigation bar)
/// so non-immersive screens (Home, Detail, Full Player) never collapse to `top = 0` when
/// an immersive reader route hides Android system bars on top of them.
class StableSystemInsetsCache extends ChangeNotifier {
  StableSystemInsetsCache._();
  static final StableSystemInsetsCache instance = StableSystemInsetsCache._();

  final Map<bool, EdgeInsets> _byLandscape = {};
  final Set<bool> _nativeQueried = {};

  static EdgeInsets _maxInsets(EdgeInsets a, EdgeInsets b) {
    return EdgeInsets.fromLTRB(
      math.max(a.left, b.left),
      math.max(a.top, b.top),
      math.max(a.right, b.right),
      math.max(a.bottom, b.bottom),
    );
  }

  EdgeInsets cachedFor(bool isLandscape) =>
      _byLandscape[isLandscape] ?? EdgeInsets.zero;

  void recordFromMediaQuery(
    MediaQueryData mq, {
    required bool isImmersive,
  }) {
    if (isImmersive) return;
    final isLandscape = mq.size.width > mq.size.height;
    final observed = _maxInsets(mq.viewPadding, mq.padding);
    if (observed == EdgeInsets.zero) return;
    final prev = _byLandscape[isLandscape] ?? EdgeInsets.zero;
    final merged = _maxInsets(prev, observed);
    if (merged != prev) {
      _byLandscape[isLandscape] = merged;
    }
  }

  void ensureNativeSynced(bool isLandscape) {
    if (!Platform.isAndroid) return;
    if (_nativeQueried.contains(isLandscape)) return;
    _nativeQueried.add(isLandscape);
    WindowChrome.getStableSystemBarInsets().then((insets) {
      if (insets == null || insets == EdgeInsets.zero) return;
      final prev = _byLandscape[isLandscape] ?? EdgeInsets.zero;
      final merged = _maxInsets(prev, insets);
      if (merged != prev) {
        _byLandscape[isLandscape] = merged;
        notifyListeners();
      }
    });
  }

  EdgeInsets stabilizeViewPadding(MediaQueryData mq) {
    final isLandscape = mq.size.width > mq.size.height;
    final cached = cachedFor(isLandscape);
    if (cached == EdgeInsets.zero) return mq.viewPadding;
    return _maxInsets(mq.viewPadding, cached);
  }

  EdgeInsets stabilizePadding(MediaQueryData mq) {
    final isLandscape = mq.size.width > mq.size.height;
    final cached = cachedFor(isLandscape);
    if (cached == EdgeInsets.zero) return mq.padding;
    // When the software keyboard is open (`viewInsets.bottom > 0`), Flutter intentionally
    // consumes bottom padding so bottom bars don't double-pad above the keyboard.
    final keepBottom = mq.viewInsets.bottom <= 0;
    return EdgeInsets.fromLTRB(
      math.max(mq.padding.left, cached.left),
      math.max(mq.padding.top, cached.top),
      math.max(mq.padding.right, cached.right),
      keepBottom ? math.max(mq.padding.bottom, cached.bottom) : mq.padding.bottom,
    );
  }

  void resetForTest() {
    _byLandscape.clear();
    _nativeQueried.clear();
  }
}

/// Wraps non-immersive pages (`AioShell`, `NovelDetailPage`, `FullPlayerPage`) so their
/// `SafeArea`, `AppBar`, and `NavigationBar` hold their exact top & bottom system bar
/// reservations while an immersive reader pushes/pops on top — eliminating the sudden
/// downward squeeze jump when exiting reading mode back to Home on Android.
class StableSystemInsetsScope extends StatelessWidget {
  final Widget child;
  final bool? forceEnableForTest;
  final bool? isImmersiveOverrideForTest;

  const StableSystemInsetsScope({
    super.key,
    required this.child,
    this.forceEnableForTest,
    this.isImmersiveOverrideForTest,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = forceEnableForTest ?? Platform.isAndroid;
    if (!enabled) return child;

    return ListenableBuilder(
      listenable: StableSystemInsetsCache.instance,
      builder: (context, _) {
        final mq = MediaQuery.of(context);
        final isLandscape = mq.size.width > mq.size.height;
        final isImmersive =
            isImmersiveOverrideForTest ?? WindowChrome.isImmersive;

        final cache = StableSystemInsetsCache.instance;
        cache.recordFromMediaQuery(mq, isImmersive: isImmersive);
        if (forceEnableForTest == null) {
          cache.ensureNativeSynced(isLandscape);
        }

        final nextPadding = cache.stabilizePadding(mq);
        final nextViewPadding = cache.stabilizeViewPadding(mq);
        if (nextPadding == mq.padding && nextViewPadding == mq.viewPadding) {
          return child;
        }
        return MediaQuery(
          data: mq.copyWith(
            padding: nextPadding,
            viewPadding: nextViewPadding,
          ),
          child: child,
        );
      },
    );
  }
}
