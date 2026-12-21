import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/utils/chapter_title_formatter.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/shelf_bundle_ui.dart';
import 'package:aio/features/novel/novel_session_cache.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

enum _EpubInputMode { none, file, paste }

enum _EpubOutputMode { overwrite, library, exportOnly, both }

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
  final int? sourceEpubChapterIndex;
  final bool hasOriginalImages;
  String title;
  String body;
  bool bodyModified;
  bool included = true;

  _StitchedChapter({
    required this.id,
    required this.title,
    required this.body,
    this.sourceEpubChapterIndex,
    this.hasOriginalImages = false,
    this.bodyModified = true,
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

/// Cross-platform responsive workspace for:
/// 1) Converting `.txt` / `.md` manuscripts into dual-compatible EPUB 3,
/// 2) Stitching web-copied clipboard text chapter-by-chapter into EPUB 3,
/// 3) Opening, editing, appending chapters to, and overwriting existing `.epub` books
///    (both Public Library & Encrypted Vault).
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
  int _compactTabIndex = 0; // 0 = chapters, 1 = metadata & output

  // File-source state (for .txt / .md)
  String? _sourcePath;
  NovelItem? _sourceNovel;
  EpubOrganizePreview? _preview;
  bool _loadingPreview = false;
  String? _loadError;
  final Set<int> _excludedIndices = {};
  final Map<int, String> _titleOverrides = {};
  String _chapterFilter = '';

  // Clipboard / manual stitch / existing EPUB edit state
  final List<_StitchedChapter> _stitchedChapters = [];
  int _stitchedIdSeq = 0;
  String? _lastPastedRawSignature;
  String? _pasteRegexError;
  String? _editingExistingEpubPath;
  String? _editingVaultNovelId;
  bool _keepSourceEpubCover = false;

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
  String? _targetBundleId;
  bool _deleteSourceAfterImport = false;

  Timer? _debounce;
  bool _metaInitializedForCurrentSource = false;

  bool get _isDesktop => Platform.isWindows;
  bool get _isEditingExistingEpub =>
      _editingExistingEpubPath != null && _editingExistingEpubPath!.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _sourceNovel = widget.sourceLibraryNovel;
    final initPath = widget.initialSourcePath?.trim();
    if (initPath != null && initPath.isNotEmpty) {
      final isEpub = widget.sourceLibraryNovel?.format == 'epub' ||
          initPath.toLowerCase().endsWith('.epub');
      if (isEpub) {
        loadExistingEpub(initPath, fromLibraryNovel: widget.sourceLibraryNovel);
      } else {
        loadSourceFile(initPath, fromLibraryNovel: widget.sourceLibraryNovel);
      }
    }
    if (_isDesktop) {
      HardwareKeyboard.instance.addHandler(_handleShortcutKey);
    }
  }

  @override
  void dispose() {
    if (_isDesktop) {
      HardwareKeyboard.instance.removeHandler(_handleShortcutKey);
    }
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

  /// Loads a `.txt` or `.md` source file for rule-based EPUB conversion.
  Future<void> loadSourceFile(
    String path, {
    NovelItem? fromLibraryNovel,
  }) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return;
    if (trimmed.toLowerCase().endsWith('.epub') ||
        fromLibraryNovel?.format == 'epub') {
      await loadExistingEpub(trimmed, fromLibraryNovel: fromLibraryNovel);
      return;
    }
    final lower = trimmed.toLowerCase();
    final isMd = lower.endsWith('.md') || lower.endsWith('.markdown');
    setState(() {
      _inputMode = _EpubInputMode.file;
      _compactTabIndex = 0;
      _sourcePath = trimmed;
      _sourceNovel = fromLibraryNovel;
      _editingExistingEpubPath = null;
      _editingVaultNovelId = null;
      _keepSourceEpubCover = false;
      _rulePreset = isMd ? 'markdown' : 'auto';
      _metaInitializedForCurrentSource = false;
      _excludedIndices.clear();
      _titleOverrides.clear();
      _coverPath = null;
      _coverRawBytes = null;
      _coverExt = null;
      _coverPreviewBytes = null;
      _coverCleared = false;
      _outputMode = _EpubOutputMode.library;
      _deleteSourceAfterImport = false;
      _loadError = null;
    });
    await _runPreview(resetMeta: true);
  }

  /// Loads an existing `.epub` (local disk OR Vault `aiov://` novel) into the
  /// bidirectional chapter editor so user can edit text, reorder, delete, append, and overwrite.
  Future<void> loadExistingEpub(
    String epubPath, {
    NovelItem? fromLibraryNovel,
  }) async {
    final trimmed = epubPath.trim();
    if (trimmed.isEmpty) return;
    setState(() {
      _inputMode = _EpubInputMode.paste;
      _compactTabIndex = 0;
      _loadingPreview = true;
      _loadError = null;
      _sourcePath = null;
      _preview = null;
      _sourceNovel = fromLibraryNovel;
      _editingExistingEpubPath = trimmed;
      _editingVaultNovelId =
          trimmed.startsWith('aiov://') ? fromLibraryNovel?.id : null;
      _stitchedChapters.clear();
      _lastPastedRawSignature = null;
      _pasteRegexError = null;
      _coverPath = null;
      _coverRawBytes = null;
      _coverExt = null;
      _coverPreviewBytes = null;
      _coverCleared = false;
      _keepSourceEpubCover = false;
      _outputMode = _EpubOutputMode.overwrite;
    });

    try {
      final res = await rust.inspectExistingEpub(epubPath: trimmed);
      if (!mounted) return;
      setState(() {
        _loadingPreview = false;
        _titleCtrl.text = res.title;
        _authorCtrl.text = res.author == '未知作者' ? '' : res.author;
        _tagsCtrl.text = res.tags.join(', ');
        _descCtrl.text = res.description;
        _keepSourceEpubCover = res.hasCover;
        _coverPreviewBytes = res.coverPreviewBytes;
        for (final ch in res.chapters) {
          _stitchedChapters.add(
            _StitchedChapter(
              id: 'ep_${++_stitchedIdSeq}',
              title: ch.title,
              body: ch.body,
              sourceEpubChapterIndex: ch.sourceIndex,
              hasOriginalImages: ch.hasImages,
              bodyModified: false,
            ),
          );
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

  void _enterPasteMode({bool resetExisting = false}) {
    setState(() {
      _inputMode = _EpubInputMode.paste;
      _compactTabIndex = 0;
      _sourcePath = null;
      _sourceNovel = null;
      _preview = null;
      _loadError = null;
      _pasteRegexError = null;
      if (resetExisting) {
        _editingExistingEpubPath = null;
        _editingVaultNovelId = null;
        _keepSourceEpubCover = false;
        _outputMode = _EpubOutputMode.library;
        _stitchedChapters.clear();
        _lastPastedRawSignature = null;
        _titleCtrl.clear();
        _authorCtrl.clear();
        _tagsCtrl.clear();
        _descCtrl.clear();
        _coverPath = null;
        _coverRawBytes = null;
        _coverPreviewBytes = null;
        _coverCleared = false;
      }
    });
  }

  Future<void> _pickExistingLibraryEpub() async {
    final epubs = widget.appState.novels
        .where((n) => n.format == 'epub')
        .toList();
    if (epubs.isEmpty) {
      AioToast.show(context, '当前书库中还没有 EPUB 图书', tone: AioToastTone.neutral);
      return;
    }

    final picked = await showModalBottomSheet<NovelItem>(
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
                          ? '选择隐私空间中的 EPUB'
                          : '选择书库中的 EPUB 编辑 / 追更',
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
                  itemCount: epubs.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final n = epubs[i];
                    return ListTile(
                      leading: const Icon(Icons.menu_book_rounded),
                      title: Text(
                        n.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        n.author,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => Navigator.pop(ctx, n),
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
      await loadExistingEpub(picked.absPath, fromLibraryNovel: picked);
    }
  }

  Future<String?> _readClipboardText() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text;
      if (text == null || text.trim().isEmpty) {
        if (mounted) {
          AioToast.show(
            context,
            '剪贴板中没有文字内容，请先在网页选中正文并复制',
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
          _compactTabIndex = 0;
          _sourcePath = null;
          _sourceNovel = null;
          _preview = null;
        }
        _pasteRegexError = res.regexError;
        _applyInferredMetaIfEmpty(res);
        for (var i = 0; i < res.chapters.length; i++) {
          final ch = res.chapters[i];
          final title = ch.title.trim().isEmpty
              ? nextSequentialChapterNumber(
                  _stitchedChapters.map((c) => c.title).toList(),
                )
              : formatUnifiedChapterTitle(ch.title);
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

  Future<void> _appendSingleChapterFromClipboard() async {
    final text = await _readClipboardText();
    if (text == null || !mounted) return;

    final sig = text.trim();
    if (_lastPastedRawSignature != null &&
        _lastPastedRawSignature == sig &&
        _stitchedChapters.isNotEmpty) {
      AioToast.show(
        context,
        '剪贴板内容与上一章完全一致，已防重跳过（请先复制下一章）',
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
      final nextNum = nextSequentialChapterNumber(
        _stitchedChapters.map((c) => c.title).toList(),
      );
      final title = ch.title.trim().isEmpty
          ? nextNum
          : formatUnifiedChapterTitle(ch.title);

      setState(() {
        _inputMode = _EpubInputMode.paste;
        _compactTabIndex = 0;
        _sourcePath = null;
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
        '已追加章节「$title」（${ch.charCount} 字）',
        tone: AioToastTone.success,
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '追加章节失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _appendChaptersFromFile() async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: '选择要追加的章节文件（TXT / MD / EPUB）',
      type: FileType.custom,
      allowedExtensions: const ['txt', 'md', 'markdown', 'epub'],
    );
    if (picked.isEmpty || !mounted) return;
    final path = picked.first.path;
    if (path == null || path.isEmpty) return;

    try {
      if (path.toLowerCase().endsWith('.epub')) {
        final ep = await rust.inspectExistingEpub(epubPath: path);
        if (!mounted) return;
        setState(() {
          for (final ch in ep.chapters) {
            _stitchedChapters.add(
              _StitchedChapter(
                id: 'app_${++_stitchedIdSeq}',
                title: ch.title,
                body: ch.body,
              ),
            );
          }
        });
        AioToast.show(
          context,
          '已从 EPUB 追加 ${ep.chapters.length} 章',
          tone: AioToastTone.success,
        );
      } else {
        final res = await rust.parseNovelFileToChapters(
          sourcePath: path,
          rulePreset: _rulePreset,
          customRegex:
              _rulePreset == 'custom' ? _customRegexCtrl.text.trim() : null,
          maxHeadingLen: _maxHeadingLen,
          stripIndent: _stripIndent,
        );
        if (!mounted) return;
        setState(() {
          _applyInferredMetaIfEmpty(res);
          for (final ch in res.chapters) {
            _stitchedChapters.add(
              _StitchedChapter(
                id: 'app_${++_stitchedIdSeq}',
                title: ch.title.trim().isEmpty
                    ? nextSequentialChapterNumber(
                        _stitchedChapters.map((c) => c.title).toList(),
                      )
                    : formatUnifiedChapterTitle(ch.title),
                body: ch.body,
              ),
            );
          }
        });
        AioToast.show(
          context,
          '已从文件追加 ${res.chapters.length} 章',
          tone: AioToastTone.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '读取追加文件失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _openChapterEditor({_StitchedChapter? editing}) async {
    final isNew = editing == null;
    final initialTitle = editing?.title ??
        nextSequentialChapterNumber(
          _stitchedChapters.map((c) => c.title).toList(),
        );
    final initialBody = editing?.body ?? '';
    final hasOrigImages = editing?.hasOriginalImages == true &&
        editing?.bodyModified == false;
    final useFullScreen = MediaQuery.sizeOf(context).width < 700;

    final ({String action, String title, String body})? res;
    if (useFullScreen) {
      res = await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => _FullScreenChapterEditorPage(
            isNew: isNew,
            initialTitle: initialTitle,
            initialBody: initialBody,
            hasOriginalImages: hasOrigImages,
          ),
        ),
      );
    } else {
      res = await showDialog<({String action, String title, String body})>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => _StitchedChapterEditorDialog(
          isNew: isNew,
          initialTitle: initialTitle,
          initialBody: initialBody,
          hasOriginalImages: hasOrigImages,
        ),
      );
    }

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
              title: res!.title.isEmpty
                  ? nextSequentialChapterNumber(
                      _stitchedChapters.map((c) => c.title).toList(),
                    )
                  : res.title,
              body: res.body,
            ),
          );
        } else {
          final bodyChanged = res!.body != editing.body;
          editing.title = res.title.isEmpty ? editing.title : res.title;
          if (bodyChanged) {
            editing.body = res.body;
            editing.bodyModified = true;
          }
        }
      });
    }
  }

  Future<void> _clearStitchedChapters() async {
    if (_stitchedChapters.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空当前章节列表？'),
        content: Text('将清空当前工作台中的 ${_stitchedChapters.length} 个章节（不影响书库里已保存的原文件）。'),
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
      dialogTitle: '选择小说原稿或已有 EPUB（TXT / MD / EPUB）',
      type: FileType.custom,
      allowedExtensions: const ['txt', 'md', 'markdown', 'epub'],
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
        _keepSourceEpubCover = false;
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

  void _renumberFileChaptersSequentially() {
    final preview = _preview;
    if (preview == null || preview.chapters.isEmpty) return;
    int seq = 1;
    setState(() {
      for (final ch in preview.chapters) {
        if (_excludedIndices.contains(ch.index)) continue;
        final current = _titleOverrides[ch.index] ?? ch.title;
        final next = formatSequentiallyRenumberedTitle(seq++, current);
        if (next == ch.title) {
          _titleOverrides.remove(ch.index);
        } else {
          _titleOverrides[ch.index] = next;
        }
      }
    });
    AioToast.show(
      context,
      '已按当前顺序重编为 1..${seq - 1}（数字 + 标题）',
      tone: AioToastTone.neutral,
    );
  }

  void _renumberStitchedChaptersSequentially() {
    if (_stitchedChapters.isEmpty) return;
    int seq = 1;
    setState(() {
      for (final ch in _stitchedChapters) {
        if (!ch.included) continue;
        ch.title = formatSequentiallyRenumberedTitle(seq++, ch.title);
      }
    });
    AioToast.show(
      context,
      '已按当前顺序重编为 1..${seq - 1}（数字 + 标题）',
      tone: AioToastTone.neutral,
    );
  }

  void _excludeShortStitchedChapters() {
    int newlyExcluded = 0;
    setState(() {
      for (final ch in _stitchedChapters) {
        if (ch.included && ch.charCount < 50 && !ch.hasOriginalImages) {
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
          .where((c) =>
              c.included &&
              (c.body.trim().isNotEmpty ||
                  (c.hasOriginalImages && !c.bodyModified)))
          .toList();
      if (active.isEmpty) {
        AioToast.show(context, '请先保留至少一个有效章节', tone: AioToastTone.warning);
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
    final effectiveMode =
        (_outputMode == _EpubOutputMode.overwrite && !_isEditingExistingEpub)
            ? _EpubOutputMode.library
            : _outputMode;

    final needsLibrary = effectiveMode == _EpubOutputMode.library ||
        effectiveMode == _EpubOutputMode.both;
    final needsOverwrite = effectiveMode == _EpubOutputMode.overwrite;
    final needsExport = effectiveMode == _EpubOutputMode.exportOnly ||
        effectiveMode == _EpubOutputMode.both;

    if (needsLibrary && widget.appState.resolvedLibraryRootPath.isEmpty) {
      AioToast.show(context, '请先在设置中配置本地媒体库目录', tone: AioToastTone.warning);
      return;
    }
    if (needsExport && (_exportDir == null || _exportDir!.isEmpty)) {
      await _pickExportDir();
      if (_exportDir == null || _exportDir!.isEmpty || !mounted) return;
    }

    final outputModeStr = switch (effectiveMode) {
      _EpubOutputMode.overwrite => 'overwrite',
      _EpubOutputMode.library => isVault ? 'vault' : 'library',
      _EpubOutputMode.exportOnly => 'export',
      _EpubOutputMode.both => isVault ? 'vault_and_export' : 'library_and_export',
    };

    final beforeIds = widget.appState.novels.map((n) => n.id).toSet();
    setState(() => _building = true);
    try {
      final EpubBuildResult result;
      if (isPaste) {
        final active = _stitchedChapters
            .where((c) =>
                c.included &&
                (c.body.trim().isNotEmpty ||
                    (c.hasOriginalImages && !c.bodyModified)))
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
            sourceEpubPath: _editingExistingEpubPath,
            keepSourceCover: _keepSourceEpubCover && !_coverCleared,
            coverPath: _coverCleared ? null : _coverPath,
            coverBytes: _coverCleared ? null : _coverRawBytes,
            coverExt: _coverCleared ? null : _coverExt,
            chapters: active
                .map(
                  (c) => ManualEpubChapterInput(
                    title: c.title,
                    body: c.body,
                    sourceEpubChapterIndex: c.sourceEpubChapterIndex,
                    bodyModified: c.bodyModified,
                  ),
                )
                .toList(),
            outputMode: outputModeStr,
            libraryRoot: widget.appState.resolvedLibraryRootPath,
            exportDir: needsExport ? _exportDir : null,
            overwriteTargetPath: needsOverwrite && _editingVaultNovelId == null
                ? _editingExistingEpubPath
                : null,
            overwriteVaultNovelId:
                needsOverwrite ? _editingVaultNovelId : null,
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

      if (_editingExistingEpubPath != null) {
        NovelSessionCache.instance.invalidate(_editingExistingEpubPath!);
      }
      for (final p in result.outputPaths) {
        NovelSessionCache.instance.invalidate(p);
      }
      if (result.importedToVault) {
        NovelSessionCache.instance.clearVaultEntries();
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
          isComic: false,
        );
        if (targetBundle != null) {
          final afterNovels = widget.appState.novels;
          NovelItem? imported;
          final newlyAdded =
              afterNovels.where((n) => !beforeIds.contains(n.id)).toList();
          if (newlyAdded.length == 1) {
            imported = newlyAdded.first;
          } else {
            final normOutputs = result.outputPaths
                .map((p) => p.replaceAll('\\', '/').toLowerCase())
                .toList();
            for (final n in afterNovels) {
              final absNorm = n.absPath.replaceAll('\\', '/').toLowerCase();
              if (normOutputs.any((o) => o == absNorm)) {
                imported = n;
                break;
              }
            }
            imported ??= newlyAdded.isNotEmpty ? newlyAdded.first : null;
          }
          if (imported != null) {
            await widget.appState.addItemToShelfBundle(
              isComic: false,
              bundleId: targetBundle.id,
              itemId: imported.id,
            );
            assignedBundleName = targetBundle.name;
          }
        }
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
      await _showSuccessDialog(
        result,
        importedOrUpdatedInLibrary: needsLibrary || needsOverwrite,
        wasOverwrite: needsOverwrite,
        assignedBundleName: assignedBundleName,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _building = false);
      AioToast.show(context, '生成 EPUB 失败：$e', tone: AioToastTone.error);
    }
  }

  Future<void> _showSuccessDialog(
    EpubBuildResult result, {
    required bool importedOrUpdatedInLibrary,
    required bool wasOverwrite,
    String? assignedBundleName,
  }) async {
    final destLabel = wasOverwrite
        ? (result.importedToVault ? '已覆盖更新隐私空间原书' : '已覆盖更新原 EPUB 文件')
        : (result.importedToVault
            ? '已加密导入隐私空间'
            : (importedOrUpdatedInLibrary ? '已导入本地书库' : '已导出到指定目录'));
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
        title: Text(wasOverwrite ? 'EPUB 保存更新完成' : '标准 EPUB 3 打包完成'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$destLabel · 共 ${result.chapterCount} 章 · ${_fmtBytes(result.sizeBytes.toInt())}',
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
          if (firstPath != null && _isDesktop)
            OutlinedButton.icon(
              onPressed: () {
                widget.appState.revealInExplorer(firstPath);
              },
              icon: const Icon(Icons.folder_open_rounded, size: 17),
              label: const Text('定位文件'),
            ),
          if (importedOrUpdatedInLibrary && widget.onOpenNovelTab != null)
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
    final isWide = MediaQuery.sizeOf(context).width >= 820;

    final activeStitchedCount = _stitchedChapters
        .where((c) =>
            c.included &&
            (c.body.trim().isNotEmpty ||
                (c.hasOriginalImages && !c.bodyModified)))
        .length;
    final canBuild = isPaste
        ? activeStitchedCount > 0
        : (preview != null && preview.chapters.length > _excludedIndices.length);
    final saveLabel = _isEditingExistingEpub &&
            _outputMode == _EpubOutputMode.overwrite
        ? (isWide ? '保存更新原书' : '保存')
        : (isWide ? '生成标准 EPUB 3' : '生成');

    return Column(
      children: [
        // Adaptive top bar: roomy on desktop/tablet, compact overflow-free on phone portrait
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
                  _isEditingExistingEpub
                      ? (isWide ? '编辑 EPUB · 章节与续更' : '编辑 EPUB')
                      : (isWide ? '小说整理 · EPUB 3' : '小说整理'),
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
                  _InfoPill(
                    icon: _isEditingExistingEpub
                        ? Icons.edit_document
                        : Icons.content_paste_rounded,
                    label: _isEditingExistingEpub ? '编辑已有 EPUB' : '网页粘贴 / 拼章',
                  ),
                  const SizedBox(width: 8),
                  _InfoPill(
                    icon: Icons.format_list_numbered_rounded,
                    label: '$activeStitchedCount / ${_stitchedChapters.length} 章',
                  ),
                ],
                const Spacer(),
                if (!isPaste) ...[
                  OutlinedButton.icon(
                    onPressed: _building ? null : () => _enterPasteMode(),
                    icon: const Icon(Icons.content_paste_go_rounded, size: 17),
                    label: const Text('网页粘贴拼章'),
                  ),
                  const SizedBox(width: 8),
                ],
                OutlinedButton.icon(
                  onPressed: _building ? null : _pickSourceFile,
                  icon: const Icon(Icons.file_open_outlined, size: 17),
                  label: Text(isFile ? '更换文件' : '打开文件 / EPUB'),
                ),
              ] else ...[
                const Spacer(),
                PopupMenuButton<String>(
                  tooltip: '切换来源',
                  enabled: !_building,
                  onSelected: (v) {
                    if (v == 'file') _pickSourceFile();
                    if (v == 'lib_epub') _pickExistingLibraryEpub();
                    if (v == 'paste') _enterPasteMode(resetExisting: true);
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'file',
                      child: Text('打开本地文件（TXT/MD/EPUB）'),
                    ),
                    PopupMenuItem(
                      value: 'lib_epub',
                      child: Text('编辑书库已有 EPUB…'),
                    ),
                    PopupMenuItem(
                      value: 'paste',
                      child: Text('新建空白逐章拼接'),
                    ),
                  ],
                ),
              ],
              if (_inputMode != _EpubInputMode.none) ...[
                SizedBox(width: isWide ? 10 : 4),
                FilledButton.icon(
                  onPressed: _building || !canBuild ? null : _buildEpub,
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
                          _isEditingExistingEpub
                              ? Icons.save_outlined
                              : Icons.auto_fix_high_rounded,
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
          child: switch (_inputMode) {
            _EpubInputMode.none => _buildEmptyLanding(context, isWide),
            _EpubInputMode.paste => _loadingPreview
                ? const Center(child: CircularProgressIndicator())
                : _loadError != null && _stitchedChapters.isEmpty
                    ? _buildErrorView(context)
                    : _buildPasteWorkspace(context, isVault, isWide),
            _EpubInputMode.file => _loadingPreview && preview == null
                ? const Center(child: CircularProgressIndicator())
                : _loadError != null && preview == null
                    ? _buildErrorView(context)
                    : _buildFileWorkspace(context, preview!, isVault, isWide),
          },
        ),
      ],
    );
  }

  Widget _buildEmptyLanding(BuildContext context, bool isWide) {
    final scheme = Theme.of(context).colorScheme;
    final hasLibEpubs =
        widget.appState.novels.any((n) => n.format == 'epub');

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(isWide ? 24 : 16, 20, isWide ? 24 : 16, 104),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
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
                      Icons.menu_book_rounded,
                      size: 30,
                      color: scheme.primary,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    _isDesktop
                        ? '拖入本地文件，或从网页直接粘贴整理'
                        : '整理本地文本、粘贴网页小说或编辑已有 EPUB',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '支持 .txt / .md 原稿智能分章、网页剪贴板逐章拼接，也支持直接打开已有 .epub 编辑章节、调序和追加更新。',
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
                    children: [
                      FilledButton.icon(
                        onPressed: _pickSourceFile,
                        icon: const Icon(Icons.folder_open_rounded, size: 18),
                        label: const Text('选择 .txt / .md / .epub'),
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
                      if (hasLibEpubs)
                        OutlinedButton.icon(
                          onPressed: _pickExistingLibraryEpub,
                          icon: const Icon(Icons.edit_document, size: 18),
                          label: const Text('编辑书库已有 EPUB'),
                        ),
                    ],
                  ),
                  if (_isDesktop) ...[
                    const SizedBox(height: 16),
                    Text(
                      '桌面快捷键：在网页 Ctrl+C 复制正文后，回到此页按 Ctrl+V 可直接载入',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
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
            Text('解析失败', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              _loadError ?? '',
              textAlign: TextAlign.center,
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

  Widget _buildConfigScrollView(
    BuildContext context, {
    required bool isVault,
    required int totalChars,
    required String? regexError,
    required bool isPasteMode,
    required bool isWide,
  }) {
    final scheme = Theme.of(context).colorScheme;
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
                          width: 84,
                          height: 118,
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
                                (_coverPreviewBytes != null ||
                                    _keepSourceEpubCover)) ...[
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
                                            _keepSourceEpubCover = false;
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

          // Chapter splitting & cleanup card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        isPasteMode ? '智能分章与清洗规则' : '分章规则',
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
                      if (_isEditingExistingEpub)
                        ChoiceChip(
                          label: const Text('覆盖更新原书'),
                          selected: _outputMode == _EpubOutputMode.overwrite,
                          onSelected: _building
                              ? null
                              : (_) => setState(
                                    () =>
                                        _outputMode = _EpubOutputMode.overwrite,
                                  ),
                        ),
                      ChoiceChip(
                        label: Text(
                          _isEditingExistingEpub
                              ? (isVault ? '另存为新隐私书' : '另存为新书入库')
                              : (isVault ? '加密导入隐私空间' : '导入到书库'),
                        ),
                        selected: _outputMode == _EpubOutputMode.library,
                        onSelected: _building
                            ? null
                            : (_) => setState(
                                  () => _outputMode = _EpubOutputMode.library,
                                ),
                      ),
                      ChoiceChip(
                        label: Text(_isDesktop ? '仅另存到电脑' : '仅导出到目录'),
                        selected: _outputMode == _EpubOutputMode.exportOnly,
                        onSelected: _building
                            ? null
                            : (_) => setState(
                                  () =>
                                      _outputMode = _EpubOutputMode.exportOnly,
                                ),
                      ),
                      if (!_isEditingExistingEpub)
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
                  if (_outputMode == _EpubOutputMode.exportOnly ||
                      _outputMode == _EpubOutputMode.both) ...[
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
                  if (_outputMode == _EpubOutputMode.library ||
                      _outputMode == _EpubOutputMode.both)
                    OrganizerBundlePicker(
                      appState: widget.appState,
                      isComic: false,
                      selectedBundleId: _targetBundleId,
                      enabled: !_building,
                      onChanged: (v) => setState(() => _targetBundleId = v),
                    ),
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
    );
  }

  Widget _buildCompactTabSwitcher({
    required String chaptersLabel,
    required String infoLabel,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
      child: SegmentedButton<int>(
        segments: [
          ButtonSegment(
            value: 0,
            icon: const Icon(Icons.format_list_numbered_rounded, size: 16),
            label: Text(chaptersLabel),
          ),
          ButtonSegment(
            value: 1,
            icon: const Icon(Icons.tune_rounded, size: 16),
            label: Text(infoLabel),
          ),
        ],
        selected: {_compactTabIndex},
        onSelectionChanged: (s) => setState(() => _compactTabIndex = s.first),
      ),
    );
  }

  Widget _buildPasteChaptersPane(BuildContext context, bool isWide) {
    final scheme = Theme.of(context).colorScheme;
    final pasteOneLabel =
        _isDesktop ? '从剪贴板追加一章 (Ctrl+V)' : '剪贴板追加一章';
    final splitClipLabel =
        _isDesktop ? '剪贴板智能分章 (Ctrl+Shift+V)' : '剪贴板智能分章';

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
                  onPressed:
                      _building ? null : _appendSingleChapterFromClipboard,
                  icon: const Icon(Icons.content_paste_go_rounded, size: 17),
                  label: Text(pasteOneLabel),
                ),
                OutlinedButton.icon(
                  onPressed: _building
                      ? null
                      : () => _pasteClipboardAutoSplit(enterPasteMode: false),
                  icon: const Icon(Icons.call_split_rounded, size: 17),
                  label: Text(splitClipLabel),
                ),
                OutlinedButton.icon(
                  onPressed: _building ? null : _appendChaptersFromFile,
                  icon: const Icon(Icons.note_add_outlined, size: 17),
                  label: const Text('从文件追加'),
                ),
                OutlinedButton.icon(
                  onPressed: _building ? null : () => _openChapterEditor(),
                  icon: const Icon(Icons.edit_note_rounded, size: 18),
                  label: const Text('手动输入'),
                ),
                if (_stitchedChapters.isNotEmpty)
                  TextButton(
                    onPressed: _building
                        ? null
                        : _renumberStitchedChaptersSequentially,
                    child: const Text('按顺序重编'),
                  ),
                if (_stitchedChapters.length >= 2)
                  TextButton(
                    onPressed: _building ? null : _excludeShortStitchedChapters,
                    child: const Text('剔除极短章'),
                  ),
                if (_stitchedChapters.isNotEmpty)
                  TextButton(
                    style: TextButton.styleFrom(foregroundColor: scheme.error),
                    onPressed: _building ? null : _clearStitchedChapters,
                    child: const Text('清空'),
                  ),
              ],
            ),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: _stitchedChapters.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.content_paste_rounded,
                          size: 40,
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
                          _isDesktop
                              ? '在浏览器复制一章正文（Ctrl+C），切回 AiO 直接按 Ctrl+V 或点上方「从剪贴板追加一章」；\n复制多章时点「剪贴板智能分章」会自动拆开。'
                              : '在浏览器复制正文后，点上方「剪贴板追加一章」即可快速收录；复制整篇多章时点「剪贴板智能分章」。',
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
                  padding: EdgeInsets.fromLTRB(
                    isWide ? 12 : 6,
                    8,
                    isWide ? 20 : 8,
                    112,
                  ),
                  itemCount: _stitchedChapters.length,
                  onReorderItem: _building
                      ? (_, _) {}
                      : (oldIdx, newIdx) {
                          setState(() {
                            final item = _stitchedChapters.removeAt(oldIdx);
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
                          dense: isWide,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          onTap: _building
                              ? null
                              : () => _openChapterEditor(editing: ch),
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
                              if (ch.hasOriginalImages && !ch.bodyModified) ...[
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 5,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: scheme.tertiaryContainer,
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  child: Text(
                                    '含插图',
                                    style: TextStyle(
                                      fontSize: 10,
                                      color: scheme.onTertiaryContainer,
                                    ),
                                  ),
                                ),
                              ],
                              if (isWide) ...[
                                const SizedBox(width: 8),
                                Text(
                                  '${ch.charCount} 字 · ${ch.paragraphCount} 段',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ],
                          ),
                          subtitle: Text(
                            isWide
                                ? (ch.excerpt.isEmpty
                                    ? '（空正文，点击编辑）'
                                    : ch.excerpt)
                                : '${ch.charCount} 字 · ${ch.excerpt.isEmpty ? '点击编辑' : ch.excerpt}',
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
                              if (isWide)
                                IconButton(
                                  tooltip: '编辑标题与正文',
                                  icon: const Icon(
                                    Icons.edit_outlined,
                                    size: 17,
                                  ),
                                  onPressed: _building
                                      ? null
                                      : () => _openChapterEditor(editing: ch),
                                ),
                              IconButton(
                                tooltip: '移除此章',
                                visualDensity: VisualDensity.compact,
                                icon: Icon(
                                  Icons.delete_outline_rounded,
                                  size: 18,
                                  color: scheme.onSurfaceVariant,
                                ),
                                onPressed: _building
                                    ? null
                                    : () => setState(
                                          () => _stitchedChapters.removeAt(i),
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
    );
  }

  Widget _buildPasteWorkspace(
    BuildContext context,
    bool isVault,
    bool isWide,
  ) {
    final totalChars = _stitchedChapters
        .where((c) => c.included)
        .fold<int>(0, (sum, c) => sum + c.charCount);
    final configView = _buildConfigScrollView(
      context,
      isVault: isVault,
      totalChars: totalChars,
      regexError: _pasteRegexError,
      isPasteMode: true,
      isWide: isWide,
    );
    final chaptersView = _buildPasteChaptersPane(context, isWide);

    if (isWide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(width: 380, child: configView),
          const VerticalDivider(width: 1),
          Expanded(child: chaptersView),
        ],
      );
    }

    return Column(
      children: [
        _buildCompactTabSwitcher(
          chaptersLabel: '章节 (${_stitchedChapters.length})',
          infoLabel: '信息与输出',
        ),
        const Divider(height: 1),
        Expanded(
          child: IndexedStack(
            index: _compactTabIndex,
            children: [chaptersView, configView],
          ),
        ),
      ],
    );
  }

  Widget _buildFileChaptersPane(
    BuildContext context,
    EpubOrganizePreview preview,
    bool isWide,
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

    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(isWide ? 16 : 12, 10, isWide ? 20 : 12, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox(
                width: isWide ? 210 : 180,
                height: 34,
                child: TextField(
                  controller: _chapterFilterCtrl,
                  onChanged: (v) => setState(() => _chapterFilter = v.trim()),
                  style: const TextStyle(fontSize: 13),
                  decoration: InputDecoration(
                    hintText: '筛选章节标题',
                    prefixIcon: const Icon(Icons.search_rounded, size: 16),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 6),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(18),
                    ),
                  ),
                ),
              ),
              TextButton(
                onPressed: _building
                    ? null
                    : () => setState(() => _excludedIndices.clear()),
                child: const Text('全选'),
              ),
              TextButton(
                onPressed: _building ? null : _renumberFileChaptersSequentially,
                child: const Text('按顺序重编'),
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
            margin: EdgeInsets.fromLTRB(isWide ? 16 : 12, 0, isWide ? 20 : 12, 8),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
                    isWide
                        ? '当前只识别到 1 个长章节，可在左侧切换「数字序号标题」「自定义正则」或「按字数分段」。'
                        : '当前只识别到 1 个长章节，可切到「信息与输出」调整分章规则。',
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
            padding: EdgeInsets.fromLTRB(
              isWide ? 12 : 6,
              8,
              isWide ? 20 : 8,
              112,
            ),
            itemCount: filteredChapters.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (ctx, i) {
              final ch = filteredChapters[i];
              final included = !_excludedIndices.contains(ch.index);
              final displayTitle = _titleOverrides[ch.index] ?? ch.title;

              return ListTile(
                dense: isWide,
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
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w500,
                          decoration:
                              included ? null : TextDecoration.lineThrough,
                          color: included
                              ? scheme.onSurface
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (isWide) ...[
                      const SizedBox(width: 8),
                      Text(
                        '${ch.charCount} 字 · ${ch.paragraphCount} 段',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
                subtitle: Text(
                  isWide
                      ? (ch.excerpt.isEmpty ? '（无正文段落）' : ch.excerpt)
                      : '${ch.charCount} 字 · ${ch.excerpt.isEmpty ? '无正文段落' : ch.excerpt}',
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
    );
  }

  Widget _buildFileWorkspace(
    BuildContext context,
    EpubOrganizePreview preview,
    bool isVault,
    bool isWide,
  ) {
    final configView = _buildConfigScrollView(
      context,
      isVault: isVault,
      totalChars: preview.totalChars.toInt(),
      regexError: preview.regexError,
      isPasteMode: false,
      isWide: isWide,
    );
    final chaptersView = _buildFileChaptersPane(context, preview, isWide);

    if (isWide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(width: 380, child: configView),
          const VerticalDivider(width: 1),
          Expanded(child: chaptersView),
        ],
      );
    }

    return Column(
      children: [
        _buildCompactTabSwitcher(
          chaptersLabel:
              '章节 (${preview.chapters.length - _excludedIndices.length}/${preview.chapters.length})',
          infoLabel: '信息与规则',
        ),
        const Divider(height: 1),
        Expanded(
          child: IndexedStack(
            index: _compactTabIndex,
            children: [chaptersView, configView],
          ),
        ),
      ],
    );
  }
}

/// Full-screen chapter editor page for narrow/phone viewports (avoids dialog clipping &
/// smoothly adapts above mobile soft keyboards).
class _FullScreenChapterEditorPage extends StatefulWidget {
  final bool isNew;
  final String initialTitle;
  final String initialBody;
  final bool hasOriginalImages;

  const _FullScreenChapterEditorPage({
    required this.isNew,
    required this.initialTitle,
    required this.initialBody,
    required this.hasOriginalImages,
  });

  @override
  State<_FullScreenChapterEditorPage> createState() =>
      _FullScreenChapterEditorPageState();
}

class _FullScreenChapterEditorPageState
    extends State<_FullScreenChapterEditorPage> {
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

  void _promoteFirstLineToTitle() {
    final lines = _bodyCtrl.text.replaceAll('\r\n', '\n').split('\n');
    final idx = lines.indexWhere((l) => l.trim().isNotEmpty);
    if (idx >= 0) {
      _titleCtrl.text = lines[idx].trim();
      lines.removeAt(idx);
      _bodyCtrl.text = lines.join('\n').trimLeft();
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final charLen = _bodyCtrl.text
        .split('\n')
        .map((l) => l.trim().length)
        .fold<int>(0, (a, b) => a + b);
    final canSave =
        _bodyCtrl.text.trim().isNotEmpty || widget.hasOriginalImages;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.isNew ? '新建章节' : '编辑章节'),
        actions: [
          Center(
            child: Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                '$charLen 字',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ),
          ),
          if (widget.isNew && _bodyCtrl.text.trim().isNotEmpty)
            TextButton(
              onPressed: () => Navigator.pop(
                context,
                (
                  action: 'split',
                  title: _titleCtrl.text.trim(),
                  body: _bodyCtrl.text,
                ),
              ),
              child: const Text('拆分为多章'),
            ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FilledButton(
              onPressed: !canSave
                  ? null
                  : () => Navigator.pop(
                        context,
                        (
                          action: 'save',
                          title: _titleCtrl.text.trim(),
                          body: _bodyCtrl.text,
                        ),
                      ),
              child: Text(widget.isNew ? '添加' : '保存'),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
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
                  OutlinedButton(
                    onPressed: _promoteFirstLineToTitle,
                    child: const Text('首行作标题'),
                  ),
                ],
              ),
              if (widget.hasOriginalImages) ...[
                const SizedBox(height: 8),
                Text(
                  '提示：本章原书含内置插图。仅修改标题会完整保留插图；若修改正文将按纯文本重建本章。',
                  style: TextStyle(fontSize: 11.5, color: scheme.primary),
                ),
              ],
              const SizedBox(height: 10),
              Expanded(
                child: TextField(
                  controller: _bodyCtrl,
                  maxLines: null,
                  expands: true,
                  textAlignVertical: TextAlignVertical.top,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    labelText: '正文内容（可直接粘贴网页文本）',
                    alignLabelWithHint: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StitchedChapterEditorDialog extends StatefulWidget {
  final bool isNew;
  final String initialTitle;
  final String initialBody;
  final bool hasOriginalImages;

  const _StitchedChapterEditorDialog({
    required this.isNew,
    required this.initialTitle,
    required this.initialBody,
    required this.hasOriginalImages,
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
    final scheme = Theme.of(context).colorScheme;
    final charLen = _bodyCtrl.text
        .split('\n')
        .map((l) => l.trim().length)
        .fold<int>(0, (a, b) => a + b);
    final canSave =
        _bodyCtrl.text.trim().isNotEmpty || widget.hasOriginalImages;

    return AlertDialog(
      title: Row(
        children: [
          Text(widget.isNew ? '手动输入 / 粘贴章节' : '编辑章节'),
          const Spacer(),
          Text(
            '$charLen 字',
            style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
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
            if (widget.hasOriginalImages) ...[
              const SizedBox(height: 8),
              Text(
                '提示：本章原书含内置插图。仅修改标题会完整保留插图；若修改正文将按纯文本重建本章。',
                style: TextStyle(fontSize: 12, color: scheme.primary),
              ),
            ],
            const SizedBox(height: 10),
            Expanded(
              child: TextField(
                controller: _bodyCtrl,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  labelText: '正文内容（支持直接粘贴网页文本）',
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
            child: const Text('按规则拆分为多章'),
          ),
        FilledButton(
          onPressed: !canSave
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
