import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/features/update/update_controller.dart';

String _fmtSize(int b) {
  if (b < 1024) return '$b B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String _fmtSpd(int bps) {
  if (bps <= 0) return '';
  if (bps < 1024) return '$bps B/s';
  if (bps < 1024 * 1024) return '${(bps / 1024).toStringAsFixed(0)} KB/s';
  return '${(bps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
}

/// Compact update card rendered inside SettingsTab (and optionally SyncQueueSheet when an update exists).
class AppUpdateCard extends StatelessWidget {
  final UpdateController updater;
  final bool onlyWhenAvailable;

  const AppUpdateCard({
    super.key,
    required this.updater,
    this.onlyWhenAvailable = false,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: updater,
      builder: (context, _) {
        if (onlyWhenAvailable && !updater.hasUpdate && !updater.isDownloading) {
          return const SizedBox.shrink();
        }
        final scheme = Theme.of(context).colorScheme;
        final avail = updater.availableUpdate;
        final downloading = updater.isDownloading;
        final hasUpd = updater.hasUpdate;
        final ready = updater.isReadyToInstall;
        final accent = ready ? const Color(0xFF34C759) : const Color(0xFF0A84FF);
        final canTapAction = ready ||
            (!downloading) ||
            (updater.phase == UpdatePhase.downloading && !updater.willAutoInstall);
        final String actionLabel;
        if (ready) {
          actionLabel = Platform.isWindows ? '重启更新' : '立即安装';
        } else if (updater.phase == UpdatePhase.installing) {
          actionLabel = '安装中…';
        } else if (updater.phase == UpdatePhase.verifying) {
          actionLabel = '校验中…';
        } else if (updater.phase == UpdatePhase.downloading) {
          actionLabel = updater.willAutoInstall ? '即将安装…' : '下载完安装';
        } else {
          actionLabel = '立即更新';
        }

        return Card(
          color: hasUpd ? accent.withValues(alpha: 0.08) : null,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(
              color: hasUpd
                  ? accent.withValues(alpha: 0.35)
                  : scheme.outlineVariant.withValues(alpha: 0.5),
            ),
          ),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: 14,
              vertical: hasUpd || downloading ? 14 : 11,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      ready
                          ? Icons.download_done_rounded
                          : (hasUpd
                              ? Icons.system_update_alt_rounded
                              : Icons.verified_outlined),
                      size: 20,
                      color: hasUpd ? accent : scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            ready
                                ? '新版本 ${avail!.displayVersion} 已就绪'
                                : (hasUpd
                                    ? '发现新版本 ${avail!.displayVersion}'
                                    : 'AiO ${updater.currentVersionDisplay}'),
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (updater.statusMessage != null &&
                              updater.statusMessage!.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              updater.statusMessage!,
                              style: TextStyle(
                                fontSize: 12,
                                color: updater.phase == UpdatePhase.error
                                    ? scheme.error
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (hasUpd)
                      FilledButton(
                        style: ready
                            ? FilledButton.styleFrom(
                                backgroundColor: const Color(0xFF34C759),
                                foregroundColor: Colors.white,
                              )
                            : null,
                        onPressed:
                            canTapAction ? updater.downloadAndInstall : null,
                        child: Text(actionLabel),
                      )
                    else
                      OutlinedButton(
                        onPressed: updater.phase == UpdatePhase.checking
                            ? null
                            : () => updater.checkForUpdate(
                                  silent: false,
                                  forceRefresh: true,
                                ),
                        child: Text(
                          updater.phase == UpdatePhase.checking
                              ? '检查中…'
                              : '检查更新',
                        ),
                      ),
                  ],
                ),
                if (hasUpd && avail!.notes.trim().isNotEmpty && !downloading) ...[
                  const SizedBox(height: 8),
                  Text(
                    avail.notes.trim(),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.45,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (downloading) ...[
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: updater.phase == UpdatePhase.downloading &&
                              updater.totalBytes > 0
                          ? updater.downloadRatio
                          : null,
                      minHeight: 5,
                      color: const Color(0xFF0A84FF),
                    ),
                  ),
                  if (updater.phase == UpdatePhase.downloading &&
                      updater.totalBytes > 0) ...[
                    const SizedBox(height: 6),
                    Text(
                      '${_fmtSize(updater.downloadedBytes)} / ${_fmtSize(updater.totalBytes)}'
                      '${_fmtSpd(updater.speedBps).isNotEmpty ? ' · ${_fmtSpd(updater.speedBps)}' : ''}',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
