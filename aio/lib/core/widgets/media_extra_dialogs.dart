import 'package:material_ui/material_ui.dart';

class ExtraPickEntry {
  final String id;
  final int orderNumber; // 1-based ordinal in original book/series
  final String title;
  final String subtitle;
  final String? otherGroupName;

  const ExtraPickEntry({
    required this.id,
    required this.orderNumber,
    required this.title,
    this.subtitle = '',
    this.otherGroupName,
  });
}

enum ExtraGroupMenuAction { manageChapters, rename, delete }

/// Shared dialogs & action sheets for creating, renaming, deleting, and assigning
/// chapters/volumes to logical Extra groups on both Novels and Comics.
class MediaExtraDialogs {
  static Future<String?> promptGroupName(
    BuildContext context, {
    required String title,
    String initialName = '',
    String confirmLabel = '确定',
    String hintText = '例如：婚后番外、IF 线、单行本特典',
  }) {
    return showDialog<String>(
      context: context,
      builder: (_) => _ExtraGroupNameDialog(
        title: title,
        initialName: initialName,
        confirmLabel: confirmLabel,
        hintText: hintText,
      ),
    );
  }

  static Future<bool> confirmDeleteGroup(
    BuildContext context, {
    required String groupName,
    required int itemCount,
    required String unitLabel, // '章' or '话'
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除番外「$groupName」？'),
        content: Text(
          itemCount > 0
              ? '仅移除番外分组，其中的 $itemCount $unitLabel将自动退回「正文」目录，不会删除任何本地文件。'
              : '将移除此空番外分组，不会影响任何本地文件。',
        ),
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
            child: const Text('删除分组'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  static Future<ExtraGroupMenuAction?> showGroupActionMenu(
    BuildContext context, {
    required String groupName,
    required int itemCount,
    required String unitLabel,
    Offset? globalPos,
  }) async {
    if (globalPos != null) {
      return showMenu<ExtraGroupMenuAction>(
        context: context,
        position: RelativeRect.fromLTRB(
          globalPos.dx,
          globalPos.dy,
          globalPos.dx + 1,
          globalPos.dy + 1,
        ),
        items: [
          PopupMenuItem(
            value: ExtraGroupMenuAction.manageChapters,
            child: Text('选择$unitLabel节…'),
          ),
          const PopupMenuItem(
            value: ExtraGroupMenuAction.rename,
            child: Text('重命名番外'),
          ),
          const PopupMenuItem(
            value: ExtraGroupMenuAction.delete,
            child: Text('删除番外分组'),
          ),
        ],
      );
    }

    return showModalBottomSheet<ExtraGroupMenuAction>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                groupName,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text('共 $itemCount $unitLabel'),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.checklist_rounded),
              title: Text('选择$unitLabel节'),
              onTap: () =>
                  Navigator.pop(ctx, ExtraGroupMenuAction.manageChapters),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('重命名番外'),
              onTap: () => Navigator.pop(ctx, ExtraGroupMenuAction.rename),
            ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: Text(
                '删除番外分组',
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () => Navigator.pop(ctx, ExtraGroupMenuAction.delete),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  /// Responsive multi-select picker (search + range selector + select-filtered)
  /// for choosing which chapters/volumes belong to a named Extra group.
  static Future<Set<String>?> pickExtraEntries(
    BuildContext context, {
    required String groupName,
    required List<ExtraPickEntry> entries,
    required Set<String> initialSelectedIds,
    required String unitLabel, // '章' or '话'
  }) {
    final width = MediaQuery.sizeOf(context).width;
    if (width < 600) {
      return showModalBottomSheet<Set<String>>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (_) => FractionallySizedBox(
          heightFactor: 0.88,
          child: _ExtraEntriesPickerContent(
            groupName: groupName,
            entries: entries,
            initialSelectedIds: initialSelectedIds,
            unitLabel: unitLabel,
            isBottomSheet: true,
          ),
        ),
      );
    }

    return showDialog<Set<String>>(
      context: context,
      builder: (_) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540, maxHeight: 640),
          child: _ExtraEntriesPickerContent(
            groupName: groupName,
            entries: entries,
            initialSelectedIds: initialSelectedIds,
            unitLabel: unitLabel,
            isBottomSheet: false,
          ),
        ),
      ),
    );
  }
}

class _ExtraGroupNameDialog extends StatefulWidget {
  final String title;
  final String initialName;
  final String confirmLabel;
  final String hintText;

  const _ExtraGroupNameDialog({
    required this.title,
    required this.initialName,
    required this.confirmLabel,
    required this.hintText,
  });

  @override
  State<_ExtraGroupNameDialog> createState() => _ExtraGroupNameDialogState();
}

class _ExtraGroupNameDialogState extends State<_ExtraGroupNameDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialName);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (text.isEmpty) return;
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        maxLength: 24,
        decoration: InputDecoration(
          hintText: widget.hintText,
          border: const OutlineInputBorder(),
          isDense: true,
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

class _ExtraEntriesPickerContent extends StatefulWidget {
  final String groupName;
  final List<ExtraPickEntry> entries;
  final Set<String> initialSelectedIds;
  final String unitLabel;
  final bool isBottomSheet;

  const _ExtraEntriesPickerContent({
    required this.groupName,
    required this.entries,
    required this.initialSelectedIds,
    required this.unitLabel,
    required this.isBottomSheet,
  });

  @override
  State<_ExtraEntriesPickerContent> createState() =>
      _ExtraEntriesPickerContentState();
}

class _ExtraEntriesPickerContentState
    extends State<_ExtraEntriesPickerContent> {
  late final Set<String> _selected;
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _fromCtrl = TextEditingController();
  final TextEditingController _toCtrl = TextEditingController();
  String _query = '';
  bool _showRangeBar = false;

  @override
  void initState() {
    super.initState();
    _selected = Set<String>.from(widget.initialSelectedIds);
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _fromCtrl.dispose();
    _toCtrl.dispose();
    super.dispose();
  }

  List<ExtraPickEntry> get _filtered {
    if (_query.isEmpty) return widget.entries;
    final q = _query.toLowerCase();
    return widget.entries.where((e) {
      return e.title.toLowerCase().contains(q) ||
          e.orderNumber.toString().contains(q);
    }).toList();
  }

  void _applyRange({required bool select}) {
    final total = widget.entries.length;
    if (total == 0) return;
    final a = int.tryParse(_fromCtrl.text.trim());
    final b = int.tryParse(_toCtrl.text.trim());
    if (a == null && b == null) return;
    var start = (a ?? b ?? 1).clamp(1, total);
    var end = (b ?? a ?? total).clamp(1, total);
    if (start > end) {
      final tmp = start;
      start = end;
      end = tmp;
    }
    setState(() {
      for (final e in widget.entries) {
        if (e.orderNumber >= start && e.orderNumber <= end) {
          if (select) {
            _selected.add(e.id);
          } else {
            _selected.remove(e.id);
          }
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final visible = _filtered;
    final u = widget.unitLabel;
    final allVisibleSelected =
        visible.isNotEmpty && visible.every((e) => _selected.contains(e.id));

    return SafeArea(
      top: false,
      child: Column(
        children: [
          // Header
          Padding(
            padding: EdgeInsets.fromLTRB(
              20,
              widget.isBottomSheet ? 2 : 18,
              14,
              10,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '选择加入「${widget.groupName}」',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '已勾选 ${_selected.length} / ${widget.entries.length} $u · 默认按原书顺序排列',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
          ),

          // Search + Quick Actions
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Column(
              children: [
                SizedBox(
                  height: 38,
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (v) => setState(() => _query = v.trim()),
                    decoration: InputDecoration(
                      hintText: '搜索$u节标题或序号（例如：番外、特典）',
                      prefixIcon: const Icon(Icons.search_rounded, size: 18),
                      suffixIcon: _query.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.close_rounded, size: 16),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() => _query = '');
                              },
                            )
                          : null,
                      isDense: true,
                      filled: true,
                      fillColor: scheme.surfaceContainerHighest
                          .withValues(alpha: 0.45),
                      contentPadding: const EdgeInsets.symmetric(vertical: 8),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(19),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    ActionChip(
                      avatar: Icon(
                        _showRangeBar
                            ? Icons.expand_less_rounded
                            : Icons.linear_scale_rounded,
                        size: 16,
                      ),
                      label: const Text('按范围选', style: TextStyle(fontSize: 12)),
                      visualDensity: VisualDensity.compact,
                      onPressed: () =>
                          setState(() => _showRangeBar = !_showRangeBar),
                    ),
                    const Spacer(),
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      onPressed: visible.isEmpty
                          ? null
                          : () {
                              setState(() {
                                if (allVisibleSelected) {
                                  for (final e in visible) {
                                    _selected.remove(e.id);
                                  }
                                } else {
                                  for (final e in visible) {
                                    _selected.add(e.id);
                                  }
                                }
                              });
                            },
                      child: Text(
                        allVisibleSelected
                            ? (_query.isEmpty ? '全部取消' : '取消筛选结果')
                            : (_query.isEmpty ? '全选' : '全选筛选结果 (${visible.length})'),
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    ),
                  ],
                ),
                if (_showRangeBar) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest
                          .withValues(alpha: 0.38),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '第',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        SizedBox(
                          width: 58,
                          height: 32,
                          child: TextField(
                            controller: _fromCtrl,
                            keyboardType: TextInputType.number,
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 13),
                            decoration: InputDecoration(
                              hintText: '1',
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 6,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                          ),
                        ),
                        Text(
                          '至',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        SizedBox(
                          width: 58,
                          height: 32,
                          child: TextField(
                            controller: _toCtrl,
                            keyboardType: TextInputType.number,
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 13),
                            decoration: InputDecoration(
                              hintText: '${widget.entries.length}',
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 6,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                          ),
                        ),
                        Text(
                          u,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        FilledButton.tonal(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                          ),
                          onPressed: () => _applyRange(select: true),
                          child: const Text('勾选', style: TextStyle(fontSize: 12)),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          onPressed: () => _applyRange(select: false),
                          child: const Text('取消', style: TextStyle(fontSize: 12)),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),

          const Divider(height: 1),

          // Scrollable Checklist
          Expanded(
            child: visible.isEmpty
                ? Center(
                    child: Text(
                      '没有匹配的$u节',
                      style: TextStyle(
                        fontSize: 13.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: visible.length,
                    separatorBuilder: (_, _) => Divider(
                      height: 1,
                      indent: 20,
                      color: scheme.outlineVariant.withValues(alpha: 0.35),
                    ),
                    itemBuilder: (_, i) {
                      final e = visible[i];
                      final checked = _selected.contains(e.id);
                      return CheckboxListTile(
                        dense: true,
                        controlAffinity: ListTileControlAffinity.leading,
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 12),
                        value: checked,
                        title: Row(
                          children: [
                            Text(
                              '${e.orderNumber}. ',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: scheme.onSurfaceVariant,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            Expanded(
                              child: Text(
                                e.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: checked
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                              ),
                            ),
                            if (e.otherGroupName != null &&
                                e.otherGroupName!.isNotEmpty) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: scheme.secondaryContainer
                                      .withValues(alpha: 0.7),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  '已在「${e.otherGroupName}」',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: scheme.onSecondaryContainer,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        subtitle: e.subtitle.isNotEmpty
                            ? Text(
                                e.subtitle,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: scheme.onSurfaceVariant
                                      .withValues(alpha: 0.75),
                                ),
                              )
                            : null,
                        onChanged: (v) {
                          setState(() {
                            if (v == true) {
                              _selected.add(e.id);
                            } else {
                              _selected.remove(e.id);
                            }
                          });
                        },
                      );
                    },
                  ),
          ),

          // Footer
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
            child: Row(
              children: [
                Text(
                  '已选 ${_selected.length} $u',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(_selected),
                  child: const Text('保存分组'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Reusable horizontal capsule chip bar for switching between `正文` and named Extra groups
/// on Detail Pages. Matches AiO's shelf category pill visual language.
class ExtraScopePillBar extends StatelessWidget {
  final int mainCount;
  final List<({String id, String name, int count})> extraGroups;
  final String? selectedGroupId; // null = 正文
  final ValueChanged<String?> onSelect;
  final VoidCallback onCreateExtra;
  final void Function(String groupId, {Offset? globalPos}) onGroupMenu;

  const ExtraScopePillBar({
    super.key,
    required this.mainCount,
    required this.extraGroups,
    required this.selectedGroupId,
    required this.onSelect,
    required this.onCreateExtra,
    required this.onGroupMenu,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 36,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        children: [
          _ScopeChip(
            label: '正文',
            count: mainCount,
            selected: selectedGroupId == null,
            scheme: scheme,
            onTap: () => onSelect(null),
          ),
          for (final g in extraGroups) ...[
            const SizedBox(width: 8),
            GestureDetector(
              onSecondaryTapUp: (d) =>
                  onGroupMenu(g.id, globalPos: d.globalPosition),
              onLongPress: () => onGroupMenu(g.id),
              child: _ScopeChip(
                label: g.name,
                count: g.count,
                selected: selectedGroupId == g.id,
                scheme: scheme,
                onTap: () => onSelect(g.id),
              ),
            ),
          ],
          const SizedBox(width: 8),
          InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: onCreateExtra,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: scheme.primary.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: scheme.primary.withValues(alpha: 0.28),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.add_rounded, size: 15, color: scheme.primary),
                  const SizedBox(width: 3),
                  Text(
                    '番外',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: scheme.primary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ScopeChip extends StatelessWidget {
  final String label;
  final int count;
  final bool selected;
  final ColorScheme scheme;
  final VoidCallback onTap;

  const _ScopeChip({
    required this.label,
    required this.count,
    required this.selected,
    required this.scheme,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? scheme.primaryContainer
              : scheme.surfaceContainerHighest.withValues(alpha: 0.48),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: selected
                ? scheme.primary.withValues(alpha: 0.45)
                : scheme.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected
                    ? scheme.onPrimaryContainer
                    : scheme.onSurface,
              ),
            ),
            const SizedBox(width: 5),
            Text(
              '$count',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: selected
                    ? scheme.onPrimaryContainer.withValues(alpha: 0.8)
                    : scheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
