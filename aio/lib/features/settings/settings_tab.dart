import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_brand_icon.dart';
import 'package:aio/core/widgets/library_welcome_card.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/sync/sync_panel.dart';
import 'package:aio/features/update/update_banner.dart';
import 'package:aio/features/update/update_controller.dart';

class SettingsTab extends StatefulWidget {
  final AioAppState appState;
  final SyncController sync;
  final UpdateController updater;
  final Widget? mobileStatusBadge;

  const SettingsTab({
    super.key,
    required this.appState,
    required this.sync,
    required this.updater,
    this.mobileStatusBadge,
  });

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  bool? _hasAndroidStoragePerm;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid) {
      _checkAndroidPerm();
    }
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
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请在系统设置中授予 AiO「所有文件访问权限」以直读本地目录')),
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
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已切换到本地目录：$picked')),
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
        title: const Text('修改本机设备名'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (val != null && val.isNotEmpty) {
      await widget.appState.updateDevice(
        widget.appState.device.copyWith(deviceName: val),
      );
      await widget.sync.reloadIfRunning();
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.appState;
    final scheme = Theme.of(context).colorScheme;
    final g = state.global;
    final d = state.device;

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

                if (Platform.isAndroid) ...[
                  _SectionHeader(title: '安卓本地权限'),
                  Card(
                    child: ListTile(
                      leading: Icon(
                        _hasAndroidStoragePerm == true
                            ? Icons.verified_user_outlined
                            : Icons.folder_off_outlined,
                        color: _hasAndroidStoragePerm == true
                            ? Colors.green
                            : scheme.error,
                      ),
                      title: const Text('所有文件访问权限'),
                      subtitle: Text(
                        _hasAndroidStoragePerm == true
                            ? '已授权，可直接高速读取本地目录'
                            : '未授权，点击授予以直读本地存储目录',
                      ),
                      trailing: FilledButton.tonal(
                        onPressed: _requestAndroidPerm,
                        child: Text(_hasAndroidStoragePerm == true ? '已就绪' : '去授权'),
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                ],

                _SectionHeader(title: '本地媒体库目录（纯原目录直读）'),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.folder_outlined, color: scheme.primary),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                d.libraryRootPath.isEmpty
                                    ? '尚未指定本地目录'
                                    : (d.libraryRootPath.startsWith('./')
                                        ? '${d.libraryRootPath}（便携目录：${state.resolvedLibraryRootPath}）'
                                        : state.resolvedLibraryRootPath),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w500,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          state.library == null
                              ? '标准结构：Music/ · Novels/ · Comics/（也兼容平铺目录）'
                              : '已索引：${state.tracks.length} 首音乐 · ${state.novels.length} 本小说 · ${state.comics.length} 部漫画',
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
                              onPressed: _showManualPathDialog,
                              icon: const Icon(Icons.edit_location_alt_outlined, size: 18),
                              label: const Text('手动输入'),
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
                ),

                const SizedBox(height: 24),

                _SectionHeader(title: '私有云与多端同步（手动开启 · 端到端加密）'),
                SyncPanel(appState: state, sync: widget.sync),
                const SizedBox(height: 12),
                AppUpdateCard(updater: widget.updater),

                const SizedBox(height: 24),

                _SectionHeader(title: '全局外观与阅读默认（全端同步设置）'),
                Card(
                  child: Column(
                    children: [
                      _ResponsiveSegmentedTile(
                        icon: Icons.palette_outlined,
                        title: '应用主题',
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
                      _ResponsiveSegmentedTile(
                        icon: Icons.view_day_outlined,
                        title: '漫画默认阅读模式',
                        subtitle: '单部漫画可在阅读器内单独覆盖',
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
                        secondary: const Icon(Icons.delete_sweep_outlined),
                        title: const Text('删除操作全端同步'),
                        subtitle: const Text('通过删除墓碑机制同步至其他在线设备'),
                        value: g.syncDeleteEnabled,
                        onChanged: (v) async {
                          await state.updateGlobal(
                            g.copyWith(syncDeleteEnabled: v),
                          );
                          await widget.sync.reloadIfRunning();
                        },
                      ),
                      const Divider(),
                      SwitchListTile(
                        secondary: const Icon(Icons.restore_from_trash_outlined),
                        title: const Text('删除前移入本地 .trash 缓冲'),
                        subtitle: const Text('防误删安全网，关闭则直接移除文件'),
                        value: g.useLocalTrash,
                        onChanged: (v) async {
                          await state.updateGlobal(
                            g.copyWith(useLocalTrash: v),
                          );
                          await widget.sync.reloadIfRunning();
                        },
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 24),

                _SectionHeader(title: '本机专属设置（仅当前设备生效 · 绝不同步）'),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.devices_outlined),
                        title: const Text('本机名称'),
                        subtitle: Text(d.deviceName),
                        trailing: TextButton(
                          onPressed: _editDeviceName,
                          child: const Text('修改'),
                        ),
                      ),
                      if (Platform.isWindows) ...[
                        const Divider(),
                        _ResponsiveSegmentedTile(
                          icon: Icons.file_download_outlined,
                          title: '桌面拖拽导入方式',
                          subtitle: '仅 Windows 桌面端生效',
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
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.font_download_outlined),
                        title: const Text('外挂自定义字体'),
                        subtitle: Text(
                          state.availableCustomFonts.isEmpty
                              ? '将 .ttf / .otf 放入 config/fonts 目录即可自动加载'
                              : '当前：${d.customFontFamily.isEmpty ? "默认 (Roboto Mono + 系统黑体)" : d.customFontFamily}',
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
                                onPressed: () async {
                                  await state.openFolderInExplorer(
                                    state.customFontsDirPath,
                                  );
                                },
                                child: const Text('打开目录'),
                              ),
                            IconButton(
                              tooltip: '刷新字体目录',
                              icon: const Icon(Icons.refresh_rounded, size: 18),
                              onPressed: () => state.reloadCustomFonts(),
                            ),
                          ],
                        ),
                      ),
                      const Divider(),
                      SwitchListTile(
                        secondary: const Icon(Icons.menu_book_outlined),
                        title: const Text('本机同步小说'),
                        value: d.syncNovels,
                        onChanged: (v) async {
                          await state.updateDevice(d.copyWith(syncNovels: v));
                          await widget.sync.reloadIfRunning();
                        },
                      ),
                      const Divider(),
                      SwitchListTile(
                        secondary: const Icon(Icons.auto_stories_outlined),
                        title: const Text('本机同步漫画'),
                        value: d.syncComics,
                        onChanged: (v) async {
                          await state.updateDevice(d.copyWith(syncComics: v));
                          await widget.sync.reloadIfRunning();
                        },
                      ),
                      const Divider(),
                      SwitchListTile(
                        secondary: const Icon(Icons.music_note_outlined),
                        title: const Text('本机同步音乐'),
                        value: d.syncMusic,
                        onChanged: (v) async {
                          await state.updateDevice(d.copyWith(syncMusic: v));
                          await widget.sync.reloadIfRunning();
                        },
                      ),
                      if (Platform.isAndroid) ...[
                        const Divider(),
                        SwitchListTile(
                          secondary: const Icon(Icons.volume_up_outlined),
                          title: const Text('小说阅读支持音量键翻页'),
                          value: d.novelVolumeKeyTurn,
                          onChanged: (v) => state.updateDevice(
                            d.copyWith(novelVolumeKeyTurn: v),
                          ),
                        ),
                        const Divider(),
                        SwitchListTile(
                          secondary: const Icon(Icons.wifi_outlined),
                          title: const Text('仅 Wi-Fi 自动拉取大体积漫画与无损音乐'),
                          subtitle: const Text('移动流量下仅同步清单与阅读进度（>5MB 暂缓）'),
                          value: d.wifiOnlyLargeSync,
                          onChanged: (v) async {
                            await state.updateDevice(
                              d.copyWith(wifiOnlyLargeSync: v),
                            );
                            await widget.sync.reloadIfRunning();
                          },
                        ),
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

class _ResponsiveSegmentedTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget control;

  const _ResponsiveSegmentedTile({
    required this.icon,
    required this.title,
    this.subtitle,
    required this.control,
  });

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    if (width >= 560) {
      return ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: subtitle != null ? Text(subtitle!) : null,
        trailing: control,
      );
    }

    final scheme = Theme.of(context).colorScheme;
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
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                      ),
                    ],
                  ],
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
  const _SectionHeader({required this.title});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
          letterSpacing: 0.2,
        ),
      ),
    );
  }
}
