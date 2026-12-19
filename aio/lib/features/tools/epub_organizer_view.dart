import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

enum _EpubOutputMode { library, exportOnly, both }

class _RulePresetOption {
  final String id;
  final String label;
  final String hint;
  const _RulePresetOption(this.id, this.label, this.hint);
}

const _rulePresets = [
  _RulePresetOption('auto', '智能中英文分章', '自动识别第X章/回/节/卷、序章/番外、Chapter 等'),
  _RulePresetOption('cn_strict', '严格中文「第X章」', '仅匹配标准「第X章/回/节/话/卷」，避免误切'),
  _RulePresetOption('numeric', '数字序号标题', '匹配「1. 标题」「001 标题」「【1】」等格式'),
  _RulePresetOption('markdown', 'Markdown 标题', '按 # / ## 标题分章，保留引用、小标题和本地插图'),
  _RulePresetOption('chunk', '按字数分段', '适合无章节标题长文，每 5000 字自动切一节'),
  _RulePresetOption('custom', '自定义正则', '输入 Rust 正则表达式，实时预览匹配章节'),
];

/// Full desktop workspace for converting `.txt` / `.md` manuscripts into dual-compatible
/// EPUB 3 (+ EPUB 2 NCX) ebooks with live chapter-splitting preview.
class EpubOrganizerView extends StatefulWidget {
  final AioAppState appState;
  final String? initialSourcePath;
  final NovelItem? sourceLibraryNovel;
  final VoidCallback onBack;
  final VoidCallback? onOpenNovelTab;

  const EpubOrganizerView({
    super.key,
    required this.appState,
    this.initialSourcePath,
    this.sourceLibraryNovel,
    required this.onBack,
    this.onOpenNovelTab,
  });

  @override
  State<EpubOrganizerView> createState() => EpubOrganizerViewState();
}

class EpubOrganizerViewState extends State<EpubOrganizerView> {
  final _titleCtrl = TextEditingController();
  final _authorCtrl = TextEditingController();
  final _tagsCtrl = TextEditingController();
  final _descCtrl = TextEditingController();
  final _customRegexCtrl = TextEditingController();
  final _chapterFilterCtrl = TextEditingController();

  String? _sourcePath;
  NovelItem? _sourceNovel;
  EpubOrganizePreview? _preview;
  bool _loadingPreview = false;
  bool _building = false;
  String? _loadError;

  String _rulePreset = 'auto';
  int _maxHeadingLen = 50;
  bool _stripIndent = true;

  final Set<int> _excludedIndices = {};
  final Map<int, String> _titleOverrides = {};
  String _chapterFilter = '';

  String? _coverPath;
  Uint8List? _coverRawBytes;
  String? _coverExt;
  Uint8List? _coverPreviewBytes;
  bool _coverCleared = false;

  _EpubOutputMode _outputMode = _EpubOutputMode.library;
  String? _exportDir;
  bool _deleteSourceAfterImport = false;

  Timer? _debounce;
  bool _metaInitializedForCurrentSource = false;

  @override
  void initState() {
    super.initState();
    _sourceNovel = widget.sourceLibraryNovel;
    if (widget.initialSourcePath != null &&
        widget.initialSourcePath!.trim().isNotEmpty) {
      loadSourceFile(
        widget.initialSourcePath!,
        fromLibraryNovel: widget.sourceLibraryNovel,
      );
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _titleCtrl.dispose();
    _authorCtrl.dispose();
    _tagsCtrl.dispose();
    _descCtrl.dispose();
    _customRegexCtrl.dispose();
    _chapterFilterCtrl.dispose();
    super.dispose();
  }

  /// Called by `ToolsTab` when a `.txt` / `.md` file is dropped or routed here.
  Future<void> loadSourceFile(
    String path, {
    NovelItem? fromLibraryNovel,
  }) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return;
    final lower = trimmed.toLowerCase();
    final isMd = lower.endsWith('.md') || lower.endsWith('.markdown');
    setState(() {
      _sourcePath = trimmed;
      _sourceNovel = fromLibraryNovel;
      _rulePreset = isMd ? 'markdown' : 'auto';
      _metaInitializedForCurrentSource = false;
      _excludedIndices.clear();
      _titleOverrides.clear();
      _coverPath = null;
      _coverRawBytes = null;
      _coverExt = null;
      _coverPreviewBytes = null;
      _coverCleared = false;
      _deleteSourceAfterImport = false;
      _loadError = null;
    });
    await _runPreview(resetMeta: true);
  }

  Future<void> _pickSourceFile() async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: '选择小说原稿（TXT / Markdown）',
      type: FileType.custom,
      allowedExtensions: const ['txt', 'md', 'markdown'],
    );
    if (picked.isEmpty || !mounted) return;
    final path = picked.first.path;
    if (path != null && path.isNotEmpty) {
      await loadSourceFile(path);
    }
  }

  Future<void> _runPreview({bool resetMeta = false}) async {
    final src = _sourcePath;
    if (src == null || src.isEmpty) return;
    setState(() {
      _loadingPreview = true;
      _loadError = null;
    });
    try {
      final res = await rust.previewEpubOrganize(
        sourcePath: src,
        rulePreset: _rulePreset,
        customRegex:
            _rulePreset == 'custom' ? _customRegexCtrl.text.trim() : null,
        maxHeadingLen: _maxHeadingLen,
        stripIndent: _stripIndent,
      );
      if (!mounted) return;
      setState(() {
        _preview = res;
        _loadingPreview = false;
        _excludedIndices.clear();
        _titleOverrides.clear();

        if (resetMeta || !_metaInitializedForCurrentSource) {
          _metaInitializedForCurrentSource = true;
          final fallbackTitle = _sourceNovel?.title.trim().isNotEmpty == true
              ? _sourceNovel!.title
              : res.inferredTitle;
          final fallbackAuthor = res.inferredAuthor.isNotEmpty
              ? res.inferredAuthor
              : (_sourceNovel != null &&
                      _sourceNovel!.author.isNotEmpty &&
                      _sourceNovel!.author != '未知作者'
                  ? _sourceNovel!.author
                  : '');
          _titleCtrl.text = fallbackTitle;
          _authorCtrl.text = fallbackAuthor;
          _tagsCtrl.text = res.inferredTags.join(', ');
          _descCtrl.text = res.inferredDescription;
          if (!_coverCleared && _coverRawBytes == null) {
            _coverPath = res.inferredCoverPath;
            _coverPreviewBytes = res.coverPreviewBytes;
          }
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingPreview = false;
        _loadError = '$e';
      });
    }
  }

  void _schedulePreview() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 260), () {
      if (mounted) _runPreview(resetMeta: false);
    });
  }

  Future<void> _pickCoverImage() async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: '选择图书封面图片',
      type: FileType.custom,
      allowedExtensions: const ['jpg', 'jpeg', 'png', 'webp', 'avif'],
    );
    if (picked.isEmpty || !mounted) return;
    final file = picked.first;
    final path = file.path;
    if (path == null || path.isEmpty) return;
    try {
      final rawBytes = await File(path).readAsBytes();
      final previewBytes = await rust.decodePreviewImageFile(absPath: path);
      if (!mounted) return;
      setState(() {
        _coverPath = path;
        _coverRawBytes = rawBytes;
        _coverExt = (file.extension ?? 'jpg').toLowerCase();
        _coverPreviewBytes = previewBytes;
        _coverCleared = false;
      });
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '读取封面图片失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _pickExportDir() async {
    // ignore: deprecated_member_use
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: '选择 EPUB 导出目录',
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

  Future<void> _renameChapterDialog(EpubPreviewChapter ch) async {
    final current = _titleOverrides[ch.index] ?? ch.title;
    final ctrl = TextEditingController(text: current);
    final updated = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('重命名第 ${ch.index + 1} 项章节'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '章节标题',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (updated != null && updated.isNotEmpty && mounted) {
      setState(() {
        if (updated == ch.title) {
          _titleOverrides.remove(ch.index);
        } else {
          _titleOverrides[ch.index] = updated;
        }
      });
    }
  }

  void _excludeShortChapters() {
    final preview = _preview;
    if (preview == null) return;
    int newlyExcluded = 0;
    setState(() {
      for (final ch in preview.chapters) {
        if (ch.charCount < 50 && !_excludedIndices.contains(ch.index)) {
          _excludedIndices.add(ch.index);
          newlyExcluded++;
        }
      }
    });
    AioToast.show(
      context,
      newlyExcluded > 0
          ? '已取消勾选 $newlyExcluded 个极短章节（<50字）'
          : '没有发现新的极短章节（<50字）',
      tone: AioToastTone.neutral,
    );
  }

  String _fmtChars(int chars) {
    if (chars >= 10000) {
      return '${(chars / 10000).toStringAsFixed(1)} 万字';
    }
    return '$chars 字';
  }

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  Future<void> _buildEpub() async {
    final preview = _preview;
    final src = _sourcePath;
    if (preview == null || src == null || _building) return;

    final activeCount = preview.chapters.length - _excludedIndices.length;
    if (activeCount <= 0) {
      AioToast.show(context, '请至少保留一个章节', tone: AioToastTone.warning);
      return;
    }

    final isVault = widget.appState.isVaultUnlocked;
    final needsLibrary =
        _outputMode == _EpubOutputMode.library || _outputMode == _EpubOutputMode.both;
    final needsExport =
        _outputMode == _EpubOutputMode.exportOnly || _outputMode == _EpubOutputMode.both;

    if (needsLibrary && widget.appState.resolvedLibraryRootPath.isEmpty) {
      AioToast.show(context, '请先在设置中配置本地媒体库目录', tone: AioToastTone.warning);
      return;
    }
    if (needsExport && (_exportDir == null || _exportDir!.isEmpty)) {
      await _pickExportDir();
      if (_exportDir == null || _exportDir!.isEmpty || !mounted) return;
    }

    final outputModeStr = switch (_outputMode) {
      _EpubOutputMode.library => isVault ? 'vault' : 'library',
      _EpubOutputMode.exportOnly => 'export',
      _EpubOutputMode.both => isVault ? 'vault_and_export' : 'library_and_export',
    };

    setState(() => _building = true);
    try {
      final overrides = _titleOverrides.entries
          .map((e) => ChapterTitleOverride(index: e.key, title: e.value))
          .toList();
      final result = await rust.buildEpubFromSource(
        request: EpubBuildRequest(
          sourcePath: src,
          rulePreset: _rulePreset,
          customRegex:
              _rulePreset == 'custom' ? _customRegexCtrl.text.trim() : null,
          maxHeadingLen: _maxHeadingLen,
          stripIndent: _stripIndent,
          title: _titleCtrl.text.trim().isEmpty
              ? preview.inferredTitle
              : _titleCtrl.text.trim(),
          author: _authorCtrl.text.trim(),
          description: _descCtrl.text.trim(),
          tags: _parseTags(_tagsCtrl.text),
          language: 'zh-CN',
          coverPath: _coverCleared ? null : _coverPath,
          coverBytes: _coverCleared ? null : _coverRawBytes,
          coverExt: _coverCleared ? null : _coverExt,
          excludedChapterIndices: Uint32List.fromList(_excludedIndices.toList()),
          chapterTitleOverrides: overrides,
          outputMode: outputModeStr,
          libraryRoot: widget.appState.resolvedLibraryRootPath,
          exportDir: needsExport ? _exportDir : null,
        ),
      );

      // Refresh relevant library state
      if (result.importedToVault) {
        await widget.appState.refreshVaultLibrary();
      } else if (needsLibrary) {
        await widget.appState.scanLibrary(silent: true);
      }

      // Optional safe deletion of source library/vault TXT after successful import
      if (_deleteSourceAfterImport && needsLibrary && _sourceNovel != null) {
        final orig = _sourceNovel!;
        if (orig.absPath.startsWith('aiov://')) {
          await widget.appState.deleteVaultItem('novel', orig.id);
        } else {
          await widget.appState.deleteItem(orig.absPath);
        }
      }

      if (!mounted) return;
      setState(() => _building = false);
      await _showSuccessDialog(result, importedToLibrary: needsLibrary);
    } catch (e) {
      if (!mounted) return;
      setState(() => _building = false);
      AioToast.show(context, '生成 EPUB 失败：$e', tone: AioToastTone.error);
    }
  }

  Future<void> _showSuccessDialog(
    EpubBuildResult result, {
    required bool importedToLibrary,
  }) async {
    final destLabel = result.importedToVault
        ? '已加密导入隐私空间'
        : (importedToLibrary ? '已导入本地书库' : '已导出到指定目录');
    final firstPath =
        result.outputPaths.isNotEmpty ? result.outputPaths.first : null;

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(
          Icons.check_circle_outline_rounded,
          color: Theme.of(ctx).colorScheme.primary,
          size: 36,
        ),
        title: const Text('标准 EPUB 3 打包完成'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('$destLabel · 共 ${result.chapterCount} 章 · ${_fmtBytes(result.sizeBytes.toInt())}'),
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
          if (firstPath != null && Platform.isWindows)
            OutlinedButton.icon(
              onPressed: () {
                widget.appState.revealInExplorer(firstPath);
              },
              icon: const Icon(Icons.folder_open_rounded, size: 17),
              label: const Text('定位文件'),
            ),
          if (importedToLibrary && widget.onOpenNovelTab != null)
            FilledButton.tonal(
              onPressed: () {
                Navigator.pop(ctx);
                widget.onOpenNovelTab!();
              },
              child: const Text('前往图书页'),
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
    final preview = _preview;
    final isVault = widget.appState.isVaultUnlocked;

    return Column(
      children: [
        // Top workspace bar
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
                '小说整理 · EPUB 3',
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              const SizedBox(width: 12),
              if (preview != null) ...[
                _InfoPill(
                  icon: Icons.text_snippet_outlined,
                  label: preview.detectedEncoding,
                ),
                const SizedBox(width: 8),
                _InfoPill(
                  icon: Icons.format_list_numbered_rounded,
                  label: '${preview.chapters.length - _excludedIndices.length} / ${preview.chapters.length} 章',
                ),
              ],
              const Spacer(),
              OutlinedButton.icon(
                onPressed: _building ? null : _pickSourceFile,
                icon: const Icon(Icons.file_open_outlined, size: 17),
                label: Text(_sourcePath == null ? '选择原稿' : '更换原稿'),
              ),
              if (preview != null) ...[
                const SizedBox(width: 10),
                FilledButton.icon(
                  onPressed: _building ? null : _buildEpub,
                  icon: _building
                      ? SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: scheme.onPrimary,
                          ),
                        )
                      : const Icon(Icons.auto_fix_high_rounded, size: 18),
                  label: Text(_building ? '正在打包…' : '生成标准 EPUB 3'),
                ),
              ],
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: _sourcePath == null
              ? _buildEmptyDropPrompt(context)
              : _loadingPreview && preview == null
                  ? const Center(child: CircularProgressIndicator())
                  : _loadError != null && preview == null
                      ? _buildErrorView(context)
                      : _buildWorkspaceBody(context, preview!, isVault),
        ),
      ],
    );
  }

  Widget _buildEmptyDropPrompt(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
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
                    Icons.menu_book_rounded,
                    size: 32,
                    color: scheme.primary,
                  ),
                ),
                const SizedBox(height: 18),
                Text(
                  '拖入或选择 TXT / Markdown 小说原稿',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
                const SizedBox(height: 8),
                Text(
                  '自动识别 UTF-8 / GB18030 / GBK / UTF-16 编码，智能正则分章并提供目录实时预览，输出双兼容标准 EPUB 3。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 22),
                FilledButton.icon(
                  onPressed: _pickSourceFile,
                  icon: const Icon(Icons.folder_open_rounded, size: 18),
                  label: const Text('选择 .txt / .md 文件'),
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
            Text('解析原稿失败', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              _loadError ?? '',
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: _pickSourceFile,
              icon: const Icon(Icons.file_open_outlined, size: 17),
              label: const Text('重新选择文件'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWorkspaceBody(
    BuildContext context,
    EpubOrganizePreview preview,
    bool isVault,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final filteredChapters = _chapterFilter.isEmpty
        ? preview.chapters
        : preview.chapters.where((c) {
            final t = (_titleOverrides[c.index] ?? c.title).toLowerCase();
            return t.contains(_chapterFilter.toLowerCase()) ||
                c.excerpt.toLowerCase().contains(_chapterFilter.toLowerCase());
          }).toList();

    final showSingleChapterHint =
        preview.chapters.length == 1 && preview.totalChars.toInt() > 12000;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Left configuration panel
        SizedBox(
          width: 390,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 88),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Metadata & cover card
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              '图书信息与封面',
                              style: Theme.of(context)
                                  .textTheme
                                  .titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            const Spacer(),
                            Text(
                              _fmtChars(preview.totalChars.toInt()),
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Cover preview
                            InkWell(
                              borderRadius: BorderRadius.circular(10),
                              onTap: _building ? null : _pickCoverImage,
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
                                child: !_coverCleared && _coverPreviewBytes != null
                                    ? Image.memory(
                                        _coverPreviewBytes!,
                                        fit: BoxFit.cover,
                                      )
                                    : Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            Icons.add_photo_alternate_outlined,
                                            color: scheme.onSurfaceVariant,
                                            size: 24,
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            '选择封面',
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
                                children: [
                                  TextField(
                                    controller: _titleCtrl,
                                    enabled: !_building,
                                    decoration: const InputDecoration(
                                      labelText: '书名',
                                      isDense: true,
                                      border: OutlineInputBorder(),
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  TextField(
                                    controller: _authorCtrl,
                                    enabled: !_building,
                                    decoration: const InputDecoration(
                                      labelText: '作者',
                                      hintText: '留空默认「未知作者」',
                                      isDense: true,
                                      border: OutlineInputBorder(),
                                    ),
                                  ),
                                  if (!_coverCleared &&
                                      _coverPreviewBytes != null) ...[
                                    const SizedBox(height: 6),
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton(
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                          ),
                                        ),
                                        onPressed: _building
                                            ? null
                                            : () => setState(() {
                                                  _coverCleared = true;
                                                  _coverPath = null;
                                                  _coverRawBytes = null;
                                                  _coverPreviewBytes = null;
                                                }),
                                        child: const Text('移除封面'),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _tagsCtrl,
                          enabled: !_building,
                          decoration: const InputDecoration(
                            labelText: '标签',
                            hintText: '逗号分隔，如：科幻, 悬疑, 短篇',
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
                            labelText: '简介',
                            hintText: '留空将自动截取首章开头作为简介',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                const SizedBox(height: 12),

                // Chapter splitting rule card
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              '分章规则',
                              style: Theme.of(context)
                                  .textTheme
                                  .titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            const Spacer(),
                            if (_loadingPreview)
                              const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final opt in _rulePresets)
                              ChoiceChip(
                                label: Text(
                                  opt.label,
                                  style: const TextStyle(fontSize: 12.5),
                                ),
                                tooltip: opt.hint,
                                visualDensity: VisualDensity.compact,
                                selected: _rulePreset == opt.id,
                                onSelected: _building
                                    ? null
                                    : (_) {
                                        if (_rulePreset != opt.id) {
                                          setState(() => _rulePreset = opt.id);
                                          _runPreview(resetMeta: false);
                                        }
                                      },
                              ),
                          ],
                        ),
                        if (_rulePreset == 'custom') ...[
                          const SizedBox(height: 10),
                          TextField(
                            controller: _customRegexCtrl,
                            enabled: !_building,
                            onChanged: (_) => _schedulePreview(),
                            decoration: InputDecoration(
                              labelText: '自定义章节标题正则',
                              hintText: r'例：^第[0-9一二三四五六七八九十百千]+章.*$',
                              isDense: true,
                              border: const OutlineInputBorder(),
                              errorText: preview.regexError,
                            ),
                          ),
                        ],
                        const SizedBox(height: 8),
                        if (_rulePreset != 'markdown' && _rulePreset != 'chunk')
                          Row(
                            children: [
                              Text(
                                '标题最大字数：$_maxHeadingLen',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                              Expanded(
                                child: Slider(
                                  value: _maxHeadingLen.toDouble(),
                                  min: 20,
                                  max: 100,
                                  divisions: 16,
                                  onChanged: _building
                                      ? null
                                      : (v) {
                                          setState(
                                            () => _maxHeadingLen = v.round(),
                                          );
                                          _schedulePreview();
                                        },
                                ),
                              ),
                            ],
                          ),
                        CheckboxListTile(
                          value: _stripIndent,
                          onChanged: _building
                              ? null
                              : (v) {
                                  setState(() => _stripIndent = v ?? true);
                                  _runPreview(resetMeta: false);
                                },
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          controlAffinity: ListTileControlAffinity.leading,
                          title: const Text(
                            '清除段首多余全角/半角空格',
                            style: TextStyle(fontSize: 13),
                          ),
                          subtitle: const Text(
                            '由 EPUB 样式表统一缩进，排版更整齐',
                            style: TextStyle(fontSize: 11.5),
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
                              _InfoPill(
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
                              selected: _outputMode == _EpubOutputMode.library,
                              onSelected: _building
                                  ? null
                                  : (_) => setState(
                                        () => _outputMode = _EpubOutputMode.library,
                                      ),
                            ),
                            ChoiceChip(
                              label: const Text('仅另存到电脑'),
                              selected:
                                  _outputMode == _EpubOutputMode.exportOnly,
                              onSelected: _building
                                  ? null
                                  : (_) => setState(
                                        () => _outputMode =
                                            _EpubOutputMode.exportOnly,
                                      ),
                            ),
                            ChoiceChip(
                              label: const Text('入库并另存'),
                              selected: _outputMode == _EpubOutputMode.both,
                              onSelected: _building
                                  ? null
                                  : (_) => setState(
                                        () => _outputMode = _EpubOutputMode.both,
                                      ),
                            ),
                          ],
                        ),
                        if (_outputMode != _EpubOutputMode.library) ...[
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
                        if (_sourceNovel != null &&
                            _outputMode != _EpubOutputMode.exportOnly) ...[
                          const SizedBox(height: 6),
                          CheckboxListTile(
                            value: _deleteSourceAfterImport,
                            onChanged: _building
                                ? null
                                : (v) => setState(
                                      () => _deleteSourceAfterImport = v ?? false,
                                    ),
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            controlAffinity: ListTileControlAffinity.leading,
                            title: const Text(
                              '转换完成后删除原书库 TXT 文件',
                              style: TextStyle(fontSize: 12.5),
                            ),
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

        // Right live chapter preview panel
        Expanded(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 20, 8),
                child: Row(
                  children: [
                    Text(
                      '章节实时预览',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      width: 210,
                      height: 34,
                      child: TextField(
                        controller: _chapterFilterCtrl,
                        onChanged: (v) =>
                            setState(() => _chapterFilter = v.trim()),
                        style: const TextStyle(fontSize: 13),
                        decoration: InputDecoration(
                          hintText: '筛选章节标题或片段',
                          prefixIcon: const Icon(Icons.search_rounded, size: 16),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(vertical: 6),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(18),
                          ),
                        ),
                      ),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: _building
                          ? null
                          : () => setState(() => _excludedIndices.clear()),
                      child: const Text('全选'),
                    ),
                    TextButton(
                      onPressed: _building ? null : _excludeShortChapters,
                      child: const Text('剔除极短章(<50字)'),
                    ),
                  ],
                ),
              ),
              if (showSingleChapterHint)
                Container(
                  margin: const EdgeInsets.fromLTRB(16, 0, 20, 8),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: scheme.tertiaryContainer.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.lightbulb_outline_rounded,
                        size: 18,
                        color: scheme.onTertiaryContainer,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '当前只识别到 1 个长章节，可在左侧切换「数字序号标题」「自定义正则」或「按字数分段」。',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: scheme.onTertiaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              const Divider(height: 1),
              Expanded(
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 8, 20, 88),
                  itemCount: filteredChapters.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (ctx, i) {
                    final ch = filteredChapters[i];
                    final included = !_excludedIndices.contains(ch.index);
                    final displayTitle = _titleOverrides[ch.index] ?? ch.title;

                    return ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      leading: Checkbox(
                        value: included,
                        onChanged: _building
                            ? null
                            : (v) => setState(() {
                                  if (v == true) {
                                    _excludedIndices.remove(ch.index);
                                  } else {
                                    _excludedIndices.add(ch.index);
                                  }
                                }),
                      ),
                      title: Row(
                        children: [
                          Text(
                            '#${ch.index + 1}',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontFamily: 'RobotoMono',
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              displayTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: FontWeight.w500,
                                decoration: included
                                    ? null
                                    : TextDecoration.lineThrough,
                                color: included
                                    ? scheme.onSurface
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${ch.charCount} 字 · ${ch.paragraphCount} 段',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                      subtitle: ch.excerpt.isEmpty
                          ? Text(
                              '（无正文段落）',
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant.withValues(
                                  alpha: 0.65,
                                ),
                              ),
                            )
                          : Text(
                              ch.excerpt,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                      trailing: IconButton(
                        tooltip: '重命名章节',
                        icon: const Icon(Icons.edit_outlined, size: 17),
                        onPressed: _building
                            ? null
                            : () => _renameChapterDialog(ch),
                      ),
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

class _InfoPill extends StatelessWidget {
  final IconData icon;
  final String label;

  const _InfoPill({required this.icon, required this.label});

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
