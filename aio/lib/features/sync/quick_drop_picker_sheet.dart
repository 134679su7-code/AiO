import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/desktop_drop_overlay.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/sync.dart';

const _imageExts = {'.jpg', '.jpeg', '.png', '.webp', '.gif', '.bmp', '.avif'};

bool isQuickDropImagePath(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return false;
  return _imageExts.contains(path.substring(dot).toLowerCase());
}

String quickDropFileName(String path) {
  final norm = path.replaceAll('\\', '/');
  final idx = norm.lastIndexOf('/');
  return idx >= 0 ? norm.substring(idx + 1) : norm;
}

String formatDropBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

IconData deviceTypeIcon(SyncDeviceInfo dev) {
  if (dev.deviceType == 'pc' || dev.deviceId.startsWith('win_')) {
    return Icons.computer_rounded;
  }
  if (dev.deviceType == 'tablet') {
    return Icons.tablet_android_rounded;
  }
  return Icons.smartphone_rounded;
}

/// Reusable horizontal target-device selector bar shared by the Interconnect Center
/// and the Quick Drop share/drag-drop picker sheet.
/// An empty [selectedDeviceIds] set means "全部设备" (all paired devices except self).
class QuickDropDevicePickerBar extends StatelessWidget {
  final List<SyncDeviceInfo> otherDevices;
  final Set<String> selectedDeviceIds;
  final ValueChanged<Set<String>> onChanged;
  final EdgeInsetsGeometry padding;

  const QuickDropDevicePickerBar({
    super.key,
    required this.otherDevices,
    required this.selectedDeviceIds,
    required this.onChanged,
    this.padding = const EdgeInsets.symmetric(horizontal: 16),
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final allSelected = selectedDeviceIds.isEmpty;

    return SizedBox(
      height: 36,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: padding,
        children: [
          _buildChip(
            context,
            selected: allSelected,
            label: '全部设备',
            icon: Icons.devices_rounded,
            dotColor: otherDevices.any((d) => d.online)
                ? const Color(0xFF34C759)
                : scheme.outline.withValues(alpha: 0.6),
            onTap: () => onChanged(<String>{}),
          ),
          for (final dev in otherDevices) ...[
            const SizedBox(width: 8),
            _buildChip(
              context,
              selected: !allSelected && selectedDeviceIds.contains(dev.deviceId),
              label: dev.name,
              icon: deviceTypeIcon(dev),
              dotColor: dev.online
                  ? const Color(0xFF34C759)
                  : scheme.outline.withValues(alpha: 0.55),
              onTap: () {
                final next = Set<String>.from(selectedDeviceIds);
                if (next.contains(dev.deviceId)) {
                  next.remove(dev.deviceId);
                } else {
                  next.add(dev.deviceId);
                }
                // Selecting every individual device cleanly collapses back to "全部设备"
                if (next.length == otherDevices.length) {
                  next.clear();
                }
                onChanged(next);
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildChip(
    BuildContext context, {
    required bool selected,
    required String label,
    required IconData icon,
    required Color dotColor,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final accent = scheme.primary;
    return Material(
      color: selected
          ? accent.withValues(alpha: 0.14)
          : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: selected
                  ? accent.withValues(alpha: 0.6)
                  : scheme.outlineVariant.withValues(alpha: 0.7),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: dotColor,
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                icon,
                size: 13.5,
                color: selected ? accent : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? accent : scheme.onSurface,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Sleek modal sheet opened automatically when the user:
/// - Shares text / images / files to `AiO 互传` from another Android app, or
/// - Drags non-library files (or chooses "互传给其他设备") onto the Windows window.
class QuickDropPickerSheet extends StatefulWidget {
  final SyncController sync;
  final VoidCallback onOpenSettings;
  final VoidCallback? onOpenDropCenter;
  final String? text;
  final List<String> filePaths;

  const QuickDropPickerSheet({
    super.key,
    required this.sync,
    required this.onOpenSettings,
    this.onOpenDropCenter,
    this.text,
    this.filePaths = const [],
  });

  static Future<bool> show(
    BuildContext context, {
    required SyncController sync,
    required VoidCallback onOpenSettings,
    VoidCallback? onOpenDropCenter,
    String? text,
    List<String> filePaths = const [],
  }) async {
    final sent = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => QuickDropPickerSheet(
        sync: sync,
        onOpenSettings: onOpenSettings,
        onOpenDropCenter: onOpenDropCenter,
        text: text,
        filePaths: filePaths,
      ),
    );
    return sent == true;
  }

  @override
  State<QuickDropPickerSheet> createState() => _QuickDropPickerSheetState();
}

class _QuickDropPickerSheetState extends State<QuickDropPickerSheet> {
  Set<String> _selectedIds = <String>{};
  bool _sending = false;
  late List<String> _validFiles;
  int _totalFileBytes = 0;
  DesktopDropModalInterceptor? _dropInterceptor;

  @override
  void initState() {
    super.initState();
    _validFiles = <String>[];
    _appendValidPaths(widget.filePaths);
    if (Platform.isWindows) {
      _dropInterceptor = DesktopDropModalInterceptor(
        onDrop: _handleMoreDroppedPaths,
        overlayTitle: '松手继续添加到本次互传',
        overlaySubtitle: '可一次连续拖入多个文件或图片后统一发送',
      );
      DesktopDropHost.pushModalInterceptor(_dropInterceptor!);
    }
  }

  @override
  void dispose() {
    if (_dropInterceptor != null) {
      DesktopDropHost.popModalInterceptor(_dropInterceptor!);
      _dropInterceptor = null;
    }
    super.dispose();
  }

  int _appendValidPaths(List<String> incoming) {
    final seen = _validFiles.map((e) => e.toLowerCase()).toSet();
    int added = 0;
    for (final raw in incoming) {
      final p = raw.trim();
      if (p.isEmpty || !seen.add(p.toLowerCase())) continue;
      final f = File(p);
      if (f.existsSync()) {
        _validFiles.add(p);
        added++;
        try {
          _totalFileBytes += f.lengthSync();
        } catch (_) {}
      }
    }
    return added;
  }

  bool _handleMoreDroppedPaths(List<String> paths) {
    if (!mounted) return false;
    final added = _appendValidPaths(paths);
    if (added == 0) {
      AioToast.show(
        context,
        '未发现可追加的新文件（暂不支持直接互传文件夹）',
        tone: AioToastTone.warning,
      );
      return true;
    }
    setState(() {});
    AioToast.show(
      context,
      '已追加 $added 个文件到本次互传',
      tone: AioToastTone.success,
    );
    return true;
  }

  bool get _hasText =>
      _validFiles.isEmpty && (widget.text?.trim().isNotEmpty ?? false);

  Future<void> _send() async {
    if (_sending) return;
    setState(() => _sending = true);
    try {
      final targets = _selectedIds.toList();
      if (_validFiles.isNotEmpty) {
        await widget.sync.sendDropFiles(
          targetDeviceIds: targets,
          absPaths: _validFiles,
        );
      } else if (_hasText) {
        await widget.sync.sendDropText(
          targetDeviceIds: targets,
          text: widget.text!.trim(),
        );
      }
      if (!mounted) return;
      Navigator.pop(context, true);
      final openCenter = widget.onOpenDropCenter;
      AioToast.show(
        context,
        _validFiles.isNotEmpty
            ? '已加入互传队列（${_validFiles.length} 项）'
            : '文字已加密发出',
        tone: AioToastTone.success,
        actionLabel: openCenter != null ? '查看' : null,
        onTap: openCenter,
        duration: const Duration(milliseconds: 2800),
      );
    } catch (e) {
      if (!mounted) return;
      AioToast.show(
        context,
        e.toString().replaceFirst('Exception: ', ''),
        tone: AioToastTone.error,
        duration: const Duration(milliseconds: 3000),
      );
      setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.sync,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final otherDevices = widget.sync.otherDevices;
        final validSelected = _selectedIds
            .where((id) => otherDevices.any((d) => d.deviceId == id))
            .toSet();
        final targetList = validSelected.isEmpty
            ? otherDevices
            : otherDevices
                .where((d) => validSelected.contains(d.deviceId))
                .toList();
        final hasOfflineTarget = targetList.any((d) => !d.online);

        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        Icons.swap_horiz_rounded,
                        size: 20,
                        color: scheme.primary,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'AiO 互传',
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            _validFiles.isNotEmpty
                                ? '${_validFiles.length} 个项目 · ${formatDropBytes(_totalFileBytes)}'
                                : '加密文本 / 链接片段',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),

                // Payload preview card
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.6),
                    ),
                  ),
                  child: _hasText
                      ? Text(
                          widget.text!.trim(),
                          maxLines: 4,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13.5, height: 1.45),
                        )
                      : ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 168),
                          child: ListView.separated(
                            shrinkWrap: true,
                            itemCount: _validFiles.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(height: 8),
                            itemBuilder: (_, i) {
                              final p = _validFiles[i];
                              final isImg = isQuickDropImagePath(p);
                              var sz = 0;
                              try {
                                sz = File(p).lengthSync();
                              } catch (_) {}
                              return Row(
                                children: [
                                  if (isImg)
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(8),
                                      child: Image.file(
                                        File(p),
                                        width: 36,
                                        height: 36,
                                        cacheWidth: 128,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, _, _) =>
                                            const Icon(Icons.image_outlined),
                                      ),
                                    )
                                  else
                                    Container(
                                      width: 36,
                                      height: 36,
                                      decoration: BoxDecoration(
                                        color: scheme.primary
                                            .withValues(alpha: 0.10),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Icon(
                                        Icons.insert_drive_file_outlined,
                                        size: 18,
                                        color: scheme.primary,
                                      ),
                                    ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      quickDropFileName(p),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    formatDropBytes(sz),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                ),
                const SizedBox(height: 16),

                if (!widget.sync.isEnabled) ...[
                  Text(
                    '当前处于纯本地模式，请先在设置中连接你的私有云以启用多端加密互传。',
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: const Text('取消'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: () {
                          Navigator.pop(context, false);
                          widget.onOpenSettings();
                        },
                        child: const Text('前往同步设置'),
                      ),
                    ],
                  ),
                ] else if (otherDevices.isEmpty) ...[
                  Text(
                    '当前房间暂无其他已配对设备，请先在另一台设备上扫码配对。',
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: const Text('取消'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        onPressed: () {
                          Navigator.pop(context, false);
                          widget.onOpenSettings();
                        },
                        child: const Text('打开配对设置'),
                      ),
                    ],
                  ),
                ] else ...[
                  Text(
                    '发送到设备',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 8),
                  QuickDropDevicePickerBar(
                    otherDevices: otherDevices,
                    selectedDeviceIds: validSelected,
                    padding: EdgeInsets.zero,
                    onChanged: (next) => setState(() => _selectedIds = next),
                  ),
                  if (hasOfflineTarget) ...[
                    const SizedBox(height: 8),
                    Text(
                      '包含当前离线设备：将自动加密暂存，对方上线后立即直传',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: _sending
                            ? null
                            : () => Navigator.pop(context, false),
                        child: const Text('取消'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: _sending ? null : _send,
                        icon: _sending
                            ? const SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.send_rounded, size: 17),
                        label: Text(_sending ? '准备中…' : '立即发送'),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
