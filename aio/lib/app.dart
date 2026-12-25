import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/layout/aio_shell.dart';
import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/aio_brand_icon.dart';
import 'package:aio/core/widgets/windows_title_bar.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/update/update_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';

/// Root MaterialApp shell.
/// Caches [ThemeData] instances and rebuilds ONLY when [themeMode] or [customFontFamily]
/// actually changes — preventing progress saves, music session persistence, or library
/// mutations from triggering full-app AnimatedTheme storms.
class AioApp extends StatefulWidget {
  final AioAppState appState;
  final MusicController music;
  final SyncController sync;
  final UpdateController updater;

  const AioApp({
    super.key,
    required this.appState,
    required this.music,
    required this.sync,
    required this.updater,
  });

  @override
  State<AioApp> createState() => _AioAppState();
}

class _AioAppState extends State<AioApp> with WidgetsBindingObserver {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  late ThemeMode _themeMode;
  late String _customFont;
  late ThemeData _lightTheme;
  late ThemeData _darkTheme;
  bool _vaultUnlocked = false;
  bool _androidPrivacyProtected = false;
  bool _androidAppBackgrounded = false;

  bool _computeAndroidPrivacyProtected() {
    if (!Platform.isAndroid) return false;
    final guardEnabled = widget.appState.device.vaultPrivacyGuard;
    if (!guardEnabled) return false;
    return widget.appState.isVaultUnlocked ||
        widget.appState.hasPendingVaultSessionRestore;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _themeMode = widget.appState.themeMode;
    _customFont = widget.appState.device.customFontFamily;
    _lightTheme = AioTheme.light(customFont: _customFont);
    _darkTheme = AioTheme.dark(customFont: _customFont);
    _vaultUnlocked = widget.appState.isVaultUnlocked;
    _androidPrivacyProtected = _computeAndroidPrivacyProtected();
    WindowChrome.setAndroidSecureFlag(_androidPrivacyProtected);
    widget.appState.addListener(_onAppStateChanged);
  }

  @override
  void didUpdateWidget(covariant AioApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.appState != widget.appState) {
      oldWidget.appState.removeListener(_onAppStateChanged);
      widget.appState.addListener(_onAppStateChanged);
      _onAppStateChanged();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.appState.removeListener(_onAppStateChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!Platform.isAndroid) return;
    final nextBg = state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused;
    if (nextBg != _androidAppBackgrounded) {
      setState(() {
        _androidAppBackgrounded = nextBg;
      });
    }
  }

  void _onAppStateChanged() {
    final nextMode = widget.appState.themeMode;
    final nextFont = widget.appState.device.customFontFamily;
    final nextVaultUnlocked = widget.appState.isVaultUnlocked;
    final nextPrivacy = _computeAndroidPrivacyProtected();
    if (nextPrivacy != _androidPrivacyProtected) {
      WindowChrome.setAndroidSecureFlag(nextPrivacy);
    }
    if (nextMode == _themeMode &&
        nextFont == _customFont &&
        nextVaultUnlocked == _vaultUnlocked &&
        nextPrivacy == _androidPrivacyProtected) {
      return;
    }
    setState(() {
      _themeMode = nextMode;
      _vaultUnlocked = nextVaultUnlocked;
      _androidPrivacyProtected = nextPrivacy;
      if (nextFont != _customFont) {
        _customFont = nextFont;
        _lightTheme = AioTheme.light(customFont: _customFont);
        _darkTheme = AioTheme.dark(customFont: _customFont);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigatorKey,
      title: 'AiO',
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      theme: _lightTheme,
      darkTheme: _darkTheme,
      themeMode: _themeMode,
      builder: (context, child) {
        final content = child ?? const SizedBox.shrink();
        if (!Platform.isWindows) {
          final showVeil = _androidPrivacyProtected && _androidAppBackgrounded;
          final showBall = _vaultUnlocked;
          final bg = Theme.of(context).scaffoldBackgroundColor;
          return ColoredBox(
            color: bg,
            child: (showBall || showVeil)
                ? Stack(
                    fit: StackFit.expand,
                    children: [
                      content,
                      if (showBall)
                        VaultFloatingBall(
                          appState: widget.appState,
                          music: widget.music,
                          navigatorKey: _navigatorKey,
                        ),
                      // Neutral background privacy veil sits above EVERYTHING including the ball
                      if (showVeil)
                        Positioned.fill(
                          child: ColoredBox(
                            color: bg,
                            child: const Center(
                              child: AioBrandIcon(size: 56),
                            ),
                          ),
                        ),
                    ],
                  )
                : content,
          );
        }
        // Inject Windows' 32px integrated caption height as MediaQuery top safe inset
        // (matching Android's edge-to-edge status bar) so every page canvas, gradient,
        // texture, and modal scrim bleeds seamlessly to y = 0 with zero color seam.
        final mq = MediaQuery.of(context);
        final topInset = WindowsTitleBar.kBarHeight;
        final paddedMq = mq.copyWith(
          padding: mq.padding.copyWith(
            top: mq.padding.top > topInset ? mq.padding.top : topInset,
          ),
          viewPadding: mq.viewPadding.copyWith(
            top: mq.viewPadding.top > topInset ? mq.viewPadding.top : topInset,
          ),
        );
        return ValueListenableBuilder<bool>(
          valueListenable: WindowChrome.isRenderActiveNotifier,
          builder: (_, renderActive, child) => TickerMode(
            enabled: renderActive,
            child: child!,
          ),
          child: ColoredBox(
            color: Theme.of(context).scaffoldBackgroundColor,
            child: Stack(
              fit: StackFit.expand,
              children: [
                MediaQuery(data: paddedMq, child: content),
                if (_vaultUnlocked)
                  VaultFloatingBall(
                    appState: widget.appState,
                    music: widget.music,
                    navigatorKey: _navigatorKey,
                    topBoundaryInset: WindowsTitleBar.kBarHeight,
                  ),
                const Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: WindowsTitleBar.kBarHeight,
                  child: WindowsTitleBar(),
                ),
              ],
            ),
          ),
        );
      },
      home: AioShell(
        appState: widget.appState,
        music: widget.music,
        sync: widget.sync,
        updater: widget.updater,
      ),
    );
  }
}
