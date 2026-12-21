import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/utils/chapter_title_formatter.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/shelf_bundle_ui.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

enum _ComicOutputMode { overwrite, library, exportOnly, both }

enum _ComicReadingStyle { webtoon, mangaRtl, standardLtr }

class _EditableChapter {
  final String id;
  String sourceKind;
  String sourcePath;
  String innerPath;
  int pageCount;
  String formatsSummary;
  int sizeBytes;
  String title;
  String numberLabel;
  bool included = true;
  final String? originalExistingFileName;
  final String originalTitle;
  final String originalNumber;
  bool contentReplaced = false;

  _EditableChapter({
    required this.id,
    required this.sourceKind,
    required this.sourcePath,
    required this.innerPath,
    required this.pageCount,
    required this.formatsSummary,
    required this.sizeBytes,
    required this.title,
    required this.numberLabel,
    this.originalExistingFileName,
  })  : originalTitle = title,
        originalNumber = numberLabel;

  bool get isUntouchedExisting =>
      originalExistingFileName != null &&
      !contentReplaced &&
      title.trim() == originalTitle.trim() &&
      numberLabel.trim() == originalNumber.trim();
}

/// Cross-platform responsive workspace for:
/// 1) Packing raw folders / `.zip` / `.7z` / `.cbz` into lossless `ZIP_STORED` per-chapter `.cbz` + `ComicInfo.xml`,
/// 2) Opening, editing, reordering, appending new chapters to, and overwriting existing Public Library or Vault comics.
class ComicOrganizerView extends StatefulWidget {
  final AioAppState appState;
  final List<String>? initialSourcePaths;
  final ComicSeries? sourceLibrarySeries;
  final VoidCallback onBack;
  final VoidCallback? onOpenComicTab;

  const ComicOrganizerView({
    super.key,
    required this.appState,
    this.initialSourcePaths,
    this.sourceLibrarySeries,
    required this.onBack,
    this.onOpenComicTab,
  });

  @override
  State<ComicOrganizerView> createState() => ComicOrganizerViewState();
}

class ComicOrganizerViewState extends State<ComicOrganizerView> {
  final _titleCtrl = TextEditingController();
  final _authorCtrl = TextEditingController();
  final _tagsCtrl = TextEditingController();
  final _descCtrl = TextEditingController();

  List<String> _sourcePaths = const [];
  List<_EditableChapter> _chapters = [];
  int _chapterIdSeq = 0;
  bool _loading = false;
  bool _appending = false;
  bool _building = false;
  String? _loadError;
  int _compactTabIndex = 0; // 0 = chapters, 1 = metadata & output

  // Existing-series overwrite target (when editing a series from Library or Vault)
  String? _overwriteSeriesDir;
  String? _overwriteVaultSeriesId;

  _ComicReadingStyle _readingStyle = _ComicReadingStyle.mangaRtl;
  bool _autoPrefixNumber = true;

  String? _detectedCoverPath;
  String _coverStatusLabel = '';
  Uint8List? _detectedCoverPreviewBytes;

  Uint8List? _customCoverRawBytes;
  String? _customCoverExt;
  Uint8List? _customCoverPreviewBytes;
  bool _useFirstPageAsCover = false;

  _ComicOutputMode _outputMode = _ComicOutputMode.library;
  String? _exportDir;
  String? _targetBundleId;

  bool get _isDesktop => Platform.isWindows;
  bool get _isEditingExistingSeries =>
      (_overwriteSeriesDir != null && _overwriteSeriesDir!.isNotEmpty) ||
      (_overwriteVaultSeriesId != null && _overwriteVaultSeriesId!.isNotEmpty);

  @override
  void initState() {
    super.initState();
    final series = widget.sourceLibrarySeries;
    if (series != null) {
      loadExistingLibrarySeries(series);
    } else if (widget.initialSourcePaths != null &&
        widget.initialSourcePaths!.isNotEmpty) {
      loadSources(widget.initialSourcePaths!);
    }
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _authorCtrl.dispose();
    _tagsCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  String _resolvePublicSeriesRoot(ComicSeries series) {
    final root = widget.appState.resolvedLibraryRootPath;
    if (series.relPath.isNotEmpty && root.isNotEmpty) {
      final candidate =
          '$root${Platform.pathSeparator}${series.relPath.replaceAll('/', Platform.pathSeparator)}';
      if (Directory(candidate).existsSync() || File(candidate).existsSync()) {
        return candidate;
      }
    }
    return series.volumes.isNotEmpty
        ? series.volumes.first.absPath
        : series.coverVolumePath;
  }

  /// Loads an existing Public Library or Encrypted Vault `ComicSeries` for editing & appending.
  Future<void> loadExistingLibrarySeries(ComicSeries series) async {
    final isVault = series.id.startsWith('vcms_');
    if (isVault) {
      setState(() {
        _sourcePaths = ['vault_comic://${series.id}'];
        _overwriteSeriesDir = null;
        _overwriteVaultSeriesId = series.id;
        _outputMode = _ComicOutputMode.overwrite;
        _compactTabIndex = 0;
        _loading = true;
        _loadError = null;
        _customCoverRawBytes = null;
        _customCoverExt = null;
        _customCoverPreviewBytes = null;
        _useFirstPageAsCover = false;
      });
      try {
        final res = await rust.inspectVaultComicOrganize(seriesId: series.id);
        if (!mounted) return;
        _applyInspectResult(res);
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _loadError = '$e';
        });
      }
      return;
    }

    final rootPath = _resolvePublicSeriesRoot(series);
    await loadSources([rootPath], overwriteDir: rootPath);
  }

  /// Loads fresh disk folders / archives (optionally targeting `overwriteDir` for in-place update).
  Future<void> loadSources(
    List<String> paths, {
    String? overwriteDir,
  }) async {
    final clean = paths.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (clean.isEmpty) return;

    setState(() {
      _sourcePaths = clean;
      _overwriteSeriesDir = overwriteDir;
      _overwriteVaultSeriesId = null;
      _outputMode = overwriteDir != null
          ? _ComicOutputMode.overwrite
          : _ComicOutputMode.library;
      _compactTabIndex = 0;
      _loading = true;
      _loadError = null;
      _customCoverRawBytes = null;
      _customCoverExt = null;
      _customCoverPreviewBytes = null;
      _useFirstPageAsCover = false;
    });

    try {
      final res = await rust.inspectComicOrganize(sourcePaths: clean);
      if (!mounted) return;
      _applyInspectResult(res);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$e';
      });
    }
  }

  static String? _directChildFileName(String filePath, String? dirPath) {
    if (dirPath == null || dirPath.trim().isEmpty) return null;
    final normFile = filePath.replaceAll('\\', '/');
    final normDir = dirPath.trim().replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final slash = normFile.lastIndexOf('/');
    if (slash <= 0) return null;
    final parent = normFile.substring(0, slash);
    final sameParent = Platform.isWindows
        ? parent.toLowerCase() == normDir.toLowerCase()
        : parent == normDir;
    if (!sameParent) return null;
    final leaf = normFile.substring(slash + 1);
    return leaf.isEmpty ? null : leaf;
  }

  void _applyInspectResult(ComicOrganizePreview res) {
    final list = res.chapters
        .map(
          (c) => _EditableChapter(
            id: 'ch_${++_chapterIdSeq}',
            sourceKind: c.sourceKind,
            sourcePath: c.sourcePath,
            innerPath: c.innerPath,
            pageCount: c.pageCount,
            formatsSummary: c.formatsSummary,
            sizeBytes: c.sizeBytes.toInt(),
            title: c.title,
            numberLabel: c.numberLabel,
            originalExistingFileName: c.sourceKind == 'cbz_file'
                ? _directChildFileName(c.sourcePath, _overwriteSeriesDir)
                : null,
          ),
        )
        .toList();

    setState(() {
      _chapters = list;
      _titleCtrl.text = res.inferredTitle;
      _authorCtrl.text = res.inferredAuthor;
      _tagsCtrl.text = res.inferredTags.join(', ');
      _descCtrl.text = res.inferredDescription;
      _readingStyle = res.inferredWebtoon
          ? _ComicReadingStyle.webtoon
          : (res.inferredMangaRtl
              ? _ComicReadingStyle.mangaRtl
              : _ComicReadingStyle.standardLtr);
      _detectedCoverPath = res.detectedCoverPath;
      _coverStatusLabel = res.detectedCoverLabel;
      _detectedCoverPreviewBytes = res.coverPreviewBytes;
      _loading = false;
    });
  }

  Future<void> _appendSources(List<String> paths) async {
    final clean = paths.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (clean.isEmpty || _appending) return;

    setState(() => _appending = true);
    try {
      final res = await rust.inspectComicOrganize(sourcePaths: clean);
      if (!mounted) return;
      final startSeq = _chapters.length;
      final added = <_EditableChapter>[];
      for (var i = 0; i < res.chapters.length; i++) {
        final c = res.chapters[i];
        added.add(
          _EditableChapter(
            id: 'ch_${++_chapterIdSeq}',
            sourceKind: c.sourceKind,
            sourcePath: c.sourcePath,
            innerPath: c.innerPath,
            pageCount: c.pageCount,
            formatsSummary: c.formatsSummary,
            sizeBytes: c.sizeBytes.toInt(),
            title: c.title,
            numberLabel: c.numberLabel.trim().isEmpty
                ? '${startSeq + i + 1}'
                : c.numberLabel,
          ),
        );
      }
      setState(() {
        _chapters.addAll(added);
        _appending = false;
      });
      AioToast.show(
        context,
        '已追加 ${added.length} 话到列表末尾',
        tone: AioToastTone.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _appending = false);
      AioToast.show(context, '追加章节失败：$e', tone: AioToastTone.error);
    }
  }

  Future<void> _pickFolder({bool append = false}) async {
    // ignore: deprecated_member_use
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: append ? '选择要追加的新话文件夹' : '选择漫画总目录或单话图片文件夹',
    );
    if (dir != null && dir.isNotEmpty && mounted) {
      if (append && _chapters.isNotEmpty) {
        await _appendSources([dir]);
      } else {
        await loadSources([dir]);
      }
    }
  }

  Future<void> _pickArchives({bool append = false}) async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: append
          ? '选择要追加的新话压缩包（.zip / .cbz / .7z / .cb7）'
          : '选择漫画压缩包（支持多选 .zip / .cbz / .7z / .cb7）',
      type: FileType.custom,
      allowedExtensions: const ['zip', 'cbz', '7z', 'cb7'],
    );
    if (picked.isEmpty || !mounted) return;
    final paths =
        picked.map((f) => f.path ?? '').where((p) => p.isNotEmpty).toList();
    if (paths.isNotEmpty) {
      if (append && _chapters.isNotEmpty) {
        await _appendSources(paths);
      } else {
        await loadSources(paths);
      }
    }
  }

  Future<void> _pickExistingLibraryComic() async {
    final comics = widget.appState.comics;
    if (comics.isEmpty) {
      AioToast.show(context, '当前书库中还没有漫画作品', tone: AioToastTone.neutral);
      return;
    }

    final picked = await showModalBottomSheet<ComicSeries>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(ctx).height * 0.65,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                child: Row(
                  children: [
                    Text(
                      widget.appState.isVaultUnlocked
                          ? '选择隐私空间中的漫画'
                          : '选择书库中的漫画编辑 / 追加新话',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: comics.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final s = comics[i];
                    return ListTile(
                      leading: const Icon(Icons.collections_bookmark_rounded),
                      title: Text(
                        s.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '${s.volumes.length} 话${s.author.isNotEmpty ? ' · ${s.author}' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => Navigator.pop(ctx, s),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked != null && mounted) {
      await loadExistingLibrarySeries(picked);
    }
  }

  Future<void> _pickCustomCover() async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: '选择漫画封面图片（支持 JPG / PNG / WebP / AVIF）',
      type: FileType.custom,
      allowedExtensions: const ['jpg', 'jpeg', 'png', 'webp', 'avif'],
    );
    if (picked.isEmpty || !mounted) return;
    final f = picked.first;
    final path = f.path;
    if (path == null || path.isEmpty) return;
    try {
      final rawBytes = await File(path).readAsBytes();
      final previewBytes = await rust.decodePreviewImageFile(absPath: path);
      if (!mounted) return;
      setState(() {
        _customCoverRawBytes = rawBytes;
        _customCoverExt = (f.extension ?? 'jpg').toLowerCase();
        _customCoverPreviewBytes = previewBytes;
        _useFirstPageAsCover = false;
        _coverStatusLabel = '已选自定义封面：${f.name}';
      });
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '读取封面失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _pickExportDir() async {
    // ignore: deprecated_member_use
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: '选择漫画导出目录（将在其下创建作品同名目录）',
    );
    if (dir != null && dir.isNotEmpty && mounted) {
      setState(() => _exportDir = dir);
    }
  }

  List<String> _parseTags(String raw) {
    final seen = <String>{};
    final out = <String>[];
    for (final part in raw.split(RegExp(r'[,，;；\n]+'))) {
      final clean = part.trim();
      if (clean.isNotEmpty && seen.add(clean)) {
        out.add(clean);
      }
    }
    return out;
  }

  Future<void> _replaceChapterContent(_EditableChapter ch) async {
    if (_building || _appending) return;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('替换本话内容'),
        content: Text(
          '将为「${ch.title}」替换新的图片内容，其余未改动章节将原样保留、不会重复同步。请选择新内容的来源：',
          style: const TextStyle(fontSize: 13.5, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          OutlinedButton.icon(
            onPressed: () => Navigator.pop(ctx, 'folder'),
            icon: const Icon(Icons.folder_outlined, size: 17),
            label: const Text('选单话文件夹'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, 'archive'),
            icon: const Icon(Icons.archive_outlined, size: 17),
            label: const Text('选单话压缩包'),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;

    String? pickedPath;
    if (choice == 'folder') {
      // ignore: deprecated_member_use
      pickedPath = await FilePicker.getDirectoryPath(
        dialogTitle: '选择替换「${ch.title}」的图片文件夹',
      );
    } else {
      final picked = await FilePicker.pickFiles(
        dialogTitle: '选择替换「${ch.title}」的单话压缩包（.cbz / .zip / .7z）',
        type: FileType.custom,
        allowedExtensions: const ['zip', 'cbz', '7z', 'cb7'],
      );
      if (picked.isNotEmpty) {
        pickedPath = picked.first.path;
      }
    }
    if (pickedPath == null || pickedPath.trim().isEmpty || !mounted) return;

    setState(() => _appending = true);
    try {
      final res =
          await rust.inspectComicOrganize(sourcePaths: [pickedPath.trim()]);
      if (!mounted) return;
      if (res.chapters.isEmpty) {
        setState(() => _appending = false);
        AioToast.show(context, '未在所选内容中检测到有效图片', tone: AioToastTone.warning);
        return;
      }
      if (res.chapters.length > 1) {
        setState(() => _appending = false);
        AioToast.show(
          context,
          '所选内容包含 ${res.chapters.length} 话，替换单话请只选择 1 话的文件或文件夹',
          tone: AioToastTone.warning,
        );
        return;
      }
      final next = res.chapters.first;
      setState(() {
        ch.sourceKind = next.sourceKind;
        ch.sourcePath = next.sourcePath;
        ch.innerPath = next.innerPath;
        ch.pageCount = next.pageCount;
        ch.formatsSummary = next.formatsSummary;
        ch.sizeBytes = next.sizeBytes.toInt();
        ch.contentReplaced = true;
        ch.included = true;
        _appending = false;
      });
      AioToast.show(
        context,
        '已替换「${ch.title}」（${next.pageCount} 页），点击覆盖更新将仅同步改动章节',
        tone: AioToastTone.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _appending = false);
      AioToast.show(context, '读取替换章节失败：$e', tone: AioToastTone.error);
    }
  }

  Future<void> _editChapterDialog(_EditableChapter ch) async {
    final res =
        await showDialog<({String title, String number, bool replace})>(
      context: context,
      builder: (ctx) => _EditComicChapterDialog(
        initialTitle: ch.title,
        initialNumber: ch.numberLabel,
      ),
    );
    if (res == null || !mounted) return;
    if (res.replace) {
      await _replaceChapterContent(ch);
      return;
    }
    setState(() {
      if (res.title.isNotEmpty) ch.title = res.title;
      if (res.number.isNotEmpty) ch.numberLabel = res.number;
    });
  }

  void _reverseChapters() {
    setState(() {
      _chapters = _chapters.reversed.toList();
    });
  }

  void _renumberSequentially() {
    int seq = 1;
    setState(() {
      for (final ch in _chapters) {
        if (ch.included) {
          ch.numberLabel = '$seq';
          ch.title = formatSequentiallyRenumberedTitle(seq, ch.title);
          seq++;
        }
      }
    });
    AioToast.show(
      context,
      '已按当前顺序重编为 1..${seq - 1}（数字 + 标题）',
      tone: AioToastTone.neutral,
    );
  }

  String _previewOutputFilename(int activeSeq, int totalActive, String title) {
    final seqStr = '$activeSeq';
    final clean = title.trim().isEmpty ? seqStr : title.trim();
    if (!_autoPrefixNumber) return '$clean.cbz';
    final pad = totalActive.toString().length.clamp(3, 6);
    final prefix = activeSeq.toString().padLeft(pad, '0');
    if (clean == prefix || clean == seqStr) {
      return '$prefix.cbz';
    }
    if (clean.startsWith('$seqStr ')) {
      final rest = clean.substring(seqStr.length + 1).trim();
      if (rest.isNotEmpty) {
        return '$prefix - $rest.cbz';
      }
    }
    if (clean.startsWith('$prefix - ') ||
        clean.startsWith('$prefix-') ||
        clean.startsWith('${prefix}_') ||
        clean.startsWith('$prefix ')) {
      return '$clean.cbz';
    }
    return '$prefix - $clean.cbz';
  }

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  Future<void> _buildComic() async {
    if (_building) return;
    final active = _chapters.where((c) => c.included).toList();
    if (active.isEmpty) {
      AioToast.show(context, '请至少保留一个章节', tone: AioToastTone.warning);
      return;
    }

    final isVault = widget.appState.isVaultUnlocked;
    final effectiveMode =
        (_outputMode == _ComicOutputMode.overwrite && !_isEditingExistingSeries)
            ? _ComicOutputMode.library
            : _outputMode;

    final needsLibrary = effectiveMode == _ComicOutputMode.library ||
        effectiveMode == _ComicOutputMode.both;
    final needsOverwrite = effectiveMode == _ComicOutputMode.overwrite;
    final needsExport = effectiveMode == _ComicOutputMode.exportOnly ||
        effectiveMode == _ComicOutputMode.both;

    if (needsLibrary && widget.appState.resolvedLibraryRootPath.isEmpty) {
      AioToast.show(context, '请先在设置中配置本地媒体库目录', tone: AioToastTone.warning);
      return;
    }
    if (needsExport && (_exportDir == null || _exportDir!.isEmpty)) {
      await _pickExportDir();
      if (_exportDir == null || _exportDir!.isEmpty || !mounted) return;
    }

    final outputModeStr = switch (effectiveMode) {
      _ComicOutputMode.overwrite => 'overwrite',
      _ComicOutputMode.library => isVault ? 'vault' : 'library',
      _ComicOutputMode.exportOnly => 'export',
      _ComicOutputMode.both => isVault ? 'vault_and_export' : 'library_and_export',
    };

    final beforeIds = widget.appState.comics.map((c) => c.id).toSet();
    final desiredTitle = _titleCtrl.text.trim().isEmpty
        ? '未命名漫画'
        : _titleCtrl.text.trim();

    setState(() => _building = true);
    try {
      final result = await rust.buildComicCbzSeries(
        request: ComicBuildRequest(
          seriesTitle: desiredTitle,
          author: _authorCtrl.text.trim(),
          description: _descCtrl.text.trim(),
          tags: _parseTags(_tagsCtrl.text),
          mangaRtl: _readingStyle == _ComicReadingStyle.mangaRtl,
          webtoon: _readingStyle == _ComicReadingStyle.webtoon,
          autoPrefixNumber: _autoPrefixNumber,
          coverPath: _useFirstPageAsCover || _customCoverRawBytes != null
              ? null
              : _detectedCoverPath,
          coverBytes: _useFirstPageAsCover ? null : _customCoverRawBytes,
          coverExt: _useFirstPageAsCover ? null : _customCoverExt,
          useFirstPageAsCover: _useFirstPageAsCover,
          chapters: active
              .map(
                (c) => ComicChapterBuildSpec(
                  sourceKind: c.sourceKind,
                  sourcePath: c.sourcePath,
                  innerPath: c.innerPath,
                  title: c.title,
                  numberLabel: c.numberLabel,
                ),
              )
              .toList(),
          outputMode: outputModeStr,
          libraryRoot: widget.appState.resolvedLibraryRootPath,
          exportDir: needsExport ? _exportDir : null,
          overwriteSeriesDir:
              needsOverwrite ? _overwriteSeriesDir : null,
          overwriteVaultSeriesId:
              needsOverwrite ? _overwriteVaultSeriesId : null,
        ),
      );

      if (result.importedToVault) {
        await widget.appState.refreshVaultLibrary();
      } else if (needsLibrary || needsOverwrite) {
        await widget.appState.scanLibrary(silent: true);
      }

      String? assignedBundleName;
      if (needsLibrary &&
          _targetBundleId != null &&
          _targetBundleId!.isNotEmpty) {
        final targetBundle = widget.appState.shelfBundleById(
          _targetBundleId!,
          isComic: true,
        );
        if (targetBundle != null) {
          final afterComics = widget.appState.comics;
          ComicSeries? imported;
          final newlyAdded =
              afterComics.where((c) => !beforeIds.contains(c.id)).toList();
          if (newlyAdded.length == 1) {
            imported = newlyAdded.first;
          } else {
            final normOutputs = result.outputPaths
                .map((p) => p.replaceAll('\\', '/').toLowerCase())
                .toList();
            final rootNorm = widget.appState.resolvedLibraryRootPath
                .replaceAll('\\', '/')
                .toLowerCase();
            for (final c in afterComics) {
              final absRel = '$rootNorm/${c.relPath.replaceAll('\\', '/').toLowerCase()}';
              if (normOutputs.any((o) => o == absRel)) {
                imported = c;
                break;
              }
            }
            imported ??= newlyAdded.isNotEmpty
                ? newlyAdded.first
                : afterComics
                    .where((c) => c.title == desiredTitle)
                    .lastOrNull;
          }
          if (imported != null) {
            await widget.appState.addItemToShelfBundle(
              isComic: true,
              bundleId: targetBundle.id,
              itemId: imported.id,
            );
            assignedBundleName = targetBundle.name;
          }
        }
      }

      if (!mounted) return;
      setState(() => _building = false);
      await _showSuccessDialog(
        result,
        importedOrUpdatedInLibrary: needsLibrary || needsOverwrite,
        wasOverwrite: needsOverwrite,
        assignedBundleName: assignedBundleName,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _building = false);
      AioToast.show(context, '无损打包漫画失败：$e', tone: AioToastTone.error);
    }
  }

  Future<void> _showSuccessDialog(
    ComicBuildResult result, {
    required bool importedOrUpdatedInLibrary,
    required bool wasOverwrite,
    String? assignedBundleName,
  }) async {
    final destLabel = wasOverwrite
        ? (result.importedToVault ? '已覆盖更新隐私空间原漫画' : '已覆盖更新原漫画目录')
        : (result.importedToVault
            ? '已加密导入隐私空间'
            : (importedOrUpdatedInLibrary ? '已导入本地书库' : '已导出到指定目录'));
    final firstDir =
        result.outputPaths.isNotEmpty ? result.outputPaths.first : null;

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(
          Icons.check_circle_outline_rounded,
          color: Theme.of(ctx).colorScheme.primary,
          size: 36,
        ),
        title: Text(wasOverwrite ? '漫画更新完成' : '无损 CBZ + ComicInfo 打包完成'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$destLabel · ${result.chapterCount} 话 · ${result.totalPages} 页 · ${_fmtBytes(result.totalSizeBytes.toInt())}',
            ),
            if (assignedBundleName != null) ...[
              const SizedBox(height: 6),
              Text(
                '已自动收入合集「$assignedBundleName」',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: Theme.of(ctx).colorScheme.primary,
                ),
              ),
            ],
            if (result.outputPaths.isNotEmpty) ...[
              const SizedBox(height: 10),
              for (final p in result.outputPaths)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: SelectableText(
                    p,
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ],
        ),
        actions: [
          if (firstDir != null && _isDesktop)
            OutlinedButton.icon(
              onPressed: () {
                if (File(firstDir).existsSync()) {
                  widget.appState.revealInExplorer(firstDir);
                } else {
                  widget.appState.openFolderInExplorer(firstDir);
                }
              },
              icon: const Icon(Icons.folder_open_rounded, size: 17),
              label: const Text('打开目录'),
            ),
          if (importedOrUpdatedInLibrary && widget.onOpenComicTab != null)
            FilledButton.tonal(
              onPressed: () {
                Navigator.pop(ctx);
                widget.onOpenComicTab!();
              },
              child: const Text('前往漫画页'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isVault = widget.appState.isVaultUnlocked;
    final isWide = MediaQuery.sizeOf(context).width >= 820;
    final activeChapters = _chapters.where((c) => c.included).toList();
    final activePages = activeChapters.fold<int>(0, (s, c) => s + c.pageCount);
    final activeSize = activeChapters.fold<int>(0, (s, c) => s + c.sizeBytes);
    final saveLabel = _isEditingExistingSeries &&
            _outputMode == _ComicOutputMode.overwrite
        ? (isWide ? '保存更新漫画' : '保存')
        : (isWide ? '无损打包 CBZ' : '打包');

    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(isWide ? 16 : 6, 10, isWide ? 20 : 12, 8),
          child: Row(
            children: [
              IconButton(
                tooltip: '返回工具箱',
                onPressed: _building ? null : widget.onBack,
                icon: const Icon(Icons.arrow_back_rounded),
              ),
              const SizedBox(width: 2),
              Flexible(
                child: Text(
                  _isEditingExistingSeries
                      ? (isWide ? '编辑漫画 · 分话与追更' : '编辑漫画')
                      : (isWide ? '漫画整理 · CBZ + ComicInfo' : '漫画整理'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: (isWide
                          ? Theme.of(context).textTheme.titleLarge
                          : Theme.of(context).textTheme.titleMedium)
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              if (isWide) ...[
                const SizedBox(width: 12),
                if (_chapters.isNotEmpty) ...[
                  _ComicInfoPill(
                    icon: Icons.layers_outlined,
                    label: '${activeChapters.length} / ${_chapters.length} 话',
                  ),
                  const SizedBox(width: 8),
                  const _ComicInfoPill(
                    icon: Icons.high_quality_outlined,
                    label: 'STORE 零损原图',
                  ),
                ],
                const Spacer(),
                OutlinedButton.icon(
                  onPressed: _building ? null : () => _pickFolder(),
                  icon: const Icon(Icons.folder_outlined, size: 17),
                  label: const Text('选文件夹'),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: _building ? null : () => _pickArchives(),
                  icon: const Icon(Icons.archive_outlined, size: 17),
                  label: const Text('选压缩包'),
                ),
              ] else ...[
                const Spacer(),
                PopupMenuButton<String>(
                  tooltip: '切换来源',
                  enabled: !_building,
                  onSelected: (v) {
                    if (v == 'archive') _pickArchives();
                    if (v == 'folder') _pickFolder();
                    if (v == 'lib') _pickExistingLibraryComic();
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'archive',
                      child: Text('重新选择压缩包 (.zip/.7z/.cbz)'),
                    ),
                    PopupMenuItem(
                      value: 'folder',
                      child: Text('重新选择漫画文件夹'),
                    ),
                    PopupMenuItem(
                      value: 'lib',
                      child: Text('编辑书库已有漫画…'),
                    ),
                  ],
                ),
              ],
              if (_chapters.isNotEmpty) ...[
                SizedBox(width: isWide ? 10 : 4),
                FilledButton.icon(
                  onPressed:
                      _building || activeChapters.isEmpty ? null : _buildComic,
                  icon: _building
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: scheme.onPrimary,
                          ),
                        )
                      : Icon(
                          _isEditingExistingSeries
                              ? Icons.save_outlined
                              : Icons.inventory_2_outlined,
                          size: 17,
                        ),
                  label: Text(_building ? '处理中…' : saveLabel),
                ),
              ],
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: _sourcePaths.isEmpty
              ? _buildEmptyPrompt(context, isWide)
              : _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _loadError != null && _chapters.isEmpty
                      ? _buildErrorView(context)
                      : _buildWorkspace(
                          context,
                          isVault: isVault,
                          isWide: isWide,
                          activeChapters: activeChapters,
                          activePages: activePages,
                          activeSize: activeSize,
                        ),
        ),
      ],
    );
  }

  Widget _buildEmptyPrompt(BuildContext context, bool isWide) {
    final scheme = Theme.of(context).colorScheme;
    final hasLibComics = widget.appState.comics.isNotEmpty;

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(isWide ? 24 : 16, 20, isWide ? 24 : 16, 104),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: Card(
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: isWide ? 32 : 20,
                vertical: isWide ? 36 : 26,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 60,
                    height: 60,
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Icon(
                      Icons.collections_bookmark_rounded,
                      size: 30,
                      color: scheme.primary,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    _isDesktop
                        ? '拖入或选择漫画文件夹 / 压缩包'
                        : '打包压缩包，或编辑书库已有漫画',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '支持 .zip / .7z / .cbz 压缩包与图片目录，也支持打开书库已有漫画调序、删话与追加新话。WebP / AVIF / JPG / PNG 零重编码 STORE 封装，写入标准 ComicInfo.xml。',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.55,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 22),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    alignment: WrapAlignment.center,
                    children: _isDesktop
                        ? [
                            FilledButton.icon(
                              onPressed: () => _pickFolder(),
                              icon: const Icon(Icons.folder_open_rounded,
                                  size: 18),
                              label: const Text('选择漫画文件夹'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () => _pickArchives(),
                              icon:
                                  const Icon(Icons.archive_outlined, size: 18),
                              label: const Text('选择 .zip / .7z / .cbz'),
                            ),
                            if (hasLibComics)
                              OutlinedButton.icon(
                                onPressed: _pickExistingLibraryComic,
                                icon: const Icon(Icons.edit_note_rounded,
                                    size: 18),
                                label: const Text('编辑书库已有漫画'),
                              ),
                          ]
                        : [
                            FilledButton.icon(
                              onPressed: () => _pickArchives(),
                              icon:
                                  const Icon(Icons.archive_outlined, size: 18),
                              label: const Text('选择 .zip / .7z / .cbz'),
                            ),
                            if (hasLibComics)
                              FilledButton.tonalIcon(
                                onPressed: _pickExistingLibraryComic,
                                icon: const Icon(Icons.edit_note_rounded,
                                    size: 18),
                                label: const Text('编辑书库已有漫画'),
                              ),
                            OutlinedButton.icon(
                              onPressed: () => _pickFolder(),
                              icon: const Icon(Icons.folder_open_rounded,
                                  size: 18),
                              label: const Text('选择漫画文件夹'),
                            ),
                          ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildErrorView(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline_rounded, size: 42, color: scheme.error),
            const SizedBox(height: 12),
            Text('解析漫画内容失败', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              _loadError ?? '',
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              children: [
                OutlinedButton.icon(
                  onPressed: () => _pickArchives(),
                  icon: const Icon(Icons.archive_outlined, size: 17),
                  label: const Text('重选压缩包'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _pickFolder(),
                  icon: const Icon(Icons.folder_outlined, size: 17),
                  label: const Text('重选文件夹'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConfigPane(
    BuildContext context, {
    required bool isVault,
    required bool isWide,
    required List<_EditableChapter> activeChapters,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final effectivePreviewBytes = _useFirstPageAsCover
        ? null
        : (_customCoverPreviewBytes ?? _detectedCoverPreviewBytes);

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        isWide ? 20 : 14,
        14,
        isWide ? 12 : 14,
        112,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Series metadata & cover card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '作品信息与封面',
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: _building ? null : _pickCustomCover,
                        child: Container(
                          width: 84,
                          height: 118,
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: scheme.outlineVariant),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: effectivePreviewBytes != null
                              ? Image.memory(
                                  effectivePreviewBytes,
                                  fit: BoxFit.cover,
                                )
                              : Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      Icons.image_outlined,
                                      color: scheme.onSurfaceVariant,
                                      size: 24,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      _useFirstPageAsCover
                                          ? '第1话首图'
                                          : '选择封面',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            TextField(
                              controller: _titleCtrl,
                              enabled: !_building,
                              decoration: const InputDecoration(
                                labelText: '作品名（Series）',
                                isDense: true,
                                border: OutlineInputBorder(),
                              ),
                            ),
                            const SizedBox(height: 10),
                            TextField(
                              controller: _authorCtrl,
                              enabled: !_building,
                              decoration: const InputDecoration(
                                labelText: '作者（Writer）',
                                isDense: true,
                                border: OutlineInputBorder(),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 6,
                              children: [
                                TextButton(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                  ),
                                  onPressed:
                                      _building ? null : _pickCustomCover,
                                  child: const Text('替换封面'),
                                ),
                                TextButton(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                  ),
                                  onPressed: _building
                                      ? null
                                      : () => setState(() {
                                            _useFirstPageAsCover = true;
                                            _customCoverRawBytes = null;
                                            _customCoverPreviewBytes = null;
                                            _coverStatusLabel =
                                                '将使用第 1 话第 1 页作为作品封面';
                                          }),
                                  child: const Text('用首话首图'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (_coverStatusLabel.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      _coverStatusLabel,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  TextField(
                    controller: _tagsCtrl,
                    enabled: !_building,
                    decoration: const InputDecoration(
                      labelText: '标签（Genre / Tags）',
                      hintText: '逗号分隔，如：国漫, 治愈, 奇幻',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _descCtrl,
                    enabled: !_building,
                    maxLines: 3,
                    minLines: 2,
                    decoration: const InputDecoration(
                      labelText: '简介（Summary）',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          // Reading style & naming rules card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '阅读制式与命名规范',
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      ChoiceChip(
                        label: const Text('条漫 (Webtoon)'),
                        selected: _readingStyle == _ComicReadingStyle.webtoon,
                        onSelected: _building
                            ? null
                            : (_) => setState(
                                  () =>
                                      _readingStyle = _ComicReadingStyle.webtoon,
                                ),
                      ),
                      ChoiceChip(
                        label: const Text('日漫 (右→左)'),
                        selected: _readingStyle == _ComicReadingStyle.mangaRtl,
                        onSelected: _building
                            ? null
                            : (_) => setState(
                                  () => _readingStyle =
                                      _ComicReadingStyle.mangaRtl,
                                ),
                      ),
                      ChoiceChip(
                        label: const Text('普通 (左→右)'),
                        selected:
                            _readingStyle == _ComicReadingStyle.standardLtr,
                        onSelected: _building
                            ? null
                            : (_) => setState(
                                  () => _readingStyle =
                                      _ComicReadingStyle.standardLtr,
                                ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  CheckboxListTile(
                    value: _autoPrefixNumber,
                    onChanged: _building
                        ? null
                        : (v) => setState(
                              () => _autoPrefixNumber = v ?? true,
                            ),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: const Text(
                      '输出文件自动补零前缀',
                      style: TextStyle(fontSize: 13),
                    ),
                    subtitle: Text(
                      activeChapters.length >= 1000
                          ? '当前 ≥1000 话，自动按 4 位补零（0001 - …）'
                          : '默认 3 位补零（001 - …），满 1000 话自动升 4 位',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          // Output destination card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        '输出目的地',
                        style: Theme.of(context)
                            .textTheme
                            .titleSmall
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      if (isVault) ...[
                        const SizedBox(width: 8),
                        const _ComicInfoPill(
                          icon: Icons.lock_outline_rounded,
                          label: '隐私空间已解锁',
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      if (_isEditingExistingSeries)
                        ChoiceChip(
                          label: const Text('覆盖更新原作品'),
                          selected: _outputMode == _ComicOutputMode.overwrite,
                          onSelected: _building
                              ? null
                              : (_) => setState(
                                    () => _outputMode =
                                        _ComicOutputMode.overwrite,
                                  ),
                        ),
                      ChoiceChip(
                        label: Text(
                          _isEditingExistingSeries
                              ? (isVault ? '另存为新隐私漫画' : '另存为新作品入库')
                              : (isVault ? '加密导入隐私空间' : '导入到书库'),
                        ),
                        selected: _outputMode == _ComicOutputMode.library,
                        onSelected: _building
                            ? null
                            : (_) => setState(
                                  () => _outputMode = _ComicOutputMode.library,
                                ),
                      ),
                      ChoiceChip(
                        label: Text(_isDesktop ? '仅另存到电脑' : '仅导出到目录'),
                        selected: _outputMode == _ComicOutputMode.exportOnly,
                        onSelected: _building
                            ? null
                            : (_) => setState(
                                  () =>
                                      _outputMode = _ComicOutputMode.exportOnly,
                                ),
                      ),
                      if (!_isEditingExistingSeries)
                        ChoiceChip(
                          label: const Text('入库并另存'),
                          selected: _outputMode == _ComicOutputMode.both,
                          onSelected: _building
                              ? null
                              : (_) => setState(
                                    () => _outputMode = _ComicOutputMode.both,
                                  ),
                        ),
                    ],
                  ),
                  if (_outputMode == _ComicOutputMode.exportOnly ||
                      _outputMode == _ComicOutputMode.both) ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            _exportDir ?? '未选择导出文件夹',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: _exportDir == null
                                  ? scheme.onSurfaceVariant
                                  : scheme.onSurface,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: _building ? null : _pickExportDir,
                          child: const Text('选择目录'),
                        ),
                      ],
                    ),
                  ],
                  if (_outputMode == _ComicOutputMode.library ||
                      _outputMode == _ComicOutputMode.both)
                    OrganizerBundlePicker(
                      appState: widget.appState,
                      isComic: true,
                      selectedBundleId: _targetBundleId,
                      enabled: !_building,
                      onChanged: (v) => setState(() => _targetBundleId = v),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChaptersPane(
    BuildContext context, {
    required bool isWide,
    required List<_EditableChapter> activeChapters,
    required int activePages,
    required int activeSize,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final activeSeqById = <String, int>{};
    int seqCounter = 1;
    for (final ch in _chapters) {
      if (ch.included) {
        activeSeqById[ch.id] = seqCounter++;
      }
    }

    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(isWide ? 16 : 12, 10, isWide ? 20 : 12, 8),
          child: SizedBox(
            width: double.infinity,
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _building || _appending
                      ? null
                      : () => _pickArchives(append: true),
                  icon: _appending
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.add_rounded, size: 17),
                  label: const Text('追加压缩包'),
                ),
                OutlinedButton.icon(
                  onPressed: _building || _appending
                      ? null
                      : () => _pickFolder(append: true),
                  icon: const Icon(Icons.create_new_folder_outlined, size: 17),
                  label: const Text('追加文件夹'),
                ),
                TextButton(
                  onPressed: _building ? null : _reverseChapters,
                  child: const Text('反转顺序'),
                ),
                TextButton(
                  onPressed: _building ? null : _renumberSequentially,
                  child: const Text('按顺序重编'),
                ),
                Text(
                  '${activeChapters.length} 话${activePages > 0 ? ' · $activePages 页' : ''} · ${_fmtBytes(activeSize)}',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ReorderableListView.builder(
            buildDefaultDragHandles: false,
            padding: EdgeInsets.fromLTRB(
              isWide ? 12 : 6,
              8,
              isWide ? 20 : 8,
              112,
            ),
            itemCount: _chapters.length,
            onReorderItem: _building
                ? (_, _) {}
                : (oldIdx, newIdx) {
                    setState(() {
                      final item = _chapters.removeAt(oldIdx);
                      _chapters.insert(newIdx, item);
                    });
                  },
            itemBuilder: (ctx, i) {
              final ch = _chapters[i];
              final activeSeq = activeSeqById[ch.id];
              final preserveUntouched = _outputMode == _ComicOutputMode.overwrite &&
                  _overwriteSeriesDir != null &&
                  ch.included &&
                  ch.isUntouchedExisting;
              final outName = activeSeq != null
                  ? (preserveUntouched
                      ? ch.originalExistingFileName!
                      : _previewOutputFilename(
                          activeSeq,
                          activeChapters.length,
                          ch.title,
                        ))
                  : '（已跳过）';
              final subtitleText = activeSeq == null
                  ? '（已跳过）'
                  : (preserveUntouched
                      ? (isWide
                          ? '保持原文件：$outName（未改动，不重传）'
                          : '${ch.pageCount > 0 ? '${ch.pageCount} 页 · ' : ''}保持原文件（不重传）')
                      : (isWide
                          ? '${ch.contentReplaced ? '替换输出：' : '输出：'}$outName'
                          : '${ch.pageCount > 0 ? '${ch.pageCount} 页 · ' : ''}$outName'));

              return Column(
                key: ValueKey(ch.id),
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    dense: isWide,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    onTap: _building ? null : () => _editChapterDialog(ch),
                    leading: Checkbox(
                      value: ch.included,
                      onChanged: _building
                          ? null
                          : (v) => setState(() => ch.included = v ?? true),
                    ),
                    title: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: ch.contentReplaced
                                ? scheme.primaryContainer
                                : scheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            '#${ch.numberLabel}',
                            style: TextStyle(
                              fontSize: 11,
                              fontFamily: 'RobotoMono',
                              color: ch.contentReplaced
                                  ? scheme.onPrimaryContainer
                                  : scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        if (ch.contentReplaced) ...[
                          const SizedBox(width: 5),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.primary.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              '已替换',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: scheme.primary,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            ch.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w500,
                              fontFeatures: kTabularFigures,
                              decoration: ch.included
                                  ? null
                                  : TextDecoration.lineThrough,
                              color: ch.included
                                  ? scheme.onSurface
                                  : scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        if (isWide) ...[
                          const SizedBox(width: 8),
                          Text(
                            '${ch.pageCount > 0 ? '${ch.pageCount} 页 · ' : ''}${ch.formatsSummary}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                    subtitle: Text(
                      subtitleText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: ch.contentReplaced
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (isWide) ...[
                          IconButton(
                            tooltip: '替换本话内容（仅更新这一话）',
                            icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                            onPressed: _building
                                ? null
                                : () => _replaceChapterContent(ch),
                          ),
                          IconButton(
                            tooltip: '编辑话名与话号',
                            icon: const Icon(Icons.edit_outlined, size: 17),
                            onPressed:
                                _building ? null : () => _editChapterDialog(ch),
                          ),
                        ],
                        ReorderableDragStartListener(
                          index: i,
                          enabled: !_building,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Icon(
                              Icons.drag_handle_rounded,
                              size: 20,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildWorkspace(
    BuildContext context, {
    required bool isVault,
    required bool isWide,
    required List<_EditableChapter> activeChapters,
    required int activePages,
    required int activeSize,
  }) {
    final configPane = _buildConfigPane(
      context,
      isVault: isVault,
      isWide: isWide,
      activeChapters: activeChapters,
    );
    final chaptersPane = _buildChaptersPane(
      context,
      isWide: isWide,
      activeChapters: activeChapters,
      activePages: activePages,
      activeSize: activeSize,
    );

    if (isWide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(width: 380, child: configPane),
          const VerticalDivider(width: 1),
          Expanded(child: chaptersPane),
        ],
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
          child: SegmentedButton<int>(
            segments: [
              ButtonSegment(
                value: 0,
                icon: const Icon(Icons.layers_outlined, size: 16),
                label: Text('分话 (${activeChapters.length}/${_chapters.length})'),
              ),
              const ButtonSegment(
                value: 1,
                icon: Icon(Icons.tune_rounded, size: 16),
                label: Text('信息与输出'),
              ),
            ],
            selected: {_compactTabIndex},
            onSelectionChanged: (s) =>
                setState(() => _compactTabIndex = s.first),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: IndexedStack(
            index: _compactTabIndex,
            children: [chaptersPane, configPane],
          ),
        ),
      ],
    );
  }
}

class _EditComicChapterDialog extends StatefulWidget {
  final String initialTitle;
  final String initialNumber;

  const _EditComicChapterDialog({
    required this.initialTitle,
    required this.initialNumber,
  });

  @override
  State<_EditComicChapterDialog> createState() =>
      _EditComicChapterDialogState();
}

class _EditComicChapterDialogState extends State<_EditComicChapterDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _numCtrl;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.initialTitle);
    _numCtrl = TextEditingController(text: widget.initialNumber);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _numCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('编辑话名与话号'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _titleCtrl,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '本话标题',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _numCtrl,
            decoration: const InputDecoration(
              labelText: '话数编号（支持小数，如 12.5）',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton.icon(
          onPressed: () => Navigator.pop(
            context,
            (
              title: _titleCtrl.text.trim(),
              number: _numCtrl.text.trim(),
              replace: true,
            ),
          ),
          icon: const Icon(Icons.swap_horiz_rounded, size: 17),
          label: const Text('替换本话内容'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(
            context,
            (
              title: _titleCtrl.text.trim(),
              number: _numCtrl.text.trim(),
              replace: false,
            ),
          ),
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _ComicInfoPill extends StatelessWidget {
  final IconData icon;
  final String label;

  const _ComicInfoPill({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: scheme.onSecondaryContainer),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: scheme.onSecondaryContainer,
            ),
          ),
        ],
      ),
    );
  }
}
