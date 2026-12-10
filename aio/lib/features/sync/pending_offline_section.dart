import 'package:material_ui/material_ui.dart';

import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/sync.dart';

String _formatBytes(BigInt raw) {
  final bytes = raw.toInt();
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// Compact, minimalist bar shown at the top of Novel / Comic / Music tabs
/// whenever other family devices hold new items but are currently offline.
class PendingOfflineBanner extends StatelessWidget {
  final SyncController sync;
  final String category;
  final String categoryLabel;

  const PendingOfflineBanner({
    super.key,
    required this.sync,
    required this.category,
    required this.categoryLabel,
  });

  @override
  Widget build(BuildContext context) {
    final items = sync.pendingForCategory(category);
    if (items.isEmpty) return const SizedBox.shrink();

    final scheme = Theme.of(context).colorScheme;
    final holderSet = <String>{};
    for (final it in items) {
      holderSet.addAll(it.holderNames);
    }
    final holdersLabel =
        holderSet.isEmpty ? '资料源设备' : holderSet.join(' / ');

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => _showDetailsSheet(context, items, holdersLabel),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xFF0A84FF).withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: const Color(0xFF0A84FF).withValues(alpha: 0.25),
            ),
          ),
          child: Row(
            children: [
              const Icon(
                Icons.cloud_off_rounded,
                size: 18,
                color: Color(0xFF0A84FF),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '有 ${items.length} 项$categoryLabel待同步 · $holdersLabel 当前离线',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      '源设备上线后将自动加密传输至本机，点击查看清单',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '立即重试查询',
                icon: const Icon(Icons.refresh_rounded, size: 18),
                onPressed: sync.triggerNow,
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showDetailsSheet(
    BuildContext context,
    List<PendingOfflineItem> items,
    String holdersLabel,
  ) {
    final scheme = Theme.of(context).colorScheme;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.5,
        maxChildSize: 0.85,
        builder: (_, scrollCtrl) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '待同步$categoryLabel（${items.length}）',
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          '$holdersLabel 离线中 · 上线后自动通过 P2P / 中继加密拉取',
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: () {
                      sync.triggerNow();
                      Navigator.pop(ctx);
                    },
                    icon: const Icon(Icons.sync_rounded, size: 16),
                    label: const Text('重试'),
                  ),
                ],
              ),
            ),
            const Divider(),
            Expanded(
              child: ListView.builder(
                controller: scrollCtrl,
                itemCount: items.length,
                itemBuilder: (_, i) {
                  final it = items[i];
                  final holderText = it.holderNames.isEmpty
                      ? '源设备离线'
                      : '${it.holderNames.join('、')} 离线';
                  return ListTile(
                    leading: const Icon(
                      Icons.schedule_rounded,
                      color: Color(0xFF0A84FF),
                    ),
                    title: Text(
                      it.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '$holderText · ${_formatBytes(it.sizeBytes)}',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
