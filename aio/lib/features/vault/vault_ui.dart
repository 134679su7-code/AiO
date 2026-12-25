import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/models.dart';
import 'package:aio/src/rust/api/sync.dart';

/// Pure single-line parser for the Quick Drop `::passphrase` unlock command.
/// Multi-line text (e.g. Markdown notes or code snippets) and `#` headings are NEVER intercepted.
class VaultPassphraseParser {
  static String? extractUnlockPassphrase(String rawText) {
    if (rawText.contains('\n') || rawText.contains('\r')) return null;
    final trimmed = rawText.trim();
    if (!trimmed.startsWith('::')) return null;
    final pass = trimmed.substring(2).trim();
    if (pass.isEmpty) return null;
    return pass;
  }
}

/// Persistent top banner displayed ONLY while the Local Encrypted Vault is unlocked.
/// Clicking 「锁定」 here is the ONLY way to lock/close the Vault.
class VaultBanner extends StatefulWidget {
  final AioAppState appState;
  final MusicController music;

  const VaultBanner({
    super.key,
    required this.appState,
    required this.music,
  });

  @override
  State<VaultBanner> createState() => _VaultBannerState();
}

class _VaultBannerState extends State<VaultBanner> {
  bool _busy = false;

  Future<void> _importDirect() async {
    if (_busy) return;
    List<String> paths = const [];

    if (Platform.isWindows) {
      final mode = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: const Text('直接加密导入隐私空间'),
          content: const Text(
            '选择本地文件或漫画/音乐文件夹，将直接加密写入本机保险柜（不经过公开书库、不参与同步）。\n也可以直接拖拽文件/文件夹到窗口中。',
            style: TextStyle(fontSize: 13.5, height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            OutlinedButton.icon(
              onPressed: () => Navigator.pop(ctx, 'dir'),
              icon: const Icon(Icons.folder_outlined, size: 17),
              label: const Text('选择文件夹'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(ctx, 'files'),
              icon: const Icon(Icons.insert_drive_file_outlined, size: 17),
              label: const Text('选择文件'),
            ),
          ],
        ),
      );
      if (mode == null || !mounted) return;
      if (mode == 'dir') {
        // ignore: deprecated_member_use
        final dir = await FilePicker.getDirectoryPath(
          dialogTitle: '选择要加密导入的漫画或媒体文件夹',
        );
        if (dir != null && dir.isNotEmpty) {
          paths = [dir];
        }
      } else {
        final picked = await FilePicker.pickFiles(
          dialogTitle: '选择要加密导入的文件',
        );
        paths = picked
            .map((f) => f.path ?? '')
            .where((p) => p.isNotEmpty)
            .toList();
      }
    } else {
      final picked = await FilePicker.pickFiles(
        dialogTitle: '选择要加密导入的文件',
      );
      paths = picked
          .map((f) => f.path ?? '')
          .where((p) => p.isNotEmpty)
          .toList();
    }

    if (paths.isEmpty || !mounted) return;
    setState(() => _busy = true);
    try {
      final summary = await widget.appState.importPathsToVault(
        paths,
        moveFiles: false,
      );
      if (!mounted) return;
      final parts = <String>[];
      if (summary.importedNovels > 0) parts.add('${summary.importedNovels} 图书');
      if (summary.importedComics > 0) parts.add('${summary.importedComics} 漫画');
      if (summary.importedMusic > 0) parts.add('${summary.importedMusic} 音乐');
      AioToast.show(
        context,
        parts.isEmpty ? '未识别到可加密导入的媒体文件' : '已加密导入隐私空间：${parts.join(' · ')}',
        tone: parts.isEmpty ? AioToastTone.warning : AioToastTone.success,
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '导入失败：$e', tone: AioToastTone.error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openMoveFromPublic() async {
    if (_busy) return;
    await VaultMoveFromPublicSheet.show(context, widget.appState);
  }

  Future<void> _toggleAndroidPrivacyGuard() async {
    if (_busy || !Platform.isAndroid) return;
    final d = widget.appState.device;
    final next = !d.vaultPrivacyGuard;
    await widget.appState.updateDevice(d.copyWith(vaultPrivacyGuard: next));
    if (!mounted) return;
    setState(() {});
    AioToast.show(
      context,
      next ? '已开启防窥保护（多任务隐身·防截屏）' : '已临时关闭防窥保护（允许系统截屏）',
      icon: next ? Icons.verified_user_rounded : Icons.gpp_maybe_outlined,
      duration: const Duration(milliseconds: 1900),
    );
  }

  Future<void> _lockNow() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.appState.lockVault(music: widget.music);
      if (mounted) {
        AioToast.show(
          context,
          '隐私空间已锁定',
          icon: Icons.lock_rounded,
          duration: const Duration(milliseconds: 1600),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isCompact = MediaQuery.sizeOf(context).width < 620;
    final accent = isDark ? const Color(0xFFFFB340) : const Color(0xFFB25E00);
    final bg = isDark
        ? const Color(0xFF231D14)
        : const Color(0xFFFFF6E8);

    return Material(
      color: bg,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: isCompact ? 12 : 18,
          vertical: 6,
        ),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: accent.withValues(alpha: isDark ? 0.28 : 0.22),
            ),
          ),
        ),
        child: Row(
          children: [
            Icon(Icons.lock_open_rounded, size: 17, color: accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                isCompact
                    ? '隐私空间 · 仅本机加密'
                    : '隐私空间已开启 · 仅本机加密存储，绝不参与多端同步',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: isDark ? const Color(0xFFF6DFB8) : const Color(0xFF6B3900),
                ),
              ),
            ),
            if (_busy)
              Padding(
                padding: const EdgeInsets.only(right: 10),
                child: SizedBox(
                  width: 15,
                  height: 15,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: accent,
                  ),
                ),
              ),
            TextButton.icon(
              style: TextButton.styleFrom(
                foregroundColor: scheme.onSurface,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              onPressed: _busy ? null : _importDirect,
              icon: const Icon(Icons.add_circle_outline_rounded, size: 16),
              label: Text(isCompact ? '导入' : '直接导入',
                  style: const TextStyle(fontSize: 12.5)),
            ),
            const SizedBox(width: 2),
            TextButton.icon(
              style: TextButton.styleFrom(
                foregroundColor: scheme.onSurface,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              onPressed: _busy ? null : _openMoveFromPublic,
              icon: const Icon(Icons.drive_file_move_outlined, size: 16),
              label: Text(isCompact ? '移入' : '从书库移入',
                  style: const TextStyle(fontSize: 12.5)),
            ),
            if (Platform.isAndroid) ...[
              const SizedBox(width: 2),
              IconButton(
                tooltip: widget.appState.device.vaultPrivacyGuard
                    ? '防窥保护已开启（点此临时关闭）'
                    : '防窥保护已关闭（点此开启）',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(
                  minWidth: 32,
                  minHeight: 32,
                ),
                padding: EdgeInsets.zero,
                onPressed: _busy ? null : _toggleAndroidPrivacyGuard,
                icon: Icon(
                  widget.appState.device.vaultPrivacyGuard
                      ? Icons.verified_user_rounded
                      : Icons.gpp_maybe_outlined,
                  size: 18,
                  color: widget.appState.device.vaultPrivacyGuard
                      ? accent
                      : scheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(width: 6),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: accent,
                foregroundColor: isDark ? const Color(0xFF1A1205) : Colors.white,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              onPressed: _busy ? null : _lockNow,
              icon: const Icon(Icons.lock_rounded, size: 15),
              label: const Text(
                '锁定',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Modal picker to move/copy existing Public Library works directly into the Local Encrypted Vault.
class VaultMoveFromPublicSheet extends StatefulWidget {
  final AioAppState appState;

  const VaultMoveFromPublicSheet({super.key, required this.appState});

  static Future<void> show(BuildContext context, AioAppState appState) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => VaultMoveFromPublicSheet(appState: appState),
    );
  }

  @override
  State<VaultMoveFromPublicSheet> createState() =>
      _VaultMoveFromPublicSheetState();
}

class _VaultMoveFromPublicSheetState extends State<VaultMoveFromPublicSheet> {
  int _cat = 0; // 0: novels, 1: comics, 2: music
  final Set<String> _selectedPaths = {};
  bool _removeFromPublic = true;
  bool _moving = false;

  String _comicSourcePath(ComicSeries s) {
    final root = widget.appState.resolvedLibraryRootPath;
    if (root.isNotEmpty) {
      final relAbs =
          '$root${Platform.pathSeparator}${s.relPath.replaceAll('/', Platform.pathSeparator)}';
      if (Directory(relAbs).existsSync() || File(relAbs).existsSync()) {
        return relAbs;
      }
    }
    return s.volumes.isNotEmpty ? s.volumes.first.absPath : s.coverVolumePath;
  }

  Future<void> _executeMove() async {
    if (_selectedPaths.isEmpty || _moving) return;
    setState(() => _moving = true);
    try {
      final summary = await widget.appState.importPathsToVault(
        _selectedPaths.toList(),
        moveFiles: _removeFromPublic,
      );
      if (!mounted) return;
      Navigator.pop(context);
      final parts = <String>[];
      if (summary.importedNovels > 0) parts.add('${summary.importedNovels} 图书');
      if (summary.importedComics > 0) parts.add('${summary.importedComics} 漫画');
      if (summary.importedMusic > 0) parts.add('${summary.importedMusic} 音乐');
      final verb = _removeFromPublic ? '已加密移入隐私空间' : '已加密复制到隐私空间';
      AioToast.show(
        context,
        parts.isEmpty ? '没有可移入的项目' : '$verb：${parts.join(' · ')}',
        tone: parts.isEmpty ? AioToastTone.warning : AioToastTone.success,
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '移入失败：$e', tone: AioToastTone.error);
      }
    } finally {
      if (mounted) setState(() => _moving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final novels = widget.appState.publicNovels;
    final comics = widget.appState.publicComics;
    final tracks = widget.appState.publicTracks;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.92,
      builder: (ctx, scrollCtrl) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 16, 10),
            child: Row(
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '从公开书库移入隐私空间',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      SizedBox(height: 2),
                      Text(
                        '勾选已有作品加密存入本机保险柜',
                        style: TextStyle(fontSize: 12.5),
                      ),
                    ],
                  ),
                ),
                FilledButton(
                  onPressed:
                      (_selectedPaths.isEmpty || _moving) ? null : _executeMove,
                  child: _moving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : Text('移入 (${_selectedPaths.length})'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                ChoiceChip(
                  label: Text('图书 (${novels.length})'),
                  selected: _cat == 0,
                  onSelected: (_) => setState(() => _cat = 0),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: Text('漫画 (${comics.length})'),
                  selected: _cat == 1,
                  onSelected: (_) => setState(() => _cat = 1),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: Text('音乐 (${tracks.length})'),
                  selected: _cat == 2,
                  onSelected: (_) => setState(() => _cat = 2),
                ),
              ],
            ),
          ),
          CheckboxListTile(
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _removeFromPublic,
            onChanged: _moving
                ? null
                : (v) => setState(() => _removeFromPublic = v ?? true),
            title: const Text(
              '同时从公开书库及其他已同步设备移除',
              style: TextStyle(fontSize: 13),
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: _cat == 0
                ? _buildList(
                    scrollCtrl,
                    scheme,
                    novels
                        .map((n) => (
                              path: n.absPath,
                              title: n.title,
                              sub: '${n.author} · ${n.format.toUpperCase()}',
                              icon: Icons.menu_book_outlined,
                            ))
                        .toList(),
                  )
                : _cat == 1
                    ? _buildList(
                        scrollCtrl,
                        scheme,
                        comics
                            .map((c) => (
                                  path: _comicSourcePath(c),
                                  title: c.title,
                                  sub: '${c.volumes.length} 话${c.author.isNotEmpty ? ' · ${c.author}' : ''}',
                                  icon: Icons.auto_stories_outlined,
                                ))
                            .toList(),
                      )
                    : _buildList(
                        scrollCtrl,
                        scheme,
                        tracks
                            .map((t) => (
                                  path: t.absPath,
                                  title: t.title,
                                  sub: '${t.artist} · ${t.format.toUpperCase()}',
                                  icon: Icons.music_note_outlined,
                                ))
                            .toList(),
                      ),
          ),
        ],
      ),
    );
  }

  Widget _buildList(
    ScrollController ctrl,
    ColorScheme scheme,
    List<({String path, String title, String sub, IconData icon})> items,
  ) {
    if (items.isEmpty) {
      return Center(
        child: Text(
          '公开书库中暂无此类作品',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      controller: ctrl,
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 24),
      itemCount: items.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (_, i) {
        final it = items[i];
        final checked = _selectedPaths.contains(it.path);
        return CheckboxListTile(
          value: checked,
          onChanged: _moving
              ? null
              : (v) {
                  setState(() {
                    if (v == true) {
                      _selectedPaths.add(it.path);
                    } else {
                      _selectedPaths.remove(it.path);
                    }
                  });
                },
          secondary: Icon(it.icon, color: scheme.onSurfaceVariant, size: 20),
          title: Text(
            it.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14),
          ),
          subtitle: Text(
            it.sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        );
      },
    );
  }
}

/// Settings card for initializing, changing passphrase, or destroying the local Vault.
class VaultSettingsCard extends StatelessWidget {
  final AioAppState appState;
  final MusicController? music;

  const VaultSettingsCard({
    super.key,
    required this.appState,
    this.music,
  });

  Future<void> _showSetupDialog(BuildContext context) async {
    final p1 = TextEditingController();
    final p2 = TextEditingController();
    String? err;
    bool busy = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: const Row(
            children: [
              Icon(Icons.enhanced_encryption_outlined, size: 22),
              SizedBox(width: 8),
              Text('初始化本机隐私保险柜', style: TextStyle(fontSize: 17)),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '隐私空间文件采用 XChaCha20-Poly1305 本地真加密，绝不参与多端同步。\n'
                  '请牢记密码——忘记密码将无法找回已加密的文件。\n\n'
                  '开启方式：在「互传」输入框发送  ::你的密码\n'
                  '关闭方式：点击隐私空间顶部的「锁定」按钮',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.55,
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: p1,
                  obscureText: true,
                  autofocus: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '设置密码（至少 4 位）',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: p2,
                  obscureText: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '再次确认密码',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                if (err != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    err!,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: Theme.of(ctx).colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () async {
                      final a = p1.text.trim();
                      final b = p2.text.trim();
                      if (a.length < 4) {
                        setModal(() => err = '密码长度至少需要 4 位');
                        return;
                      }
                      if (a != b) {
                        setModal(() => err = '两次输入的密码不一致');
                        return;
                      }
                      setModal(() {
                        busy = true;
                        err = null;
                      });
                      try {
                        await appState.setupVault(a);
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (context.mounted) {
                          AioToast.show(
                            context,
                            '隐私保险柜已创建并解锁（发送 ::密码 可随时开启）',
                            tone: AioToastTone.success,
                            duration: const Duration(milliseconds: 2800),
                          );
                        }
                      } catch (e) {
                        setModal(() {
                          busy = false;
                          err = e.toString().replaceFirst('Exception: ', '');
                        });
                      }
                    },
              child: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Text('创建并开启'),
            ),
          ],
        ),
      ),
    );
    p1.dispose();
    p2.dispose();
  }

  Future<void> _showChangePassphraseDialog(BuildContext context) async {
    final oldCtrl = TextEditingController();
    final new1 = TextEditingController();
    final new2 = TextEditingController();
    String? err;
    bool busy = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: const Text('修改保险柜密码', style: TextStyle(fontSize: 17)),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: oldCtrl,
                  obscureText: true,
                  autofocus: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '原密码',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: new1,
                  obscureText: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '新密码（至少 4 位）',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: new2,
                  obscureText: true,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: '确认新密码',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                if (err != null) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      err!,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: Theme.of(ctx).colorScheme.error,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () async {
                      final o = oldCtrl.text.trim();
                      final a = new1.text.trim();
                      final b = new2.text.trim();
                      if (a.length < 4) {
                        setModal(() => err = '新密码长度至少需要 4 位');
                        return;
                      }
                      if (a != b) {
                        setModal(() => err = '两次输入的新密码不一致');
                        return;
                      }
                      setModal(() {
                        busy = true;
                        err = null;
                      });
                      try {
                        await appState.changeVaultPassphrase(o, a);
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (context.mounted) {
                          AioToast.show(
                            context,
                            '保险柜密码已修改',
                            tone: AioToastTone.success,
                          );
                        }
                      } catch (e) {
                        setModal(() {
                          busy = false;
                          err = e.toString().replaceFirst('Exception: ', '');
                        });
                      }
                    },
              child: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Text('确认修改'),
            ),
          ],
        ),
      ),
    );
    oldCtrl.dispose();
    new1.dispose();
    new2.dispose();
  }

  Future<void> _showDestroyDialog(BuildContext context) async {
    final passCtrl = TextEditingController();
    String? err;
    bool busy = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) {
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
            title: Text(
              '永久销毁隐私保险柜？',
              style: TextStyle(fontSize: 17, color: scheme.error),
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '此操作将永久删除本机保险柜内的所有加密图书、漫画、音乐和阅读进度，无法恢复。如需保留请先「移出到公开书库」。',
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: passCtrl,
                    obscureText: true,
                    autofocus: true,
                    enabled: !busy,
                    decoration: const InputDecoration(
                      labelText: '输入当前保险柜密码以确认',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      err!,
                      style: TextStyle(fontSize: 12.5, color: scheme.error),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: scheme.error,
                  foregroundColor: scheme.onError,
                ),
                onPressed: busy
                    ? null
                    : () async {
                        setModal(() {
                          busy = true;
                          err = null;
                        });
                        try {
                          await appState.destroyVault(
                            passCtrl.text.trim(),
                            music: music,
                          );
                          if (ctx.mounted) Navigator.pop(ctx);
                          if (context.mounted) {
                            AioToast.show(context, '本机隐私保险柜已销毁');
                          }
                        } catch (e) {
                          setModal(() {
                            busy = false;
                            err = e.toString().replaceFirst('Exception: ', '');
                          });
                        }
                      },
                child: busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('确认销毁'),
              ),
            ],
          );
        },
      ),
    );
    passCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final configured = appState.isVaultConfigured;
    final unlocked = appState.isVaultUnlocked;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  unlocked
                      ? Icons.lock_open_rounded
                      : Icons.enhanced_encryption_outlined,
                  color: scheme.primary,
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    '本机隐私保险柜',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    configured ? (unlocked ? '已开启' : '已配置') : '未配置',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: unlocked ? scheme.primary : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              configured
                  ? '本地加密存储，绝不参与多端同步。在「互传」输入框发送 ::密码 开启，点击顶部「锁定」关闭。'
                  : '加密存放仅本机可见的图书、漫画与音乐，不参与多端同步，不在外部留明文文件。',
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                if (!configured)
                  FilledButton.icon(
                    onPressed: () => _showSetupDialog(context),
                    icon: const Icon(Icons.key_rounded, size: 17),
                    label: const Text('初始化隐私保险柜'),
                  )
                else ...[
                  FilledButton.tonalIcon(
                    onPressed: () => _showChangePassphraseDialog(context),
                    icon: const Icon(Icons.password_rounded, size: 17),
                    label: const Text('修改密码'),
                  ),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: scheme.error,
                      side: BorderSide(
                        color: scheme.error.withValues(alpha: 0.5),
                      ),
                    ),
                    onPressed: () => _showDestroyDialog(context),
                    icon: const Icon(Icons.delete_forever_outlined, size: 17),
                    label: const Text('销毁保险柜'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Device picker sheet for silent Vault-to-Vault encrypted transfer (Scheme A).
/// Always requires explicit selection of target device(s); never writes drop history or public library.
class VaultSendDeviceSheet extends StatefulWidget {
  final SyncController sync;
  final String category;
  final String itemId;
  final String displayTitle;

  const VaultSendDeviceSheet({
    super.key,
    required this.sync,
    required this.category,
    required this.itemId,
    required this.displayTitle,
  });

  static Future<void> show(
    BuildContext context, {
    required SyncController sync,
    required String category,
    required String itemId,
    required String displayTitle,
  }) async {
    if (!sync.isEnabled || !sync.isRunning) {
      AioToast.show(
        context,
        '请先在「设置」中连接私有云后再使用隐私互传',
        tone: AioToastTone.warning,
      );
      return;
    }
    if (sync.otherDevices.isEmpty) {
      AioToast.show(
        context,
        '暂无其他已配对设备，请先配对目标设备',
        tone: AioToastTone.warning,
      );
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => VaultSendDeviceSheet(
        sync: sync,
        category: category,
        itemId: itemId,
        displayTitle: displayTitle,
      ),
    );
  }

  @override
  State<VaultSendDeviceSheet> createState() => _VaultSendDeviceSheetState();
}

class _VaultSendDeviceSheetState extends State<VaultSendDeviceSheet> {
  final Set<String> _selectedIds = {};
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    // Pre-select the single peer if only one other device exists (still visible & editable).
    final others = widget.sync.otherDevices;
    if (others.length == 1) {
      _selectedIds.add(others.first.deviceId);
    }
  }

  IconData _deviceIcon(String type) {
    switch (type) {
      case 'pc':
        return Icons.laptop_windows_rounded;
      case 'tablet':
        return Icons.tablet_android_rounded;
      default:
        return Icons.phone_android_rounded;
    }
  }

  Future<void> _send() async {
    if (_sending || _selectedIds.isEmpty) return;
    setState(() => _sending = true);
    try {
      await widget.sync.sendVaultItem(
        category: widget.category,
        itemId: widget.itemId,
        targetDeviceIds: _selectedIds.toList(),
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      AioToast.show(
        context,
        '已发起静默隐私互传（留意左下角琥珀金圆环进度）',
        tone: AioToastTone.success,
        icon: Icons.enhanced_encryption_outlined,
        duration: const Duration(milliseconds: 2600),
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(
          context,
          '发起失败：${e.toString().replaceFirst('Exception: ', '')}',
          tone: AioToastTone.error,
          duration: const Duration(milliseconds: 2800),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amber = isDark ? const Color(0xFFFFB340) : const Color(0xFFD97706);

    return AnimatedBuilder(
      animation: widget.sync,
      builder: (context, _) {
        final devices = widget.sync.otherDevices;
        final validIds = devices.map((d) => d.deviceId).toSet();
        _selectedIds.removeWhere((id) => !validIds.contains(id));

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.enhanced_encryption_outlined, color: amber, size: 20),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '隐私互传给其他设备',
                        style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '《${widget.displayTitle}》将直发至所选设备的隐私空间：不经公开书库、不留互传记录；对方锁定时也可静默封箱暂存，解锁后自动入库。',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: devices.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 6),
                    itemBuilder: (ctx, i) {
                      final SyncDeviceInfo dev = devices[i];
                      final selected = _selectedIds.contains(dev.deviceId);
                      return InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: _sending
                            ? null
                            : () {
                                setState(() {
                                  if (selected) {
                                    _selectedIds.remove(dev.deviceId);
                                  } else {
                                    _selectedIds.add(dev.deviceId);
                                  }
                                });
                              },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            color: selected
                                ? amber.withValues(alpha: isDark ? 0.14 : 0.10)
                                : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                            border: Border.all(
                              color: selected
                                  ? amber.withValues(alpha: 0.65)
                                  : scheme.outlineVariant.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                _deviceIcon(dev.deviceType),
                                size: 20,
                                color: selected ? amber : scheme.onSurfaceVariant,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      dev.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Row(
                                      children: [
                                        Container(
                                          width: 7,
                                          height: 7,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: dev.online
                                                ? const Color(0xFF30D158)
                                                : scheme.outline,
                                          ),
                                        ),
                                        const SizedBox(width: 5),
                                        Text(
                                          dev.online ? '在线 · 立即静默直传' : '离线 · 对方上线后自动直传',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: scheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              Checkbox(
                                value: selected,
                                activeColor: amber,
                                onChanged: _sending
                                    ? null
                                    : (v) {
                                        setState(() {
                                          if (v == true) {
                                            _selectedIds.add(dev.deviceId);
                                          } else {
                                            _selectedIds.remove(dev.deviceId);
                                          }
                                        });
                                      },
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _sending ? null : () => Navigator.of(context).pop(),
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: amber,
                        foregroundColor: isDark ? const Color(0xFF1A1200) : Colors.white,
                      ),
                      onPressed:
                          (_sending || _selectedIds.isEmpty) ? null : _send,
                      icon: _sending
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.send_rounded, size: 17),
                      label: Text(
                        _sending
                            ? '加密打包中…'
                            : (_selectedIds.isEmpty
                                ? '请选择目标设备'
                                : '静默发送（${_selectedIds.length} 台）'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
