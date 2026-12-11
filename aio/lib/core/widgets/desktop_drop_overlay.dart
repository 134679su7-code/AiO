import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/widgets/aio_brand_icon.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

/// Listens for native Windows OLE drag-and-drop events and handles smart media import.
/// On non-Windows platforms this widget is a zero-cost transparent pass-through.
class DesktopDropHost extends StatefulWidget {
  final AioAppState appState;
  final Widget child;

  const DesktopDropHost({
    super.key,
    required this.appState,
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
    switch (call.method) {
      case 'dragEnter':
        setState(() => _dragging = true);
      case 'dragLeave':
        setState(() => _dragging = false);
      case 'drop':
        setState(() => _dragging = false);
        final raw = call.arguments as List<dynamic>? ?? const [];
        final paths = raw.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
        if (paths.isNotEmpty) {
          await _processDrop(paths);
        }
    }
  }

  Future<void> _processDrop(List<String> paths) async {
    if (_importing) return;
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
    if (totalRecognized == 0) {
      if (mounted) {
        AioToast.show(
          context,
          '未识别到可导入的音乐、小说或漫画文件',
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
      final choice = await _showDropChoiceDialog(preview);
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
        if (summary.importedNovels > 0) parts.add('${summary.importedNovels} 项小说');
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

  Future<_DropChoice?> _showDropChoiceDialog(DropInspectResult preview) async {
    bool remember = true;
    final parts = <String>[];
    if (preview.novelCount > 0) parts.add('${preview.novelCount} 项小说 → Novels/');
    if (preview.comicCount > 0) parts.add('${preview.comicCount} 项漫画 → Comics/');
    if (preview.musicCount > 0) parts.add('${preview.musicCount} 项音乐 → Music/');

    return showDialog<_DropChoice>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Row(
              children: [
                AioBrandIcon(size: 22),
                SizedBox(width: 10),
                Text('导入到本地媒体库', style: TextStyle(fontSize: 18)),
              ],
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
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
                        color: const Color(0xFF0A84FF),
                        width: 2.2,
                      ),
                      color: const Color(0xFF0A84FF).withValues(alpha: 0.06),
                    ),
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_importing)
                            const SizedBox(
                              width: 36,
                              height: 36,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                                color: Color(0xFF0A84FF),
                              ),
                            )
                          else
                            const AioBrandIcon(size: 46),
                          const SizedBox(height: 16),
                          Text(
                            _importing
                                ? '正在整理归位到本地目录…'
                                : (hasRoot
                                    ? '松手导入到 AiO 本地媒体库'
                                    : '松手将此文件夹设为 AiO 本地目录'),
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            _importing
                                ? '原文件结构保持开放透明'
                                : '自动识别音乐 / 小说 / 漫画并按目录归位',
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
  const _DropChoice({required this.moveFiles, required this.remember});
}
