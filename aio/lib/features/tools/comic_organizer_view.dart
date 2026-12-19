import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

enum _ComicOutputMode { library, exportOnly, both }

enum _ComicReadingStyle { webtoon, mangaRtl, standardLtr }

class _EditableChapter {
  final String id;
  final String sourceKind;
  final String sourcePath;
  final String innerPath;
  final int pageCount;
  final String formatsSummary;
  final int sizeBytes;
  String title;
  String numberLabel;
  bool included = true;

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
  });
}

/// Full desktop workspace for packing raw image folders / `.zip` / `.7z` / `.cbz`
/// into lossless `ZIP_STORED` per-chapter `.cbz` archives with Anansi-standard
/// `ComicInfo.xml` and `cover.*`.
class ComicOrganizerView extends StatefulWidget {
  final AioAppState appState;
  final List<String>? initialSourcePaths;
  final VoidCallback onBack;
  final VoidCallback? onOpenComicTab;

  const ComicOrganizerView({
    super.key,
    required this.appState,
    this.initialSourcePaths,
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
  bool _loading = false;
  bool _building = false;
  String? _loadError;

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

  @override
  void initState() {
    super.initState();
    final initial = widget.initialSourcePaths;
    if (initial != null && initial.isNotEmpty) {
      loadSources(initial);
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

  /// Called by `ToolsTab` when folders or archives are dropped/routed here.
  Future<void> loadSources(List<String> paths) async {
    final clean = paths.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (clean.isEmpty) return;

    setState(() {
      _sourcePaths = clean;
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
      final list = res.chapters
          .map(
            (c) => _EditableChapter(
              id: c.id,
              sourceKind: c.sourceKind,
              sourcePath: c.sourcePath,
              innerPath: c.innerPath,
              pageCount: c.pageCount,
              formatsSummary: c.formatsSummary,
              sizeBytes: c.sizeBytes.toInt(),
              title: c.title,
              numberLabel: c.numberLabel,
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
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$e';
      });
    }
  }

  Future<void> _pickFolder() async {
    // ignore: deprecated_member_use
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: '选择漫画总目录或单话图片文件夹',
    );
    if (dir != null && dir.isNotEmpty && mounted) {
      await loadSources([dir]);
    }
  }

  Future<void> _pickArchives() async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: '选择漫画压缩包（支持多选 .zip / .cbz / .7z / .cb7）',
      type: FileType.custom,
      allowedExtensions: const ['zip', 'cbz', '7z', 'cb7'],
    );
    if (picked.isEmpty || !mounted) return;
    final paths =
        picked.map((f) => f.path ?? '').where((p) => p.isNotEmpty).toList();
    if (paths.isNotEmpty) {
      await loadSources(paths);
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

  Future<void> _editChapterDialog(_EditableChapter ch) async {
    final res = await showDialog<({String title, String number})>(
      context: context,
      builder: (ctx) => _EditComicChapterDialog(
        initialTitle: ch.title,
        initialNumber: ch.numberLabel,
      ),
    );
    if (res != null && mounted) {
      setState(() {
        if (res.title.isNotEmpty) ch.title = res.title;
        if (res.number.isNotEmpty) ch.numberLabel = res.number;
      });
    }
  }

  void _reverseChapters() {
    setState(() {
      _chapters = _chapters.reversed.toList();
    });
  }

  void _renumberSequentially() {
    setState(() {
      int seq = 1;
      for (final ch in _chapters) {
        if (ch.included) {
          ch.numberLabel = '$seq';
          seq++;
        }
      }
    });
    AioToast.show(context, '已按当前顺序重新编排话号 1..N', tone: AioToastTone.neutral);
  }

  String _previewOutputFilename(int activeSeq, int totalActive, String title) {
    final clean = title.trim().isEmpty ? '第$activeSeq话' : title.trim();
    if (!_autoPrefixNumber) return '$clean.cbz';
    final pad = totalActive.toString().length.clamp(3, 6);
    final prefix = activeSeq.toString().padLeft(pad, '0');
    if (clean.startsWith('$prefix - ') ||
        clean.startsWith('$prefix-') ||
        clean.startsWith('${prefix}_') ||
        clean.startsWith('$prefix ') ||
        clean == prefix) {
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
    final needsLibrary =
        _outputMode == _ComicOutputMode.library || _outputMode == _ComicOutputMode.both;
    final needsExport =
        _outputMode == _ComicOutputMode.exportOnly || _outputMode == _ComicOutputMode.both;

    if (needsLibrary && widget.appState.resolvedLibraryRootPath.isEmpty) {
      AioToast.show(context, '请先在设置中配置本地媒体库目录', tone: AioToastTone.warning);
      return;
    }
    if (needsExport && (_exportDir == null || _exportDir!.isEmpty)) {
      await _pickExportDir();
      if (_exportDir == null || _exportDir!.isEmpty || !mounted) return;
    }

    final outputModeStr = switch (_outputMode) {
      _ComicOutputMode.library => isVault ? 'vault' : 'library',
      _ComicOutputMode.exportOnly => 'export',
      _ComicOutputMode.both => isVault ? 'vault_and_export' : 'library_and_export',
    };

    setState(() => _building = true);
    try {
      final result = await rust.buildComicCbzSeries(
        request: ComicBuildRequest(
          seriesTitle: _titleCtrl.text.trim().isEmpty
              ? '未命名漫画'
              : _titleCtrl.text.trim(),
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
        ),
      );

      if (result.importedToVault) {
        await widget.appState.refreshVaultLibrary();
      } else if (needsLibrary) {
        await widget.appState.scanLibrary(silent: true);
      }

      if (!mounted) return;
      setState(() => _building = false);
      await _showSuccessDialog(result, importedToLibrary: needsLibrary);
    } catch (e) {
      if (!mounted) return;
      setState(() => _building = false);
      AioToast.show(context, '无损打包漫画失败：$e', tone: AioToastTone.error);
    }
  }

  Future<void> _showSuccessDialog(
    ComicBuildResult result, {
    required bool importedToLibrary,
  }) async {
    final destLabel = result.importedToVault
        ? '已加密导入隐私空间'
        : (importedToLibrary ? '已导入本地书库' : '已导出到指定目录');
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
        title: const Text('无损 CBZ + ComicInfo.xml 打包完成'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$destLabel · ${result.chapterCount} 话 · ${result.totalPages} 页 · ${_fmtBytes(result.totalSizeBytes.toInt())}',
            ),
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
          if (firstDir != null && Platform.isWindows)
            OutlinedButton.icon(
              onPressed: () {
                widget.appState.openFolderInExplorer(firstDir);
              },
              icon: const Icon(Icons.folder_open_rounded, size: 17),
              label: const Text('打开目录'),
            ),
          if (importedToLibrary && widget.onOpenComicTab != null)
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
    final activeChapters = _chapters.where((c) => c.included).toList();
    final activePages = activeChapters.fold<int>(0, (s, c) => s + c.pageCount);
    final activeSize = activeChapters.fold<int>(0, (s, c) => s + c.sizeBytes);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 20, 8),
          child: Row(
            children: [
              IconButton(
                tooltip: '返回工具箱',
                onPressed: _building ? null : widget.onBack,
                icon: const Icon(Icons.arrow_back_rounded),
              ),
              const SizedBox(width: 4),
              Text(
                '漫画整理 · CBZ + ComicInfo',
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              const SizedBox(width: 12),
              if (_chapters.isNotEmpty) ...[
                _ComicInfoPill(
                  icon: Icons.layers_outlined,
                  label: '${activeChapters.length} / ${_chapters.length} 话',
                ),
                const SizedBox(width: 8),
                _ComicInfoPill(
                  icon: Icons.high_quality_outlined,
                  label: 'STORE 零损原图',
                ),
              ],
              const Spacer(),
              OutlinedButton.icon(
                onPressed: _building ? null : _pickFolder,
                icon: const Icon(Icons.folder_outlined, size: 17),
                label: const Text('选文件夹'),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: _building ? null : _pickArchives,
                icon: const Icon(Icons.archive_outlined, size: 17),
                label: const Text('选压缩包'),
              ),
              if (_chapters.isNotEmpty) ...[
                const SizedBox(width: 10),
                FilledButton.icon(
                  onPressed: _building ? null : _buildComic,
                  icon: _building
                      ? SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: scheme.onPrimary,
                          ),
                        )
                      : const Icon(Icons.inventory_2_outlined, size: 18),
                  label: Text(_building ? '正在打包…' : '无损打包 CBZ'),
                ),
              ],
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: _sourcePaths.isEmpty
              ? _buildEmptyPrompt(context)
              : _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _loadError != null && _chapters.isEmpty
                      ? _buildErrorView(context)
                      : _buildWorkspace(
                          context,
                          isVault: isVault,
                          activeChapters: activeChapters,
                          activePages: activePages,
                          activeSize: activeSize,
                        ),
        ),
      ],
    );
  }

  Widget _buildEmptyPrompt(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 540),
        child: Card(
          margin: const EdgeInsets.all(24),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 40),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Icon(
                    Icons.collections_bookmark_rounded,
                    size: 32,
                    color: scheme.primary,
                  ),
                ),
                const SizedBox(height: 18),
                Text(
                  '拖入或选择漫画文件夹 / 压缩包',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
                const SizedBox(height: 8),
                Text(
                  '支持多话子目录、单话图片目录、.zip / .7z / .cbz（也支持一次拖入多个章节）。原图 WebP / AVIF / JPG / PNG 零重编码 STORE 封装，自动写入标准 ComicInfo.xml。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 22),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    FilledButton.icon(
                      onPressed: _pickFolder,
                      icon: const Icon(Icons.folder_open_rounded, size: 18),
                      label: const Text('选择漫画文件夹'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _pickArchives,
                      icon: const Icon(Icons.archive_outlined, size: 18),
                      label: const Text('选择 .zip / .7z / .cbz'),
                    ),
                  ],
                ),
              ],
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
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              children: [
                OutlinedButton.icon(
                  onPressed: _pickFolder,
                  icon: const Icon(Icons.folder_outlined, size: 17),
                  label: const Text('重选文件夹'),
                ),
                OutlinedButton.icon(
                  onPressed: _pickArchives,
                  icon: const Icon(Icons.archive_outlined, size: 17),
                  label: const Text('重选压缩包'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWorkspace(
    BuildContext context, {
    required bool isVault,
    required List<_EditableChapter> activeChapters,
    required int activePages,
    required int activeSize,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final effectivePreviewBytes = _useFirstPageAsCover
        ? null
        : (_customCoverPreviewBytes ?? _detectedCoverPreviewBytes);

    // Build map of chapter id -> active 1-based sequence number for instant filename preview
    final activeSeqById = <String, int>{};
    int seqCounter = 1;
    for (final ch in _chapters) {
      if (ch.included) {
        activeSeqById[ch.id] = seqCounter++;
      }
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Left metadata & options panel
        SizedBox(
          width: 390,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 88),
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
                                width: 88,
                                height: 122,
                                decoration: BoxDecoration(
                                  color: scheme.surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: scheme.outlineVariant,
                                  ),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: effectivePreviewBytes != null
                                    ? Image.memory(
                                        effectivePreviewBytes,
                                        fit: BoxFit.cover,
                                      )
                                    : Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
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
                              selected:
                                  _readingStyle == _ComicReadingStyle.webtoon,
                              onSelected: _building
                                  ? null
                                  : (_) => setState(
                                        () => _readingStyle =
                                            _ComicReadingStyle.webtoon,
                                      ),
                            ),
                            ChoiceChip(
                              label: const Text('日漫 (右→左)'),
                              selected:
                                  _readingStyle == _ComicReadingStyle.mangaRtl,
                              onSelected: _building
                                  ? null
                                  : (_) => setState(
                                        () => _readingStyle =
                                            _ComicReadingStyle.mangaRtl,
                                      ),
                            ),
                            ChoiceChip(
                              label: const Text('普通 (左→右)'),
                              selected: _readingStyle ==
                                  _ComicReadingStyle.standardLtr,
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
                            ChoiceChip(
                              label: Text(isVault ? '加密导入隐私空间' : '导入到书库'),
                              selected: _outputMode == _ComicOutputMode.library,
                              onSelected: _building
                                  ? null
                                  : (_) => setState(
                                        () =>
                                            _outputMode = _ComicOutputMode.library,
                                      ),
                            ),
                            ChoiceChip(
                              label: const Text('仅另存到电脑'),
                              selected:
                                  _outputMode == _ComicOutputMode.exportOnly,
                              onSelected: _building
                                  ? null
                                  : (_) => setState(
                                        () => _outputMode =
                                            _ComicOutputMode.exportOnly,
                                      ),
                            ),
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
                        if (_outputMode != _ComicOutputMode.library) ...[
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
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),

        const VerticalDivider(width: 1),

        // Right reorderable chapter preview list
        Expanded(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 20, 8),
                child: Row(
                  children: [
                    Text(
                      '分话列表（可拖拽排序）',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      '${activeChapters.length} 话 · ${activePages > 0 ? '$activePages 页 · ' : ''}${_fmtBytes(activeSize)}',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: _building
                          ? null
                          : () => setState(() {
                                for (final c in _chapters) {
                                  c.included = true;
                                }
                              }),
                      child: const Text('全选'),
                    ),
                    TextButton(
                      onPressed: _building ? null : _reverseChapters,
                      child: const Text('反转顺序'),
                    ),
                    TextButton(
                      onPressed: _building ? null : _renumberSequentially,
                      child: const Text('重编话号 1..N'),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ReorderableListView.builder(
                  buildDefaultDragHandles: false,
                  padding: const EdgeInsets.fromLTRB(12, 8, 20, 88),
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
                    final outName = activeSeq != null
                        ? _previewOutputFilename(
                            activeSeq,
                            activeChapters.length,
                            ch.title,
                          )
                        : '（已跳过）';

                    return Column(
                      key: ValueKey(ch.id),
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ListTile(
                          dense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          leading: Checkbox(
                            value: ch.included,
                            onChanged: _building
                                ? null
                                : (v) => setState(
                                      () => ch.included = v ?? true,
                                    ),
                          ),
                          title: Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: scheme.surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  '#${ch.numberLabel}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontFamily: 'RobotoMono',
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  ch.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w500,
                                    decoration: ch.included
                                        ? null
                                        : TextDecoration.lineThrough,
                                    color: ch.included
                                        ? scheme.onSurface
                                        : scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                '${ch.pageCount > 0 ? '${ch.pageCount} 页 · ' : ''}${ch.formatsSummary}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                          subtitle: Text(
                            '输出：$outName',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: '编辑话名与话号',
                                icon: const Icon(Icons.edit_outlined, size: 17),
                                onPressed: _building
                                    ? null
                                    : () => _editChapterDialog(ch),
                              ),
                              ReorderableDragStartListener(
                                index: i,
                                enabled: !_building,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                  ),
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
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(
            context,
            (title: _titleCtrl.text.trim(), number: _numCtrl.text.trim()),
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
