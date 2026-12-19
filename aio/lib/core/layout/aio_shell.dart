import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/aio_brand_icon.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/desktop_drop_overlay.dart';
import 'package:aio/core/widgets/stable_safe_area.dart';
import 'package:aio/features/comic/comic_tab.dart';
import 'package:aio/features/music/full_player_page.dart';
import 'package:aio/features/music/mini_player_bar.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/music_tab.dart';
import 'package:aio/features/novel/novel_tab.dart';
import 'package:aio/features/settings/settings_tab.dart';
import 'package:aio/features/sync/quick_drop_picker_sheet.dart';
import 'package:aio/features/sync/quick_drop_platform.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/sync/sync_queue_sheet.dart';
import 'package:aio/features/sync/sync_ring_button.dart';
import 'package:aio/features/tools/tools_tab.dart';
import 'package:aio/features/update/update_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';
import 'package:aio/src/rust/api/models.dart';
import 'package:aio/src/rust/api/sync.dart';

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

class _AioShellState extends State<AioShell>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  static const _androidNetChannel =
      MethodChannel('com.aio.media.aio/device_network');
  int _tabIndex = 0;
  final Set<int> _mountedTabs = {};
  final ToolsTabController _toolsController = ToolsTabController();
  late final AnimationController _tabFadeCtrl;
  late final CurvedAnimation _tabFadeAnim;
  DateTime? _lastForegroundScanAt;
  DateTime? _lastBackPressedAt;
  bool _sharePickerOpen = false;

  int get _toolsTabIndex => 3;
  int get _settingsTabIndex => 4;
  int get _tabCount => 5;

  @override
  void initState() {
    super.initState();
    _tabIndex = _resolveInitialTab();
    _mountedTabs.add(_tabIndex);
    _tabFadeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 145),
      value: 1.0,
    );
    _tabFadeAnim = CurvedAnimation(
      parent: _tabFadeCtrl,
      curve: Curves.easeOutCubic,
    );
    WidgetsBinding.instance.addObserver(this);
    widget.music.onPlaybackError = (msg) {
      if (mounted) {
        AioToast.show(context, msg, tone: AioToastTone.error);
      }
    };
    widget.sync.onIncomingDropReceived = _handleIncomingDropReceived;
    widget.sync.onVaultIncomingReceived = _handleVaultIncomingReceived;
    widget.updater.onUpdateReadyToInstall = _handleUpdateReadyToInstall;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        QuickDropPlatform.init(_handleExternalShare);
      }
    });
    if (Platform.isWindows) {
      HardwareKeyboard.instance.addHandler(_handleDesktopMediaKeys);
    }
  }

  int _resolveInitialTab() {
    final d = widget.appState.device;
    switch (d.startupTab) {
      case 'novel':
        return 0;
      case 'comic':
        return 1;
      case 'music':
        return 2;
      default:
        return d.lastTabIndex.clamp(0, 2);
    }
  }

  void _selectTab(int i) {
    if (_tabIndex == i) return;
    setState(() {
      _tabIndex = i;
      _mountedTabs.add(i);
    });
    _tabFadeCtrl.forward(from: 0.0);
    if (i >= 0 && i <= 2 && widget.appState.device.lastTabIndex != i) {
      widget.appState.updateDevice(
        widget.appState.device.copyWith(lastTabIndex: i),
      );
    }
  }

  @override
  void dispose() {
    _toolsController.dispose();
    _tabFadeAnim.dispose();
    _tabFadeCtrl.dispose();
    WidgetsBinding.instance.removeObserver(this);
    widget.music.onPlaybackError = null;
    widget.sync.onIncomingDropReceived = null;
    widget.sync.onVaultIncomingReceived = null;
    widget.updater.onUpdateReadyToInstall = null;
    QuickDropPlatform.dispose();
    if (Platform.isWindows) {
      HardwareKeyboard.instance.removeHandler(_handleDesktopMediaKeys);
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.appState.retryPendingVaultSessionRestore();
      if (Platform.isWindows) {
        final now = DateTime.now();
        if (_lastForegroundScanAt == null ||
            now.difference(_lastForegroundScanAt!) >= const Duration(seconds: 3)) {
          _lastForegroundScanAt = now;
          widget.appState.scanLibrary(silent: true);
        }
      }
    }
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
    final activeTrack = widget.music.currentTrack;
    if (activeTrack == null) return false;

    final key = event.logicalKey;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    final isTopRoute = ModalRoute.of(context)?.isCurrent == true;
    final showOverlayHint = !isTopRoute && !FullPlayerPage.isOpen;

    void flashHint(String msg, {IconData? icon}) {
      if (!showOverlayHint || !mounted) return;
      AioToast.show(
        context,
        msg,
        icon: icon,
        duration: const Duration(milliseconds: 1400),
      );
    }

    if (key == LogicalKeyboardKey.mediaPlayPause ||
        (ctrl && key == LogicalKeyboardKey.space)) {
      final willPlay = !widget.music.isPlaying;
      widget.music.togglePlayPause();
      flashHint(
        '${willPlay ? '继续播放' : '已暂停'} · ${activeTrack.title}',
        icon: willPlay ? Icons.play_arrow_rounded : Icons.pause_rounded,
      );
      return true;
    } else if (key == LogicalKeyboardKey.mediaTrackNext ||
        (ctrl && key == LogicalKeyboardKey.arrowRight)) {
      widget.music.next().then((_) {
        final nextTrack = widget.music.currentTrack;
        if (nextTrack != null) {
          flashHint(
            '下一首 · ${nextTrack.title}',
            icon: Icons.skip_next_rounded,
          );
        }
      });
      return true;
    } else if (key == LogicalKeyboardKey.mediaTrackPrevious ||
        (ctrl && key == LogicalKeyboardKey.arrowLeft)) {
      final prevId = activeTrack.id;
      widget.music.previous().then((_) {
        final nextTrack = widget.music.currentTrack;
        if (nextTrack != null) {
          final prefix = nextTrack.id == prevId ? '重新播放' : '上一首';
          flashHint(
            '$prefix · ${nextTrack.title}',
            icon: Icons.skip_previous_rounded,
          );
        }
      });
      return true;
    } else if (key == LogicalKeyboardKey.space && isTopRoute) {
      widget.music.togglePlayPause();
      return true;
    } else if (ctrl && key == LogicalKeyboardKey.arrowUp) {
      final nextVol = (widget.music.volume + 0.05).clamp(0.0, 1.0);
      widget.music.setVolume(nextVol);
      flashHint(
        '音乐音量 ${(nextVol * 100).round()}%',
        icon: Icons.volume_up_rounded,
      );
      return true;
    } else if (ctrl && key == LogicalKeyboardKey.arrowDown) {
      final nextVol = (widget.music.volume - 0.05).clamp(0.0, 1.0);
      widget.music.setVolume(nextVol);
      flashHint(
        '音乐音量 ${(nextVol * 100).round()}%',
        icon: nextVol <= 0.001
            ? Icons.volume_off_rounded
            : Icons.volume_down_rounded,
      );
      return true;
    }
    return false;
  }

  Future<void> _handleAndroidBackPress() async {
    if (_tabIndex == _toolsTabIndex &&
        _toolsController.activeTool != ActiveDesktopTool.none) {
      _toolsController.backToHub();
      return;
    }
    if (_tabIndex != 0) {
      _selectTab(0);
      return;
    }
    final now = DateTime.now();
    if (_lastBackPressedAt != null &&
        now.difference(_lastBackPressedAt!) < const Duration(seconds: 2)) {
      _lastBackPressedAt = null;
      if (widget.music.isPlaying) {
        try {
          await _androidNetChannel.invokeMethod<bool>('moveToBackground');
          return;
        } catch (_) {}
      }
      await SystemNavigator.pop();
      return;
    }
    _lastBackPressedAt = now;
    if (mounted) {
      AioToast.show(
        context,
        widget.music.isPlaying ? '再按一次退至后台播放' : '再按一次退出 AiO',
        duration: const Duration(milliseconds: 1800),
      );
    }
  }

  void _openSettings() => _selectTab(_settingsTabIndex);

  void _openNovelInOrganizer(NovelItem novel) {
    _toolsController.openEpubTool(
      sourcePath: novel.absPath,
      fromLibraryNovel: novel,
    );
    _selectTab(_toolsTabIndex);
  }

  void _openComicInOrganizer(ComicSeries series) {
    _toolsController.openComicTool(fromLibrarySeries: series);
    _selectTab(_toolsTabIndex);
  }

  void _openSyncQueue({int initialTab = 0}) {
    SyncQueueSheet.show(
      context,
      appState: widget.appState,
      sync: widget.sync,
      updater: widget.updater,
      onOpenSettings: _openSettings,
      initialTab: initialTab,
    );
  }

  void _handleIncomingDropReceived(DropTransferItem item) {
    if (!mounted) return;
    final String msg;
    final IconData icon;
    switch (item.kind) {
      case 'text':
        msg = '收到来自 ${item.fromDeviceName} 的文字';
        icon = Icons.notes_rounded;
      case 'image':
        msg = '收到来自 ${item.fromDeviceName} 的图片';
        icon = Icons.image_outlined;
      default:
        msg = '收到来自 ${item.fromDeviceName} 的文件：${item.title}';
        icon = Icons.insert_drive_file_outlined;
    }
    final localPath = item.localPath?.trim();
    final revealDirectlyOnWindows = Platform.isWindows &&
        item.kind != 'text' &&
        localPath != null &&
        localPath.isNotEmpty;
    AioToast.show(
      context,
      msg,
      tone: AioToastTone.success,
      icon: icon,
      actionLabel: '查看',
      duration: const Duration(milliseconds: 3600),
      onTap: () async {
        if (!mounted) return;
        if (revealDirectlyOnWindows) {
          final exists = widget.sync.verifyDropFileExistsOrMarkDeleted(item);
          if (exists) {
            try {
              await QuickDropPlatform.revealInFolder(localPath);
              return;
            } catch (_) {}
          } else {
            AioToast.show(
              context,
              '原文件已删除，已更新记录状态',
              tone: AioToastTone.warning,
            );
            return;
          }
        }
        if (mounted) _openSyncQueue(initialTab: 0);
      },
    );
  }

  void _handleVaultIncomingReceived() {
    if (!mounted || !widget.appState.isVaultUnlocked) return;
    AioToast.show(
      context,
      '隐私空间已静默收到新作品',
      tone: AioToastTone.success,
      icon: Icons.lock_open_rounded,
      duration: const Duration(milliseconds: 2200),
    );
  }

  void _handleExternalShare(QuickDropIncomingShare share) {
    if (!mounted || share.isEmpty) return;
    if (_sharePickerOpen && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
    _sharePickerOpen = true;
    QuickDropPickerSheet.show(
      context,
      sync: widget.sync,
      onOpenSettings: _openSettings,
      onOpenDropCenter: () {
        if (mounted) _openSyncQueue(initialTab: 0);
      },
      text: share.text,
      filePaths: share.files,
    ).whenComplete(() {
      _sharePickerOpen = false;
    });
  }

  void _handleUpdateReadyToInstall(AvailableUpdateInfo info) {
    if (!mounted) return;
    AioToast.show(
      context,
      '新版本 ${info.displayVersion} 已自动下载就绪',
      tone: AioToastTone.success,
      icon: Icons.download_done_rounded,
      actionLabel: Platform.isWindows ? '重启更新' : '立即安装',
      duration: const Duration(seconds: 6),
      onTap: () {
        if (mounted) widget.updater.downloadAndInstall();
      },
    );
  }

  Widget _buildSettingsNavIcon({required bool selected}) {
    final baseIcon = Icon(selected ? Icons.tune_rounded : Icons.tune_outlined);
    return ListenableBuilder(
      listenable: widget.updater,
      builder: (_, _) {
        if (!widget.updater.hasUpdate) return baseIcon;
        final dotColor = widget.updater.isReadyToInstall
            ? const Color(0xFF34C759)
            : const Color(0xFF0A84FF);
        return Stack(
          clipBehavior: Clip.none,
          children: [
            baseIcon,
            Positioned(
              right: -3,
              top: -2,
              child: Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildSyncStatusBadge(BuildContext context, {required bool compact}) {
    return SyncRingButton(
      appState: widget.appState,
      sync: widget.sync,
      onTap: _openSyncQueue,
      size: compact ? 36 : 42,
    );
  }

  Widget _buildTabPage(int idx, Widget? mobileBadge) {
    if (idx == 0) {
      return NovelTab(
        appState: widget.appState,
        music: widget.music,
        sync: widget.sync,
        onOpenSettings: _openSettings,
        mobileStatusBadge: mobileBadge,
        onConvertTxtToEpub: _openNovelInOrganizer,
      );
    }
    if (idx == 1) {
      return ComicTab(
        appState: widget.appState,
        music: widget.music,
        sync: widget.sync,
        onOpenSettings: _openSettings,
        mobileStatusBadge: mobileBadge,
        onEditComicInOrganizer: _openComicInOrganizer,
      );
    }
    if (idx == 2) {
      return MusicTab(
        appState: widget.appState,
        music: widget.music,
        sync: widget.sync,
        onOpenSettings: _openSettings,
        mobileStatusBadge: mobileBadge,
      );
    }
    if (idx == _toolsTabIndex) {
      return ToolsTab(
        appState: widget.appState,
        controller: _toolsController,
        onOpenNovelTab: () => _selectTab(0),
        onOpenComicTab: () => _selectTab(1),
        mobileStatusBadge: mobileBadge,
      );
    }
    return SettingsTab(
      appState: widget.appState,
      music: widget.music,
      sync: widget.sync,
      updater: widget.updater,
      mobileStatusBadge: mobileBadge,
    );
  }

  @override
  Widget build(BuildContext context) {
    // Strictly decoupled from 5-10Hz music position & 320ms sync ticks!
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, _) {
        final theme = Theme.of(context);
        WindowChrome.setBaseFromTheme(theme);
        WindowChrome.syncMinimizeToTray(
          widget.appState.device.minimizeToTrayOnClose,
        );
        final isDark = theme.brightness == Brightness.dark;
        final overlayStyle = WindowChrome.androidOverlayStyle(isDark: isDark);
        final size = MediaQuery.sizeOf(context);
        // Desktop & Tablet Landscape use left NavigationRail;
        // Phone & Tablet Portrait use bottom NavigationBar + top-right sync dot.
        final isWide = size.width >= 720 && size.width > size.height;
        final scheme = Theme.of(context).colorScheme;

        final mobileBadge =
            isWide ? null : _buildSyncStatusBadge(context, compact: true);

        final content = Stack(
          children: [
            // Lazy-mounted keep-alive tabs with crisp zero-overlap fade-in:
            // preserves scroll positions, eliminates remount jank on tab switch,
            // and never double-exposes outgoing & incoming tabs.
            for (var i = 0; i < _tabCount; i++)
              if (_mountedTabs.contains(i))
                Offstage(
                  key: ValueKey('aio_tab_$i'),
                  offstage: _tabIndex != i,
                  child: TickerMode(
                    enabled: _tabIndex == i,
                    child: RepaintBoundary(
                      child: FadeTransition(
                        opacity: _tabIndex == i
                            ? _tabFadeAnim
                            : kAlwaysCompleteAnimation,
                        child: _buildTabPage(i, mobileBadge),
                      ),
                    ),
                  ),
                ),
            Positioned(
              left: isWide ? 24 : 12,
              right: isWide ? 24 : 12,
              bottom: 14,
              child: ListenableBuilder(
                listenable: widget.music.metaRevision,
                builder: (_, _) {
                  if (widget.music.currentTrack == null) {
                    return const SizedBox.shrink();
                  }
                  return Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: MiniPlayerBar(
                        appState: widget.appState,
                        music: widget.music,
                        compact: !isWide,
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        );

        final mainContent = Column(
          children: [
            if (widget.appState.isVaultUnlocked)
              VaultBanner(
                appState: widget.appState,
                music: widget.music,
              ),
            Expanded(child: content),
          ],
        );

        final onToolsTab = Platform.isWindows && _tabIndex == _toolsTabIndex;
        final dropInterceptor =
            onToolsTab ? _toolsController.routeDroppedPaths : null;
        final dropTitle = onToolsTab ? '松手载入媒体整理工具' : null;
        final dropSubtitle = onToolsTab
            ? '自动识别 .txt / .md / .epub（小说整理编辑）或漫画文件夹 / .zip / .7z（无损打包 CBZ）'
            : null;

        if (isWide) {
          final wideScaffold = StableSystemInsetsScope(
            child: DesktopDropHost(
              appState: widget.appState,
              sync: widget.sync,
              onOpenSettings: _openSettings,
              onOpenDropCenter: () => _openSyncQueue(initialTab: 0),
              onInterceptDrop: dropInterceptor,
              customDropTitle: dropTitle,
              customDropSubtitle: dropSubtitle,
              child: Scaffold(
              body: Row(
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
                    child: SafeArea(
                      right: false,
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
                            onDestinationSelected: _selectTab,
                            labelType: NavigationRailLabelType.all,
                            destinations: [
                              const NavigationRailDestination(
                                icon: Icon(Icons.menu_book_outlined),
                                selectedIcon: Icon(Icons.menu_book_rounded),
                                label: Text('图书'),
                              ),
                              const NavigationRailDestination(
                                icon: Icon(Icons.auto_stories_outlined),
                                selectedIcon: Icon(Icons.auto_stories_rounded),
                                label: Text('漫画'),
                              ),
                              const NavigationRailDestination(
                                icon: Icon(Icons.music_note_outlined),
                                selectedIcon: Icon(Icons.music_note_rounded),
                                label: Text('音乐'),
                              ),
                              const NavigationRailDestination(
                                icon: Icon(Icons.handyman_outlined),
                                selectedIcon: Icon(Icons.handyman_rounded),
                                label: Text('工具'),
                              ),
                              NavigationRailDestination(
                                icon: _buildSettingsNavIcon(selected: false),
                                selectedIcon:
                                    _buildSettingsNavIcon(selected: true),
                                label: const Text('设置'),
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 18),
                          child: _buildSyncStatusBadge(context, compact: false),
                        ),
                      ],
                    ),
                    ),
                  ),
                  Expanded(child: SafeArea(left: false, child: mainContent)),
                ],
              ),
          ),
          ),
          );
          if (Platform.isAndroid) {
            return AnnotatedRegion<SystemUiOverlayStyle>(
              value: overlayStyle,
              child: PopScope(
                canPop: false,
                onPopInvokedWithResult: (didPop, _) {
                  if (!didPop) {
                    _handleAndroidBackPress();
                  }
                },
                child: wideScaffold,
              ),
            );
          }
          return wideScaffold;
        }

        final mobileScaffold = StableSystemInsetsScope(
          child: DesktopDropHost(
            appState: widget.appState,
            sync: widget.sync,
            onOpenSettings: _openSettings,
            onOpenDropCenter: () => _openSyncQueue(initialTab: 0),
            onInterceptDrop: dropInterceptor,
            customDropTitle: dropTitle,
            customDropSubtitle: dropSubtitle,
            child: Scaffold(
            body: SafeArea(child: mainContent),
            bottomNavigationBar: NavigationBar(
              height: 66,
              backgroundColor: scheme.surface,
              indicatorColor: scheme.primary.withValues(alpha: 0.14),
              selectedIndex: _tabIndex,
              onDestinationSelected: _selectTab,
              destinations: [
                const NavigationDestination(
                  icon: Icon(Icons.menu_book_outlined),
                  selectedIcon: Icon(Icons.menu_book_rounded),
                  label: '图书',
                ),
                const NavigationDestination(
                  icon: Icon(Icons.auto_stories_outlined),
                  selectedIcon: Icon(Icons.auto_stories_rounded),
                  label: '漫画',
                ),
                const NavigationDestination(
                  icon: Icon(Icons.music_note_outlined),
                  selectedIcon: Icon(Icons.music_note_rounded),
                  label: '音乐',
                ),
                const NavigationDestination(
                  icon: Icon(Icons.handyman_outlined),
                  selectedIcon: Icon(Icons.handyman_rounded),
                  label: '工具',
                ),
                NavigationDestination(
                  icon: _buildSettingsNavIcon(selected: false),
                  selectedIcon: _buildSettingsNavIcon(selected: true),
                  label: '设置',
                ),
              ],
            ),
          ),
        ),
        );

        if (Platform.isAndroid) {
          return AnnotatedRegion<SystemUiOverlayStyle>(
            value: overlayStyle,
            child: PopScope(
              canPop: false,
              onPopInvokedWithResult: (didPop, _) {
                if (!didPop) {
                  _handleAndroidBackPress();
                }
              },
              child: mobileScaffold,
            ),
          );
        }
        return mobileScaffold;
      },
    );
  }
}
