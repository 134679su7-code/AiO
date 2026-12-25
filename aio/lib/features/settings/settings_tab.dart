import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/aio_brand_icon.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/library_welcome_card.dart';
import 'package:aio/features/music/floating_lyrics_service.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/sync/sync_panel.dart';
import 'package:aio/features/update/update_banner.dart';
import 'package:aio/features/update/update_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

class SettingsTab extends StatefulWidget {
  final AioAppState appState;
  final MusicController? music;
  final SyncController sync;
  final UpdateController updater;
  final Widget? mobileStatusBadge;

  const SettingsTab({
    super.key,
    required this.appState,
    this.music,
    required this.sync,
    required this.updater,
    this.mobileStatusBadge,
  });

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  bool? _hasAndroidStoragePerm;
  bool _windowsAutoStart = false;
  List<TrashItemInfo> _trashItems = const [];

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid) {
      _checkAndroidPerm();
    } else if (Platform.isWindows) {
      _loadWindowsAutoStart();
    }
    _refreshTrash();
  }

  Future<void> _loadWindowsAutoStart() async {
    final enabled = await WindowChrome.getAutoStart();
    if (mounted) {
      setState(() => _windowsAutoStart = enabled);
    }
  }

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  Future<void> _refreshTrash() async {
    final root = widget.appState.resolvedLibraryRootPath;
    if (root.isEmpty) return;
    try {
      final list = await rust.listTrashItems(rootPath: root);
      if (mounted) setState(() => _trashItems = list);
    } catch (_) {}
  }

  Future<void> _openTrashSheet() async {
    await _refreshTrash();
    if (!mounted) return;
    final root = widget.appState.resolvedLibraryRootPath;
    if (root.isEmpty) return;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          Future<void> reload() async {
            final list = await rust.listTrashItems(rootPath: root);
            if (mounted) setState(() => _trashItems = list);
            if (ctx.mounted) setModalState(() {});
          }

          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.58,
            minChildSize: 0.35,
            maxChildSize: 0.9,
            builder: (_, scrollCtrl) => Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 14, 10),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '回收站',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (_trashItems.isNotEmpty)
                        TextButton(
                          style: TextButton.styleFrom(
                            foregroundColor: scheme.error,
                          ),
                          onPressed: () async {
                            final ok = await showDialog<bool>(
                              context: ctx,
                              builder: (dCtx) => AlertDialog(
                                title: const Text('清空回收站？'),
                                content: Text(
                                  '将永久删除 ${_trashItems.length} 项文件，无法恢复。',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(dCtx, false),
                                    child: const Text('取消'),
                                  ),
                                  FilledButton(
                                    style: FilledButton.styleFrom(
                                      backgroundColor: scheme.error,
                                      foregroundColor: scheme.onError,
                                    ),
                                    onPressed: () => Navigator.pop(dCtx, true),
                                    child: const Text('清空'),
                                  ),
                                ],
                              ),
                            );
                            if (ok == true) {
                              await rust.emptyTrash(rootPath: root);
                              await reload();
                            }
                          },
                          child: const Text('清空'),
                        ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: _trashItems.isEmpty
                      ? Center(
                          child: Text(
                            '回收站为空',
                            style: TextStyle(color: scheme.onSurfaceVariant),
                          ),
                        )
                      : ListView.separated(
                          controller: scrollCtrl,
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                          itemCount: _trashItems.length,
                          separatorBuilder: (_, _) => const Divider(height: 1),
                          itemBuilder: (_, i) {
                            final item = _trashItems[i];
                            return ListTile(
                              leading: Icon(
                                item.isDir
                                    ? Icons.folder_outlined
                                    : Icons.insert_drive_file_outlined,
                                color: scheme.onSurfaceVariant,
                              ),
                              title: Text(
                                item.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '${item.originalRelPath} · ${_fmtBytes(item.sizeBytes.toInt())}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12),
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    tooltip: '恢复',
                                    icon: Icon(
                                      Icons.restore_rounded,
                                      size: 20,
                                      color: scheme.primary,
                                    ),
                                    onPressed: () async {
                                      await rust.restoreTrashItem(
                                        rootPath: root,
                                        trashName: item.trashName,
                                      );
                                      await reload();
                                      await widget.appState.scanLibrary();
                                    },
                                  ),
                                  IconButton(
                                    tooltip: '彻底删除',
                                    icon: Icon(
                                      Icons.delete_forever_outlined,
                                      size: 20,
                                      color: scheme.error,
                                    ),
                                    onPressed: () async {
                                      await rust.deleteTrashItem(
                                        rootPath: root,
                                        trashName: item.trashName,
                                      );
                                      await reload();
                                    },
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _checkAndroidPerm() async {
    final granted = await Permission.manageExternalStorage.isGranted ||
        await Permission.storage.isGranted;
    if (mounted) {
      setState(() => _hasAndroidStoragePerm = granted);
    }
  }

  Future<void> _requestAndroidPerm() async {
    await Permission.notification.request();
    var status = await Permission.manageExternalStorage.request();
    if (!status.isGranted) {
      status = await Permission.storage.request();
    }
    await _checkAndroidPerm();
    if (mounted && !status.isGranted) {
      AioToast.show(
        context,
        '请在系统设置中授予「所有文件访问权限」',
        tone: AioToastTone.warning,
        duration: const Duration(milliseconds: 2600),
      );
      await openAppSettings();
    }
  }

  Future<void> _pickDirectory() async {
    final picked = await LibraryDirPicker.pick(context, widget.appState);
    if (picked != null && picked.isNotEmpty) {
      await widget.appState.setLibraryRoot(picked);
      await widget.sync.reloadIfRunning();
      if (mounted) {
        AioToast.show(
          context,
          '已切换目录：$picked',
          tone: AioToastTone.success,
        );
      }
    }
  }

  Future<void> _showManualPathDialog() async {
    final result = await LibraryDirPicker.showManualDialog(
      context,
      widget.appState,
    );
    if (result != null && result.isNotEmpty) {
      await widget.appState.setLibraryRoot(result, initializeDirs: true);
      await widget.sync.reloadIfRunning();
    }
  }

  Future<void> _editDeviceName() async {
    final ctrl = TextEditingController(text: widget.appState.device.deviceName);
    final val = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('设备名称'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '留空恢复自动命名（如 电脑 1 / 平板 1）',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (val != null) {
      await widget.sync.renameSelfDevice(val);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.appState;
    final scheme = Theme.of(context).colorScheme;
    final g = state.global;
    final d = state.device;
    final isPortable = d.libraryRootPath.startsWith('./') ||
        d.libraryRootPath.startsWith('.\\');

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 120),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 780),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const AioBrandIcon(size: 26),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '设置',
                        style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                    ),
                    if (widget.mobileStatusBadge != null)
                      widget.mobileStatusBadge!,
                  ],
                ),
                const SizedBox(height: 18),

                if (Platform.isAndroid && _hasAndroidStoragePerm != true) ...[
                  Card(
                    child: ListTile(
                      leading: Icon(Icons.folder_off_outlined, color: scheme.error),
                      title: const Text('文件访问权限'),
                      trailing: FilledButton.tonal(
                        onPressed: _requestAndroidPerm,
                        child: const Text('授权'),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                ],

                // 1. Top-pinned Version & Update card
                AppUpdateCard(updater: widget.updater),

                const SizedBox(height: 22),

                // 2. Cloud Sync, Paired Devices & Sync Policy
                const _SectionHeader(
                  title: '云同步与设备',
                  badge: 'E2EE',
                  badgeIcon: Icons.lock_outline_rounded,
                ),
                SyncPanel(appState: state, sync: widget.sync),
                const SizedBox(height: 10),
                Card(
                  child: Column(
                    children: [
                      _ResponsiveSegmentedTile(
                        icon: Icons.sync_alt_rounded,
                        title: '同步范围',
                        badge: '仅本机',
                        control: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            FilterChip(
                              label: const Text('图书'),
                              selected: d.syncNovels,
                              visualDensity: VisualDensity.compact,
                              onSelected: (v) async {
                                await state.updateDevice(
                                  d.copyWith(syncNovels: v),
                                );
                                await widget.sync.reloadIfRunning();
                              },
                            ),
                            FilterChip(
                              label: const Text('漫画'),
                              selected: d.syncComics,
                              visualDensity: VisualDensity.compact,
                              onSelected: (v) async {
                                await state.updateDevice(
                                  d.copyWith(syncComics: v),
                                );
                                await widget.sync.reloadIfRunning();
                              },
                            ),
                            FilterChip(
                              label: const Text('音乐'),
                              selected: d.syncMusic,
                              visualDensity: VisualDensity.compact,
                              onSelected: (v) async {
                                await state.updateDevice(
                                  d.copyWith(syncMusic: v),
                                );
                                await widget.sync.reloadIfRunning();
                              },
                            ),
                          ],
                        ),
                      ),
                      const Divider(),
                      SwitchListTile(
                        secondary: const Icon(Icons.delete_sweep_outlined),
                        title: Row(
                          children: [
                            const Flexible(child: Text('同步删除')),
                            const SizedBox(width: 8),
                            _MicroTag(
                              label: '多端同步',
                              color: scheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                        value: g.syncDeleteEnabled,
                        onChanged: (v) async {
                          await state.updateGlobal(
                            g.copyWith(syncDeleteEnabled: v),
                          );
                          await widget.sync.reloadIfRunning();
                        },
                      ),
                      if (Platform.isAndroid) ...[
                        const Divider(),
                        SwitchListTile(
                          secondary: const Icon(Icons.wifi_outlined),
                          title: Row(
                            children: [
                              const Flexible(child: Text('仅 Wi-Fi 同步大文件')),
                              const SizedBox(width: 8),
                              _MicroTag(
                                label: '>5MB',
                                color: scheme.onSurfaceVariant,
                              ),
                            ],
                          ),
                          value: d.wifiOnlyLargeSync,
                          onChanged: (v) async {
                            await state.updateDevice(
                              d.copyWith(wifiOnlyLargeSync: v),
                            );
                            await widget.sync.reloadIfRunning();
                          },
                        ),
                        const Divider(),
                        SwitchListTile(
                          secondary: const Icon(Icons.cloud_done_outlined),
                          title: const Text('后台常驻保活'),
                          subtitle: const Text(
                            '退后台时通过静默服务保持云端在线，随时接收同步与互传',
                          ),
                          value: d.androidBackgroundKeepAlive,
                          onChanged: (v) async {
                            await state.updateDevice(
                              d.copyWith(androidBackgroundKeepAlive: v),
                            );
                            widget.sync.syncKeepAliveState(force: true);
                          },
                        ),
                      ],
                    ],
                  ),
                ),

                const SizedBox(height: 22),

                // 3. Local Library & Storage / Trash
                _SectionHeader(
                  title: '媒体库与存储',
                  badge: isPortable ? '便携' : null,
                  badgeIcon: isPortable ? Icons.folder_special_outlined : null,
                ),
                Card(
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.folder_outlined, color: scheme.primary),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Tooltip(
                                    message: state.resolvedLibraryRootPath,
                                    child: Text(
                                      d.libraryRootPath.isEmpty
                                          ? '未设置目录'
                                          : (isPortable
                                              ? d.libraryRootPath
                                              : state.resolvedLibraryRootPath),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w500,
                                        fontSize: 14,
                                      ),
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: '手动输入路径',
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(
                                    Icons.edit_location_alt_outlined,
                                    size: 19,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                  onPressed: _showManualPathDialog,
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              state.library == null
                                  ? 'Music · Novels · Comics'
                                  : '${state.publicTracks.length} 音乐 · ${state.publicNovels.length} 图书 · ${state.publicComics.length} 漫画',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 14),
                            Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              children: [
                                FilledButton.icon(
                                  onPressed: _pickDirectory,
                                  icon: const Icon(Icons.folder_open, size: 18),
                                  label: const Text('更改目录'),
                                ),
                                if (Platform.isAndroid)
                                  FilledButton.tonalIcon(
                                    onPressed: () =>
                                        LibraryFileImporter.pickAndImport(
                                      context,
                                      state,
                                    ),
                                    icon: const Icon(
                                      Icons.file_upload_outlined,
                                      size: 18,
                                    ),
                                    label: const Text('导入文件'),
                                  ),
                                if (Platform.isWindows &&
                                    state.resolvedLibraryRootPath.isNotEmpty)
                                  FilledButton.tonalIcon(
                                    onPressed: () => state.openFolderInExplorer(
                                      state.resolvedLibraryRootPath,
                                    ),
                                    icon: const Icon(Icons.launch_rounded, size: 18),
                                    label: const Text('打开目录'),
                                  ),
                                OutlinedButton.icon(
                                  onPressed: d.libraryRootPath.isEmpty || state.isScanning
                                      ? null
                                      : () => state.scanLibrary(),
                                  icon: const Icon(Icons.refresh, size: 18),
                                  label: Text(state.isScanning ? '扫描中…' : '刷新'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const Divider(),
                      SwitchListTile(
                        secondary: const Icon(Icons.restore_from_trash_outlined),
                        title: Row(
                          children: [
                            const Flexible(child: Text('删除移入回收站')),
                            const SizedBox(width: 8),
                            _MicroTag(
                              label: '多端同步',
                              color: scheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                        value: g.useLocalTrash,
                        onChanged: (v) async {
                          await state.updateGlobal(
                            g.copyWith(useLocalTrash: v),
                          );
                          await widget.sync.reloadIfRunning();
                        },
                      ),
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.delete_outline_rounded),
                        title: const Text('本地回收站'),
                        subtitle: Text(
                          _trashItems.isEmpty
                              ? '空'
                              : '${_trashItems.length} 项 · ${_fmtBytes(_trashItems.fold<int>(0, (acc, e) => acc + e.sizeBytes.toInt()))}',
                        ),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: _openTrashSheet,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                VaultSettingsCard(appState: state, music: widget.music),

                const SizedBox(height: 22),

                // 4. Appearance & Reading Defaults
                const _SectionHeader(
                  title: '外观与阅读',
                  badge: '多端同步',
                  badgeIcon: Icons.cloud_done_outlined,
                ),
                Card(
                  child: Column(
                    children: [
                      _ResponsiveSegmentedTile(
                        icon: Icons.palette_outlined,
                        title: '主题',
                        control: SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'system', label: Text('自动')),
                            ButtonSegment(value: 'light', label: Text('暖白')),
                            ButtonSegment(value: 'dark', label: Text('深墨')),
                          ],
                          selected: {g.themeMode},
                          onSelectionChanged: (s) => state.updateGlobal(
                            g.copyWith(themeMode: s.first),
                          ),
                        ),
                      ),
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.font_download_outlined),
                        title: Row(
                          children: [
                            const Text('字体'),
                            const SizedBox(width: 8),
                            _MicroTag(
                              label: '仅本机',
                              color: scheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                        subtitle: Text(
                          d.customFontFamily.isEmpty
                              ? '默认'
                              : d.customFontFamily,
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (state.availableCustomFonts.isNotEmpty)
                              DropdownButton<String>(
                                value: state.availableCustomFonts
                                        .contains(d.customFontFamily)
                                    ? d.customFontFamily
                                    : '',
                                underline: const SizedBox.shrink(),
                                items: [
                                  const DropdownMenuItem(
                                    value: '',
                                    child: Text('默认'),
                                  ),
                                  for (final f in state.availableCustomFonts)
                                    DropdownMenuItem(value: f, child: Text(f)),
                                ],
                                onChanged: (v) => state.updateDevice(
                                  d.copyWith(customFontFamily: v ?? ''),
                                ),
                              ),
                            if (Platform.isWindows &&
                                state.customFontsDirPath.isNotEmpty)
                              TextButton(
                                onPressed: () => state.openFolderInExplorer(
                                  state.customFontsDirPath,
                                ),
                                child: const Text('字体目录'),
                              ),
                            IconButton(
                              tooltip: '刷新',
                              icon: const Icon(Icons.refresh_rounded, size: 18),
                              onPressed: () => state.reloadCustomFonts(),
                            ),
                          ],
                        ),
                      ),
                      const Divider(),
                      _ResponsiveSegmentedTile(
                        icon: Icons.view_day_outlined,
                        title: '漫画模式',
                        control: SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'webtoon', label: Text('条漫')),
                            ButtonSegment(value: 'single', label: Text('单页')),
                            ButtonSegment(value: 'double', label: Text('双页')),
                          ],
                          selected: {g.comicDefaultMode},
                          onSelectionChanged: (s) => state.updateGlobal(
                            g.copyWith(comicDefaultMode: s.first),
                          ),
                        ),
                      ),
                      const Divider(),
                      SwitchListTile(
                        secondary: const Icon(Icons.equalizer_rounded),
                        title: const Text('音乐动态波形'),
                        value: g.musicSpectrumEnabled,
                        onChanged: (v) => state.updateGlobal(
                          g.copyWith(musicSpectrumEnabled: v),
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 22),

                // 5. Local Device & OS Preferences
                const _SectionHeader(
                  title: '本机与系统',
                  badge: '仅本机',
                  badgeIcon: Icons.devices_outlined,
                ),
                Card(
                  child: Column(
                    children: [
                      _ResponsiveSegmentedTile(
                        icon: Icons.home_outlined,
                        title: '启动默认页',
                        control: SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'last', label: Text('上次')),
                            ButtonSegment(value: 'novel', label: Text('图书')),
                            ButtonSegment(value: 'comic', label: Text('漫画')),
                            ButtonSegment(value: 'music', label: Text('音乐')),
                          ],
                          selected: {d.startupTab},
                          onSelectionChanged: (s) => state.updateDevice(
                            d.copyWith(startupTab: s.first),
                          ),
                        ),
                      ),
                      const Divider(),
                      SwitchListTile(
                        secondary: const Icon(Icons.light_mode_outlined),
                        title: const Text('阅读时保持屏幕常亮'),
                        value: d.keepScreenAwakeInReader,
                        onChanged: (v) => state.updateDevice(
                          d.copyWith(keepScreenAwakeInReader: v),
                        ),
                      ),
                      const Divider(),
                      SwitchListTile(
                        secondary: const Icon(
                          Icons.picture_in_picture_alt_outlined,
                        ),
                        title: Text(FloatingLyricsService.featureLabel),
                        value: d.floatingLyricsEnabled,
                        onChanged: (v) =>
                            FloatingLyricsService.instance.toggleEnabled(
                          context,
                          v,
                        ),
                      ),
                      if (d.floatingLyricsEnabled) ...[
                        const Divider(),
                        SwitchListTile(
                          secondary: Icon(
                            d.floatingLyricsLocked
                                ? Icons.lock_rounded
                                : Icons.lock_open_rounded,
                          ),
                          title: Text('${FloatingLyricsService.featureLabel}锁定穿透'),
                          value: d.floatingLyricsLocked,
                          onChanged: (v) =>
                              FloatingLyricsService.instance.setLocked(v),
                        ),
                        const Divider(),
                        _ResponsiveSegmentedTile(
                          icon: Icons.view_stream_outlined,
                          title: '${FloatingLyricsService.featureLabel}行数',
                          control: SegmentedButton<bool>(
                            segments: const [
                              ButtonSegment(value: false, label: Text('单行')),
                              ButtonSegment(value: true, label: Text('双行')),
                            ],
                            selected: {d.floatingLyricsDualLine},
                            onSelectionChanged: (s) => FloatingLyricsService
                                .instance
                                .setDualLine(s.first),
                          ),
                        ),
                        const Divider(),
                        _ResponsiveSegmentedTile(
                          icon: Icons.format_size_rounded,
                          title: '${FloatingLyricsService.featureLabel}字号',
                          control: SegmentedButton<int>(
                            segments: const [
                              ButtonSegment(value: 0, label: Text('小')),
                              ButtonSegment(value: 1, label: Text('中')),
                              ButtonSegment(value: 2, label: Text('大')),
                            ],
                            selected: {d.floatingLyricsSize.clamp(0, 2)},
                            onSelectionChanged: (s) => FloatingLyricsService
                                .instance
                                .setSizeLevel(s.first),
                          ),
                        ),
                      ],
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.badge_outlined),
                        title: const Text('设备名称'),
                        subtitle: Text(d.deviceName),
                        trailing: TextButton(
                          onPressed: _editDeviceName,
                          child: const Text('修改'),
                        ),
                      ),
                      if (Platform.isWindows) ...[
                        const Divider(),
                        SwitchListTile(
                          secondary: const Icon(Icons.south_east_rounded),
                          title: const Text('关闭时最小化到托盘'),
                          value: d.minimizeToTrayOnClose,
                          onChanged: (v) async {
                            await state.updateDevice(
                              d.copyWith(minimizeToTrayOnClose: v),
                            );
                            await WindowChrome.syncMinimizeToTray(v);
                          },
                        ),
                        const Divider(),
                        SwitchListTile(
                          secondary: const Icon(Icons.power_settings_new_rounded),
                          title: const Text('开机静默启动到托盘'),
                          value: _windowsAutoStart,
                          onChanged: (v) async {
                            final ok = await WindowChrome.setAutoStart(v);
                            if (mounted) {
                              setState(() => _windowsAutoStart = ok ? v : _windowsAutoStart);
                            }
                          },
                        ),
                        const Divider(),
                        _ResponsiveSegmentedTile(
                          icon: Icons.file_download_outlined,
                          title: '拖入方式',
                          control: SegmentedButton<String>(
                            segments: const [
                              ButtonSegment(value: 'ask', label: Text('询问')),
                              ButtonSegment(value: 'copy', label: Text('复制')),
                              ButtonSegment(value: 'move', label: Text('移动')),
                            ],
                            selected: {d.desktopDropBehavior},
                            onSelectionChanged: (s) => state.updateDevice(
                              d.copyWith(desktopDropBehavior: s.first),
                            ),
                          ),
                        ),
                      ],
                      if (Platform.isAndroid) ...[
                        const Divider(),
                        SwitchListTile(
                          secondary: const Icon(Icons.volume_up_outlined),
                          title: const Text('音量键翻页'),
                          value: d.novelVolumeKeyTurn,
                          onChanged: (v) => state.updateDevice(
                            d.copyWith(novelVolumeKeyTurn: v),
                          ),
                        ),
                        if (d.novelVolumeKeyTurn) ...[
                          const Divider(),
                          SwitchListTile(
                            secondary: const Icon(Icons.headphones_outlined),
                            title: const Text('听歌时音量键优先调音量'),
                            value: d.musicYieldsVolumeKeys,
                            onChanged: (v) => state.updateDevice(
                              d.copyWith(musicYieldsVolumeKeys: v),
                            ),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _MicroTag extends StatelessWidget {
  final String label;
  final Color color;
  final IconData? icon;

  const _MicroTag({
    required this.label,
    required this.color,
    this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: color),
            const SizedBox(width: 3),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _ResponsiveSegmentedTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? badge;
  final Widget control;

  const _ResponsiveSegmentedTile({
    required this.icon,
    required this.title,
    this.badge,
    required this.control,
  });

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final scheme = Theme.of(context).colorScheme;
    final titleWidget = badge == null
        ? Text(title)
        : Row(
            children: [
              Flexible(child: Text(title)),
              const SizedBox(width: 8),
              _MicroTag(label: badge!, color: scheme.onSurfaceVariant),
            ],
          );

    if (width >= 560) {
      return ListTile(
        leading: Icon(icon),
        title: titleWidget,
        trailing: control,
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: scheme.onSurfaceVariant),
              const SizedBox(width: 14),
              Expanded(
                child: DefaultTextStyle(
                  style: Theme.of(context).textTheme.bodyLarge!,
                  child: titleWidget,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(width: double.infinity, child: control),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;
  final String? badge;
  final IconData? badgeIcon;

  const _SectionHeader({
    required this.title,
    this.badge,
    this.badgeIcon,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Row(
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
              letterSpacing: 0.2,
            ),
          ),
          if (badge != null) ...[
            const SizedBox(width: 8),
            _MicroTag(
              label: badge!,
              icon: badgeIcon,
              color: scheme.onSurfaceVariant,
            ),
          ],
        ],
      ),
    );
  }
}
