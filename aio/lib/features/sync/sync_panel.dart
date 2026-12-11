import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/features/sync/qr_code_dialog.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/sync.dart';

class SyncPanel extends StatelessWidget {
  final AioAppState appState;
  final SyncController sync;

  const SyncPanel({
    super.key,
    required this.appState,
    required this.sync,
  });

  String _formatHost(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return url;
    return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  }

  String _friendlyError(Object e) {
    var msg = e.toString().trim();
    msg = msg.replaceFirst(RegExp(r'^Exception:\s*'), '');
    final anyhowMatch =
        RegExp(r'^(?:AnyhowException|PanicException)\((.*)\)$', dotAll: true)
            .firstMatch(msg);
    if (anyhowMatch != null) {
      msg = anyhowMatch.group(1) ?? msg;
    }
    final btIdx = msg.indexOf('Backtrace');
    if (btIdx > 0) {
      msg = msg.substring(0, btIdx).trim();
    }
    return msg.trim();
  }

  String _formatCategories(List<String> cats) {
    final names = <String>[];
    if (cats.contains('novel')) names.add('小说');
    if (cats.contains('comic')) names.add('漫画');
    if (cats.contains('music')) names.add('音乐');
    return names.isEmpty ? '未订阅' : names.join(' · ');
  }

  static IconData _deviceIcon(SyncDeviceInfo dev) {
    final t = dev.deviceType.isNotEmpty
        ? dev.deviceType
        : (dev.deviceId.startsWith('win_') ? 'pc' : 'phone');
    switch (t) {
      case 'pc':
        return Icons.computer_rounded;
      case 'tablet':
        return Icons.tablet_android_rounded;
      default:
        return Icons.smartphone_rounded;
    }
  }

  static Color _routeColor(String kind) {
    if (kind == 'direct') return const Color(0xFF34C759);
    if (kind == 'relay') return const Color(0xFF0A84FF);
    return const Color(0xFF32ADE6);
  }

  Future<void> _renameSelfDialog(BuildContext context) async {
    final ctrl = TextEditingController(text: appState.device.deviceName);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text('重命名本机', style: TextStyle(fontSize: 18)),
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
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (result != null) {
      await sync.renameSelfDevice(result);
    }
  }

  String _formatLastSeen(int lastSeenMs) {
    if (lastSeenMs <= 0) return '未知';
    final dt = DateTime.fromMillisecondsSinceEpoch(lastSeenMs);
    final diff = DateTime.now().difference(dt);
    if (diff.inSeconds < 60) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24) return '${diff.inHours} 小时前';
    final mm = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    return '$mm-$dd $hh:$mi';
  }

  String _formatExactTime(int lastSeenMs) {
    if (lastSeenMs <= 0) return '未知';
    final dt = DateTime.fromMillisecondsSinceEpoch(lastSeenMs);
    final mm = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    return '$mm-$dd $hh:$mi';
  }

  Future<void> _scanAndJoin(BuildContext context) async {
    try {
      final scanned = await QrScannerBridge.scan();
      if (scanned == null || scanned.trim().isEmpty) return;
      await sync.connectWithPairingCode(scanned.trim());
      if (context.mounted) {
        AioToast.show(context, '配对成功', tone: AioToastTone.success);
      }
    } catch (e) {
      if (context.mounted) {
        AioToast.show(
          context,
          '扫码配对失败：${_friendlyError(e)}',
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
    }
  }

  Future<void> _showConnectServerDialog(BuildContext context) async {
    final serverCtrl = TextEditingController(text: appState.device.syncServerUrl);
    final relayCtrl = TextEditingController(text: appState.device.syncRelayUrl);
    final keyCtrl = TextEditingController(text: appState.device.familyKey);
    bool showAdvanced = false;
    bool testing = false;
    bool connecting = false;
    String? testMsg;
    bool? testOk;
    String? errorMsg;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            scrollable: true,
            insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Row(
              children: [
                Icon(Icons.cloud_outlined, color: Color(0xFF0A84FF), size: 22),
                SizedBox(width: 10),
                Text('连接服务器', style: TextStyle(fontSize: 18)),
              ],
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: serverCtrl,
                    decoration: InputDecoration(
                      labelText: '协调服务器',
                      hintText: 'http://IP:18443',
                      border: const OutlineInputBorder(),
                      isDense: true,
                      suffixIcon: IconButton(
                        tooltip: '粘贴',
                        icon: const Icon(Icons.content_paste_rounded, size: 18),
                        onPressed: () async {
                          final clip = await Clipboard.getData('text/plain');
                          if (clip?.text != null &&
                              clip!.text!.trim().isNotEmpty) {
                            serverCtrl.text = clip.text!.trim();
                            setModalState(() => errorMsg = null);
                          }
                        },
                      ),
                    ),
                    onChanged: (_) {
                      if (relayCtrl.text.trim().isEmpty) {
                        setModalState(() {});
                      }
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: relayCtrl,
                    decoration: InputDecoration(
                      labelText: '中继地址（留空自动）',
                      hintText: SyncController.deriveDefaultRelayUrl(serverCtrl.text)
                              .isNotEmpty
                          ? SyncController.deriveDefaultRelayUrl(serverCtrl.text)
                          : 'http://IP:18444',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () =>
                        setModalState(() => showAdvanced = !showAdvanced),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            showAdvanced
                                ? Icons.expand_less_rounded
                                : Icons.expand_more_rounded,
                            size: 18,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '自定义密钥',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (showAdvanced) ...[
                    const SizedBox(height: 8),
                    TextField(
                      controller: keyCtrl,
                      decoration: const InputDecoration(
                        labelText: '主密钥（留空自动生成）',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ],
                  if (testMsg != null) ...[
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: (testOk == true
                                ? const Color(0xFF34C759)
                                : scheme.error)
                            .withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        testMsg!,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: testOk == true
                              ? const Color(0xFF28A745)
                              : scheme.error,
                        ),
                      ),
                    ),
                  ],
                  if (errorMsg != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      errorMsg!,
                      style: TextStyle(fontSize: 12.5, color: scheme.error),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: connecting ? null : () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              OutlinedButton(
                onPressed: (testing || connecting)
                    ? null
                    : () async {
                        setModalState(() {
                          testing = true;
                          testMsg = null;
                          errorMsg = null;
                        });
                        try {
                          final info = await sync.testServer(
                            serverCtrl.text,
                            relayCtrl.text,
                          );
                          setModalState(() {
                            testOk = info.coordinatorOk && info.relayOk;
                            testMsg = info.message;
                          });
                        } catch (e) {
                          setModalState(() {
                            testOk = false;
                            testMsg = _friendlyError(e);
                          });
                        } finally {
                          setModalState(() => testing = false);
                        }
                      },
                child: Text(testing ? '检测中…' : '测试'),
              ),
              FilledButton(
                onPressed: connecting
                    ? null
                    : () async {
                        setModalState(() {
                          connecting = true;
                          errorMsg = null;
                        });
                        try {
                          await sync.connectManual(
                            serverUrl: serverCtrl.text,
                            relayUrl: relayCtrl.text,
                            familyKey: keyCtrl.text,
                          );
                          if (ctx.mounted) Navigator.pop(ctx);
                          if (context.mounted) {
                            AioToast.show(
                              context,
                              '已连接',
                              tone: AioToastTone.success,
                            );
                          }
                        } catch (e) {
                          setModalState(() {
                            errorMsg = _friendlyError(e);
                          });
                        } finally {
                          if (ctx.mounted) {
                            setModalState(() => connecting = false);
                          }
                        }
                      },
                child: Text(connecting ? '连接中…' : '连接'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _showJoinPairingDialog(BuildContext context) async {
    final codeCtrl = TextEditingController();
    bool joining = false;
    String? errorMsg;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            scrollable: true,
            insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Row(
              children: [
                Icon(Icons.qr_code_2_rounded, color: Color(0xFF0A84FF), size: 22),
                SizedBox(width: 10),
                Text('配对加入', style: TextStyle(fontSize: 18)),
              ],
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: codeCtrl,
                    minLines: 2,
                    maxLines: 3,
                    style: const TextStyle(fontSize: 12.5, height: 1.4),
                    decoration: const InputDecoration(
                      labelText: '配对码',
                      hintText: 'aio://pair?s=...&r=...&k=...',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (QrScannerBridge.isSupported)
                        TextButton.icon(
                          onPressed: joining
                              ? null
                              : () async {
                                  try {
                                    final scanned = await QrScannerBridge.scan();
                                    if (scanned != null &&
                                        scanned.trim().isNotEmpty) {
                                      codeCtrl.text = scanned.trim();
                                      setModalState(() => errorMsg = null);
                                    }
                                  } catch (e) {
                                    setModalState(
                                      () => errorMsg = _friendlyError(e),
                                    );
                                  }
                                },
                          icon: const Icon(Icons.qr_code_scanner_rounded, size: 16),
                          label: const Text('扫码'),
                        ),
                      TextButton.icon(
                        onPressed: () async {
                          final clip = await Clipboard.getData('text/plain');
                          if (clip?.text != null && clip!.text!.trim().isNotEmpty) {
                            codeCtrl.text = clip.text!.trim();
                            setModalState(() => errorMsg = null);
                          }
                        },
                        icon: const Icon(Icons.content_paste_rounded, size: 16),
                        label: const Text('粘贴'),
                      ),
                    ],
                  ),
                  if (errorMsg != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      errorMsg!,
                      style: TextStyle(fontSize: 12.5, color: scheme.error),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: joining ? null : () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: joining
                    ? null
                    : () async {
                        setModalState(() {
                          joining = true;
                          errorMsg = null;
                        });
                        try {
                          await sync.connectWithPairingCode(codeCtrl.text);
                          if (ctx.mounted) Navigator.pop(ctx);
                          if (context.mounted) {
                            AioToast.show(
                              context,
                              '配对成功',
                              tone: AioToastTone.success,
                            );
                          }
                        } catch (e) {
                          setModalState(() {
                            errorMsg = _friendlyError(e);
                          });
                        } finally {
                          if (ctx.mounted) {
                            setModalState(() => joining = false);
                          }
                        }
                      },
                child: Text(joining ? '连接中…' : '加入'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _confirmDisconnect(BuildContext context) async {
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('断开云同步？'),
        content: const Text('本地文件与阅读进度均保留在本地。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx, 'deregister'),
            child: const Text('注销本机'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'pause'),
            child: const Text('仅断开'),
          ),
        ],
      ),
    );
    if (choice == 'pause') {
      await sync.disconnect(forgetConfig: false);
    } else if (choice == 'deregister') {
      await sync.disconnect(forgetConfig: true);
    }
  }

  Future<void> _showPairingCode(BuildContext context) async {
    final uri = sync.buildPairingUri();
    if (uri.isEmpty) return;
    await QrCodePairingDialog.show(context, uri);
  }

  Future<void> _confirmRemoveDevice(
    BuildContext context,
    SyncDeviceInfo dev,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('注销「${dev.name}」？'),
        content: Text(
          '最近联络：${dev.online ? '当前在线' : _formatExactTime(dev.lastSeenMs)}\n将从云端移除该设备记录，不影响其本地文件。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('注销'),
          ),
        ],
      ),
    );
    if (ok == true) {
      try {
        await sync.removeDevice(dev.deviceId);
        if (context.mounted) {
          AioToast.show(
            context,
            '已注销 ${dev.name}',
            tone: AioToastTone.success,
          );
        }
      } catch (e) {
        if (context.mounted) {
          AioToast.show(
            context,
            '注销失败：${_friendlyError(e)}',
            tone: AioToastTone.error,
            duration: const Duration(milliseconds: 2800),
          );
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final d = appState.device;
        final st = sync.status;

        if (!d.syncEnabled) {
          return Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: scheme.outline,
                        ),
                      ),
                      const SizedBox(width: 10),
                      const Text(
                        '未连接',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 14.5,
                        ),
                      ),
                    ],
                  ),
                  if (sync.revokedNotice != null &&
                      sync.revokedNotice!.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFF9F0A).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        sync.revokedNotice!,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFFD97706),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: sync.isBusy
                            ? null
                            : () => _showConnectServerDialog(context),
                        icon: const Icon(Icons.cloud_outlined, size: 18),
                        label: const Text('连接服务器'),
                      ),
                      if (QrScannerBridge.isSupported)
                        FilledButton.tonalIcon(
                          onPressed: sync.isBusy
                              ? null
                              : () => _scanAndJoin(context),
                          icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                          label: const Text('扫码加入'),
                        ),
                      OutlinedButton.icon(
                        onPressed: sync.isBusy
                            ? null
                            : () => _showJoinPairingDialog(context),
                        icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                        label: const Text('配对码'),
                      ),
                      if (d.hasCloudConfig)
                        OutlinedButton.icon(
                          onPressed: sync.isBusy
                              ? null
                              : () async {
                                  try {
                                    await sync.connectManual(
                                      serverUrl: d.syncServerUrl,
                                      relayUrl: d.syncRelayUrl,
                                      familyKey: d.familyKey,
                                    );
                                  } catch (e) {
                                    if (context.mounted) {
                                      AioToast.show(
                                        context,
                                        '重连失败：${_friendlyError(e)}',
                                        tone: AioToastTone.error,
                                        duration:
                                            const Duration(milliseconds: 2800),
                                      );
                                    }
                                  }
                                },
                          icon: const Icon(Icons.link_rounded, size: 18),
                          label: Text('重连 ${_formatHost(d.syncServerUrl)}'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          );
        }

        // Connected view — strictly aligned with Duo Interconnect Ring semantics
        final isUploading = sync.isUploading;
        final isDownloading = sync.isDownloading;
        final isTransferring = isUploading || isDownloading;
        final orderedDevices = List<SyncDeviceInfo>.from(st.devices)
          ..sort((a, b) {
            final c = a.registeredAtMs.compareTo(b.registeredAtMs);
            if (c != 0) return c;
            return a.deviceId.compareTo(b.deviceId);
          });

        final Color dotColor;
        final String phaseLabel;
        final String? routeTag;
        if (isUploading && isDownloading) {
          dotColor = const Color(0xFF0A84FF);
          phaseLabel = '↑↓ 双向传输中';
          routeTag = null;
        } else if (isUploading) {
          dotColor = _routeColor(st.uploadRouteKind);
          phaseLabel = '↑ 上传中';
          routeTag = st.uploadRouteKind == 'direct'
              ? 'P2P'
              : (st.uploadRouteKind == 'relay' ? '中继' : null);
        } else if (isDownloading) {
          dotColor = _routeColor(st.downloadRouteKind);
          phaseLabel = '↓ 下载中';
          routeTag = st.downloadRouteKind == 'direct'
              ? 'P2P'
              : (st.downloadRouteKind == 'relay' ? '中继' : null);
        } else if (st.wsConnected) {
          dotColor = const Color(0xFF34C759);
          phaseLabel = '在线';
          routeTag = null;
        } else {
          dotColor = const Color(0xFFFF453A);
          phaseLabel = st.phase == 'error' ? '未连接' : '重连中…';
          routeTag = null;
        }

        return Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (isTransferring)
                      Icon(
                        isUploading && isDownloading
                            ? Icons.swap_vert_rounded
                            : (isUploading
                                ? Icons.arrow_upward_rounded
                                : Icons.arrow_downward_rounded),
                        size: 16,
                        color: dotColor,
                      )
                    else
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: dotColor,
                        ),
                      ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              phaseLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 14.5,
                              ),
                            ),
                          ),
                          if (routeTag != null) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: dotColor.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                routeTag,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: dotColor,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    Text(
                      _formatHost(d.syncServerUrl),
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                if (st.lastError != null && st.lastError!.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: scheme.error.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      st.lastError!,
                      style: TextStyle(fontSize: 12, color: scheme.error),
                    ),
                  ),
                ],
                if (st.warning != null && st.warning!.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFF9F0A).withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      st.warning!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFFD97706),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: () => _showPairingCode(context),
                      icon: const Icon(Icons.qr_code_2_rounded, size: 17),
                      label: const Text('配对码'),
                    ),
                    OutlinedButton.icon(
                      onPressed: sync.triggerNow,
                      icon: const Icon(Icons.sync_rounded, size: 17),
                      label: const Text('立即同步'),
                    ),
                    TextButton.icon(
                      onPressed: sync.isBusy
                          ? null
                          : () => _confirmDisconnect(context),
                      icon: const Icon(Icons.link_off_rounded, size: 17),
                      label: const Text('断开'),
                    ),
                  ],
                ),
                if (orderedDevices.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  const Divider(),
                  const SizedBox(height: 8),
                  Text(
                    '设备 (${orderedDevices.where((x) => x.online).length}/${orderedDevices.length})',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final dev in orderedDevices) _buildDeviceRow(context, dev),
                ],
                if (st.pendingOfflineItems.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0A84FF).withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '${st.pendingOfflineItems.length} 项待源设备上线',
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: Color(0xFF0A84FF),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildDeviceRow(BuildContext context, SyncDeviceInfo dev) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Icon(
            _deviceIcon(dev),
            size: 18,
            color: dev.online ? const Color(0xFF0A84FF) : scheme.outline,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        dev.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    if (dev.isSelf) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '本机',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(width: 2),
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () => _renameSelfDialog(context),
                        child: Padding(
                          padding: const EdgeInsets.all(3),
                          child: Icon(
                            Icons.edit_outlined,
                            size: 13.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                Text(
                  dev.online
                      ? _formatCategories(dev.subscribedCategories)
                      : '${_formatCategories(dev.subscribedCategories)} · 最近联络 ${_formatLastSeen(dev.lastSeenMs)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Row(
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
              Text(
                dev.online ? '在线' : '离线',
                style: TextStyle(
                  fontSize: 12,
                  color: dev.online
                      ? const Color(0xFF28A745)
                      : scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: dev.isSelf ? '断开 / 注销本机' : '注销设备',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(
                  minWidth: 28,
                  minHeight: 28,
                ),
                padding: EdgeInsets.zero,
                icon: Icon(
                  Icons.close_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                onPressed: dev.isSelf
                    ? () => _confirmDisconnect(context)
                    : () => _confirmRemoveDevice(context, dev),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
