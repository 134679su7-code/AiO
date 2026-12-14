import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/layout/aio_shell.dart';
import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/windows_title_bar.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/update/update_controller.dart';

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

class _AioAppState extends State<AioApp> {
  late ThemeMode _themeMode;
  late String _customFont;
  late ThemeData _lightTheme;
  late ThemeData _darkTheme;

  @override
  void initState() {
    super.initState();
    _themeMode = widget.appState.themeMode;
    _customFont = widget.appState.device.customFontFamily;
    _lightTheme = AioTheme.light(customFont: _customFont);
    _darkTheme = AioTheme.dark(customFont: _customFont);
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
    widget.appState.removeListener(_onAppStateChanged);
    super.dispose();
  }

  void _onAppStateChanged() {
    final nextMode = widget.appState.themeMode;
    final nextFont = widget.appState.device.customFontFamily;
    if (nextMode == _themeMode && nextFont == _customFont) return;
    setState(() {
      _themeMode = nextMode;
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
      title: 'AiO',
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      theme: _lightTheme,
      darkTheme: _darkTheme,
      themeMode: _themeMode,
      builder: (context, child) {
        final content = child ?? const SizedBox.shrink();
        if (!Platform.isWindows) {
          return ColoredBox(
            color: Theme.of(context).scaffoldBackgroundColor,
            child: content,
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
