import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/features/comic/comic_detail_page.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/novel/novel_session_cache.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

/// Unified direct write-back metadata & cover editors for Comics (`ComicInfo.xml` + `cover.*`),
/// EPUB books (in-place OPF + embedded cover), and Music tracks (`lofty` embedded tags/art + `.lrc`).
/// PDF books are intentionally omitted (Page 1 is natively the cover; raw PDF rewriting is unsafe).
class MediaMetadataEditor {
  static List<String> _parseTags(String raw) {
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

  static Future<({Uint8List bytes, String ext, bool isAvif})?> _pickCoverImage({
    required bool allowAvif,
  }) async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: allowAvif
          ? const ['jpg', 'jpeg', 'png', 'webp', 'avif']
          : const ['jpg', 'jpeg', 'png', 'webp'],
    );
    if (res.isEmpty) return null;
    final picked = res.first;
    final path = picked.path;
    if (path == null || path.isEmpty) return null;
    final bytes = await File(path).readAsBytes();
    if (bytes.isEmpty) return null;
    final ext = (picked.extension ?? '').toLowerCase();
    final isAvif = ext == 'avif' ||
        (bytes.length >= 12 &&
            bytes[4] == 0x66 &&
            bytes[5] == 0x74 &&
            bytes[6] == 0x79 &&
            bytes[7] == 0x70);
    return (bytes: bytes, ext: ext.isEmpty ? 'jpg' : ext, isAvif: isAvif);
  }

  static Future<bool> editComic(
    BuildContext context,
    AioAppState appState,
    ComicSeries series,
  ) async {
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _EditComicDialog(
        appState: appState,
        series: series,
      ),
    );
    return saved == true;
  }

  static Future<bool> editEpub(
    BuildContext context,
    AioAppState appState,
    NovelItem novel,
  ) async {
    if (novel.format != 'epub') return false;
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _EditEpubDialog(
        appState: appState,
        novel: novel,
      ),
    );
    return saved == true;
  }

  static Future<bool> editMusic(
    BuildContext context,
    AioAppState appState,
    MusicController? music,
    MusicTrack track,
  ) async {
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _EditMusicDialog(
        appState: appState,
        music: music,
        track: track,
      ),
    );
    return saved == true;
  }
}

class _CoverPickerPreview extends StatelessWidget {
  final double width;
  final double height;
  final String cacheKey;
  final Uint8List? initialCachedBytes;
  final Future<Uint8List?> Function() loader;
  final Uint8List? pendingBytes;
  final bool pendingIsAvif;
  final bool cleared;
  final IconData fallbackIcon;
  final VoidCallback onPick;
  final VoidCallback? onClear;
  final VoidCallback? onUndoPick;
  final bool busy;

  const _CoverPickerPreview({
    required this.width,
    required this.height,
    required this.cacheKey,
    required this.initialCachedBytes,
    required this.loader,
    required this.pendingBytes,
    required this.pendingIsAvif,
    required this.cleared,
    required this.fallbackIcon,
    required this.onPick,
    this.onClear,
    this.onUndoPick,
    required this.busy,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget preview;
    if (pendingBytes != null && !pendingIsAvif) {
      preview = ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.memory(
          pendingBytes!,
          width: width,
          height: height,
          fit: BoxFit.cover,
        ),
      );
    } else if (pendingBytes != null && pendingIsAvif) {
      preview = Container(
        width: width,
        height: height,
        decoration: BoxDecoration(
          color: scheme.primaryContainer.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: scheme.primary.withValues(alpha: 0.5)),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.image_rounded, color: scheme.primary, size: 28),
            const SizedBox(height: 6),
            Text(
              '已选 AVIF 封面',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: scheme.primary,
              ),
            ),
          ],
        ),
      );
    } else if (cleared) {
      preview = Container(
        width: width,
        height: height,
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.hide_image_outlined,
                color: scheme.onSurfaceVariant, size: 26),
            const SizedBox(height: 4),
            Text(
              '保存后清除',
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      );
    } else {
      preview = SizedBox(
        width: width,
        height: height,
        child: AsyncCover(
          cacheKey: cacheKey,
          initialBytes: initialCachedBytes,
          loader: loader,
          fallbackLabel: '',
          fallbackIcon: fallbackIcon,
          borderRadius: BorderRadius.circular(12),
        ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        preview,
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: busy ? null : onPick,
                    icon: const Icon(Icons.photo_library_outlined, size: 17),
                    label: const Text('更换封面'),
                  ),
                  if (pendingBytes != null && onUndoPick != null)
                    TextButton(
                      onPressed: busy ? null : onUndoPick,
                      child: const Text('撤销选择'),
                    )
                  else if (onClear != null && !cleared)
                    TextButton(
                      onPressed: busy ? null : onClear,
                      child: const Text('清除封面'),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '直接写回标准文件，拷至其他设备或软件也会保留。',
                style: TextStyle(
                  fontSize: 11.5,
                  color: scheme.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 1. Comic Metadata & Cover Editor (ComicInfo.xml + cover.<ext>)
// ─────────────────────────────────────────────────────────────────────────────

class _EditComicDialog extends StatefulWidget {
  final AioAppState appState;
  final ComicSeries series;

  const _EditComicDialog({
    required this.appState,
    required this.series,
  });

  @override
  State<_EditComicDialog> createState() => _EditComicDialogState();
}

class _EditComicDialogState extends State<_EditComicDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _authorCtrl;
  late final TextEditingController _tagsCtrl;
  late final TextEditingController _summaryCtrl;
  late bool _mangaRtl;
  late bool _webtoon;

  Uint8List? _pendingCoverBytes;
  String? _pendingCoverExt;
  bool _pendingCoverIsAvif = false;
  bool _clearCover = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.series.title);
    _authorCtrl = TextEditingController(text: widget.series.author);
    _tagsCtrl = TextEditingController(text: widget.series.tags.join(', '));
    _summaryCtrl = TextEditingController(text: widget.series.description);
    _mangaRtl = widget.series.mangaRtlHint;
    _webtoon = widget.series.webtoonHint;
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _authorCtrl.dispose();
    _tagsCtrl.dispose();
    _summaryCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickCover() async {
    final picked = await MediaMetadataEditor._pickCoverImage(allowAvif: true);
    if (picked == null || !mounted) return;
    setState(() {
      _pendingCoverBytes = picked.bytes;
      _pendingCoverExt = picked.ext;
      _pendingCoverIsAvif = picked.isAvif;
      _clearCover = false;
    });
  }

  Future<void> _save() async {
    final title = _titleCtrl.text.trim();
    if (title.isEmpty) {
      AioToast.show(context, '漫画名称不能为空', tone: AioToastTone.error);
      return;
    }
    setState(() => _saving = true);
    try {
      await widget.appState.updateComicMetadata(
        series: widget.series,
        title: title,
        author: _authorCtrl.text.trim(),
        summary: _summaryCtrl.text.trim(),
        tags: MediaMetadataEditor._parseTags(_tagsCtrl.text),
        mangaRtl: _mangaRtl,
        webtoon: _webtoon,
        coverBytes: _pendingCoverBytes,
        coverExt: _pendingCoverExt,
        clearCover: _clearCover,
      );
      if (mounted) {
        AioToast.show(
          context,
          '已写入 ComicInfo.xml 并触发跨端同步',
          tone: AioToastTone.success,
        );
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          '保存失败：${e.toString().replaceFirst('Exception: ', '')}',
          tone: AioToastTone.error,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final coverKey = comicCoverCacheKey(widget.series);
    return AlertDialog(
      title: const Text('编辑漫画信息与封面'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _CoverPickerPreview(
                width: 82,
                height: 116,
                cacheKey: coverKey,
                initialCachedBytes: widget.appState.peekCover(coverKey),
                loader: () => widget.appState.loadComicCover(widget.series),
                pendingBytes: _pendingCoverBytes,
                pendingIsAvif: _pendingCoverIsAvif,
                cleared: _clearCover,
                fallbackIcon: Icons.auto_stories_rounded,
                busy: _saving,
                onPick: _pickCover,
                onClear: () => setState(() {
                  _pendingCoverBytes = null;
                  _pendingCoverExt = null;
                  _clearCover = true;
                }),
                onUndoPick: () => setState(() {
                  _pendingCoverBytes = null;
                  _pendingCoverExt = null;
                  _pendingCoverIsAvif = false;
                }),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _titleCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: '漫画标题',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _authorCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: '作者',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _tagsCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: '标签（多个用逗号分隔）',
                  hintText: '如：国漫, 奇幻, 治愈',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _summaryCtrl,
                enabled: !_saving,
                maxLines: 4,
                minLines: 2,
                decoration: const InputDecoration(
                  labelText: '简介',
                  alignLabelWithHint: true,
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  FilterChip(
                    label: const Text('日漫右翻提示 (RTL)'),
                    selected: _mangaRtl,
                    onSelected:
                        _saving ? null : (v) => setState(() => _mangaRtl = v),
                  ),
                  FilterChip(
                    label: const Text('条漫模式提示'),
                    selected: _webtoon,
                    onSelected:
                        _saving ? null : (v) => setState(() => _webtoon = v),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('保存并同步'),
        ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 2. EPUB Book Metadata & Cover Editor (in-place OPF + embedded cover)
// ─────────────────────────────────────────────────────────────────────────────

class _EditEpubDialog extends StatefulWidget {
  final AioAppState appState;
  final NovelItem novel;

  const _EditEpubDialog({
    required this.appState,
    required this.novel,
  });

  @override
  State<_EditEpubDialog> createState() => _EditEpubDialogState();
}

class _EditEpubDialogState extends State<_EditEpubDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _authorCtrl;
  late final TextEditingController _tagsCtrl;
  late final TextEditingController _descCtrl;

  bool _loadingMeta = true;
  Uint8List? _pendingCoverBytes;
  String? _pendingCoverExt;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.novel.title);
    _authorCtrl = TextEditingController(text: widget.novel.author);
    _tagsCtrl = TextEditingController();
    _descCtrl = TextEditingController();
    _loadCurrentEpubMeta();
  }

  Future<void> _loadCurrentEpubMeta() async {
    try {
      final toc = await NovelSessionCache.instance.getOrLoadToc(widget.novel);
      if (!mounted) return;
      if (toc.title.trim().isNotEmpty) _titleCtrl.text = toc.title.trim();
      if (toc.author.trim().isNotEmpty) _authorCtrl.text = toc.author.trim();
      if (toc.tags.isNotEmpty) _tagsCtrl.text = toc.tags.join(', ');
      if (toc.description.trim().isNotEmpty) {
        _descCtrl.text = toc.description.trim();
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _loadingMeta = false);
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

  Future<void> _pickCover() async {
    final picked = await MediaMetadataEditor._pickCoverImage(allowAvif: false);
    if (picked == null || !mounted) return;
    setState(() {
      _pendingCoverBytes = picked.bytes;
      _pendingCoverExt = picked.ext;
    });
  }

  Future<void> _save() async {
    final title = _titleCtrl.text.trim();
    if (title.isEmpty) {
      AioToast.show(context, '书名不能为空', tone: AioToastTone.error);
      return;
    }
    setState(() => _saving = true);
    try {
      await widget.appState.updateEpubMetadata(
        novel: widget.novel,
        title: title,
        author: _authorCtrl.text.trim(),
        description: _descCtrl.text.trim(),
        tags: MediaMetadataEditor._parseTags(_tagsCtrl.text),
        coverBytes: _pendingCoverBytes,
        coverExt: _pendingCoverExt,
      );
      if (mounted) {
        AioToast.show(
          context,
          '已写回 EPUB 文件并触发跨端同步',
          tone: AioToastTone.success,
        );
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          '保存失败：${e.toString().replaceFirst('Exception: ', '')}',
          tone: AioToastTone.error,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final coverKey = 'nvl_${widget.novel.id}_${widget.novel.modifiedMs}';
    return AlertDialog(
      title: const Text('编辑 EPUB 图书信息与封面'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _CoverPickerPreview(
                width: 82,
                height: 116,
                cacheKey: coverKey,
                initialCachedBytes: widget.appState.peekCover(coverKey),
                loader: () => widget.appState.loadNovelCover(widget.novel),
                pendingBytes: _pendingCoverBytes,
                pendingIsAvif: false,
                cleared: false,
                fallbackIcon: Icons.menu_book_rounded,
                busy: _saving,
                onPick: _pickCover,
                onUndoPick: () => setState(() {
                  _pendingCoverBytes = null;
                  _pendingCoverExt = null;
                }),
              ),
              const SizedBox(height: 16),
              if (_loadingMeta)
                const Padding(
                  padding: EdgeInsets.only(bottom: 12),
                  child: LinearProgressIndicator(minHeight: 2),
                ),
              TextField(
                controller: _titleCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: '书名',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _authorCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: '作者',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _tagsCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: '标签（多个用逗号分隔）',
                  hintText: '如：科幻, 短篇, 悬疑',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _descCtrl,
                enabled: !_saving,
                maxLines: 4,
                minLines: 2,
                decoration: const InputDecoration(
                  labelText: '简介',
                  alignLabelWithHint: true,
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('保存并同步'),
        ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 3. Music Track Metadata, Embedded Cover & LRC Lyrics Editor
// ─────────────────────────────────────────────────────────────────────────────

class _EditMusicDialog extends StatefulWidget {
  final AioAppState appState;
  final MusicController? music;
  final MusicTrack track;

  const _EditMusicDialog({
    required this.appState,
    required this.music,
    required this.track,
  });

  @override
  State<_EditMusicDialog> createState() => _EditMusicDialogState();
}

class _EditMusicDialogState extends State<_EditMusicDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _artistCtrl;
  late final TextEditingController _albumCtrl;
  late final TextEditingController _trackNoCtrl;
  late final TextEditingController _lyricsCtrl;

  String _initialLyrics = '';
  bool _lyricsLoaded = false;
  bool _showLyricsBox = false;
  Uint8List? _pendingCoverBytes;
  bool _clearCover = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.track.title);
    _artistCtrl = TextEditingController(
      text: widget.track.artist == '未知歌手' ? '' : widget.track.artist,
    );
    _albumCtrl = TextEditingController(
      text: widget.track.album == '默认专辑' ? '' : widget.track.album,
    );
    _trackNoCtrl = TextEditingController(
      text: widget.track.trackNumber != null
          ? widget.track.trackNumber.toString()
          : '',
    );
    _lyricsCtrl = TextEditingController();
    _loadRawLyrics();
  }

  Future<void> _loadRawLyrics() async {
    try {
      final raw = await rust.readTrackRawLyrics(
        absPath: widget.track.absPath,
        lrcPath: widget.track.lrcPath,
      );
      if (!mounted) return;
      _initialLyrics = raw;
      _lyricsCtrl.text = raw;
    } catch (_) {
    } finally {
      if (mounted) setState(() => _lyricsLoaded = true);
    }
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _artistCtrl.dispose();
    _albumCtrl.dispose();
    _trackNoCtrl.dispose();
    _lyricsCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickCover() async {
    final picked = await MediaMetadataEditor._pickCoverImage(allowAvif: false);
    if (picked == null || !mounted) return;
    setState(() {
      _pendingCoverBytes = picked.bytes;
      _clearCover = false;
    });
  }

  Future<void> _importLrcFile() async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['lrc', 'txt'],
    );
    if (res.isEmpty) return;
    final picked = res.first;
    final path = picked.path;
    if (path == null || path.isEmpty) return;
    final rawBytes = await File(path).readAsBytes();
    final content = utf8.decode(rawBytes, allowMalformed: true);
    if (!mounted) return;
    setState(() {
      _lyricsCtrl.text = content;
      _showLyricsBox = true;
    });
  }

  Future<void> _save() async {
    final title = _titleCtrl.text.trim();
    if (title.isEmpty) {
      AioToast.show(context, '曲名不能为空', tone: AioToastTone.error);
      return;
    }
    final parsedTrackNo = int.tryParse(_trackNoCtrl.text.trim());
    final lyricsChanged = _lyricsLoaded && _lyricsCtrl.text != _initialLyrics;

    setState(() => _saving = true);
    try {
      await widget.appState.updateMusicMetadata(
        track: widget.track,
        title: title,
        artist: _artistCtrl.text.trim(),
        album: _albumCtrl.text.trim(),
        trackNumber: parsedTrackNo,
        coverBytes: _pendingCoverBytes,
        clearCover: _clearCover,
        lyricsText: lyricsChanged ? _lyricsCtrl.text : null,
        music: widget.music,
      );
      if (mounted) {
        AioToast.show(
          context,
          '已写回音频标签并触发跨端同步',
          tone: AioToastTone.success,
        );
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          '保存失败：${e.toString().replaceFirst('Exception: ', '')}',
          tone: AioToastTone.error,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final coverKey = 'trk_${widget.track.id}_${widget.track.modifiedMs}';
    return AlertDialog(
      title: const Text('编辑歌曲信息与封面'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _CoverPickerPreview(
                width: 96,
                height: 96,
                cacheKey: coverKey,
                initialCachedBytes: widget.appState.peekCover(coverKey),
                loader: () => widget.appState.loadTrackCover(widget.track),
                pendingBytes: _pendingCoverBytes,
                pendingIsAvif: false,
                cleared: _clearCover,
                fallbackIcon: Icons.music_note_rounded,
                busy: _saving,
                onPick: _pickCover,
                onClear: () => setState(() {
                  _pendingCoverBytes = null;
                  _clearCover = true;
                }),
                onUndoPick: () => setState(() => _pendingCoverBytes = null),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _titleCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: '曲名',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _artistCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: '歌手',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: _albumCtrl,
                      enabled: !_saving,
                      decoration: const InputDecoration(
                        labelText: '专辑',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 1,
                    child: TextField(
                      controller: _trackNoCtrl,
                      enabled: !_saving,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '音轨',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  TextButton.icon(
                    onPressed: _saving
                        ? null
                        : () => setState(() => _showLyricsBox = !_showLyricsBox),
                    icon: Icon(
                      _showLyricsBox
                          ? Icons.expand_less_rounded
                          : Icons.subtitles_outlined,
                      size: 18,
                    ),
                    label: Text(
                      _showLyricsBox
                          ? '收起歌词编辑'
                          : (_lyricsCtrl.text.trim().isNotEmpty
                              ? '编辑 LRC 歌词'
                              : '添加 LRC 歌词'),
                    ),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: _saving ? null : _importLrcFile,
                    icon: const Icon(Icons.upload_file_outlined, size: 17),
                    label: const Text('导入 .lrc'),
                  ),
                ],
              ),
              if (_showLyricsBox) ...[
                const SizedBox(height: 6),
                TextField(
                  controller: _lyricsCtrl,
                  enabled: !_saving,
                  maxLines: 6,
                  minLines: 4,
                  style: const TextStyle(fontSize: 12.5, height: 1.45),
                  decoration: const InputDecoration(
                    hintText: '[00:01.00]在这里粘贴或编辑 LRC 歌词（留空保存将删除外挂 .lrc）',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('保存并同步'),
        ),
      ],
    );
  }
}
