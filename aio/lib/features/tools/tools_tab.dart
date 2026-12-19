import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/features/tools/comic_organizer_view.dart';
import 'package:aio/features/tools/epub_organizer_view.dart';
import 'package:aio/src/rust/api/models.dart';

enum ActiveDesktopTool { none, epub, comic }

/// Coordinates opening specific organizer tools and routing desktop drag-and-drop paths
/// when the user is actively viewing the `工具` tab.
class ToolsTabController extends ChangeNotifier {
  ActiveDesktopTool _activeTool = ActiveDesktopTool.none;
  String? _pendingEpubPath;
  NovelItem? _pendingEpubNovel;
  List<String>? _pendingComicPaths;
  ComicSeries? _pendingComicSeries;
  int _sessionNonce = 0;

  ActiveDesktopTool get activeTool => _activeTool;
  String? get pendingEpubPath => _pendingEpubPath;
  NovelItem? get pendingEpubNovel => _pendingEpubNovel;
  List<String>? get pendingComicPaths => _pendingComicPaths;
  ComicSeries? get pendingComicSeries => _pendingComicSeries;
  int get sessionNonce => _sessionNonce;

  void openEpubTool({String? sourcePath, NovelItem? fromLibraryNovel}) {
    _activeTool = ActiveDesktopTool.epub;
    _pendingEpubPath = sourcePath;
    _pendingEpubNovel = fromLibraryNovel;
    _pendingComicPaths = null;
    _pendingComicSeries = null;
    _sessionNonce++;
    notifyListeners();
  }

  void openComicTool({
    List<String>? sourcePaths,
    ComicSeries? fromLibrarySeries,
  }) {
    _activeTool = ActiveDesktopTool.comic;
    _pendingComicPaths = sourcePaths;
    _pendingComicSeries = fromLibrarySeries;
    _pendingEpubPath = null;
    _pendingEpubNovel = null;
    _sessionNonce++;
    notifyListeners();
  }

  void backToHub() {
    if (_activeTool == ActiveDesktopTool.none) return;
    _activeTool = ActiveDesktopTool.none;
    _pendingEpubPath = null;
    _pendingEpubNovel = null;
    _pendingComicPaths = null;
    _pendingComicSeries = null;
    notifyListeners();
  }

  static bool _isNovelOrganizerPath(String p) {
    final low = p.toLowerCase();
    return low.endsWith('.txt') ||
        low.endsWith('.md') ||
        low.endsWith('.markdown') ||
        low.endsWith('.epub');
  }

  static bool _isComicSourcePath(String p) {
    if (Directory(p).existsSync()) return true;
    final low = p.toLowerCase();
    return low.endsWith('.zip') ||
        low.endsWith('.cbz') ||
        low.endsWith('.7z') ||
        low.endsWith('.cb7');
  }

  /// Smartly routes dropped files/folders when the user is on the `工具` tab on desktop.
  /// Returns `true` if handled by an organizer tool, or `false` if unsupported.
  bool routeDroppedPaths(List<String> paths) {
    final clean = paths.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (clean.isEmpty) return false;

    // 1. Single .txt / .md / .epub file -> EPUB 3 Organizer / Editor
    if (clean.length == 1 &&
        File(clean.first).existsSync() &&
        _isNovelOrganizerPath(clean.first)) {
      openEpubTool(sourcePath: clean.first);
      return true;
    }

    // 2. Comic folder(s) or .zip/.cbz/.7z archive(s) -> CBZ + ComicInfo Organizer
    final comicSources = clean.where(_isComicSourcePath).toList();
    if (comicSources.isNotEmpty) {
      openComicTool(sourcePaths: comicSources);
      return true;
    }

    // 3. Fallback: if any novel file exists among mixed dropped files, pick the first one
    final firstNovel =
        clean.where((p) => File(p).existsSync() && _isNovelOrganizerPath(p));
    if (firstNovel.isNotEmpty) {
      openEpubTool(sourcePath: firstNovel.first);
      return true;
    }

    return false;
  }
}

class _ToolCardSpec {
  final String id;
  final String title;
  final String badge;
  final String description;
  final List<String> highlights;
  final IconData icon;
  final VoidCallback onOpen;

  const _ToolCardSpec({
    required this.id,
    required this.title,
    required this.badge,
    required this.description,
    required this.highlights,
    required this.icon,
    required this.onOpen,
  });
}

/// Cross-platform extensible toolbox tab (`工具`).
/// Adapts layout & interaction cues across Windows desktop, Android tablet, and phone portrait.
/// Lazily mounted on demand; consumes zero idle memory until opened.
class ToolsTab extends StatefulWidget {
  final AioAppState appState;
  final ToolsTabController controller;
  final VoidCallback? onOpenNovelTab;
  final VoidCallback? onOpenComicTab;
  final Widget? mobileStatusBadge;

  const ToolsTab({
    super.key,
    required this.appState,
    required this.controller,
    this.onOpenNovelTab,
    this.onOpenComicTab,
    this.mobileStatusBadge,
  });

  @override
  State<ToolsTab> createState() => _ToolsTabState();
}

class _ToolsTabState extends State<ToolsTab> {
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.controller, widget.appState]),
      builder: (context, _) {
        final ctrl = widget.controller;
        return switch (ctrl.activeTool) {
          ActiveDesktopTool.epub => EpubOrganizerView(
              key: ValueKey('epub_org_${ctrl.sessionNonce}'),
              appState: widget.appState,
              initialSourcePath: ctrl.pendingEpubPath,
              sourceLibraryNovel: ctrl.pendingEpubNovel,
              onBack: ctrl.backToHub,
              onOpenNovelTab: widget.onOpenNovelTab,
            ),
          ActiveDesktopTool.comic => ComicOrganizerView(
              key: ValueKey('comic_org_${ctrl.sessionNonce}'),
              appState: widget.appState,
              initialSourcePaths: ctrl.pendingComicPaths,
              sourceLibrarySeries: ctrl.pendingComicSeries,
              onBack: ctrl.backToHub,
              onOpenComicTab: widget.onOpenComicTab,
            ),
          ActiveDesktopTool.none => _buildToolboxHub(context),
        };
      },
    );
  }

  Widget _buildToolboxHub(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isVault = widget.appState.isVaultUnlocked;
    final isDesktop = Platform.isWindows;
    final isWide = MediaQuery.sizeOf(context).width >= 720;

    final tools = <_ToolCardSpec>[
      _ToolCardSpec(
        id: 'epub_organizer',
        title: '小说整理 · 转标准 EPUB 3',
        badge: 'EPUB 3',
        description:
            '支持 TXT / Markdown 分章打包、网页剪贴板逐章拼接，以及直接打开已有 EPUB 编辑章节、调序与追加追更。',
        highlights: const ['编辑已有 EPUB', '网页剪贴板追更', 'UTF-8 / GBK 分章', '原地覆盖更新'],
        icon: Icons.menu_book_rounded,
        onOpen: () => widget.controller.openEpubTool(),
      ),
      _ToolCardSpec(
        id: 'comic_organizer',
        title: '漫画整理 · 分话 CBZ + ComicInfo',
        badge: '无损 STORE',
        description:
            '将压缩包或图片目录无损打包为分话 .cbz 与标准 ComicInfo.xml，并支持打开书库已有漫画调序、删话与追加新话。',
        highlights: const ['编辑已有漫画', '原图 100% 零损', '追加新话 / 排序', '自动补零编号'],
        icon: Icons.collections_bookmark_rounded,
        onOpen: () => widget.controller.openComicTool(),
      ),
    ];

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        isWide ? 24 : 18,
        isWide ? 16 : 12,
        isWide ? 24 : 18,
        112,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1080),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    '工具',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                  const SizedBox(width: 10),
                  if (isWide)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        '本地轻量化引擎 · 零额外依赖',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  const Spacer(),
                  if (isVault && isWide)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.primaryContainer.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.lock_open_rounded,
                            size: 14,
                            color: scheme.onPrimaryContainer,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '隐私空间已解锁 · 支持直接加密入库与原地编辑',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: scheme.onPrimaryContainer,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (widget.mobileStatusBadge != null) ...[
                    const SizedBox(width: 8),
                    widget.mobileStatusBadge!,
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '轻量化媒体制式整理与编辑工作台，复用内置 Rust 核心，闲置零内存占用。',
                style: TextStyle(
                  fontSize: 13.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (isVault && !isWide) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer.withValues(alpha: 0.65),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.lock_open_rounded,
                        size: 14,
                        color: scheme.onPrimaryContainer,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          '隐私空间已解锁 · 整理后可直接加密入库或编辑隐私作品',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 18),

              // Modular responsive tool card grid
              LayoutBuilder(
                builder: (ctx, box) {
                  final twoCols = box.maxWidth >= 680;
                  final cardWidth = twoCols
                      ? (box.maxWidth - 16) / 2
                      : box.maxWidth;
                  return Wrap(
                    spacing: 16,
                    runSpacing: 16,
                    children: [
                      for (final tool in tools)
                        SizedBox(
                          width: cardWidth,
                          child: _ToolHubCard(
                            spec: tool,
                            enableHoverEffect: isDesktop,
                          ),
                        ),
                    ],
                  );
                },
              ),

              const SizedBox(height: 18),

              // Platform-tailored interaction tip banner
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 13,
                ),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.7),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      isDesktop
                          ? Icons.drive_file_move_outline
                          : Icons.touch_app_outlined,
                      size: 20,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        isDesktop
                            ? '快捷操作：直接把 .txt / .md / .epub 或漫画文件夹 / .zip / .7z 拖到此页面即可载入；也可以在图书/漫画页右键已有作品直接追更。'
                            : '快捷操作：在图书或漫画页长按已有作品可直接进入「编辑章节与续更」；在浏览器复制章节后切回这里即可一键粘贴追更。',
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.45,
                          color: scheme.onSurfaceVariant,
                        ),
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

class _ToolHubCard extends StatefulWidget {
  final _ToolCardSpec spec;
  final bool enableHoverEffect;

  const _ToolHubCard({
    required this.spec,
    required this.enableHoverEffect,
  });

  @override
  State<_ToolHubCard> createState() => _ToolHubCardState();
}

class _ToolHubCardState extends State<_ToolHubCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final spec = widget.spec;
    final hovered = widget.enableHoverEffect && _hovered;

    final card = AnimatedContainer(
      duration: AioMotion.fast,
      curve: AioMotion.smooth,
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: hovered
              ? scheme.primary.withValues(alpha: 0.55)
              : scheme.outlineVariant.withValues(alpha: 0.75),
        ),
        boxShadow: hovered
            ? [
                BoxShadow(
                  color: scheme.primary.withValues(alpha: 0.08),
                  blurRadius: 16,
                  offset: const Offset(0, 6),
                ),
              ]
            : const [],
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: spec.onOpen,
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.11),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(spec.icon, color: scheme.primary, size: 24),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          spec.title,
                          style: Theme.of(context)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.secondaryContainer
                                .withValues(alpha: 0.7),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            spec.badge,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    Icons.arrow_forward_ios_rounded,
                    size: 16,
                    color: hovered ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                spec.description,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.55,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final h in spec.highlights)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest
                            .withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        h,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    if (!widget.enableHoverEffect) return card;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: card,
    );
  }
}
