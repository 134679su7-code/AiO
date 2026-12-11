import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/update/update_banner.dart';
import 'package:aio/features/update/update_controller.dart';
import 'package:aio/src/rust/api/sync.dart';

String _fmtBytes(BigInt raw) {
  final b = raw.toInt();
  if (b < 1024) return '$b B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1024 * 1024 * 1024) {
    return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String _fmtSpeed(BigInt bpsRaw) {
  final bps = bpsRaw.toInt();
  if (bps <= 0) return '';
  if (bps < 1024) return '$bps B/s';
  if (bps < 1024 * 1024) return '${(bps / 1024).toStringAsFixed(0)} KB/s';
  return '${(bps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
}

/// Download-manager-style sync queue & live transfer progress sheet.
/// Opened whenever the user taps the status dot (Phone top-right / Tablet & PC bottom-left).
class SyncQueueSheet extends StatelessWidget {
  final AioAppState appState;
  final SyncController sync;
  final UpdateController? updater;
  final VoidCallback onOpenSettings;

  const SyncQueueSheet({
    super.key,
    required this.appState,
    required this.sync,
    this.updater,
    required this.onOpenSettings,
  });

  static Future<void> show(
    BuildContext context, {
    required AioAppState appState,
    required SyncController sync,
    UpdateController? updater,
    required VoidCallback onOpenSettings,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => SyncQueueSheet(
        appState: appState,
        sync: sync,
        updater: updater,
        onOpenSettings: onOpenSettings,
      ),
    );
  }

  IconData _categoryIcon(String cat) {
    switch (cat) {
      case 'novel':
        return Icons.menu_book_rounded;
      case 'comic':
        return Icons.auto_stories_rounded;
      case 'music':
        return Icons.music_note_rounded;
      default:
        return Icons.insert_drive_file_outlined;
    }
  }

  int _stateSortOrder(String state) {
    switch (state) {
      case 'downloading':
      case 'uploading':
        return 0;
      case 'queued':
        return 1;
      case 'failed':
        return 2;
      case 'offline':
        return 3;
      case 'wifi_wait':
        return 3;
      case 'completed':
        return 4;
      default:
        return 5;
    }
  }

  static Color _routeAccent(String routeKind) {
    if (routeKind == 'direct') return const Color(0xFF34C759);
    if (routeKind == 'relay') return const Color(0xFF0A84FF);
    return const Color(0xFF0A84FF);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([appState, sync]),
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final st = sync.status;
        final sortedTasks = List<SyncTransferItem>.from(st.transferTasks)
          ..sort((a, b) {
            final ord =
                _stateSortOrder(a.state).compareTo(_stateSortOrder(b.state));
            if (ord != 0) return ord;
            return b.updatedAtMs.compareTo(a.updatedAtMs);
          });

        final activeCount = sortedTasks
            .where((t) =>
                t.state == 'downloading' ||
                t.state == 'uploading' ||
                t.state == 'queued')
            .length;
        final offlineCount =
            sortedTasks.where((t) => t.state == 'offline').length;
        final completedCount =
            sortedTasks.where((t) => t.state == 'completed').length;
        final downloading = sync.currentDownloadingTask;
        final uploading = sync.currentUploadingTask;
        final orderedDevices = List<SyncDeviceInfo>.from(st.devices)
          ..sort((a, b) {
            final c = a.registeredAtMs.compareTo(b.registeredAtMs);
            if (c != 0) return c;
            return a.deviceId.compareTo(b.deviceId);
          });

        final String headerSubtitle;
        if (!sync.isEnabled) {
          headerSubtitle = '纯本地离线模式';
        } else if (uploading != null || downloading != null) {
          final parts = <String>[];
          if (uploading != null) {
            final spd = _fmtSpeed(uploading.speedBps);
            final rt = uploading.routeKind == 'direct'
                ? 'P2P'
                : (uploading.routeKind == 'relay' ? '中继' : '');
            final tag = [if (spd.isNotEmpty) spd, if (rt.isNotEmpty) rt].join(' ');
            parts.add(tag.isNotEmpty ? '↑ $tag' : '↑ 上传中');
          }
          if (downloading != null) {
            final spd = _fmtSpeed(downloading.speedBps);
            final rt = downloading.routeKind == 'direct'
                ? 'P2P'
                : (downloading.routeKind == 'relay' ? '中继' : '');
            final tag = [if (spd.isNotEmpty) spd, if (rt.isNotEmpty) rt].join(' ');
            parts.add(tag.isNotEmpty ? '↓ $tag' : '↓ 下载中');
          }
          headerSubtitle = '进行中 $activeCount 项 · ${parts.join(' · ')}';
        } else if (offlineCount > 0) {
          headerSubtitle = '$offlineCount 项待源设备上线';
        } else if (sync.isOnline) {
          final onlineCount = orderedDevices.where((d) => d.online).length;
          headerSubtitle = '$onlineCount/${orderedDevices.length} 台设备在线';
        } else {
          headerSubtitle = st.lastError ?? '未连接，正在重连…';
        }

        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.62,
          minChildSize: 0.38,
          maxChildSize: 0.92,
          builder: (ctx, scrollCtrl) => Column(
            children: [
              // Header
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 16, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '同步列表',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            headerSubtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (sync.isEnabled && completedCount > 0)
                      IconButton(
                        tooltip: '清空已完成',
                        icon: const Icon(Icons.cleaning_services_outlined, size: 20),
                        onPressed: sync.clearCompletedTransfers,
                      ),
                    if (sync.isEnabled)
                      IconButton(
                        tooltip: '立即同步',
                        icon: const Icon(Icons.sync_rounded),
                        onPressed: sync.triggerNow,
                      )
                    else
                      IconButton(
                        tooltip: '扫描本地目录',
                        icon: const Icon(Icons.refresh_rounded),
                        onPressed: () => appState.scanLibrary(),
                      ),
                    TextButton(
                      onPressed: () {
                        Navigator.pop(ctx);
                        onOpenSettings();
                      },
                      child: const Text('设置'),
                    ),
                  ],
                ),
              ),

              // Compact online devices bar when connected (left-to-right registration order matching ring dots)
              if (sync.isEnabled && orderedDevices.isNotEmpty)
                SizedBox(
                  height: 36,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    itemCount: orderedDevices.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (_, i) {
                      final dev = orderedDevices[i];
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest
                              .withValues(alpha: 0.5),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: dev.online
                                ? const Color(0xFF34C759).withValues(alpha: 0.35)
                                : scheme.outlineVariant,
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
                                color: dev.online
                                    ? const Color(0xFF34C759)
                                    : scheme.outline.withValues(alpha: 0.6),
                              ),
                            ),
                            const SizedBox(width: 5),
                            Icon(
                              dev.deviceType == 'pc' || dev.deviceId.startsWith('win_')
                                  ? Icons.computer_rounded
                                  : (dev.deviceType == 'tablet'
                                      ? Icons.tablet_android_rounded
                                      : Icons.smartphone_rounded),
                              size: 13,
                              color: scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              dev.isSelf ? '${dev.name}(本机)' : dev.name,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),

              if (sync.isEnabled && st.devices.isNotEmpty)
                const SizedBox(height: 10),
              if (updater != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: AppUpdateCard(
                    updater: updater!,
                    onlyWhenAvailable: true,
                  ),
                ),
              const Divider(height: 1),

              // Body: Transfer List or Empty State
              Expanded(
                child: !sync.isEnabled
                    ? _buildOfflineModeHint(ctx, scheme)
                    : sortedTasks.isEmpty
                        ? _buildAllSyncedHint(scheme)
                        : ListView.separated(
                            controller: scrollCtrl,
                            padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
                            itemCount: sortedTasks.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(height: 10),
                            itemBuilder: (_, i) =>
                                _buildTaskCard(context, sortedTasks[i]),
                          ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildOfflineModeHint(BuildContext ctx, ColorScheme scheme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.cloud_off_rounded,
              size: 40,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 12),
            const Text(
              '当前处于纯本地模式',
              style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              '前往设置连接你的私有云或粘贴配对码后，这里会实时显示多端同步队列与下载进度。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.tonal(
              onPressed: () {
                Navigator.pop(ctx);
                onOpenSettings();
              },
              child: const Text('前往同步设置'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAllSyncedHint(ColorScheme scheme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.check_circle_outline_rounded,
              size: 42,
              color: Color(0xFF34C759),
            ),
            const SizedBox(height: 12),
            const Text(
              '所有内容均已同步完成',
              style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              '其他设备新增图书、漫画或音乐时，会自动出现在此列表并静默加密同步。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTaskCard(BuildContext context, SyncTransferItem task) {
    final scheme = Theme.of(context).colorScheme;
    final total = task.totalBytes.toInt();
    final done = task.transferredBytes.toInt();
    final ratio = total > 0 ? (done / total).clamp(0.0, 1.0) : 0.0;
    final pct = (ratio * 100).round();
    final speed = _fmtSpeed(task.speedBps);

    final isUpload = task.direction == 'upload' || task.state == 'uploading';
    final Color accent;
    final String statusBadge;
    final String detailLine;

    switch (task.state) {
      case 'uploading':
        accent = _routeAccent(task.routeKind);
        statusBadge = '↑ $pct%';
        final dst =
            task.sourceDevice.isNotEmpty ? ' · 发往 ${task.sourceDevice}' : '';
        final spd = speed.isNotEmpty ? ' · $speed' : '';
        detailLine =
            '${_fmtBytes(task.transferredBytes)} / ${_fmtBytes(task.totalBytes)}$spd$dst';
      case 'downloading':
        accent = _routeAccent(task.routeKind);
        statusBadge = '↓ $pct%';
        final src =
            task.sourceDevice.isNotEmpty ? ' · 来自 ${task.sourceDevice}' : '';
        final spd = speed.isNotEmpty ? ' · $speed' : '';
        detailLine =
            '${_fmtBytes(task.transferredBytes)} / ${_fmtBytes(task.totalBytes)}$spd$src';
      case 'queued':
        accent = scheme.onSurfaceVariant;
        statusBadge = '排队中';
        final src =
            task.sourceDevice.isNotEmpty ? ' · 来源 ${task.sourceDevice}' : '';
        detailLine = '${_fmtBytes(task.totalBytes)}$src';
      case 'completed':
        accent = const Color(0xFF34C759);
        statusBadge = isUpload ? '已上传' : '已完成';
        final peer = task.sourceDevice.isNotEmpty
            ? (isUpload ? ' · 发往 ${task.sourceDevice}' : ' · 来自 ${task.sourceDevice}')
            : '';
        detailLine = '${_fmtBytes(task.totalBytes)}$peer';
      case 'offline':
        accent = const Color(0xFFFF9F0A);
        statusBadge = done > 0 ? '待续传 $pct%' : '源离线';
        final src = task.sourceDevice.isNotEmpty ? task.sourceDevice : '源设备';
        detailLine = done > 0
            ? '${_fmtBytes(task.transferredBytes)} / ${_fmtBytes(task.totalBytes)} · $src 离线，上线后自动续传'
            : '$src 当前离线 · ${_fmtBytes(task.totalBytes)}';
      case 'wifi_wait':
        accent = const Color(0xFF0A84FF);
        statusBadge = '等 Wi-Fi';
        detailLine =
            '${task.error ?? '移动流量已暂缓拉取大文件'} · ${_fmtBytes(task.totalBytes)}';
      default:
        accent = scheme.error;
        statusBadge = '失败';
        detailLine = task.error ?? '传输中断，点击顶部刷新重试';
    }

    final isActive = task.state == 'downloading' || task.state == 'uploading';

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isActive
              ? accent.withValues(alpha: 0.45)
              : scheme.outlineVariant.withValues(alpha: 0.75),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: Icon(
                  task.state == 'uploading'
                      ? Icons.arrow_upward_rounded
                      : (task.state == 'downloading'
                          ? Icons.arrow_downward_rounded
                          : (task.state == 'completed'
                              ? Icons.check_rounded
                              : (task.state == 'offline'
                                  ? Icons.cloud_off_rounded
                                  : (task.state == 'wifi_wait'
                                      ? Icons.wifi_off_rounded
                                      : _categoryIcon(task.category))))),
                  size: 18,
                  color: accent,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      task.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      detailLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: task.state == 'failed'
                            ? scheme.error
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (task.routeKind == 'direct' || task.routeKind == 'relay') ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: (task.routeKind == 'direct'
                            ? const Color(0xFF34C759)
                            : const Color(0xFF0A84FF))
                        .withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: Text(
                    task.routeKind == 'direct' ? 'P2P' : '中继',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: task.routeKind == 'direct'
                          ? const Color(0xFF28A745)
                          : const Color(0xFF0A84FF),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  statusBadge,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: accent,
                  ),
                ),
              ),
              if (task.state == 'failed') ...[
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '重试',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  padding: EdgeInsets.zero,
                  icon: Icon(Icons.refresh_rounded, size: 17, color: scheme.primary),
                  onPressed: sync.triggerNow,
                ),
              ],
            ],
          ),
          if (isActive || task.state == 'queued') ...[
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: isActive ? (total > 0 ? ratio : null) : 0.0,
                minHeight: 4,
                backgroundColor: scheme.surfaceContainerHighest,
                color: accent,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
