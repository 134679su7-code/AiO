import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/hover_card.dart';
import 'package:aio/core/widgets/library_welcome_card.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/novel/novel_detail_page.dart';
import 'package:aio/features/novel/novel_reader_page.dart';
import 'package:aio/features/novel/novel_session_cache.dart';
import 'package:aio/features/sync/pending_offline_section.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/models.dart';

enum _NovelView { all, recent, folders }

class NovelTab extends StatefulWidget {
  final AioAppState appState;
  final MusicController music;
  final SyncController sync;
  final VoidCallback onOpenSettings;
  final Widget? mobileStatusBadge;

  const NovelTab({
    super.key,
    required this.appState,
    required this.music,
    required this.sync,
    required this.onOpenSettings,
    this.mobileStatusBadge,
  });

  @override
  State<NovelTab> createState() => _NovelTabState();
}

class _NovelTabState extends State<NovelTab> {
  _NovelView _view = _NovelView.all;
  String _query = '';
  String? _selectedFolder;
  String? _lastPrewarmedKey;

  void _maybePrewarmTopNovel(List<NovelItem> novels) {
    if (novels.isEmpty) return;
    NovelItem? target;
    int targetCh = 0;
    int latestMs = -1;
    for (final n in novels) {
      final p = widget.appState.novelProgress[n.id];
      if (p != null && p.updatedAtMs > latestMs) {
        latestMs = p.updatedAtMs;
        target = n;
        targetCh = p.chapterIndex;
      }
    }
    target ??= novels.first;
    final key = '${target.absPath}|${target.modifiedMs}|$targetCh';
    if (_lastPrewarmedKey == key) return;
    _lastPrewarmedKey = key;
    NovelSessionCache.instance.prewarm(target, chapterIndex: targetCh);
  }

  void _openNovelDetail(NovelItem novel) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => NovelDetailPage(
          novel: novel,
          appState: widget.appState,
          music: widget.music,
        ),
      ),
    );
  }

  void _openNovelReader(NovelItem novel) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => NovelReaderPage(
          novel: novel,
          appState: widget.appState,
          music: widget.music,
        ),
      ),
    );
  }

  void _handleNovelTap(NovelItem novel) {
    final hasProgress = widget.appState.novelProgress.containsKey(novel.id);
    if (hasProgress) {
      _openNovelReader(novel);
    } else {
      _openNovelDetail(novel);
    }
  }

  Future<void> _showMobileActionSheet(NovelItem novel) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.info_outline_rounded),
              title: const Text('查看详情'),
              onTap: () => Navigator.pop(ctx, 'detail'),
            ),
            ListTile(
              leading: const Icon(Icons.auto_stories_rounded),
              title: const Text('直接阅读'),
              onTap: () => Navigator.pop(ctx, 'open'),
            ),
            if (Platform.isWindows)
              ListTile(
                leading: const Icon(Icons.folder_open_rounded),
                title: const Text('在资源管理器中显示'),
                onTap: () => Navigator.pop(ctx, 'reveal'),
              ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: Text(
                '删除本地文件',
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == 'detail') {
      _openNovelDetail(novel);
    } else if (choice == 'open') {
      _openNovelReader(novel);
    } else if (choice == 'reveal') {
      await widget.appState.revealInExplorer(novel.absPath);
    } else if (choice == 'delete') {
      await _confirmDelete(novel);
    }
  }
  Future<void> _confirmDelete(NovelItem novel) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除小说？'),
        content: Text(
          widget.appState.global.useLocalTrash
              ? '将把「${novel.title}」移入本地 .trash 回收缓冲。'
              : '将永久删除本地文件「${novel.relPath}」。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await widget.appState.deleteItem(novel.absPath);
    }
  }

  Future<void> _showContextMenu(NovelItem novel, Offset pos) async {
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx + 1, pos.dy + 1),
      items: [
        const PopupMenuItem(value: 'detail', child: Text('查看详情')),
        const PopupMenuItem(value: 'open', child: Text('直接阅读')),
        if (Platform.isWindows)
          const PopupMenuItem(value: 'reveal', child: Text('在资源管理器中显示')),
        const PopupMenuItem(value: 'delete', child: Text('删除本地文件')),
      ],
    );
    if (choice == 'detail') {
      _openNovelDetail(novel);
    } else if (choice == 'open') {
      _openNovelReader(novel);
    } else if (choice == 'reveal') {
      await widget.appState.revealInExplorer(novel.absPath);
    } else if (choice == 'delete') {
      await _confirmDelete(novel);
    }
  }

  Widget _buildGrid(List<NovelItem> list) {
    final scheme = Theme.of(context).colorScheme;
    final filtered = _query.isEmpty
        ? list
        : list.where((n) {
            final q = _query.toLowerCase();
            return n.title.toLowerCase().contains(q) ||
                n.author.toLowerCase().contains(q);
          }).toList();

    if (filtered.isEmpty) {
      return Center(
        child: Text(
          '没有匹配的小说',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }

    final width = MediaQuery.sizeOf(context).width;
    final cols = width >= 1150 ? 6 : (width >= 820 ? 4 : (width >= 560 ? 3 : 2));

    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 110),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: cols,
        mainAxisSpacing: 18,
        crossAxisSpacing: 16,
        childAspectRatio: 0.62,
      ),
      itemCount: filtered.length,
      itemBuilder: (_, i) {
        final novel = filtered[i];
        final progress = widget.appState.novelProgress[novel.id];
        final pct = ((progress?.overallProgress ?? 0) * 100).round();

        final coverKey = 'nvl_${novel.id}_${novel.modifiedMs}';

        return HoverMediaCard(
          borderRadius: BorderRadius.circular(14),
          onTap: () => _handleNovelTap(novel),
          onLongPress: () => _showMobileActionSheet(novel),
          onSecondaryTap: (pos) => _showContextMenu(novel, pos),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: AsyncCover(
                        cacheKey: coverKey,
                        initialBytes: widget.appState.peekCover(coverKey),
                        loader: () => widget.appState.loadNovelCover(novel),
                        fallbackLabel: novel.title,
                        fallbackIcon: Icons.menu_book_rounded,
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    Positioned(
                      top: 8,
                      right: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.56),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          novel.format.toUpperCase(),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.4,
                          ),
                        ),
                      ),
                    ),
                    if (progress != null)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: ClipRRect(
                          borderRadius: const BorderRadius.vertical(
                            bottom: Radius.circular(14),
                          ),
                          child: LinearProgressIndicator(
                            value: progress.overallProgress,
                            minHeight: 3.5,
                            backgroundColor: Colors.black26,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Text(
                novel.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
              ),
              const SizedBox(height: 2),
              Text(
                progress != null ? '${novel.author} · $pct%' : novel.author,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildFoldersView(List<NovelItem> novels) {
    final Map<String, List<NovelItem>> byFolder = {};
    for (final n in novels) {
      final k = n.folder.isEmpty ? '根目录' : n.folder;
      byFolder.putIfAbsent(k, () => []).add(n);
    }

    if (_selectedFolder != null && byFolder.containsKey(_selectedFolder)) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 20, 4),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back_rounded),
                  onPressed: () => setState(() => _selectedFolder = null),
                ),
                Text(
                  _selectedFolder!,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ),
          Expanded(child: _buildGrid(byFolder[_selectedFolder]!)),
        ],
      );
    }

    final folders = byFolder.keys.toList()..sort();
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 110),
      itemCount: folders.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (_, i) {
        final f = folders[i];
        return Card(
          child: ListTile(
            leading: Icon(
              Icons.folder_outlined,
              color: Theme.of(context).colorScheme.primary,
            ),
            title: Text(f, style: const TextStyle(fontWeight: FontWeight.w500)),
            subtitle: Text('${byFolder[f]!.length} 本小说'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => setState(() => _selectedFolder = f),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.appState, widget.sync]),
      builder: (context, _) {
        final novels = widget.appState.novels;
        _maybePrewarmTopNovel(novels);
        final pendingOffline = widget.sync.pendingForCategory('novel');
        final scheme = Theme.of(context).colorScheme;

        if (novels.isEmpty) {
          return Column(
            children: [
              if (widget.mobileStatusBadge != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                  child: Row(
                    children: [
                      Text(
                        '小说',
                        style: Theme.of(context)
                            .textTheme
                            .headlineSmall
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const Spacer(),
                      widget.mobileStatusBadge!,
                    ],
                  ),
                ),
              if (pendingOffline.isNotEmpty) ...[
                const SizedBox(height: 8),
                PendingOfflineBanner(
                  sync: widget.sync,
                  category: 'novel',
                  categoryLabel: '小说',
                ),
              ],
              Expanded(
                child: EmptyShelfHint(
                  appState: widget.appState,
                  icon: Icons.menu_book_rounded,
                  categoryLabel: '小说',
                  subdirName: 'Novels',
                  formatsHint: 'EPUB / TXT / MD',
                ),
              ),
            ],
          );
        }

        final recentNovels = novels
            .where((n) => widget.appState.novelProgress.containsKey(n.id))
            .toList()
          ..sort((a, b) {
            final ta = widget.appState.novelProgress[a.id]?.updatedAtMs ?? 0;
            final tb = widget.appState.novelProgress[b.id]?.updatedAtMs ?? 0;
            return tb.compareTo(ta);
          });

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
              child: Row(
                children: [
                  Text(
                    '小说',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: SizedBox(
                      height: 38,
                      child: TextField(
                        onChanged: (v) => setState(() => _query = v.trim()),
                        decoration: InputDecoration(
                          hintText: '搜索书名或作者',
                          prefixIcon: const Icon(Icons.search_rounded, size: 18),
                          isDense: true,
                          filled: true,
                          fillColor: scheme.surface,
                          contentPadding: const EdgeInsets.symmetric(vertical: 8),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(20),
                            borderSide: BorderSide(color: scheme.outlineVariant),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(20),
                            borderSide: BorderSide(color: scheme.outlineVariant),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (widget.mobileStatusBadge != null) ...[
                    const SizedBox(width: 10),
                    widget.mobileStatusBadge!,
                  ],
                ],
              ),
            ),
            SizedBox(
              height: 44,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 20),
                children: [
                  for (final entry in const [
                    (_NovelView.all, '全部小说'),
                    (_NovelView.recent, '最近阅读'),
                    (_NovelView.folders, '文件夹'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(entry.$2),
                        selected: _view == entry.$1,
                        onSelected: (_) => setState(() {
                          _view = entry.$1;
                          _selectedFolder = null;
                        }),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            PendingOfflineBanner(
              sync: widget.sync,
              category: 'novel',
              categoryLabel: '小说',
            ),
            Expanded(
              child: switch (_view) {
                _NovelView.all => _buildGrid(novels),
                _NovelView.recent => recentNovels.isEmpty
                    ? Center(
                        child: Text(
                          '还没有阅读记录',
                          style: TextStyle(color: scheme.onSurfaceVariant),
                        ),
                      )
                    : _buildGrid(recentNovels),
                _NovelView.folders => _buildFoldersView(novels),
              },
            ),
          ],
        );
      },
    );
  }
}
