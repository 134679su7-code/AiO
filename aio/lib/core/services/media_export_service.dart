import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/features/sync/quick_drop_platform.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

/// Unified streaming exporter for Novels, Comics (lossless `.zip` with `<title>/`),
/// and Music across both Public Library and Encrypted Vault (zero touch on Public Library
/// and zero cross-device sync triggered when exporting from Vault).
class MediaExportService {
  static String _sanitizeFileBase(String raw, String fallback) {
    final cleaned = raw
        .trim()
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]+'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'^[\.\s_]+|[\.\s_]+$'), '');
    if (cleaned.isEmpty) return fallback;
    return cleaned.length > 96 ? cleaned.substring(0, 96).trim() : cleaned;
  }

  static String _extractExt(String pathOrName, String fallback) {
    final norm = pathOrName.replaceAll('\\', '/');
    final leaf = norm.contains('/') ? norm.substring(norm.lastIndexOf('/') + 1) : norm;
    final dot = leaf.lastIndexOf('.');
    if (dot > 0 && dot + 1 < leaf.length) {
      final ext = leaf.substring(dot + 1).toLowerCase().trim();
      if (ext.isNotEmpty && ext.length <= 8 && RegExp(r'^[a-z0-9]+$').hasMatch(ext)) {
        return ext;
      }
    }
    return fallback;
  }

  static String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static Future<void> exportNovel(
    BuildContext context,
    NovelItem novel,
  ) async {
    final isVault = novel.absPath.startsWith('aiov://');
    final fmtExt = novel.format.trim().toLowerCase();
    final ext = (fmtExt == 'epub' || fmtExt == 'txt' || fmtExt == 'pdf')
        ? fmtExt
        : _extractExt(novel.relPath, 'epub');
    final base = _sanitizeFileBase(novel.title, '未命名图书');
    final suggestedName = '$base.$ext';

    await _runExport(
      context,
      category: 'novel',
      itemId: novel.id,
      sourcePath: novel.absPath,
      title: novel.title,
      suggestedName: suggestedName,
      extension: ext,
      filterLabel: '${ext.toUpperCase()} 图书 (*.$ext)',
      dialogTitle: isVault ? '解密导出图书' : '导出图书',
      isVault: isVault,
    );
  }

  static Future<void> exportComic(
    BuildContext context,
    AioAppState appState,
    ComicSeries series,
  ) async {
    final isVault = series.id.startsWith('vcms_');
    String sourcePath = '';
    if (!isVault) {
      final root = appState.resolvedLibraryRootPath;
      if (root.isNotEmpty && series.relPath.trim().isNotEmpty) {
        final candidateDir =
            '$root${Platform.pathSeparator}${series.relPath.replaceAll('/', Platform.pathSeparator)}';
        if (Directory(candidateDir).existsSync() || File(candidateDir).existsSync()) {
          sourcePath = candidateDir;
        }
      }
      if (sourcePath.isEmpty && series.volumes.isNotEmpty) {
        sourcePath = series.volumes.first.absPath;
      }
    }

    final base = _sanitizeFileBase(series.title, '未命名漫画');
    final suggestedName = '$base.zip';

    await _runExport(
      context,
      category: 'comic',
      itemId: series.id,
      sourcePath: sourcePath,
      title: series.title,
      suggestedName: suggestedName,
      extension: 'zip',
      filterLabel: 'ZIP 漫画包 (*.zip)',
      dialogTitle: isVault ? '解密导出漫画为 ZIP' : '导出漫画为 ZIP',
      isVault: isVault,
    );
  }

  static Future<void> exportMusic(
    BuildContext context,
    MusicTrack track,
  ) async {
    final isVault = track.absPath.startsWith('aiov://');
    final fmtLower = track.format.trim().toLowerCase();
    final ext = (fmtLower.isNotEmpty &&
            fmtLower.length <= 6 &&
            RegExp(r'^[a-z0-9]+$').hasMatch(fmtLower))
        ? fmtLower
        : _extractExt(track.relPath, 'flac');
    final cleanTitle = _sanitizeFileBase(track.title, '未命名歌曲');
    final cleanArtist = track.artist.trim();
    final base = (cleanArtist.isNotEmpty && cleanArtist != '未知艺术家')
        ? _sanitizeFileBase('$cleanTitle - $cleanArtist', cleanTitle)
        : cleanTitle;
    final suggestedName = '$base.$ext';

    await _runExport(
      context,
      category: 'music',
      itemId: track.id,
      sourcePath: track.absPath,
      title: track.title,
      suggestedName: suggestedName,
      extension: ext,
      filterLabel: '${ext.toUpperCase()} 音频 (*.$ext)',
      dialogTitle: isVault ? '解密导出音频' : '导出音频',
      isVault: isVault,
    );
  }

  static Future<void> _runExport(
    BuildContext context, {
    required String category,
    required String itemId,
    required String sourcePath,
    required String title,
    required String suggestedName,
    required String extension,
    required String filterLabel,
    required String dialogTitle,
    required bool isVault,
  }) async {
    if (Platform.isWindows) {
      final destPath = await QuickDropPlatform.pickSaveFilePath(
        suggestedName: suggestedName,
        dialogTitle: dialogTitle,
        filterLabel: filterLabel,
        extension: extension,
      );
      if (destPath == null || destPath.isEmpty || !context.mounted) return;

      final nav = Navigator.of(context, rootNavigator: true);
      _showProgressDialog(
        context,
        isVault: isVault,
        isComicZip: category == 'comic',
      );
      try {
        final bytes = await rust.exportMediaItem(
          category: category,
          itemId: itemId,
          sourcePath: sourcePath,
          title: title,
          destPath: destPath,
          isVault: isVault,
        );
        if (nav.canPop()) nav.pop();
        if (!context.mounted) return;
        AioToast.show(
          context,
          '已导出（${_fmtBytes(bytes.toInt())}）',
          tone: AioToastTone.success,
          actionLabel: '查看',
          duration: const Duration(milliseconds: 3600),
          onTap: () => QuickDropPlatform.revealInFolder(destPath),
        );
      } catch (e) {
        if (nav.canPop()) nav.pop();
        if (context.mounted) {
          AioToast.show(
            context,
            '导出失败：${e.toString().replaceFirst('Exception: ', '')}',
            tone: AioToastTone.error,
            duration: const Duration(milliseconds: 3200),
          );
        }
      }
      return;
    }

    if (Platform.isAndroid) {
      final nav = Navigator.of(context, rootNavigator: true);
      _showProgressDialog(
        context,
        isVault: isVault,
        isComicZip: category == 'comic',
      );
      String? stagedPath;
      try {
        final tmpRoot = await getTemporaryDirectory();
        final stageDir =
            Directory('${tmpRoot.path}${Platform.pathSeparator}aio_export');
        if (!stageDir.existsSync()) {
          stageDir.createSync(recursive: true);
        }
        stagedPath =
            '${stageDir.path}${Platform.pathSeparator}${DateTime.now().millisecondsSinceEpoch}_$suggestedName';

        final bytes = await rust.exportMediaItem(
          category: category,
          itemId: itemId,
          sourcePath: sourcePath,
          title: title,
          destPath: stagedPath,
          isVault: isVault,
        );
        final dlRes = await QuickDropPlatform.exportFileToDownloads(
          sourcePath: stagedPath,
          fileName: suggestedName,
          deleteSource: true,
        );
        stagedPath = null; // already deleted by native side
        if (nav.canPop()) nav.pop();
        if (!context.mounted) return;
        AioToast.show(
          context,
          '已导出到 ${dlRes.displayPath}（${_fmtBytes(bytes.toInt())}）',
          tone: AioToastTone.success,
          actionLabel: '分享',
          duration: const Duration(milliseconds: 4200),
          onTap: () => QuickDropPlatform.shareExportedResult(dlRes),
        );
      } catch (e) {
        if (stagedPath != null) {
          try {
            final f = File(stagedPath);
            if (f.existsSync()) f.deleteSync();
          } catch (_) {}
        }
        if (nav.canPop()) nav.pop();
        if (context.mounted) {
          AioToast.show(
            context,
            '导出失败：${e.toString().replaceFirst('Exception: ', '')}',
            tone: AioToastTone.error,
            duration: const Duration(milliseconds: 3200),
          );
        }
      }
      return;
    }

    if (context.mounted) {
      AioToast.show(context, '当前平台暂不支持导出', tone: AioToastTone.warning);
    }
  }

  static void _showProgressDialog(
    BuildContext context, {
    required bool isVault,
    required bool isComicZip,
  }) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          content: Row(
            children: [
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isVault
                          ? (isComicZip ? '正在解密并打包漫画 ZIP…' : '正在解密导出…')
                          : (isComicZip ? '正在无损打包漫画 ZIP…' : '正在导出文件…'),
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      isVault
                          ? '直接导出到外部，不经过公开书库且不会触发同步'
                          : '保持原格式无损复制，不影响书库原件',
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
