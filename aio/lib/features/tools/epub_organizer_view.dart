import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

enum _EpubInputMode { none, file, paste }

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

class _StitchedChapter {
  final String id;
  String title;
  String body;
  bool included = true;

  _StitchedChapter({
    required this.id,
    required this.title,
    required this.body,
  });

  int get charCount {
    int count = 0;
    for (final line in body.split('\n')) {
      final t = line.trim();
      if (t.isNotEmpty) count += t.length;
    }
    return count;
  }

  int get paragraphCount {
    int count = 0;
    for (final line in body.split('\n')) {
      if (line.trim().isNotEmpty) count++;
    }
    return count;
  }

  String get excerpt {
    final buf = StringBuffer();
    for (final line in body.split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      if (buf.isNotEmpty) buf.write(' ');
      buf.write(t);
      if (buf.length >= 120) break;
    }
    final s = buf.toString();
    return s.length > 110 ? '${s.substring(0, 110)}…' : s;
  }
}

/// Full desktop workspace for converting `.txt` / `.md` manuscripts OR web-copied
/// clipboard text / chapter-by-chapter stitches into dual-compatible EPUB 3 (+ EPUB 2 NCX) ebooks.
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

  _EpubInputMode _inputMode = _EpubInputMode.none;

  // File-source state
  String? _sourcePath;
  NovelItem? _sourceNovel;
  EpubOrganizePreview? _preview;
  bool _loadingPreview = false;
  String? _loadError;
  final Set<int> _excludedIndices = {};
  final Map<int, String> _titleOverrides = {};
  String _chapterFilter = '';

  // Clipboard / manual stitch state
  final List<_StitchedChapter> _stitchedChapters = [];
  int _stitchedIdSeq = 0;
  String? _lastPastedRawSignature;
  String? _pasteRegexError;

  // Shared configuration & build state
  bool _building = false;
  String _rulePreset = 'auto';
  int _maxHeadingLen = 50;
  bool _stripIndent = true;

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
    HardwareKeyboard.instance.addHandler(_handleShortcutKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleShortcutKey);
    _debounce?.cancel();
    _titleCtrl.dispose();
    _authorCtrl.dispose();
    _tagsCtrl.dispose();
    _descCtrl.dispose();
    _customRegexCtrl.dispose();
    _chapterFilterCtrl.dispose();
    super.dispose();
  }

  bool _isTextFieldFocused() {
    final focusCtx = FocusManager.instance.primaryFocus?.context;
    if (focusCtx == null) return false;
    if (focusCtx.widget is EditableText) return true;
    return focusCtx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool _handleShortcutKey(KeyEvent event) {
    if (!mounted || _building) return false;
    if (event is! KeyDownEvent) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    if (ModalRoute.of(context)?.isCurrent != true) return false;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    if (!ctrl || event.logicalKey != LogicalKeyboardKey.keyV) return false;
    if (_isTextFieldFocused()) return false;

    final shift = HardwareKeyboard.instance.isShiftPressed;
    if (_inputMode == _EpubInputMode.none) {
      _pasteClipboardAutoSplit(enterPasteMode: true);
      return true;
    }
    if (_inputMode == _EpubInputMode.paste) {
      if (shift) {
        _pasteClipboardAutoSplit(enterPasteMode: false);
      } else {
        _appendSingleChapterFromClipboard();
      }
      return true;
    }
    return false;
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
      _inputMode = _EpubInputMode.file;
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

  void _enterPasteMode({bool resetExisting = false}) {
    setState(() {
      _inputMode = _EpubInputMode.paste;
      _sourcePath = null;
      _sourceNovel = null;
      _preview = null;
      _loadError = null;
      _pasteRegexError = null;
      if (resetExisting) {
        _stitchedChapters.clear();
        _lastPastedRawSignature = null;
        _titleCtrl.clear();
        _authorCtrl.clear();
        _tagsCtrl.clear();
        _descCtrl.clear();
      }
    });
  }

  Future<String?> _readClipboardText() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text;
      if (text == null || text.trim().isEmpty) {
        if (mounted) {
          AioToast.show(
            context,
            '剪贴板中没有文字内容，请先在网页选中正文后按 Ctrl+C 复制',
            tone: AioToastTone.warning,
          );
        }
        return null;
      }
      return text;
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '读取剪贴板失败：$e', tone: AioToastTone.error);
      }
      return null;
    }
  }

  void _applyInferredMetaIfEmpty(PastedNovelParseResult res) {
    if (_titleCtrl.text.trim().isEmpty && res.inferredTitle.trim().isNotEmpty) {
      _titleCtrl.text = res.inferredTitle.trim();
    }
    if (_authorCtrl.text.trim().isEmpty &&
        res.inferredAuthor.trim().isNotEmpty) {
      _authorCtrl.text = res.inferredAuthor.trim();
    }
    if (_descCtrl.text.trim().isEmpty &&
        res.inferredDescription.trim().isNotEmpty) {
      _descCtrl.text = res.inferredDescription.trim();
    }
    if (_tagsCtrl.text.trim().isEmpty && res.inferredTags.isNotEmpty) {
      _tagsCtrl.text = res.inferredTags.join(', ');
    }
  }

  /// Reads clipboard and runs full chapter-splitting (ideal for copying an entire
  /// short story or a multi-chapter web text dump).
  Future<void> _pasteClipboardAutoSplit({required bool enterPasteMode}) async {
    final text = await _readClipboardText();
    if (text == null || !mounted) return;
    await _importRawTextWithSplit(text, enterPasteMode: enterPasteMode);
  }

  Future<void> _importRawTextWithSplit(
    String rawText, {
    required bool enterPasteMode,
  }) async {
    try {
      final res = await rust.parsePastedNovelText(
        rawText: rawText,
        rulePreset: _rulePreset,
        customRegex:
            _rulePreset == 'custom' ? _customRegexCtrl.text.trim() : null,
        maxHeadingLen: _maxHeadingLen,
        stripIndent: _stripIndent,
      );
      if (!mounted) return;
      if (res.chapters.isEmpty) {
        AioToast.show(context, '未识别到有效正文段落', tone: AioToastTone.warning);
        return;
      }

      setState(() {
        if (enterPasteMode) {
          _inputMode = _EpubInputMode.paste;
          _sourcePath = null;
          _sourceNovel = null;
          _preview = null;
        }
        _pasteRegexError = res.regexError;
        _applyInferredMetaIfEmpty(res);
        final startIdx = _stitchedChapters.length;
        for (var i = 0; i < res.chapters.length; i++) {
          final ch = res.chapters[i];
          final title = ch.title.trim().isEmpty
              ? '第 ${startIdx + i + 1} 章'
              : ch.title.trim();
          _stitchedChapters.add(
            _StitchedChapter(
              id: 'st_${++_stitchedIdSeq}',
              title: title,
              body: ch.body,
            ),
          );
        }
        _lastPastedRawSignature = rawText.trim();
      });

      AioToast.show(
        context,
        res.chapters.length == 1
            ? '已导入 1 章「${_stitchedChapters.last.title}」'
            : '已智能拆分为 ${res.chapters.length} 章并加入列表',
        tone: AioToastTone.success,
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '解析粘贴文本失败：$e', tone: AioToastTone.error);
      }
    }
  }

  /// Reads clipboard as a single new chapter and appends it to the stitch list
  /// (ideal for chapter-by-chapter paginated web novels).
  Future<void> _appendSingleChapterFromClipboard() async {
    final text = await _readClipboardText();
    if (text == null || !mounted) return;

    final sig = text.trim();
    if (_lastPastedRawSignature != null &&
        _lastPastedRawSignature == sig &&
        _stitchedChapters.isNotEmpty) {
      AioToast.show(
        context,
        '剪贴板内容与上一章完全一致，已防重跳过（请先在网页复制下一章）',
        tone: AioToastTone.warning,
      );
      return;
    }

    try {
      final res = await rust.parsePastedNovelText(
        rawText: text,
        rulePreset: 'single_chapter',
        maxHeadingLen: _maxHeadingLen,
        stripIndent: _stripIndent,
      );
      if (!mounted || res.chapters.isEmpty) return;

      final ch = res.chapters.first;
      final nextNum = _stitchedChapters.length + 1;
      final title =
          ch.title.trim().isEmpty ? '第 $nextNum 章' : ch.title.trim();

      setState(() {
        _inputMode = _EpubInputMode.paste;
        _sourcePath = null;
        _sourceNovel = null;
        _preview = null;
        _stitchedChapters.add(
          _StitchedChapter(
            id: 'st_${++_stitchedIdSeq}',
            title: title,
            body: ch.body,
          ),
        );
        _lastPastedRawSignature = sig;
      });

      AioToast.show(
        context,
        '已追加第 $nextNum 章「$title」（${ch.charCount} 字）',
        tone: AioToastTone.success,
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '追加章节失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _openChapterEditorDialog({_StitchedChapter? editing}) async {
    final isNew = editing == null;
    final res = await showDialog<({String action, String title, String body})>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _StitchedChapterEditorDialog(
        isNew: isNew,
        initialTitle: editing?.title ?? '第 ${_stitchedChapters.length + 1} 章',
        initialBody: editing?.body ?? '',
      ),
    );
    if (!mounted || res == null) return;
    if (res.action == 'split') {
      await _importRawTextWithSplit(res.body, enterPasteMode: true);
    } else if (res.action == 'save') {
      setState(() {
        if (isNew) {
          _inputMode = _EpubInputMode.paste;
          _stitchedChapters.add(
            _StitchedChapter(
              id: 'st_${++_stitchedIdSeq}',
              title: res.title.isEmpty
                  ? '第 ${_stitchedChapters.length + 1} 章'
                  : res.title,
              body: res.body,
            ),
          );
        } else {
          editing.title = res.title.isEmpty ? editing.title : res.title;
          editing.body = res.body;
        }
      });
    }
  }

  Future<void> _clearStitchedChapters() async {
    if (_stitchedChapters.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空已拼接的章节？'),
        content: Text('将清空当前列表中的 ${_stitchedChapters.length} 个章节（不影响已导入书库的文件）。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      setState(() {
        _stitchedChapters.clear();
        _lastPastedRawSignature = null;
      });
    }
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
    if (_inputMode != _EpubInputMode.file) return;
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

  Future<void> _renameFileChapterDialog(EpubPreviewChapter ch) async {
    final current = _titleOverrides[ch.index] ?? ch.title;
    final updated = await showDialog<String>(
      context: context,
      builder: (ctx) => _RenameChapterTitleDialog(
        dialogTitle: '重命名第 ${ch.index + 1} 项章节',
        initialTitle: current,
      ),
    );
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

  void _excludeShortFileChapters() {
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

  void _excludeShortStitchedChapters() {
    int newlyExcluded = 0;
    setState(() {
      for (final ch in _stitchedChapters) {
        if (ch.included && ch.charCount < 50) {
          ch.included = false;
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
    if (_building) return;
    final isPaste = _inputMode == _EpubInputMode.paste;

    if (isPaste) {
      final active = _stitchedChapters
          .where((c) => c.included && c.body.trim().isNotEmpty)
          .toList();
      if (active.isEmpty) {
        AioToast.show(context, '请先粘贴或添加至少一个有正文的章节', tone: AioToastTone.warning);
        return;
      }
    } else {
      final preview = _preview;
      if (preview == null || _sourcePath == null) return;
      final activeCount = preview.chapters.length - _excludedIndices.length;
      if (activeCount <= 0) {
        AioToast.show(context, '请至少保留一个章节', tone: AioToastTone.warning);
        return;
      }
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
      final EpubBuildResult result;
      if (isPaste) {
        final active = _stitchedChapters
            .where((c) => c.included && c.body.trim().isNotEmpty)
            .toList();
        final resolvedTitle = _titleCtrl.text.trim().isNotEmpty
            ? _titleCtrl.text.trim()
            : (active.first.title.trim().isNotEmpty
                ? active.first.title.trim()
                : '网页整理小说');
        result = await rust.buildEpubFromChapters(
          request: EpubChaptersBuildRequest(
            title: resolvedTitle,
            author: _authorCtrl.text.trim(),
            description: _descCtrl.text.trim(),
            tags: _parseTags(_tagsCtrl.text),
            language: 'zh-CN',
            stripIndent: _stripIndent,
            coverPath: _coverCleared ? null : _coverPath,
            coverBytes: _coverCleared ? null : _coverRawBytes,
            coverExt: _coverCleared ? null : _coverExt,
            chapters: active
                .map((c) => ManualEpubChapterInput(title: c.title, body: c.body))
                .toList(),
            outputMode: outputModeStr,
            libraryRoot: widget.appState.resolvedLibraryRootPath,
            exportDir: needsExport ? _exportDir : null,
          ),
        );
      } else {
        final preview = _preview!;
        final overrides = _titleOverrides.entries
            .map((e) => ChapterTitleOverride(index: e.key, title: e.value))
            .toList();
        result = await rust.buildEpubFromSource(
          request: EpubBuildRequest(
            sourcePath: _sourcePath!,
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
            excludedChapterIndices:
                Uint32List.fromList(_excludedIndices.toList()),
            chapterTitleOverrides: overrides,
            outputMode: outputModeStr,
            libraryRoot: widget.appState.resolvedLibraryRootPath,
            exportDir: needsExport ? _exportDir : null,
          ),
        );
      }

      if (result.importedToVault) {
        await widget.appState.refreshVaultLibrary();
      } else if (needsLibrary) {
        await widget.appState.scanLibrary(silent: true);
      }

      if (!isPaste &&
          _deleteSourceAfterImport &&
          needsLibrary &&
          _sourceNovel != null) {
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
            Text(
              '$destLabel · 共 ${result.chapterCount} 章 · ${_fmtBytes(result.sizeBytes.toInt())}',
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
    final isPaste = _inputMode == _EpubInputMode.paste;
    final isFile = _inputMode == _EpubInputMode.file;

    final activeStitchedCount =
        _stitchedChapters.where((c) => c.included && c.body.trim().isNotEmpty).length;
    final canBuild = isPaste
        ? activeStitchedCount > 0
        : (preview != null && preview.chapters.length > _excludedIndices.length);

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
              if (isFile && preview != null) ...[
                _InfoPill(
                  icon: Icons.text_snippet_outlined,
                  label: preview.detectedEncoding,
                ),
                const SizedBox(width: 8),
                _InfoPill(
                  icon: Icons.format_list_numbered_rounded,
                  label:
                      '${preview.chapters.length - _excludedIndices.length} / ${preview.chapters.length} 章',
                ),
              ] else if (isPaste) ...[
                const _InfoPill(
                  icon: Icons.content_paste_rounded,
                  label: '网页粘贴 / 拼章',
                ),
                const SizedBox(width: 8),
                _InfoPill(
                  icon: Icons.format_list_numbered_rounded,
                  label: '$activeStitchedCount / ${_stitchedChapters.length} 章',
                ),
              ],
              const Spacer(),
              if (!isPaste)
                OutlinedButton.icon(
                  onPressed: _building ? null : () => _enterPasteMode(),
                  icon: const Icon(Icons.content_paste_go_rounded, size: 17),
                  label: const Text('网页粘贴拼章'),
                ),
              if (!isPaste) const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: _building ? null : _pickSourceFile,
                icon: const Icon(Icons.file_open_outlined, size: 17),
                label: Text(isFile ? '更换原稿' : '选择本地文件'),
              ),
              if (_inputMode != _EpubInputMode.none) ...[
                const SizedBox(width: 10),
                FilledButton.icon(
                  onPressed: _building || !canBuild ? null : _buildEpub,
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
          child: switch (_inputMode) {
            _EpubInputMode.none => _buildEmptyLanding(context),
            _EpubInputMode.paste => _buildPasteWorkspace(context, isVault),
            _EpubInputMode.file => _loadingPreview && preview == null
                ? const Center(child: CircularProgressIndicator())
                : _loadError != null && preview == null
                    ? _buildErrorView(context)
                    : _buildFileWorkspace(context, preview!, isVault),
          },
        ),
      ],
    );
  }

  Widget _buildEmptyLanding(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 590),
        child: Card(
          margin: const EdgeInsets.all(24),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 38),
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
                  '拖入本地原稿，或直接从网页复制粘贴',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
                const SizedBox(height: 8),
                Text(
                  '支持 .txt / .md 文件（自动识别 UTF-8 / GBK 编码与智能分章），也支持直接从网页复制整篇或一章章粘贴拼接，一键输出双兼容标准 EPUB 3。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.55,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 24),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: [
                    FilledButton.icon(
                      onPressed: _pickSourceFile,
                      icon: const Icon(Icons.folder_open_rounded, size: 18),
                      label: const Text('选择 .txt / .md 文件'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: () =>
                          _pasteClipboardAutoSplit(enterPasteMode: true),
                      icon: const Icon(Icons.content_paste_rounded, size: 18),
                      label: const Text('从剪贴板粘贴文本'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _enterPasteMode(resetExisting: true),
                      icon: const Icon(Icons.playlist_add_rounded, size: 18),
                      label: const Text('新建逐章拼接'),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Text(
                  '快捷提示：在网页按 Ctrl+C 复制正文后，回到此页直接按 Ctrl+V 即可载入',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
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

  Widget _buildLeftConfigColumn(
    BuildContext context, {
    required bool isVault,
    required int totalChars,
    required String? regexError,
    required bool isPasteMode,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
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
                          _fmtChars(totalChars),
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
                                    mainAxisAlignment: MainAxisAlignment.center,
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

            // Chapter splitting & text cleanup card
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          isPasteMode ? '智能分章与网页清洗' : '分章规则',
                          style: Theme.of(context)
                              .textTheme
                              .titleSmall
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const Spacer(),
                        if (!isPasteMode && _loadingPreview)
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
                                      if (!isPasteMode) {
                                        _runPreview(resetMeta: false);
                                      }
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
                          errorText: regexError,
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
                              if (!isPasteMode) {
                                _runPreview(resetMeta: false);
                              }
                            },
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(
                        isPasteMode
                            ? '清理段首空格与网页不可见字符'
                            : '清除段首多余全角/半角空格',
                        style: const TextStyle(fontSize: 13),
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
                          const _InfoPill(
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
                          selected: _outputMode == _EpubOutputMode.exportOnly,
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
                    if (!isPasteMode &&
                        _sourceNovel != null &&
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
    );
  }

  Widget _buildPasteWorkspace(BuildContext context, bool isVault) {
    final scheme = Theme.of(context).colorScheme;
    final totalChars = _stitchedChapters
        .where((c) => c.included)
        .fold<int>(0, (sum, c) => sum + c.charCount);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildLeftConfigColumn(
          context,
          isVault: isVault,
          totalChars: totalChars,
          regexError: _pasteRegexError,
          isPasteMode: true,
        ),
        const VerticalDivider(width: 1),
        Expanded(
          child: Column(
            children: [
              // Rapid capture toolbar
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 20, 10),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed:
                          _building ? null : _appendSingleChapterFromClipboard,
                      icon: const Icon(Icons.content_paste_go_rounded, size: 17),
                      label: const Text('从剪贴板追加一章 (Ctrl+V)'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _building
                          ? null
                          : () =>
                              _pasteClipboardAutoSplit(enterPasteMode: false),
                      icon: const Icon(Icons.call_split_rounded, size: 17),
                      label: const Text('剪贴板智能分章 (Ctrl+Shift+V)'),
                    ),
                    OutlinedButton.icon(
                      onPressed:
                          _building ? null : () => _openChapterEditorDialog(),
                      icon: const Icon(Icons.edit_note_rounded, size: 18),
                      label: const Text('手动输入 / 粘贴'),
                    ),
                    if (_stitchedChapters.length >= 2)
                      TextButton(
                        onPressed:
                            _building ? null : _excludeShortStitchedChapters,
                        child: const Text('剔除极短章(<50字)'),
                      ),
                    if (_stitchedChapters.isNotEmpty)
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: scheme.error,
                        ),
                        onPressed: _building ? null : _clearStitchedChapters,
                        child: const Text('清空'),
                      ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: _stitchedChapters.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(28),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.content_paste_rounded,
                                size: 42,
                                color: scheme.primary.withValues(alpha: 0.7),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                '还没有添加章节',
                                style: Theme.of(context)
                                    .textTheme
                                    .titleMedium
                                    ?.copyWith(fontWeight: FontWeight.w600),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '在浏览器复制一章正文（Ctrl+C），切回 AiO 直接按 Ctrl+V 或点上方「从剪贴板追加一章」；\n如果一次复制了整本/多章，点「剪贴板智能分章」会自动拆开。',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 13,
                                  height: 1.55,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    : ReorderableListView.builder(
                        buildDefaultDragHandles: false,
                        padding: const EdgeInsets.fromLTRB(12, 8, 20, 88),
                        itemCount: _stitchedChapters.length,
                        onReorderItem: _building
                            ? (_, _) {}
                            : (oldIdx, newIdx) {
                                setState(() {
                                  final item =
                                      _stitchedChapters.removeAt(oldIdx);
                                  _stitchedChapters.insert(newIdx, item);
                                });
                              },
                        itemBuilder: (ctx, i) {
                          final ch = _stitchedChapters[i];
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
                                onTap: _building
                                    ? null
                                    : () => _openChapterEditorDialog(
                                          editing: ch,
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
                                    Text(
                                      '#${i + 1}',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontFamily: 'RobotoMono',
                                        color: scheme.onSurfaceVariant,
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
                                      '${ch.charCount} 字 · ${ch.paragraphCount} 段',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                                subtitle: Text(
                                  ch.excerpt.isEmpty
                                      ? '（空正文，点击编辑）'
                                      : ch.excerpt,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    IconButton(
                                      tooltip: '编辑标题与正文',
                                      icon: const Icon(
                                        Icons.edit_outlined,
                                        size: 17,
                                      ),
                                      onPressed: _building
                                          ? null
                                          : () => _openChapterEditorDialog(
                                                editing: ch,
                                              ),
                                    ),
                                    IconButton(
                                      tooltip: '移除此章',
                                      icon: Icon(
                                        Icons.delete_outline_rounded,
                                        size: 18,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                      onPressed: _building
                                          ? null
                                          : () => setState(
                                                () => _stitchedChapters
                                                    .removeAt(i),
                                              ),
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

  Widget _buildFileWorkspace(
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
        _buildLeftConfigColumn(
          context,
          isVault: isVault,
          totalChars: preview.totalChars.toInt(),
          regexError: preview.regexError,
          isPasteMode: false,
        ),
        const VerticalDivider(width: 1),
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
                          contentPadding:
                              const EdgeInsets.symmetric(vertical: 6),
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
                      onPressed: _building ? null : _excludeShortFileChapters,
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
                            : () => _renameFileChapterDialog(ch),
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

class _StitchedChapterEditorDialog extends StatefulWidget {
  final bool isNew;
  final String initialTitle;
  final String initialBody;

  const _StitchedChapterEditorDialog({
    required this.isNew,
    required this.initialTitle,
    required this.initialBody,
  });

  @override
  State<_StitchedChapterEditorDialog> createState() =>
      _StitchedChapterEditorDialogState();
}

class _StitchedChapterEditorDialogState
    extends State<_StitchedChapterEditorDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _bodyCtrl;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.initialTitle);
    _bodyCtrl = TextEditingController(text: widget.initialBody);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _bodyCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final charLen = _bodyCtrl.text
        .split('\n')
        .map((l) => l.trim().length)
        .fold<int>(0, (a, b) => a + b);

    return AlertDialog(
      title: Row(
        children: [
          Text(widget.isNew ? '手动输入 / 粘贴章节' : '编辑章节'),
          const Spacer(),
          Text(
            '$charLen 字',
            style: TextStyle(
              fontSize: 12.5,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 660,
        height: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _titleCtrl,
                    decoration: const InputDecoration(
                      labelText: '章节标题',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: () {
                    final lines =
                        _bodyCtrl.text.replaceAll('\r\n', '\n').split('\n');
                    final idx = lines.indexWhere((l) => l.trim().isNotEmpty);
                    if (idx >= 0) {
                      _titleCtrl.text = lines[idx].trim();
                      lines.removeAt(idx);
                      _bodyCtrl.text = lines.join('\n').trimLeft();
                      setState(() {});
                    }
                  },
                  icon: const Icon(Icons.title_rounded, size: 16),
                  label: const Text('首行提为标题'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Expanded(
              child: TextField(
                controller: _bodyCtrl,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  labelText: '正文内容（支持直接 Ctrl+V 粘贴网页文本）',
                  alignLabelWithHint: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        if (widget.isNew)
          OutlinedButton(
            onPressed: _bodyCtrl.text.trim().isEmpty
                ? null
                : () => Navigator.pop(
                      context,
                      (
                        action: 'split',
                        title: _titleCtrl.text.trim(),
                        body: _bodyCtrl.text,
                      ),
                    ),
            child: const Text('按左侧规则拆分为多章'),
          ),
        FilledButton(
          onPressed: _bodyCtrl.text.trim().isEmpty
              ? null
              : () => Navigator.pop(
                    context,
                    (
                      action: 'save',
                      title: _titleCtrl.text.trim(),
                      body: _bodyCtrl.text,
                    ),
                  ),
          child: Text(widget.isNew ? '添加此章' : '保存修改'),
        ),
      ],
    );
  }
}

class _RenameChapterTitleDialog extends StatefulWidget {
  final String dialogTitle;
  final String initialTitle;

  const _RenameChapterTitleDialog({
    required this.dialogTitle,
    required this.initialTitle,
  });

  @override
  State<_RenameChapterTitleDialog> createState() =>
      _RenameChapterTitleDialogState();
}

class _RenameChapterTitleDialogState extends State<_RenameChapterTitleDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialTitle);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.dialogTitle),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        decoration: const InputDecoration(
          labelText: '章节标题',
          border: OutlineInputBorder(),
        ),
        onSubmitted: (v) => Navigator.pop(context, v.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _ctrl.text.trim()),
          child: const Text('确定'),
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
