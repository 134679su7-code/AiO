import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_brand_icon.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/src/rust/api/media.dart' as rust;

/// Shared directory picker helper (handles Android storage permission + SAF URI normalization).
class LibraryDirPicker {
  static Future<String?> pick(BuildContext context, AioAppState appState) async {
    if (Platform.isAndroid) {
      await Permission.notification.request();
      final granted = await Permission.manageExternalStorage.isGranted ||
          await Permission.storage.isGranted;
      if (!granted) {
        var status = await Permission.manageExternalStorage.request();
        if (!status.isGranted) {
          status = await Permission.storage.request();
        }
        if (!status.isGranted && context.mounted) {
          AioToast.show(
            context,
            '请在系统设置中授予 AiO「所有文件访问权限」',
            tone: AioToastTone.warning,
            duration: const Duration(milliseconds: 2600),
          );
          await openAppSettings();
          return null;
        }
      }
    }

    String? path;
    try {
      // ignore: deprecated_member_use
      path = await FilePicker.getDirectoryPath(
        dialogTitle: '选择本地目录',
        initialDirectory: appState.resolvedLibraryRootPath.isNotEmpty
            ? appState.resolvedLibraryRootPath
            : null,
      );
    } catch (_) {
      path = null;
    }

    if (path == null || path.isEmpty) return null;
    if (Platform.isAndroid && path.startsWith('content://')) {
      final decoded = Uri.decodeFull(path);
      const marker = 'primary:';
      final idx = decoded.indexOf(marker);
      if (idx >= 0) {
        path = '/storage/emulated/0/${decoded.substring(idx + marker.length)}';
      }
    }
    return path;
  }

  static Future<String?> showManualDialog(
    BuildContext context,
    AioAppState appState,
  ) async {
    final suggestion = appState.resolvedLibraryRootPath.isNotEmpty
        ? appState.resolvedLibraryRootPath
        : (Platform.isWindows ? r'D:\AiO' : '/storage/emulated/0/AiO');
    final ctrl = TextEditingController(text: suggestion);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('更改本地目录'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '目录路径',
                hintText: r'例如 D:\AiO 或 /storage/emulated/0/AiO',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              '支持 Music / Novels / Comics 子目录，也兼容平铺目录。',
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('确认'),
          ),
        ],
      ),
    );
  }
}

/// Local file importer for Android (and fallback button), reusing Rust smart classification.
class LibraryFileImporter {
  static Future<void> pickAndImport(
    BuildContext context,
    AioAppState appState,
  ) async {
    final root = appState.resolvedLibraryRootPath;
    if (root.isEmpty) {
      if (context.mounted) {
        AioToast.show(
          context,
          '请先设置媒体库目录',
          tone: AioToastTone.warning,
        );
      }
      return;
    }

    List<PlatformFile> picked = const [];
    try {
      picked = await FilePicker.pickFiles(dialogTitle: '导入媒体文件');
    } catch (_) {
      picked = const [];
    }
    if (picked.isEmpty) return;
    final paths = picked
        .map((f) => f.path)
        .whereType<String>()
        .where((p) => p.isNotEmpty)
        .toList();
    if (paths.isEmpty) return;

    try {
      final inVault = appState.isVaultUnlocked;
      final summary = inVault
          ? await appState.importPathsToVault(paths, moveFiles: false)
          : await rust.importDroppedPaths(
              rootPath: root,
              paths: paths,
              moveFiles: false,
            );
      if (!inVault) {
        await appState.scanLibrary();
      }
      if (context.mounted) {
        final parts = <String>[];
        if (summary.importedNovels > 0) parts.add('${summary.importedNovels} 图书');
        if (summary.importedComics > 0) parts.add('${summary.importedComics} 漫画');
        if (summary.importedMusic > 0) parts.add('${summary.importedMusic} 音乐');
        final msg = parts.isEmpty
            ? '未识别到可导入的新媒体文件'
            : (inVault
                ? '已加密导入隐私空间：${parts.join(' · ')}'
                : '已导入：${parts.join(' · ')}');
        AioToast.show(
          context,
          msg,
          tone: parts.isEmpty ? AioToastTone.neutral : AioToastTone.success,
        );
      }
    } catch (e) {
      if (context.mounted) {
        AioToast.show(
          context,
          '导入失败：$e',
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
    }
  }
}

/// Clean, friction-free empty shelf state: folder is already ready out of the box,
/// so users on Windows can immediately drag files/folders right in.
class EmptyShelfHint extends StatelessWidget {
  final AioAppState appState;
  final IconData icon;
  final String categoryLabel;
  final String subdirName;
  final String formatsHint;

  const EmptyShelfHint({
    super.key,
    required this.appState,
    required this.icon,
    required this.categoryLabel,
    required this.subdirName,
    required this.formatsHint,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final inVault = appState.isVaultUnlocked;
    final root = appState.resolvedLibraryRootPath;
    final displayRoot = appState.device.libraryRootPath;
    final targetDir =
        root.isEmpty ? '' : '$root${Platform.pathSeparator}$subdirName';

    if (inVault) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: const Color(0xFFFF9F0A).withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  alignment: Alignment.center,
                  child: Icon(icon, size: 30, color: const Color(0xFFFF9F0A)),
                ),
                const SizedBox(height: 18),
                Text(
                  '隐私空间暂无$categoryLabel',
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.2,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  Platform.isWindows
                      ? '直接拖入 $formatsHint 文件或文件夹，或点击顶部「直接导入」「从书库移入」加密保存'
                      : '点击顶部「导入」或「从书库移入」加密保存 $formatsHint（仅本机可见，绝不参与同步）',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.55,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: 0.09),
                  borderRadius: BorderRadius.circular(20),
                ),
                alignment: Alignment.center,
                child: Icon(icon, size: 30, color: scheme.primary),
              ),
              const SizedBox(height: 18),
              Text(
                Platform.isWindows
                    ? '拖入$categoryLabel即可直接导入'
                    : '暂无$categoryLabel',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.2,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                Platform.isWindows
                    ? '支持 $formatsHint，可直接拖入文件或文件夹'
                    : '将 $formatsHint 放入下方本地目录后刷新即可',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.55,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (root.isNotEmpty) ...[
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                  decoration: BoxDecoration(
                    color: scheme.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: scheme.outlineVariant),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const AioBrandIcon(size: 15),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          displayRoot,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 18),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (Platform.isWindows && targetDir.isNotEmpty)
                    FilledButton.tonalIcon(
                      onPressed: () => appState.openFolderInExplorer(targetDir),
                      icon: const Icon(Icons.folder_open_rounded, size: 18),
                      label: Text('打开 $subdirName 目录'),
                    ),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final picked = await LibraryDirPicker.pick(context, appState);
                      if (picked != null) {
                        await appState.setLibraryRoot(picked);
                      }
                    },
                    icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                    label: const Text('更改目录'),
                  ),
                  if (!Platform.isWindows) ...[
                    FilledButton.icon(
                      onPressed: () =>
                          LibraryFileImporter.pickAndImport(context, appState),
                      icon: const Icon(Icons.file_upload_outlined, size: 18),
                      label: const Text('导入文件'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: () => appState.scanLibrary(),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('刷新扫描'),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
