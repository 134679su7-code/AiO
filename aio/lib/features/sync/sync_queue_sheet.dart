import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kPrimaryMouseButton;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/desktop_drop_overlay.dart';
import 'package:aio/features/sync/quick_drop_picker_sheet.dart';
import 'package:aio/features/sync/quick_drop_platform.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/update/update_banner.dart';
import 'package:aio/features/update/update_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';
import 'package:aio/src/rust/api/sync.dart';

String _fmtBytes(BigInt raw) => formatDropBytes(raw.toInt());

String _fmtSpeed(BigInt bpsRaw) {
  final bps = bpsRaw.toInt();
  if (bps <= 0) return '';
  if (bps < 1024) return '$bps B/s';
  if (bps < 1024 * 1024) return '${(bps / 1024).toStringAsFixed(0)} KB/s';
  return '${(bps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
}

String _fmtShortTime(int ms) {
  if (ms <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(ms);
  final now = DateTime.now();
  final diff = now.difference(dt);
  if (diff.inSeconds < 45) return '刚刚';
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
    return '$hh:$mm';
  }
  return '${dt.month}/${dt.day} $hh:$mm';
}

/// Dual-tab Interconnect Center (`互联中心`):
/// - Tab 0 (`互传`): Zero-cloud-storage E2EE cross-device Quick Drop (text, clipboard, images, arbitrary files)
/// - Tab 1 (`同步`): Real-time Books / Comics / Music P2P & Relay sync queue + paired device overview
class SyncQueueSheet extends StatefulWidget {
  final AioAppState appState;
  final SyncController sync;
  final UpdateController? updater;
  final VoidCallback onOpenSettings;
  final int initialTab;

  const SyncQueueSheet({
    super.key,
    required this.appState,
    required this.sync,
    this.updater,
    required this.onOpenSettings,
    this.initialTab = 0,
  });

  static Future<void> show(
    BuildContext context, {
    required AioAppState appState,
    required SyncController sync,
    UpdateController? updater,
    required VoidCallback onOpenSettings,
    int initialTab = 0,
  }) {
    sync.refreshDropHistoryNow();
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => SyncQueueSheet(
        appState: appState,
        sync: sync,
        updater: updater,
        onOpenSettings: onOpenSettings,
        initialTab: initialTab,
      ),
    );
  }

  @override
  State<SyncQueueSheet> createState() => _SyncQueueSheetState();
}

class _SyncQueueSheetState extends State<SyncQueueSheet> {
  late int _tabIndex;
  Set<String> _selectedDeviceIds = <String>{};
  final TextEditingController _textCtrl = TextEditingController();
  final FocusNode _textFocus = FocusNode();
  final List<String> _stagedFilePaths = [];
  bool _dropHovering = false;
  DesktopDropModalInterceptor? _dropInterceptor;
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _tabIndex = widget.initialTab.clamp(0, 1);
    if (Platform.isWindows) {
      _dropInterceptor = DesktopDropModalInterceptor(
        onDrop: _handleDroppedPathsIntoComposer,
        onDraggingChanged: (dragging) {
          if (mounted && _dropHovering != dragging) {
            setState(() => _dropHovering = dragging);
          }
        },
        overlayTitle: '松手添加到 AiO 互传',
        overlaySubtitle: '文件将直接加入互传发送框，选好目标设备后点发送即可',
      );
      DesktopDropHost.pushModalInterceptor(_dropInterceptor!);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        widget.sync.refreshDropHistoryNow();
      }
    });
  }

  @override
  void dispose() {
    if (_dropInterceptor != null) {
      DesktopDropHost.popModalInterceptor(_dropInterceptor!);
      _dropInterceptor = null;
    }
    _textCtrl.dispose();
    _textFocus.dispose();
    super.dispose();
  }

  bool _handleDroppedPathsIntoComposer(List<String> paths) {
    if (!mounted) return false;
    final regularFiles = paths
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty && File(p).existsSync())
        .toList();
    if (regularFiles.isEmpty) {
      AioToast.show(
        context,
        '暂不支持直接互传文件夹，请拖入文件或图片',
        tone: AioToastTone.warning,
      );
      return true;
    }
    final existingLower = _stagedFilePaths.map((e) => e.toLowerCase()).toSet();
    final newlyAdded = <String>[];
    for (final p in regularFiles) {
      if (existingLower.add(p.toLowerCase())) {
        newlyAdded.add(p);
      }
    }
    setState(() {
      _tabIndex = 0;
      _dropHovering = false;
      _stagedFilePaths.addAll(newlyAdded);
    });
    AioToast.show(
      context,
      newlyAdded.isEmpty
          ? '所选文件已在互传发送框中'
          : (newlyAdded.length == 1
              ? '已添加到互传框：${quickDropFileName(newlyAdded.first)}'
              : '已添加 ${newlyAdded.length} 个文件到互传框，点发送即可传输'),
      tone: AioToastTone.success,
      duration: const Duration(milliseconds: 2200),
    );
    return true;
  }

  Future<void> _submitComposer() async {
    if (_sending) return;
    final rawText = _textCtrl.text;
    final hasText = rawText.trim().isNotEmpty;
    final hasFiles = _stagedFilePaths.isNotEmpty;
    if (!hasText && !hasFiles) return;

    // Preserve local-only Vault unlock trigger when only `::passphrase` is entered
    if (hasText && !hasFiles) {
      await _sendText(rawText);
      return;
    }

    if (!widget.sync.isEnabled || widget.sync.otherDevices.isEmpty) {
      if (mounted) {
        AioToast.show(
          context,
          !widget.sync.isEnabled
              ? '当前处于离线模式，连接云端后可互传给其他设备'
              : '请先配对第二台设备后再发送互传内容',
          tone: AioToastTone.warning,
          duration: const Duration(milliseconds: 2200),
        );
      }
      return;
    }

    final filesToSend = List<String>.from(_stagedFilePaths);
    final targets = _resolvedTargetIds();
    setState(() => _sending = true);
    try {
      if (hasText) {
        await widget.sync.sendDropText(
          targetDeviceIds: targets,
          text: rawText,
        );
        _textCtrl.clear();
      }
      if (filesToSend.isNotEmpty) {
        await widget.sync.sendDropFiles(
          targetDeviceIds: targets,
          absPaths: filesToSend,
        );
        if (mounted) {
          setState(() => _stagedFilePaths.clear());
        } else {
          _stagedFilePaths.clear();
        }
      }
      if (mounted) {
        final msg = filesToSend.isNotEmpty && hasText
            ? '已发送文字与 ${filesToSend.length} 个文件'
            : (filesToSend.length == 1
                ? '已加入互传队列'
                : '已加入 ${filesToSend.length} 个互传文件');
        AioToast.show(
          context,
          msg,
          tone: AioToastTone.success,
          duration: const Duration(milliseconds: 1800),
        );
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          e.toString().replaceFirst('Exception: ', ''),
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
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

  List<String> _resolvedTargetIds() {
    final others = widget.sync.otherDevices;
    final valid = _selectedDeviceIds
        .where((id) => others.any((d) => d.deviceId == id))
        .toList();
    return valid;
  }

  Future<void> _sendText(String rawText) async {
    final trimmed = rawText.trim();
    if (trimmed.isEmpty || _sending) return;

    // Local-only Vault unlock trigger: single-line `::passphrase` (NEVER sent over network or logged)
    final vaultPass = VaultPassphraseParser.extractUnlockPassphrase(rawText);
    if (vaultPass != null) {
      _textCtrl.clear();
      if (widget.appState.isVaultUnlocked) {
        if (mounted) {
          AioToast.show(
            context,
            '隐私空间已处于开启状态',
            icon: Icons.lock_open_rounded,
            duration: const Duration(milliseconds: 1600),
          );
          Navigator.of(context).pop();
        }
        return;
      }
      if (!widget.appState.isVaultConfigured) {
        if (mounted) {
          AioToast.show(
            context,
            '请先在「设置 → 本机隐私保险柜」初始化密码',
            tone: AioToastTone.warning,
            duration: const Duration(milliseconds: 2400),
          );
        }
        return;
      }
      setState(() => _sending = true);
      try {
        final ok = await widget.appState.unlockVaultWithPassphrase(vaultPass);
        if (!mounted) return;
        if (ok) {
          final drained = widget.appState.lastDrainedVaultInboxCount;
          AioToast.show(
            context,
            drained > 0 ? '隐私空间已开启 · 已自动接收 $drained 项隐私作品' : '隐私空间已开启',
            tone: AioToastTone.success,
            icon: Icons.lock_open_rounded,
            duration: Duration(milliseconds: drained > 0 ? 2800 : 1800),
          );
          Navigator.of(context).pop();
        } else {
          AioToast.show(
            context,
            '口令未匹配',
            tone: AioToastTone.warning,
            duration: const Duration(milliseconds: 1800),
          );
        }
      } catch (e) {
        if (mounted) {
          AioToast.show(
            context,
            '解锁失败：${e.toString().replaceFirst('Exception: ', '')}',
            tone: AioToastTone.error,
            duration: const Duration(milliseconds: 2400),
          );
        }
      } finally {
        if (mounted) setState(() => _sending = false);
      }
      return;
    }

    if (!widget.sync.isEnabled || widget.sync.otherDevices.isEmpty) {
      if (mounted) {
        AioToast.show(
          context,
          !widget.sync.isEnabled
              ? '当前处于离线模式，连接云端后可互传给其他设备'
              : '请先配对第二台设备后再发送互传内容',
          tone: AioToastTone.warning,
          duration: const Duration(milliseconds: 2200),
        );
      }
      return;
    }

    setState(() => _sending = true);
    try {
      await widget.sync.sendDropText(
        targetDeviceIds: _resolvedTargetIds(),
        text: rawText,
      );
      _textCtrl.clear();
      if (mounted) {
        AioToast.show(
          context,
          '已加密发送',
          tone: AioToastTone.success,
          duration: const Duration(milliseconds: 1600),
        );
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          e.toString().replaceFirst('Exception: ', ''),
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _pasteAndSendClipboard() async {
    if (_sending) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final txt = data?.text ?? '';
    if (txt.trim().isEmpty) {
      if (mounted) {
        AioToast.show(context, '剪贴板为空', tone: AioToastTone.warning);
      }
      return;
    }
    await _sendText(txt);
  }

  Future<void> _pickAndSendFiles() async {
    if (_sending) return;
    final picked = await FilePicker.pickFiles(
      dialogTitle: '选择要互传的文件或图片',
    );
    if (picked.isEmpty) return;
    final paths = picked
        .map((f) => f.path ?? '')
        .where((p) => p.isNotEmpty)
        .toList();
    if (paths.isEmpty) return;

    setState(() => _sending = true);
    try {
      await widget.sync.sendDropFiles(
        targetDeviceIds: _resolvedTargetIds(),
        absPaths: paths,
      );
      if (mounted) {
        AioToast.show(
          context,
          paths.length == 1 ? '已加入互传队列' : '已加入 ${paths.length} 个互传文件',
          tone: AioToastTone.success,
          duration: const Duration(milliseconds: 1800),
        );
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          e.toString().replaceFirst('Exception: ', ''),
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _cancelDrop(String dropId) async {
    try {
      await widget.sync.cancelDrop(dropId);
      if (mounted) {
        AioToast.show(context, '已取消传输', duration: const Duration(milliseconds: 1400));
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '取消失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _openLocalFile(DropTransferItem item) async {
    final exists = widget.sync.verifyDropFileExistsOrMarkDeleted(item);
    if (!exists) {
      if (mounted) {
        AioToast.show(context, '原文件已删除，已更新记录状态', tone: AioToastTone.warning);
      }
      return;
    }
    try {
      await QuickDropPlatform.openFile(item.localPath!);
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '无法打开文件：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _revealLocalFile(DropTransferItem item) async {
    final exists = widget.sync.verifyDropFileExistsOrMarkDeleted(item);
    if (!exists) {
      if (mounted) {
        AioToast.show(context, '原文件已删除，已更新记录状态', tone: AioToastTone.warning);
      }
      return;
    }
    try {
      await QuickDropPlatform.revealInFolder(item.localPath!);
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '无法定位文件：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _saveImageToGallery(DropTransferItem item) async {
    final exists = widget.sync.verifyDropFileExistsOrMarkDeleted(item);
    if (!exists) {
      if (mounted) {
        AioToast.show(context, '原图已删除，已更新记录状态', tone: AioToastTone.warning);
      }
      return;
    }
    try {
      await QuickDropPlatform.saveImageToGallery(item.localPath!);
      if (mounted) {
        AioToast.show(
          context,
          '已保存到系统相册（Pictures/AiO）',
          tone: AioToastTone.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '保存失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _shareFileAndroid(DropTransferItem item) async {
    final exists = widget.sync.verifyDropFileExistsOrMarkDeleted(item);
    if (!exists) {
      if (mounted) {
        AioToast.show(context, '原文件已删除，已更新记录状态', tone: AioToastTone.warning);
      }
      return;
    }
    try {
      await QuickDropPlatform.shareFile(item.localPath!);
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '分享失败：$e', tone: AioToastTone.error);
      }
    }
  }

  void _openImageViewer(DropTransferItem item) {
    final exists = widget.sync.verifyDropFileExistsOrMarkDeleted(item);
    if (!mounted) return;
    if (exists) {
      final path = item.localPath!;
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => _QuickDropImageViewerPage(
            title: item.title,
            filePath: path,
            isPreviewOnly: false,
            onSaveGallery: Platform.isAndroid
                ? () => _saveImageToGallery(item)
                : null,
            onOpenSystem: () => _openLocalFile(item),
            onRevealFolder: Platform.isWindows
                ? () => _revealLocalFile(item)
                : null,
          ),
        ),
      );
      return;
    }
    final thumb = widget.sync.dropThumbFile(item.dropId);
    if (thumb != null) {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => _QuickDropImageViewerPage(
            title: item.title,
            filePath: thumb.path,
            isPreviewOnly: true,
          ),
        ),
      );
      return;
    }
    AioToast.show(context, '原图已删除，已更新记录状态', tone: AioToastTone.warning);
  }

  void _showFullTextDialog(DropTransferItem item) {
    final body = item.textContent ?? item.title;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: Text(
          item.direction == 'incoming'
              ? '来自 ${item.fromDeviceName}'
              : '发往 ${item.targetDeviceNames.join('、')}',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420, maxHeight: 340),
          child: SingleChildScrollView(
            child: SelectableText(
              body,
              style: const TextStyle(fontSize: 14, height: 1.55),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
          FilledButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: body));
              if (ctx.mounted) Navigator.pop(ctx);
              if (mounted) {
                AioToast.show(context, '已复制到剪贴板', tone: AioToastTone.success);
              }
            },
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: const Text('复制全部'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.appState, widget.sync]),
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final sync = widget.sync;
        final st = sync.status;

        final sortedTasks = List<SyncTransferItem>.from(st.transferTasks)
          ..sort((a, b) {
            final ord =
                _stateSortOrder(a.state).compareTo(_stateSortOrder(b.state));
            if (ord != 0) return ord;
            return b.updatedAtMs.compareTo(a.updatedAtMs);
          });

        final activeSyncCount = sortedTasks
            .where((t) =>
                t.state == 'downloading' ||
                t.state == 'uploading' ||
                t.state == 'queued')
            .length;
        final offlineSyncCount =
            sortedTasks.where((t) => t.state == 'offline').length;
        final completedSyncCount =
            sortedTasks.where((t) => t.state == 'completed').length;

        final dropItems = sync.dropItems;
        final activeDropCount = dropItems
            .where((d) => d.state == 'waiting' || d.state == 'transferring')
            .length;
        final completedDropCount = dropItems
            .where((d) => d.state == 'completed' || d.state == 'failed')
            .length;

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
        } else if (sync.isUploading || sync.isDownloading) {
          final parts = <String>[];
          if (sync.isUploading) {
            final spd = uploading != null ? _fmtSpeed(uploading.speedBps) : '';
            final rt = st.uploadRouteKind == 'direct'
                ? 'P2P'
                : (st.uploadRouteKind == 'relay' ? '中继' : '');
            final tag = [if (spd.isNotEmpty) spd, if (rt.isNotEmpty) rt].join(' ');
            parts.add(tag.isNotEmpty ? '↑ $tag' : '↑ 上传中');
          }
          if (sync.isDownloading) {
            final spd = downloading != null ? _fmtSpeed(downloading.speedBps) : '';
            final rt = st.downloadRouteKind == 'direct'
                ? 'P2P'
                : (st.downloadRouteKind == 'relay' ? '中继' : '');
            final tag = [if (spd.isNotEmpty) spd, if (rt.isNotEmpty) rt].join(' ');
            final connecting = downloading != null &&
                downloading.transferredBytes == BigInt.zero &&
                spd.isEmpty &&
                rt.isEmpty;
            parts.add(
              tag.isNotEmpty
                  ? '↓ $tag'
                  : (connecting ? '↓ 连接对端中…' : '↓ 下载中'),
            );
          }
          headerSubtitle = parts.join(' · ');
        } else if (sync.isOnline) {
          final onlineCount = orderedDevices.where((d) => d.online).length;
          headerSubtitle = '$onlineCount/${orderedDevices.length} 台设备在线';
        } else {
          headerSubtitle = st.lastError ?? '未连接，正在重连…';
        }

        final canClear = _tabIndex == 0
            ? completedDropCount > 0
            : (sync.isEnabled && completedSyncCount > 0);

        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.72,
          minChildSize: 0.42,
          maxChildSize: 0.94,
          builder: (ctx, scrollCtrl) => Column(
            children: [
              // Header
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 14, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '互联中心',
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
                    if (canClear)
                      IconButton(
                        tooltip: _tabIndex == 0 ? '清空互传记录' : '清空已完成',
                        icon: const Icon(Icons.cleaning_services_outlined, size: 20),
                        onPressed: () {
                          if (_tabIndex == 0) {
                            sync.clearDropHistory();
                            AioToast.show(context, '已清空互传记录（保留本地文件）');
                          } else {
                            sync.clearCompletedTransfers();
                          }
                        },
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
                        onPressed: () => widget.appState.scanLibrary(),
                      ),
                    TextButton(
                      onPressed: () {
                        Navigator.pop(ctx);
                        widget.onOpenSettings();
                      },
                      child: const Text('设置'),
                    ),
                  ],
                ),
              ),

              // Dual-Tab Segmented Switcher: [ 互传 | 同步 ]
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: _buildSegmentedTabs(
                  scheme,
                  dropBadge: activeDropCount,
                  syncBadge: activeSyncCount > 0 ? activeSyncCount : offlineSyncCount,
                  syncBadgeActive: activeSyncCount > 0,
                ),
              ),

              if (widget.updater != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: AppUpdateCard(
                    updater: widget.updater!,
                    onlyWhenAvailable: true,
                  ),
                ),

              const Divider(height: 1),

              Expanded(
                child: _tabIndex == 0
                    ? _buildQuickDropTab(ctx, scrollCtrl, scheme, dropItems)
                    : _buildLibrarySyncTab(
                        ctx,
                        scrollCtrl,
                        scheme,
                        orderedDevices,
                        sortedTasks,
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSegmentedTabs(
    ColorScheme scheme, {
    required int dropBadge,
    required int syncBadge,
    required bool syncBadgeActive,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      height: 38,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.55 : 0.65),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Expanded(
            child: _buildSegmentPill(
              selected: _tabIndex == 0,
              icon: Icons.swap_horiz_rounded,
              label: '互传',
              badgeCount: dropBadge,
              badgeColor: const Color(0xFF0A84FF),
              onTap: () {
                setState(() => _tabIndex = 0);
                widget.sync.refreshDropHistoryNow();
              },
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _buildSegmentPill(
              selected: _tabIndex == 1,
              icon: Icons.cloud_sync_outlined,
              label: '同步',
              badgeCount: syncBadge,
              badgeColor: syncBadgeActive
                  ? const Color(0xFF34C759)
                  : const Color(0xFFFF9F0A),
              onTap: () => setState(() => _tabIndex = 1),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSegmentPill({
    required bool selected,
    required IconData icon,
    required String label,
    required int badgeCount,
    required Color badgeColor,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected ? scheme.surface : Colors.transparent,
      elevation: selected ? 1 : 0,
      shadowColor: Colors.black.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onTap: onTap,
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? scheme.primary : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
                ),
              ),
              if (badgeCount > 0) ...[
                const SizedBox(width: 5),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1),
                  decoration: BoxDecoration(
                    color: badgeColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    '$badgeCount',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: badgeColor,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  // ───────────────────────────────────────────────────────────────────────────
  // Tab 0: AiO 互传 (Quick Drop)
  // ───────────────────────────────────────────────────────────────────────────

  Widget _buildQuickDropTab(
    BuildContext ctx,
    ScrollController scrollCtrl,
    ColorScheme scheme,
    List<DropTransferItem> dropItems,
  ) {
    final sync = widget.sync;
    final otherDevices = sync.otherDevices;
    final validSelected = _selectedDeviceIds
        .where((id) => otherDevices.any((d) => d.deviceId == id))
        .toSet();
    final targetDevs = validSelected.isEmpty
        ? otherDevices
        : otherDevices.where((d) => validSelected.contains(d.deviceId)).toList();
    final hasOfflineTarget = targetDevs.any((d) => !d.online);

    final canNetworkDrop = sync.isEnabled && otherDevices.isNotEmpty;

    return ListView(
      controller: scrollCtrl,
      padding: EdgeInsets.fromLTRB(
        16,
        12,
        16,
        24 + MediaQuery.viewInsetsOf(ctx).bottom,
      ),
      children: [
        if (!sync.isEnabled) ...[
          Container(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Icon(Icons.cloud_off_rounded, size: 18, color: scheme.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    dropItems.isEmpty
                        ? '连接私有云并配对多台设备后，可随时端到端加密互传文字、图片与文件'
                        : '当前处于离线模式，以下为历史接收记录',
                    style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
                  ),
                ),
                TextButton(
                  onPressed: () {
                    Navigator.pop(ctx);
                    widget.onOpenSettings();
                  },
                  child: const Text('连接云端'),
                ),
              ],
            ),
          ),
          _buildComposerCard(scheme, canNetworkDrop: false),
          const SizedBox(height: 14),
        ] else ...[
          if (otherDevices.isEmpty) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.6),
                ),
              ),
              child: Row(
                children: [
                  Icon(Icons.devices_other_rounded, size: 20, color: scheme.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '配对第二台设备后即可互传文字、图片与文件',
                      style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      widget.onOpenSettings();
                    },
                    child: const Text('去配对'),
                  ),
                ],
              ),
            ),
            _buildComposerCard(scheme, canNetworkDrop: false),
            const SizedBox(height: 14),
          ] else ...[
            QuickDropDevicePickerBar(
              otherDevices: otherDevices,
              selectedDeviceIds: validSelected,
              padding: EdgeInsets.zero,
              onChanged: (next) => setState(() => _selectedDeviceIds = next),
            ),
            if (hasOfflineTarget)
              Padding(
                padding: const EdgeInsets.only(top: 6, left: 2),
                child: Text(
                  '目标离线时会自动加密暂存，对方上线后立即直传',
                  style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                ),
              ),
            const SizedBox(height: 10),
            _buildComposerCard(scheme, canNetworkDrop: canNetworkDrop),
            const SizedBox(height: 14),
          ],
        ],

        if (dropItems.isEmpty)
          _buildEmptyDropHint(scheme)
        else ...[
          for (var i = 0; i < dropItems.length; i++) ...[
            _buildDropCard(context, dropItems[i]),
            if (i != dropItems.length - 1) const SizedBox(height: 10),
          ],
          const SizedBox(height: 14),
          Center(
            child: Text(
              Platform.isWindows
                  ? '接收的文件保存在 Library/Inbox/，可按住文件卡片直接拖出到桌面复制'
                  : '接收的文件保存在 Library/Inbox/，不混入书架',
              style: TextStyle(
                fontSize: 11.5,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildComposerCard(
    ColorScheme scheme, {
    required bool canNetworkDrop,
  }) {
    final canSend =
        !_sending && (_textCtrl.text.trim().isNotEmpty || _stagedFilePaths.isNotEmpty);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: _dropHovering
            ? scheme.primary.withValues(alpha: 0.08)
            : scheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          width: _dropHovering ? 1.8 : 1.0,
          color: _dropHovering
              ? scheme.primary
              : scheme.outlineVariant.withValues(alpha: 0.75),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_dropHovering)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: scheme.primary.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(Icons.file_download_outlined, size: 16, color: scheme.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '松手将文件添加到此处，即可互传给目标设备',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Focus(
            onKeyEvent: (_, event) {
              if (Platform.isWindows &&
                  event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.enter &&
                  !HardwareKeyboard.instance.isShiftPressed) {
                if (_textCtrl.text.trim().isNotEmpty || _stagedFilePaths.isNotEmpty) {
                  _submitComposer();
                  return KeyEventResult.handled;
                }
              }
              return KeyEventResult.ignored;
            },
            child: TextField(
              controller: _textCtrl,
              focusNode: _textFocus,
              minLines: 1,
              maxLines: 3,
              textInputAction: TextInputAction.newline,
              onChanged: (_) => setState(() {}),
              style: const TextStyle(fontSize: 13.5, height: 1.4),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 4),
                hintText: Platform.isWindows
                    ? '输入文字、链接，或直接拖入文件到这里发送…'
                    : '输入文字、链接发给其他设备…',
                hintStyle: TextStyle(
                  fontSize: 13.5,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
                ),
              ),
            ),
          ),
          if (_stagedFilePaths.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (var idx = 0; idx < _stagedFilePaths.length; idx++)
                  _buildStagedFilePill(scheme, _stagedFilePaths[idx], idx),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              if (canNetworkDrop) ...[
                _buildComposerToolChip(
                  scheme,
                  icon: Icons.content_paste_go_rounded,
                  label: '粘贴发送',
                  onTap: _sending ? null : _pasteAndSendClipboard,
                ),
                const SizedBox(width: 8),
                _buildComposerToolChip(
                  scheme,
                  icon: Icons.attach_file_rounded,
                  label: '文件/图片',
                  onTap: _sending ? null : _pickAndSendFiles,
                ),
              ],
              const Spacer(),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                onPressed: canSend ? _submitComposer : null,
                icon: _sending
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.send_rounded, size: 15),
                label: Text(
                  _stagedFilePaths.isNotEmpty
                      ? '发送 (${_stagedFilePaths.length})'
                      : '发送',
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildStagedFilePill(ColorScheme scheme, String path, int index) {
    final isImg = isQuickDropImagePath(path);
    final name = quickDropFileName(path);
    int? sizeBytes;
    try {
      sizeBytes = File(path).lengthSync();
    } catch (_) {}
    final sizeLabel = sizeBytes != null ? ' · ${formatDropBytes(sizeBytes)}' : '';
    return Container(
      constraints: const BoxConstraints(maxWidth: 240),
      padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.28)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isImg ? Icons.image_outlined : Icons.insert_drive_file_outlined,
            size: 14,
            color: scheme.primary,
          ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              '$name$sizeLabel',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: scheme.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 2),
          InkWell(
            borderRadius: BorderRadius.circular(99),
            onTap: _sending
                ? null
                : () => setState(() => _stagedFilePaths.removeAt(index)),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(
                Icons.close_rounded,
                size: 14,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildComposerToolChip(
    ColorScheme scheme, {
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
  }) {
    return Material(
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: scheme.primary),
              const SizedBox(width: 5),
              Text(
                label,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyDropHint(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 34, horizontal: 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.swap_horizontal_circle_outlined,
            size: 40,
            color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
          ),
          const SizedBox(height: 10),
          const Text(
            '跨设备加密直传',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Text(
            Platform.isWindows
                ? '直接拖拽任意文件到窗口，或在上方粘贴文字/选择文件发送；手机相册也可直接分享到「AiO 互传」。'
                : '在相册、微信或浏览器点「分享 → AiO 互传」，或在上方一键粘贴剪贴板发送给电脑与平板。',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.55,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDropCard(BuildContext context, DropTransferItem item) {
    final scheme = Theme.of(context).colorScheme;
    final isOutgoing = item.direction == 'outgoing';
    final isActive = item.state == 'transferring';
    final isWaiting = item.state == 'waiting';
    final isCompleted = item.state == 'completed';
    final isFailed = item.state == 'failed';
    final isLocalDeleted = isCompleted &&
        item.kind != 'text' &&
        widget.sync.isDropFileDeleted(item.dropId);
    final total = item.totalBytes.toInt();
    final done = item.transferredBytes.toInt();
    final ratio = total > 0 ? (done / total).clamp(0.0, 1.0) : 0.0;
    final pct = (ratio * 100).round();
    final speed = _fmtSpeed(item.speedBps);

    final onlineIds = <String>{
      for (final d in widget.sync.status.devices)
        if (d.online) d.deviceId,
    };
    final waitErr = (item.error ?? '').trim();
    final hasWaitError = isWaiting && waitErr.isNotEmpty;
    final senderOnline = onlineIds.contains(item.fromDeviceId);
    final unackedOnlineNames = <String>[];
    final unackedOfflineNames = <String>[];
    if (isOutgoing && isWaiting) {
      for (var i = 0; i < item.targetDeviceIds.length; i++) {
        final tid = item.targetDeviceIds[i];
        if (!item.ackedDeviceIds.contains(tid)) {
          final name = i < item.targetDeviceNames.length
              ? item.targetDeviceNames[i]
              : '目标设备';
          if (onlineIds.contains(tid)) {
            unackedOnlineNames.add(name);
          } else {
            unackedOfflineNames.add(name);
          }
        }
      }
    }

    final Color accent;
    final String statusText;
    if (isActive) {
      accent = _routeAccent(item.routeKind);
      statusText = (done == 0 && speed.isEmpty)
          ? '连接中'
          : '${isOutgoing ? '↑' : '↓'} $pct%';
    } else if (isWaiting) {
      if (hasWaitError) {
        accent = const Color(0xFFFF9F0A);
        statusText = '重试中';
      } else if (isOutgoing &&
          item.targetDeviceIds.length > 1 &&
          item.ackedDeviceIds.isNotEmpty) {
        accent = const Color(0xFF0A84FF);
        statusText = '已达 ${item.ackedDeviceIds.length}/${item.targetDeviceIds.length}';
      } else if (isOutgoing &&
          unackedOfflineNames.isEmpty &&
          unackedOnlineNames.isNotEmpty) {
        accent = const Color(0xFF0A84FF);
        statusText = '待接收';
      } else if (!isOutgoing && senderOnline) {
        accent = const Color(0xFF0A84FF);
        statusText = '准备接收';
      } else {
        accent = const Color(0xFFFF9F0A);
        statusText = '等待上线';
      }
    } else if (isLocalDeleted) {
      accent = scheme.onSurfaceVariant;
      statusText = '已删除';
    } else if (isCompleted) {
      accent = const Color(0xFF34C759);
      statusText = isOutgoing ? '已送达' : '已接收';
    } else {
      accent = scheme.error;
      statusText = '失败';
    }

    final peerLabel = isOutgoing
        ? '发往 ${item.targetDeviceNames.isEmpty ? '全部设备' : item.targetDeviceNames.join('、')}'
        : '来自 ${item.fromDeviceName}';
    final timeStr = _fmtShortTime(item.createdAtMs);

    String detailLine;
    if (isActive) {
      if (done == 0 && speed.isEmpty) {
        detailLine = '正在建立加密通道… · ${_fmtBytes(item.totalBytes)}';
      } else {
        final spd = speed.isNotEmpty ? ' · $speed' : '';
        detailLine = '${_fmtBytes(item.transferredBytes)} / ${_fmtBytes(item.totalBytes)}$spd';
      }
    } else if (isWaiting) {
      if (hasWaitError) {
        detailLine = '$waitErr · 将自动重试';
      } else if (isOutgoing) {
        if (unackedOfflineNames.isEmpty && unackedOnlineNames.isNotEmpty) {
          final who = unackedOnlineNames.join('、');
          detailLine = item.kind == 'text'
              ? '已推送给 $who，等待确认'
              : '已通知 $who，等待建立传输 · ${_fmtBytes(item.totalBytes)}';
        } else {
          final waitWho = unackedOfflineNames.isEmpty
              ? '目标设备'
              : unackedOfflineNames.join('、');
          detailLine = item.kind == 'text'
              ? '等待 $waitWho 上线接收'
              : '等待 $waitWho 上线后自动传输 · ${_fmtBytes(item.totalBytes)}';
        }
      } else if (senderOnline) {
        detailLine = '正在连接 ${item.fromDeviceName}… · ${_fmtBytes(item.totalBytes)}';
      } else {
        detailLine = '等待 ${item.fromDeviceName} 上线后自动接收 · ${_fmtBytes(item.totalBytes)}';
      }
    } else if (isFailed) {
      detailLine = item.error ?? '传输失败';
    } else {
      detailLine = item.kind == 'text'
          ? '$peerLabel${timeStr.isNotEmpty ? ' · $timeStr' : ''}'
          : '${_fmtBytes(item.totalBytes)} · $peerLabel${timeStr.isNotEmpty ? ' · $timeStr' : ''}';
    }

    final localPath = item.localPath;
    final hasLocalPath = localPath != null && localPath.isNotEmpty;
    final thumbFile = item.kind == 'image'
        ? widget.sync.dropThumbFile(item.dropId)
        : null;
    final File? previewFile = thumbFile ??
        ((item.kind == 'image' && hasLocalPath && !isLocalDeleted)
            ? File(localPath)
            : null);

    final canWindowsDragOut = Platform.isWindows &&
        isCompleted &&
        item.kind != 'text' &&
        hasLocalPath &&
        !isLocalDeleted;

    final card = Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isActive
              ? accent.withValues(alpha: 0.45)
              : scheme.outlineVariant.withValues(alpha: 0.72),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Leading persistent thumbnail (works even after original file is deleted) or crisp icon
              if (previewFile != null)
                GestureDetector(
                  onTap: () => _openImageViewer(item),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.file(
                      previewFile,
                      width: 48,
                      height: 48,
                      cacheWidth: 256,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => _dropTypeIconBox(item.kind, accent),
                    ),
                  ),
                )
              else
                _dropTypeIconBox(item.kind, accent),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (item.kind == 'text')
                      GestureDetector(
                        onTap: () => _showFullTextDialog(item),
                        child: Text(
                          item.textContent ?? item.title,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w500,
                            height: 1.4,
                          ),
                        ),
                      )
                    else
                      Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            detailLine,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: isFailed ? scheme.error : scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        if (canWindowsDragOut) ...[
                          const SizedBox(width: 4),
                          Tooltip(
                            message: '按住卡片可直接拖出到桌面或其他软件复制',
                            child: Icon(
                              Icons.drag_indicator_rounded,
                              size: 14,
                              color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (item.routeKind == 'direct' || item.routeKind == 'relay') ...[
                        _routePill(item.routeKind),
                        const SizedBox(width: 5),
                      ],
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: Text(
                          statusText,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (isWaiting || isActive) ...[
                    const SizedBox(height: 2),
                    if (isOutgoing || isWaiting)
                      IconButton(
                        tooltip: isOutgoing ? '取消传输' : '取消接收',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                        padding: EdgeInsets.zero,
                        icon: Icon(Icons.close_rounded, size: 16, color: scheme.onSurfaceVariant),
                        onPressed: () => _cancelDrop(item.dropId),
                      ),
                  ] else ...[
                    const SizedBox(height: 2),
                    IconButton(
                      tooltip: '移除记录',
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 15,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                      ),
                      onPressed: () => widget.sync.clearDropHistory(dropId: item.dropId),
                    ),
                  ],
                ],
              ),
            ],
          ),

          if (isActive) ...[
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: total > 0 ? ratio : null,
                minHeight: 4,
                backgroundColor: scheme.surfaceContainerHighest,
                color: accent,
              ),
            ),
          ],

          // Quick action bar on completed items (or outgoing text)
          if (isCompleted || item.kind == 'text') ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (item.kind == 'text') ...[
                  _dropActionChip(
                    scheme,
                    icon: Icons.copy_rounded,
                    label: '复制',
                    onTap: () async {
                      await Clipboard.setData(
                        ClipboardData(text: item.textContent ?? item.title),
                      );
                      if (context.mounted) {
                        AioToast.show(context, '已复制', tone: AioToastTone.success);
                      }
                    },
                  ),
                  if ((item.textContent?.length ?? 0) > 60)
                    _dropActionChip(
                      scheme,
                      icon: Icons.open_in_full_rounded,
                      label: '查看全文',
                      onTap: () => _showFullTextDialog(item),
                    ),
                ] else if (isLocalDeleted) ...[
                  if (item.kind == 'image' && thumbFile != null)
                    _dropActionChip(
                      scheme,
                      icon: Icons.visibility_outlined,
                      label: '查看预览',
                      onTap: () => _openImageViewer(item),
                    ),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 2),
                    child: Text(
                      item.kind == 'image' && thumbFile != null
                          ? '原图已删除（保留预览）'
                          : '原文件已删除（保留记录）',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                      ),
                    ),
                  ),
                ] else if (hasLocalPath) ...[
                  if (item.kind == 'image')
                    _dropActionChip(
                      scheme,
                      icon: Icons.visibility_outlined,
                      label: '查看',
                      onTap: () => _openImageViewer(item),
                    )
                  else
                    _dropActionChip(
                      scheme,
                      icon: Icons.open_in_new_rounded,
                      label: '打开',
                      onTap: () => _openLocalFile(item),
                    ),
                  if (Platform.isWindows) ...[
                    if (item.kind == 'image')
                      _dropActionChip(
                        scheme,
                        icon: Icons.open_in_new_rounded,
                        label: '系统打开',
                        onTap: () => _openLocalFile(item),
                      ),
                    _dropActionChip(
                      scheme,
                      icon: Icons.folder_open_rounded,
                      label: '所在目录',
                      onTap: () => _revealLocalFile(item),
                    ),
                  ],
                  if (Platform.isAndroid) ...[
                    if (item.kind == 'image')
                      _dropActionChip(
                        scheme,
                        icon: Icons.photo_library_outlined,
                        label: '存相册',
                        onTap: () => _saveImageToGallery(item),
                      ),
                    _dropActionChip(
                      scheme,
                      icon: Icons.share_outlined,
                      label: '分享',
                      onTap: () => _shareFileAndroid(item),
                    ),
                  ],
                ],
              ],
            ),
          ],
        ],
      ),
    );

    if (!canWindowsDragOut) return card;

    return _WindowsDraggableDropCard(
      onTriggerDragOut: () {
        final exists = widget.sync.verifyDropFileExistsOrMarkDeleted(item);
        if (!exists) {
          if (mounted) {
            AioToast.show(context, '原文件已删除，已更新记录状态', tone: AioToastTone.warning);
          }
          return;
        }
        QuickDropPlatform.startFileDrag(localPath);
      },
      child: card,
    );
  }

  Widget _dropTypeIconBox(String kind, Color accent) {
    final IconData icon;
    switch (kind) {
      case 'text':
        icon = Icons.notes_rounded;
      case 'image':
        icon = Icons.image_outlined;
      default:
        icon = Icons.insert_drive_file_outlined;
    }
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(11),
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: 20, color: accent),
    );
  }

  Widget _dropActionChip(
    ColorScheme scheme, {
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Material(
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13.5, color: scheme.primary),
              const SizedBox(width: 4),
              Text(
                label,
                style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _routePill(String routeKind) {
    final isDirect = routeKind == 'direct';
    final color = isDirect ? const Color(0xFF28A745) : const Color(0xFF0A84FF);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2.5),
      decoration: BoxDecoration(
        color: (isDirect ? const Color(0xFF34C759) : const Color(0xFF0A84FF))
            .withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Text(
        isDirect ? 'P2P' : '中继',
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }

  // ───────────────────────────────────────────────────────────────────────────
  // Tab 1: 同步 (Existing Library Sync Queue & Devices)
  // ───────────────────────────────────────────────────────────────────────────

  Widget _buildLibrarySyncTab(
    BuildContext ctx,
    ScrollController scrollCtrl,
    ColorScheme scheme,
    List<SyncDeviceInfo> orderedDevices,
    List<SyncTransferItem> sortedTasks,
  ) {
    final sync = widget.sync;
    if (!sync.isEnabled) {
      return _buildOfflineModeHint(
        ctx,
        scheme,
        description: '前往设置连接你的私有云或粘贴配对码后，这里会实时显示多端书库同步队列与下载进度。',
      );
    }

    return Column(
      children: [
        if (orderedDevices.isNotEmpty) ...[
          const SizedBox(height: 10),
          SizedBox(
            height: 36,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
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
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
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
                        deviceTypeIcon(dev),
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
          const SizedBox(height: 8),
        ],
        Expanded(
          child: sortedTasks.isEmpty
              ? _buildAllSyncedHint(scheme)
              : ListView.separated(
                  controller: scrollCtrl,
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
                  itemCount: sortedTasks.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (_, i) => _buildTaskCard(context, sortedTasks[i]),
                ),
        ),
      ],
    );
  }

  Widget _buildOfflineModeHint(
    BuildContext ctx,
    ColorScheme scheme, {
    required String description,
  }) {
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
              description,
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
                widget.onOpenSettings();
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
        final connecting =
            done == 0 && speed.isEmpty && task.routeKind.isEmpty;
        statusBadge = connecting ? '连接中' : '↓ $pct%';
        final src =
            task.sourceDevice.isNotEmpty ? ' · 来自 ${task.sourceDevice}' : '';
        final spd = speed.isNotEmpty ? ' · $speed' : '';
        detailLine = connecting
            ? '正在连接 ${task.sourceDevice.isNotEmpty ? task.sourceDevice : '对端'} · ${_fmtBytes(task.totalBytes)}'
            : '${_fmtBytes(task.transferredBytes)} / ${_fmtBytes(task.totalBytes)}$spd$src';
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
                _routePill(task.routeKind),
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
                  onPressed: widget.sync.triggerNow,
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

class _QuickDropImageViewerPage extends StatelessWidget {
  final String title;
  final String filePath;
  final bool isPreviewOnly;
  final VoidCallback? onSaveGallery;
  final VoidCallback? onOpenSystem;
  final VoidCallback? onRevealFolder;

  const _QuickDropImageViewerPage({
    required this.title,
    required this.filePath,
    this.isPreviewOnly = false,
    this.onSaveGallery,
    this.onOpenSystem,
    this.onRevealFolder,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black.withValues(alpha: 0.72),
        foregroundColor: Colors.white,
        title: Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15),
        ),
        actions: [
          if (!isPreviewOnly && onSaveGallery != null)
            IconButton(
              tooltip: '保存到相册',
              icon: const Icon(Icons.save_alt_rounded),
              onPressed: onSaveGallery,
            ),
          if (!isPreviewOnly && onRevealFolder != null)
            IconButton(
              tooltip: '打开所在目录',
              icon: const Icon(Icons.folder_open_rounded),
              onPressed: onRevealFolder,
            ),
          if (!isPreviewOnly && onOpenSystem != null)
            IconButton(
              tooltip: '系统打开',
              icon: const Icon(Icons.open_in_new_rounded),
              onPressed: onOpenSystem,
            ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: InteractiveViewer(
              minScale: 0.5,
              maxScale: 5.0,
              child: Image.file(
                File(filePath),
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => const Text(
                  '无法加载图片',
                  style: TextStyle(color: Colors.white70),
                ),
              ),
            ),
          ),
          if (isPreviewOnly)
            Positioned(
              left: 0,
              right: 0,
              bottom: MediaQuery.paddingOf(context).bottom + 24,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.68),
                    borderRadius: BorderRadius.circular(99),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.18),
                    ),
                  ),
                  child: const Text(
                    '原图已删除 · 当前为历史预览图',
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// WeChat-style Windows drag-out wrapper for completed local Quick Drop file cards:
/// holding the primary mouse button and dragging >= 8px starts a native OLE
/// `DoDragDrop(DROPEFFECT_COPY)` so users can drop the file straight onto the
/// Windows Desktop, File Explorer, or chat apps while keeping normal clicks intact.
class _WindowsDraggableDropCard extends StatefulWidget {
  final VoidCallback onTriggerDragOut;
  final Widget child;

  const _WindowsDraggableDropCard({
    required this.onTriggerDragOut,
    required this.child,
  });

  @override
  State<_WindowsDraggableDropCard> createState() =>
      _WindowsDraggableDropCardState();
}

class _WindowsDraggableDropCardState extends State<_WindowsDraggableDropCard> {
  static const double _kDragThresholdPx = 8.0;
  Offset? _downPos;
  bool _dragTriggered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (e) {
          if (e.kind == PointerDeviceKind.mouse &&
              (e.buttons & kPrimaryMouseButton) != 0) {
            _downPos = e.position;
            _dragTriggered = false;
          }
        },
        onPointerMove: (e) {
          if (_downPos == null || _dragTriggered) return;
          if ((e.buttons & kPrimaryMouseButton) == 0) {
            _downPos = null;
            return;
          }
          if ((e.position - _downPos!).distance >= _kDragThresholdPx) {
            _dragTriggered = true;
            _downPos = null;
            widget.onTriggerDragOut();
          }
        },
        onPointerUp: (_) {
          _downPos = null;
          _dragTriggered = false;
        },
        onPointerCancel: (_) {
          _downPos = null;
          _dragTriggered = false;
        },
        child: widget.child,
      ),
    );
  }
}
