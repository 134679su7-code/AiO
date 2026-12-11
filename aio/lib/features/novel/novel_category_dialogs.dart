import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/src/rust/api/models.dart';

/// Shared dialogs for managing cloud-synced Novel custom categories (collections).
class NovelCategoryDialogs {
  static Future<NovelCollection?> showCreate(
    BuildContext context,
    AioAppState appState,
  ) async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建分类'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 24,
          decoration: const InputDecoration(
            hintText: '例如：科幻、轻小说、技术书',
            border: OutlineInputBorder(),
            isDense: true,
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
            child: const Text('创建'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return null;
    final col = await appState.createNovelCollection(name);
    if (context.mounted) {
      AioToast.show(context, '已创建分类「${col.name}」', tone: AioToastTone.success);
    }
    return col;
  }

  static Future<void> showRename(
    BuildContext context,
    AioAppState appState,
    NovelCollection col,
  ) async {
    final ctrl = TextEditingController(text: col.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名分类'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 24,
          decoration: const InputDecoration(
            hintText: '输入分类名称',
            border: OutlineInputBorder(),
            isDense: true,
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
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (name != null && name.isNotEmpty && name != col.name) {
      await appState.renameNovelCollection(col.id, name);
      if (context.mounted) {
        AioToast.show(context, '已重命名为「$name」', tone: AioToastTone.success);
      }
    }
  }

  static Future<bool> confirmDelete(
    BuildContext context,
    AioAppState appState,
    NovelCollection col,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除分类「${col.name}」？'),
        content: const Text('仅移除此分类分组，书架中的本地书籍文件不会受任何影响。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除分类'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await appState.deleteNovelCollection(col.id);
      if (context.mounted) {
        AioToast.show(context, '已删除分类「${col.name}」');
      }
      return true;
    }
    return false;
  }

  /// Multi-select which categories a single book belongs to (with inline "+ 新建分类").
  static Future<void> pickCategoriesForBook(
    BuildContext context,
    AioAppState appState,
    NovelItem novel,
  ) async {
    final selected = Set<String>.from(appState.collectionIdsForNovel(novel.id));
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final cols = appState.novelCollections;
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            title: const Text('加入分类'),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360, maxHeight: 380),
              child: SizedBox(
                width: double.maxFinite,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      novel.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (cols.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Text(
                          '还没有自定义分类，点下方「新建分类」创建一个吧。',
                          style: TextStyle(
                            fontSize: 13,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: cols.length,
                          itemBuilder: (_, i) {
                            final c = cols[i];
                            final checked = selected.contains(c.id);
                            return CheckboxListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              value: checked,
                              title: Text(c.name),
                              subtitle: Text(
                                '${c.novelIds.length} 本',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                              onChanged: (v) {
                                setModalState(() {
                                  if (v == true) {
                                    selected.add(c.id);
                                  } else {
                                    selected.remove(c.id);
                                  }
                                });
                              },
                            );
                          },
                        ),
                      ),
                    const SizedBox(height: 4),
                    TextButton.icon(
                      onPressed: () async {
                        final created = await showCreate(ctx, appState);
                        if (created != null) {
                          setModalState(() => selected.add(created.id));
                        }
                      },
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text('新建分类'),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确定'),
              ),
            ],
          );
        },
      ),
    );
    if (saved == true) {
      await appState.setNovelCollectionsForBook(novel.id, selected);
      if (context.mounted) {
        AioToast.show(
          context,
          selected.isEmpty ? '已移出全部分类' : '已更新分类',
          tone: AioToastTone.success,
        );
      }
    }
  }

  /// Batch-select books belonging to a given category.
  static Future<void> manageBooksInCategory(
    BuildContext context,
    AioAppState appState,
    NovelCollection col,
  ) async {
    final selected = Set<String>.from(col.novelIds);
    String filter = '';
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          final books = appState.novels.where((n) {
            if (filter.isEmpty) return true;
            final q = filter.toLowerCase();
            return n.title.toLowerCase().contains(q) ||
                n.author.toLowerCase().contains(q);
          }).toList();
          return AlertDialog(
            title: Text('管理「${col.name}」书目'),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400, maxHeight: 420),
              child: SizedBox(
                width: double.maxFinite,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      onChanged: (v) => setModalState(() => filter = v.trim()),
                      decoration: const InputDecoration(
                        hintText: '筛选书名或作者',
                        prefixIcon: Icon(Icons.search_rounded, size: 18),
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Flexible(
                      child: books.isEmpty
                          ? Center(
                              child: Text(
                                '没有可选书籍',
                                style: TextStyle(color: scheme.onSurfaceVariant),
                              ),
                            )
                          : ListView.builder(
                              shrinkWrap: true,
                              itemCount: books.length,
                              itemBuilder: (_, i) {
                                final b = books[i];
                                final checked = selected.contains(b.id);
                                return CheckboxListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  value: checked,
                                  title: Text(
                                    b.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    '${b.format.toUpperCase()} · ${b.author}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  onChanged: (v) {
                                    setModalState(() {
                                      if (v == true) {
                                        selected.add(b.id);
                                      } else {
                                        selected.remove(b.id);
                                      }
                                    });
                                  },
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text('保存（${selected.length} 本）'),
              ),
            ],
          );
        },
      ),
    );
    if (saved == true) {
      await appState.setBooksForNovelCollection(col.id, selected);
      if (context.mounted) {
        AioToast.show(
          context,
          '已更新「${col.name}」书目（${selected.length} 本）',
          tone: AioToastTone.success,
        );
      }
    }
  }
}
