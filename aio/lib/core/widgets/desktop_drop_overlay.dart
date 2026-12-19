import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/widgets/aio_brand_icon.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/features/sync/quick_drop_picker_sheet.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

/// High-priority drop interceptor registered by open modal sheets (e.g., `SyncQueueSheet`
/// or `QuickDropPickerSheet`) so dragging files while a modal is visible routes into the
/// active modal instead of falling through to the background library importer.
class DesktopDropModalInterceptor {
  final bool Function(List<String> paths) onDrop;
  final ValueChanged<bool>? onDraggingChanged;
  final String? overlayTitle;
  final String? overlaySubtitle;

  const DesktopDropModalInterceptor({
    required this.onDrop,
    this.onDraggingChanged,
    this.overlayTitle,
    this.overlaySubtitle,
  });
}

/// Listens for native Windows OLE drag-and-drop events and handles smart media import
/// as well as instant AiO 互传 for arbitrary non-library files.
/// On non-Windows platforms this widget is a zero-cost transparent pass-through.
class DesktopDropHost extends StatefulWidget {
  final AioAppState appState;
  final SyncController? sync;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenDropCenter;
  final bool Function(List<String> paths)? onInterceptDrop;
  final String? customDropTitle;
  final String? customDropSubtitle;
  final Widget child;

  static final List<DesktopDropModalInterceptor> _modalInterceptors = [];

  static DesktopDropModalInterceptor? get activeModalInterceptor =>
      _modalInterceptors.isEmpty ? null : _modalInterceptors.last;

  static void pushModalInterceptor(DesktopDropModalInterceptor interceptor) {
    _modalInterceptors.remove(interceptor);
    _modalInterceptors.add(interceptor);
  }

  static void popModalInterceptor(DesktopDropModalInterceptor interceptor) {
    final wasTop = _modalInterceptors.isNotEmpty &&
        identical(_modalInterceptors.last, interceptor);
    _modalInterceptors.remove(interceptor);
    if (wasTop) {
      interceptor.onDraggingChanged?.call(false);
    }
  }

  const DesktopDropHost({
    super.key,
    required this.appState,
    this.sync,
    this.onOpenSettings,
    this.onOpenDropCenter,
    this.onInterceptDrop,
    this.customDropTitle,
    this.customDropSubtitle,
    required this.child,
  });

  @override
  State<DesktopDropHost> createState() => _DesktopDropHostState();
}

class _DesktopDropHostState extends State<DesktopDropHost> {
  static const _channel = MethodChannel('com.aio.media.aio/desktop_drop');
  bool _dragging = false;
  bool _importing = false;

  @override
  void initState() {
    super.initState();
    if (Platform.isWindows) {
      _channel.setMethodCallHandler(_handleNativeDrop);
    }
  }

  @override
  void dispose() {
    if (Platform.isWindows) {
      _channel.setMethodCallHandler(null);
    }
    super.dispose();
  }

  Future<void> _handleNativeDrop(MethodCall call) async {
    if (!mounted) return;
    final modal = DesktopDropHost.activeModalInterceptor;
    switch (call.method) {
      case 'dragEnter':
        modal?.onDraggingChanged?.call(true);
        setState(() => _dragging = true);
      case 'dragLeave':
        modal?.onDraggingChanged?.call(false);
        setState(() => _dragging = false);
      case 'drop':
        modal?.onDraggingChanged?.call(false);
        setState(() => _dragging = false);
        final raw = call.arguments as List<dynamic>? ?? const [];
        final paths = raw.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
        if (paths.isNotEmpty) {
          await _processDrop(paths);
        }
    }
  }

  Future<void> _processDrop(List<String> paths) async {
    final modal = DesktopDropHost.activeModalInterceptor;
    if (modal != null) {
      modal.onDrop(paths);
      return;
    }
    if (_importing) return;
    final interceptor = widget.onInterceptDrop;
    if (interceptor != null) {
      final handled = interceptor(paths);
      if (!handled && mounted) {
        AioToast.show(
          context,
          '请拖入 .txt / .md 小说原稿，或漫画文件夹 / .zip / .7z / .cbz 压缩包',
          tone: AioToastTone.warning,
        );
      }
      return;
    }
    final currentRoot = widget.appState.resolvedLibraryRootPath;

    // 1. If no library root configured yet and a single folder is dropped -> set it as root!
    if (currentRoot.isEmpty && paths.length == 1 && Directory(paths.first).existsSync()) {
      await widget.appState.setLibraryRoot(paths.first);
      if (mounted) {
        AioToast.show(
          context,
          '已将该目录设为本地媒体库：${paths.first}',
          tone: AioToastTone.success,
        );
      }
      return;
    }

    if (currentRoot.isEmpty) {
      if (mounted) {
        AioToast.show(
          context,
          '请先拖入一个文件夹作为本地媒体库根目录，或在设置中选择目录',
          tone: AioToastTone.warning,
        );
      }
      return;
    }

    // 1b. State-driven Vault Import: when Local Encrypted Vault is unlocked, ALL dropped
    // media files/folders encrypt straight into `.aio_vault/` and NEVER touch Public Library!
    if (widget.appState.isVaultUnlocked) {
      await _processVaultDrop(paths);
      return;
    }

    // 2. Inspect dropped items via Rust
    DropInspectResult preview;
    try {
      preview = await rust.classifyDroppedPaths(paths: paths);
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          '无法读取拖入内容：$e',
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
      return;
    }

    if (!mounted) return;

    // 3. If user dropped a full library root folder (has .sync-root or Music/Novels/Comics)
    if (preview.isLibraryRootCandidate) {
      final action = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('检测到完整媒体库目录'),
          content: Text('「${paths.first}」看起来是一个标准媒体库目录，希望如何处理？'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            OutlinedButton(
              onPressed: () => Navigator.pop(ctx, 'import'),
              child: const Text('导入里面的文件'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, 'switch'),
              child: const Text('切换为当前媒体库'),
            ),
          ],
        ),
      );
      if (action == 'switch') {
        await widget.appState.setLibraryRoot(paths.first);
        return;
      } else if (action != 'import') {
        return;
      }
    }

    final totalRecognized =
        preview.musicCount + preview.novelCount + preview.comicCount;
    final regularFiles =
        paths.where((p) => File(p).existsSync()).toList(growable: false);

    if (totalRecognized == 0) {
      if (regularFiles.isNotEmpty && widget.sync != null) {
        if (!mounted) return;
        await QuickDropPickerSheet.show(
          context,
          sync: widget.sync!,
          onOpenSettings: widget.onOpenSettings ?? () {},
          onOpenDropCenter: widget.onOpenDropCenter,
          filePaths: regularFiles,
        );
        return;
      }
      if (mounted) {
        AioToast.show(
          context,
          '未识别到可导入的书库文件（暂不支持直接互传文件夹）',
          tone: AioToastTone.warning,
        );
      }
      return;
    }

    // 4. Respect local-only desktopDropBehavior ('ask' on first time, or 'copy' / 'move')
    final behavior = widget.appState.device.desktopDropBehavior;
    bool moveFiles;
    if (behavior == 'copy') {
      moveFiles = false;
    } else if (behavior == 'move') {
      moveFiles = true;
    } else {
      final choice = await _showDropChoiceDialog(
        preview,
        canQuickDrop: widget.sync != null && regularFiles.isNotEmpty,
      );
      if (choice == null) return;
      if (choice.quickDrop) {
        if (!mounted || widget.sync == null) return;
        await QuickDropPickerSheet.show(
          context,
          sync: widget.sync!,
          onOpenSettings: widget.onOpenSettings ?? () {},
          onOpenDropCenter: widget.onOpenDropCenter,
          filePaths: regularFiles,
        );
        return;
      }
      moveFiles = choice.moveFiles;
      if (choice.remember) {
        await widget.appState.updateDevice(
          widget.appState.device.copyWith(
            desktopDropBehavior: moveFiles ? 'move' : 'copy',
          ),
        );
      }
    }

    // 5. Execute import via Rust and refresh library
    setState(() => _importing = true);
    try {
      final summary = await rust.importDroppedPaths(
        rootPath: currentRoot,
        paths: paths,
        moveFiles: moveFiles,
      );
      await widget.appState.scanLibrary();
      if (mounted) {
        final parts = <String>[];
        if (summary.importedMusic > 0) parts.add('${summary.importedMusic} 项音乐');
        if (summary.importedNovels > 0) parts.add('${summary.importedNovels} 项图书');
        if (summary.importedComics > 0) parts.add('${summary.importedComics} 项漫画');
        final verb = moveFiles ? '移动' : '复制';
        final msg = parts.isEmpty
            ? '文件已在当前媒体库中，无需重复导入'
            : '已$verb导入：${parts.join(' · ')}';
        AioToast.show(
          context,
          msg,
          tone: parts.isEmpty ? AioToastTone.neutral : AioToastTone.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          '导入失败：$e',
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _processVaultDrop(List<String> paths) async {
    DropInspectResult preview;
    try {
      preview = await rust.classifyDroppedPaths(paths: paths);
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          '无法读取拖入内容：$e',
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
      return;
    }
    if (!mounted) return;

    final totalRecognized =
        preview.musicCount + preview.novelCount + preview.comicCount;
    if (totalRecognized == 0) {
      AioToast.show(
        context,
        '未识别到可加密导入隐私空间的图书、漫画或音乐',
        tone: AioToastTone.warning,
      );
      return;
    }

    final behavior = widget.appState.device.desktopDropBehavior;
    bool moveFiles;
    if (behavior == 'copy') {
      moveFiles = false;
    } else if (behavior == 'move') {
      moveFiles = true;
    } else {
      final choice = await _showDropChoiceDialog(
        preview,
        canQuickDrop: false,
        forVault: true,
      );
      if (choice == null) return;
      moveFiles = choice.moveFiles;
      if (choice.remember) {
        await widget.appState.updateDevice(
          widget.appState.device.copyWith(
            desktopDropBehavior: moveFiles ? 'move' : 'copy',
          ),
        );
      }
    }

    setState(() => _importing = true);
    try {
      final summary = await widget.appState.importPathsToVault(
        paths,
        moveFiles: moveFiles,
      );
      if (mounted) {
        final parts = <String>[];
        if (summary.importedMusic > 0) parts.add('${summary.importedMusic} 项音乐');
        if (summary.importedNovels > 0) parts.add('${summary.importedNovels} 项图书');
        if (summary.importedComics > 0) parts.add('${summary.importedComics} 项漫画');
        final verb = moveFiles ? '移动并加密导入' : '加密导入';
        AioToast.show(
          context,
          parts.isEmpty ? '未导入任何新项目' : '已$verb隐私空间：${parts.join(' · ')}',
          tone: parts.isEmpty ? AioToastTone.neutral : AioToastTone.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          '隐私导入失败：$e',
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<_DropChoice?> _showDropChoiceDialog(
    DropInspectResult preview, {
    required bool canQuickDrop,
    bool forVault = false,
  }) async {
    bool remember = true;
    final parts = <String>[];
    if (preview.novelCount > 0) {
      parts.add(forVault
          ? '${preview.novelCount} 项图书 → 隐私空间（加密）'
          : '${preview.novelCount} 项图书 → Novels/');
    }
    if (preview.comicCount > 0) {
      parts.add(forVault
          ? '${preview.comicCount} 项漫画 → 隐私空间（加密）'
          : '${preview.comicCount} 项漫画 → Comics/');
    }
    if (preview.musicCount > 0) {
      parts.add(forVault
          ? '${preview.musicCount} 项音乐 → 隐私空间（加密）'
          : '${preview.musicCount} 项音乐 → Music/');
    }

    return showDialog<_DropChoice>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Row(
              children: [
                if (forVault)
                  const Icon(Icons.lock_open_rounded, size: 22, color: Color(0xFFFF9F0A))
                else
                  const AioBrandIcon(size: 22),
                const SizedBox(width: 10),
                Text(
                  forVault ? '加密导入隐私空间（不同步）' : '导入到本地媒体库',
                  style: const TextStyle(fontSize: 18),
                ),
              ],
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final line in parts)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Text(
                              '• $line',
                              style: const TextStyle(fontSize: 13.5),
                            ),
                          ),
                        if (preview.ignoredCount > 0)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '已忽略 ${preview.ignoredCount} 个非媒体文件',
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: remember,
                    onChanged: (v) => setModalState(() => remember = v ?? true),
                    title: const Text(
                      '记住此选择（仅本机生效，可在设置中修改）',
                      style: TextStyle(fontSize: 13),
                    ),
                  ),
                  if (canQuickDrop) ...[
                    const SizedBox(height: 4),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () => Navigator.pop(
                          ctx,
                          const _DropChoice(
                            moveFiles: false,
                            remember: false,
                            quickDrop: true,
                          ),
                        ),
                        icon: const Icon(Icons.swap_horiz_rounded, size: 17),
                        label: const Text(
                          '改为互传给其他设备',
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              OutlinedButton.icon(
                onPressed: () => Navigator.pop(
                  ctx,
                  _DropChoice(moveFiles: true, remember: remember),
                ),
                icon: const Icon(Icons.drive_file_move_outlined, size: 18),
                label: const Text('移动进去'),
              ),
              FilledButton.icon(
                onPressed: () => Navigator.pop(
                  ctx,
                  _DropChoice(moveFiles: false, remember: remember),
                ),
                icon: const Icon(Icons.file_copy_outlined, size: 18),
                label: const Text('复制进去'),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows) return widget.child;
    final scheme = Theme.of(context).colorScheme;
    final hasRoot = widget.appState.device.libraryRootPath.isNotEmpty;
    final modal = DesktopDropHost.activeModalInterceptor;
    final inVault = modal == null && widget.appState.isVaultUnlocked;
    final accent = inVault ? const Color(0xFFFF9F0A) : const Color(0xFF0A84FF);

    return Stack(
      children: [
        widget.child,
        if (_dragging || _importing)
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedOpacity(
                opacity: (_dragging || _importing) ? 1.0 : 0.0,
                duration: AioMotion.fast,
                child: Container(
                  color: scheme.surface.withValues(alpha: 0.84),
                  padding: const EdgeInsets.all(24),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(
                        color: accent,
                        width: 2.2,
                      ),
                      color: accent.withValues(alpha: 0.06),
                    ),
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_importing)
                            SizedBox(
                              width: 36,
                              height: 36,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                                color: accent,
                              ),
                            )
                          else if (inVault)
                            Icon(Icons.lock_open_rounded, size: 46, color: accent)
                          else
                            const AioBrandIcon(size: 46),
                          const SizedBox(height: 16),
                          Text(
                            _importing
                                ? (inVault
                                    ? '正在加密写入本机隐私空间…'
                                    : '正在整理归位到本地目录…')
                                : (modal?.overlayTitle ??
                                    widget.customDropTitle ??
                                    (inVault
                                        ? '松手加密导入本机隐私空间'
                                        : (hasRoot
                                            ? '松手导入书库或跨设备互传'
                                            : '松手将此文件夹设为 AiO 本地目录'))),
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            _importing
                                ? (inVault
                                    ? '不经过公开书库，绝不触发跨端同步'
                                    : '原文件结构保持开放透明')
                                : (modal?.overlaySubtitle ??
                                    widget.customDropSubtitle ??
                                    (inVault
                                        ? '自动加密保存图书 / 漫画 / 音乐 · 仅本机可见，不参与同步'
                                        : '自动识别音乐 / 图书 / 漫画入库 · 其他文件自动唤起 AiO 互传')),
                            style: TextStyle(
                              fontSize: 13.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _DropChoice {
  final bool moveFiles;
  final bool remember;
  final bool quickDrop;
  const _DropChoice({
    required this.moveFiles,
    required this.remember,
    this.quickDrop = false,
  });
}
