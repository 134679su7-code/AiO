import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/aio_brand_icon.dart';
import 'package:aio/core/widgets/desktop_drop_overlay.dart';
import 'package:aio/features/comic/comic_tab.dart';
import 'package:aio/features/music/mini_player_bar.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/music_tab.dart';
import 'package:aio/features/novel/novel_tab.dart';
import 'package:aio/features/settings/settings_tab.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/sync/sync_queue_sheet.dart';
import 'package:aio/features/update/update_controller.dart';

class AioShell extends StatefulWidget {
  final AioAppState appState;
  final MusicController music;
  final SyncController sync;
  final UpdateController updater;

  const AioShell({
    super.key,
    required this.appState,
    required this.music,
    required this.sync,
    required this.updater,
  });

  @override
  State<AioShell> createState() => _AioShellState();
}

class _AioShellState extends State<AioShell> with WidgetsBindingObserver {
  int _tabIndex = 0;
  DateTime? _lastForegroundScanAt;
  Brightness? _lastAndroidOverlayBrightness;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isWindows) {
      HardwareKeyboard.instance.addHandler(_handleDesktopMediaKeys);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (Platform.isWindows) {
      HardwareKeyboard.instance.removeHandler(_handleDesktopMediaKeys);
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && Platform.isWindows) {
      final now = DateTime.now();
      if (_lastForegroundScanAt == null ||
          now.difference(_lastForegroundScanAt!) >= const Duration(seconds: 3)) {
        _lastForegroundScanAt = now;
        widget.appState.scanLibrary(silent: true);
      }
    }
  }

  void _syncAndroidSystemBars(ThemeData theme) {
    if (!Platform.isAndroid) return;
    final b = theme.brightness;
    if (_lastAndroidOverlayBrightness == b) return;
    _lastAndroidOverlayBrightness = b;
    final isDark = b == Brightness.dark;
    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
        statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
        systemNavigationBarColor: theme.colorScheme.surface,
        systemNavigationBarIconBrightness:
            isDark ? Brightness.light : Brightness.dark,
      ),
    );
  }

  bool _isTextInputFocused() {
    final focusCtx = FocusManager.instance.primaryFocus?.context;
    if (focusCtx == null) return false;
    if (focusCtx.widget is EditableText) return true;
    return focusCtx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool _handleDesktopMediaKeys(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (_isTextInputFocused()) return false;
    if (widget.music.currentTrack == null) return false;

    final key = event.logicalKey;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    final isTopRoute = ModalRoute.of(context)?.isCurrent == true;

    if (key == LogicalKeyboardKey.mediaPlayPause) {
      widget.music.togglePlayPause();
      return true;
    } else if (key == LogicalKeyboardKey.mediaTrackNext ||
        (ctrl && key == LogicalKeyboardKey.arrowRight && isTopRoute)) {
      widget.music.next();
      return true;
    } else if (key == LogicalKeyboardKey.mediaTrackPrevious ||
        (ctrl && key == LogicalKeyboardKey.arrowLeft && isTopRoute)) {
      widget.music.previous();
      return true;
    } else if (key == LogicalKeyboardKey.space && isTopRoute) {
      widget.music.togglePlayPause();
      return true;
    }
    return false;
  }

  void _openSettings() => setState(() => _tabIndex = 3);

  void _openSyncQueue() {
    SyncQueueSheet.show(
      context,
      appState: widget.appState,
      sync: widget.sync,
      updater: widget.updater,
      onOpenSettings: _openSettings,
    );
  }

  Widget _buildSyncStatusBadge(BuildContext context, bool compact) {
    final scheme = Theme.of(context).colorScheme;
    final scanning = widget.appState.isScanning;
    final hasRoot = widget.appState.device.libraryRootPath.isNotEmpty;
    final sync = widget.sync;
    final st = sync.status;
    final isSyncing = sync.isEnabled && st.phase == 'syncing';
    final activeCount = sync.activeTransferCount;
    final pending = sync.totalPendingOffline;

    final Color dotColor;
    final String? countBadge;
    final String tooltip;

    if (scanning) {
      dotColor = scheme.primary;
      countBadge = null;
      tooltip = '正在扫描本地目录…（点击查看同步列表）';
    } else if (!sync.isEnabled) {
      dotColor = hasRoot ? const Color(0xFF4CAF7D) : scheme.outline;
      countBadge = null;
      tooltip = '纯本地离线模式（点击查看同步列表）';
    } else if (isSyncing) {
      dotColor = const Color(0xFF0A84FF);
      countBadge = activeCount > 0 ? '$activeCount' : null;
      tooltip = st.activeTransfer ?? '正在静默加密同步…（点击查看进度）';
    } else if (pending > 0) {
      dotColor = const Color(0xFFFF9F0A);
      countBadge = '$pending';
      tooltip = '有 $pending 项待同步（源设备离线，点击查看列表）';
    } else if (sync.isOnline) {
      dotColor = const Color(0xFF34C759);
      countBadge = null;
      final others = sync.otherOnlineDevices;
      tooltip = others > 0
          ? '私有云在线 · $others 台其他设备在线（点击查看同步列表）'
          : '私有云在线（点击查看同步列表）';
    } else {
      dotColor = st.phase == 'error' ? scheme.error : const Color(0xFFFF9F0A);
      countBadge = null;
      tooltip = st.lastError ?? '正在连接私有云…';
    }

    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: _openSyncQueue,
        child: AnimatedContainer(
          duration: AioMotion.fast,
          height: compact ? 30 : 34,
          padding: EdgeInsets.symmetric(
            horizontal: countBadge != null ? 10 : (compact ? 10 : 12),
          ),
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: (isSyncing || pending > 0)
                  ? dotColor.withValues(alpha: 0.45)
                  : scheme.outlineVariant,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (scanning || isSyncing)
                SizedBox(
                  width: 11,
                  height: 11,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.7,
                    color: dotColor,
                  ),
                )
              else
                Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: dotColor,
                  ),
                ),
              if (countBadge != null) ...[
                const SizedBox(width: 6),
                Text(
                  countBadge,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: dotColor,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.appState,
        widget.music,
        widget.sync,
        widget.updater,
      ]),
      builder: (context, _) {
        final theme = Theme.of(context);
        WindowChrome.syncFromTheme(theme);
        WindowChrome.syncMinimizeToTray(
          widget.appState.device.minimizeToTrayOnClose,
        );
        _syncAndroidSystemBars(theme);
        final size = MediaQuery.sizeOf(context);
        // Desktop & Tablet Landscape use left NavigationRail;
        // Phone & Tablet Portrait use bottom NavigationBar + top-right sync dot.
        final isWide = size.width >= 720 && size.width > size.height;
        final scheme = Theme.of(context).colorScheme;

        final mobileBadge =
            isWide ? null : _buildSyncStatusBadge(context, true);

        final pages = [
          NovelTab(
            appState: widget.appState,
            music: widget.music,
            sync: widget.sync,
            onOpenSettings: _openSettings,
            mobileStatusBadge: mobileBadge,
          ),
          ComicTab(
            appState: widget.appState,
            music: widget.music,
            sync: widget.sync,
            onOpenSettings: _openSettings,
            mobileStatusBadge: mobileBadge,
          ),
          MusicTab(
            appState: widget.appState,
            music: widget.music,
            sync: widget.sync,
            onOpenSettings: _openSettings,
            mobileStatusBadge: mobileBadge,
          ),
          SettingsTab(
            appState: widget.appState,
            sync: widget.sync,
            updater: widget.updater,
            mobileStatusBadge: mobileBadge,
          ),
        ];

        final content = Stack(
          children: [
            AnimatedSwitcher(
              duration: AioMotion.fast,
              switchInCurve: AioMotion.smooth,
              switchOutCurve: AioMotion.smooth,
              child: KeyedSubtree(
                key: ValueKey(_tabIndex),
                child: pages[_tabIndex],
              ),
            ),
            if (widget.music.currentTrack != null)
              Positioned(
                left: isWide ? 24 : 12,
                right: isWide ? 24 : 12,
                bottom: 14,
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: MiniPlayerBar(
                      appState: widget.appState,
                      music: widget.music,
                      compact: !isWide,
                    ),
                  ),
                ),
              ),
          ],
        );

        if (isWide) {
          return DesktopDropHost(
            appState: widget.appState,
            child: Scaffold(
              body: SafeArea(
                child: Row(
                children: [
                  Container(
                    width: 84,
                    decoration: BoxDecoration(
                      color: scheme.surface.withValues(alpha: 0.65),
                      border: Border(
                        right: BorderSide(
                          color: scheme.outlineVariant.withValues(alpha: 0.65),
                        ),
                      ),
                    ),
                    child: Column(
                      children: [
                        const SizedBox(height: 18),
                        Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: scheme.primary.withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          alignment: Alignment.center,
                          child: const AioBrandIcon(size: 26),
                        ),
                        const SizedBox(height: 18),
                        Expanded(
                          child: NavigationRail(
                            backgroundColor: Colors.transparent,
                            selectedIndex: _tabIndex,
                            onDestinationSelected: (i) =>
                                setState(() => _tabIndex = i),
                            labelType: NavigationRailLabelType.all,
                            destinations: const [
                              NavigationRailDestination(
                                icon: Icon(Icons.menu_book_outlined),
                                selectedIcon: Icon(Icons.menu_book_rounded),
                                label: Text('小说'),
                              ),
                              NavigationRailDestination(
                                icon: Icon(Icons.auto_stories_outlined),
                                selectedIcon: Icon(Icons.auto_stories_rounded),
                                label: Text('漫画'),
                              ),
                              NavigationRailDestination(
                                icon: Icon(Icons.music_note_outlined),
                                selectedIcon: Icon(Icons.music_note_rounded),
                                label: Text('音乐'),
                              ),
                              NavigationRailDestination(
                                icon: Icon(Icons.tune_outlined),
                                selectedIcon: Icon(Icons.tune_rounded),
                                label: Text('设置'),
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 18),
                          child: _buildSyncStatusBadge(context, true),
                        ),
                      ],
                    ),
                  ),
                  Expanded(child: content),
                ],
              ),
            ),
          ),
          );
        }

        return DesktopDropHost(
          appState: widget.appState,
          child: Scaffold(
          body: SafeArea(child: content),
          bottomNavigationBar: NavigationBar(
            height: 66,
            backgroundColor: scheme.surface,
            indicatorColor: scheme.primary.withValues(alpha: 0.14),
            selectedIndex: _tabIndex,
            onDestinationSelected: (i) => setState(() => _tabIndex = i),
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.menu_book_outlined),
                selectedIcon: Icon(Icons.menu_book_rounded),
                label: '小说',
              ),
              NavigationDestination(
                icon: Icon(Icons.auto_stories_outlined),
                selectedIcon: Icon(Icons.auto_stories_rounded),
                label: '漫画',
              ),
              NavigationDestination(
                icon: Icon(Icons.music_note_outlined),
                selectedIcon: Icon(Icons.music_note_rounded),
                label: '音乐',
              ),
              NavigationDestination(
                icon: Icon(Icons.tune_outlined),
                selectedIcon: Icon(Icons.tune_rounded),
                label: '设置',
              ),
            ],
          ),
        ),
        );
      },
    );
  }
}
