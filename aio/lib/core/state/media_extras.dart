import 'package:aio/src/rust/api/models.dart';

/// Normalizes a chapter title into a resilient fingerprint for re-matching
/// chapters after an EPUB/TXT is edited and indices shift.
String normalizeExtraChapterTitle(String title) {
  return title
      .trim()
      .replaceAll(RegExp(r'[\s\u3000]+'), ' ')
      .toLowerCase();
}

/// Stable reference to a novel chapter inside a named extra group.
/// Keeps both the 0-based TOC [index] and a normalized [titleNorm] fingerprint
/// so mid-book chapter insertions/deletions can auto-realign without drifting.
class NovelChapterRef {
  final int index;
  final String titleNorm;

  const NovelChapterRef({
    required this.index,
    this.titleNorm = '',
  });

  factory NovelChapterRef.fromMeta(NovelChapterMeta meta) => NovelChapterRef(
        index: meta.index,
        titleNorm: normalizeExtraChapterTitle(meta.title),
      );

  Map<String, dynamic> toJson() => {
        'index': index,
        if (titleNorm.isNotEmpty) 'titleNorm': titleNorm,
      };

  factory NovelChapterRef.fromJson(Map<String, dynamic> j) => NovelChapterRef(
        index: (j['index'] as num?)?.toInt() ?? 0,
        titleNorm: (j['titleNorm'] as String?) ?? '',
      );

  @override
  bool operator ==(Object other) =>
      other is NovelChapterRef &&
      other.index == index &&
      other.titleNorm == titleNorm;

  @override
  int get hashCode => Object.hash(index, titleNorm);
}

/// Named logical extra/side-story group for a novel (e.g. "婚后番外", "IF 线").
class NovelExtraGroup {
  final String id;
  final String name;
  final List<NovelChapterRef> chapters;
  final int createdAtMs;
  final int updatedAtMs;

  const NovelExtraGroup({
    required this.id,
    required this.name,
    required this.chapters,
    required this.createdAtMs,
    this.updatedAtMs = 0,
  });

  NovelExtraGroup copyWith({
    String? name,
    List<NovelChapterRef>? chapters,
    int? updatedAtMs,
  }) =>
      NovelExtraGroup(
        id: id,
        name: name ?? this.name,
        chapters: chapters ?? this.chapters,
        createdAtMs: createdAtMs,
        updatedAtMs: updatedAtMs ?? this.updatedAtMs,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'chapters': chapters.map((c) => c.toJson()).toList(),
        'createdAtMs': createdAtMs,
        'updatedAtMs': updatedAtMs,
      };

  factory NovelExtraGroup.fromJson(Map<String, dynamic> j) => NovelExtraGroup(
        id: (j['id'] as String?) ?? '',
        name: (j['name'] as String?) ?? '番外',
        chapters: (j['chapters'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(NovelChapterRef.fromJson)
            .toList(),
        createdAtMs: (j['createdAtMs'] as num?)?.toInt() ?? 0,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// Named logical extra/side-story group for a comic series.
class ComicExtraGroup {
  final String id;
  final String name;
  final List<String> volumeIds;
  final int createdAtMs;
  final int updatedAtMs;

  const ComicExtraGroup({
    required this.id,
    required this.name,
    required this.volumeIds,
    required this.createdAtMs,
    this.updatedAtMs = 0,
  });

  ComicExtraGroup copyWith({
    String? name,
    List<String>? volumeIds,
    int? updatedAtMs,
  }) =>
      ComicExtraGroup(
        id: id,
        name: name ?? this.name,
        volumeIds: volumeIds ?? this.volumeIds,
        createdAtMs: createdAtMs,
        updatedAtMs: updatedAtMs ?? this.updatedAtMs,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'volumeIds': volumeIds,
        'createdAtMs': createdAtMs,
        'updatedAtMs': updatedAtMs,
      };

  factory ComicExtraGroup.fromJson(Map<String, dynamic> j) => ComicExtraGroup(
        id: (j['id'] as String?) ?? '',
        name: (j['name'] as String?) ?? '番外',
        volumeIds: (j['volumeIds'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(),
        createdAtMs: (j['createdAtMs'] as num?)?.toInt() ?? 0,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
      );
}

class ResolvedNovelExtraGroup {
  final NovelExtraGroup group;
  final List<NovelChapterMeta> chapters;

  const ResolvedNovelExtraGroup({
    required this.group,
    required this.chapters,
  });
}

class ResolvedNovelExtras {
  final List<NovelChapterMeta> mainChapters;
  final List<ResolvedNovelExtraGroup> groups;
  final Map<int, String> chapterToGroupId;

  const ResolvedNovelExtras({
    required this.mainChapters,
    required this.groups,
    required this.chapterToGroupId,
  });

  int get mainCount => mainChapters.length;
  int get extraCount => chapterToGroupId.length;
  int get totalCount => mainCount + extraCount;
  bool get hasGroups => groups.isNotEmpty;

  ResolvedNovelExtraGroup? groupById(String? groupId) {
    if (groupId == null) return null;
    for (final g in groups) {
      if (g.group.id == groupId) return g;
    }
    return null;
  }

  /// Formats chapter count label such as `130+8 章` when extras exist, else `138 章`.
  String formatCountLabel() {
    if (extraCount > 0) return '$mainCount+$extraCount 章';
    return '$totalCount 章';
  }
}

/// Resolves a novel's TOC chapters into Main (`正文`) and ordered Extra groups,
/// preserving natural original book order and self-healing shifted indices via
/// normalized title fingerprints.
ResolvedNovelExtras resolveNovelExtras(
  List<NovelChapterMeta> allChapters,
  List<NovelExtraGroup> extraGroups,
) {
  if (extraGroups.isEmpty || allChapters.isEmpty) {
    return ResolvedNovelExtras(
      mainChapters: allChapters,
      groups: [
        for (final g in extraGroups)
          ResolvedNovelExtraGroup(group: g, chapters: const []),
      ],
      chapterToGroupId: const {},
    );
  }

  final byIdx = <int, NovelChapterMeta>{
    for (final c in allChapters) c.index: c,
  };
  final normByIdx = <int, String>{
    for (final c in allChapters) c.index: normalizeExtraChapterTitle(c.title),
  };

  final claimed = <int, String>{}; // chapterIndex -> groupId
  final pendingShifted = <({String groupId, NovelChapterRef ref})>[];

  // Pass 1: exact index + title fingerprint match (O(1) fast path)
  for (final g in extraGroups) {
    for (final ref in g.chapters) {
      final ch = byIdx[ref.index];
      if (ch != null && !claimed.containsKey(ref.index)) {
        final norm = normByIdx[ref.index] ?? '';
        if (ref.titleNorm.isEmpty || norm == ref.titleNorm) {
          claimed[ref.index] = g.id;
          continue;
        }
      }
      if (ref.titleNorm.isNotEmpty) {
        pendingShifted.add((groupId: g.id, ref: ref));
      }
    }
  }

  // Pass 2: title-fingerprint realignment for chapters shifted by EPUB edits
  for (final item in pendingShifted) {
    int? bestIdx;
    int bestDist = 1 << 30;
    for (final c in allChapters) {
      if (claimed.containsKey(c.index)) continue;
      if (normByIdx[c.index] == item.ref.titleNorm) {
        final dist = (c.index - item.ref.index).abs();
        if (dist < bestDist) {
          bestDist = dist;
          bestIdx = c.index;
        }
      }
    }
    if (bestIdx != null) {
      claimed[bestIdx] = item.groupId;
    }
  }

  final mainChapters = <NovelChapterMeta>[];
  final perGroup = <String, List<NovelChapterMeta>>{
    for (final g in extraGroups) g.id: <NovelChapterMeta>[],
  };

  // Single linear pass over `allChapters` guarantees natural book order everywhere.
  for (final c in allChapters) {
    final gid = claimed[c.index];
    if (gid != null && perGroup.containsKey(gid)) {
      perGroup[gid]!.add(c);
    } else {
      mainChapters.add(c);
    }
  }

  return ResolvedNovelExtras(
    mainChapters: mainChapters,
    groups: [
      for (final g in extraGroups)
        ResolvedNovelExtraGroup(
          group: g,
          chapters: perGroup[g.id] ?? const [],
        ),
    ],
    chapterToGroupId: claimed,
  );
}

class ResolvedComicExtraGroup {
  final ComicExtraGroup group;
  final List<ComicVolume> volumes;

  const ResolvedComicExtraGroup({
    required this.group,
    required this.volumes,
  });
}

class ResolvedComicExtras {
  final List<ComicVolume> mainVolumes;
  final List<ResolvedComicExtraGroup> groups;
  final Map<String, String> volumeToGroupId;

  const ResolvedComicExtras({
    required this.mainVolumes,
    required this.groups,
    required this.volumeToGroupId,
  });

  int get mainCount => mainVolumes.length;
  int get extraCount => volumeToGroupId.length;
  int get totalCount => mainCount + extraCount;
  bool get hasGroups => groups.isNotEmpty;

  ResolvedComicExtraGroup? groupById(String? groupId) {
    if (groupId == null) return null;
    for (final g in groups) {
      if (g.group.id == groupId) return g;
    }
    return null;
  }

  /// Formats episode count label such as `130+8 话` when extras exist, else `138 话`.
  String formatCountLabel() {
    if (extraCount > 0) return '$mainCount+$extraCount 话';
    return '$totalCount 话';
  }
}

/// Resolves a comic series' volumes into Main (`正文`) and ordered Extra groups,
/// strictly preserving the series' natural volume order.
ResolvedComicExtras resolveComicExtras(
  ComicSeries series,
  List<ComicExtraGroup> extraGroups,
) {
  final allVolumes = series.volumes;
  if (extraGroups.isEmpty || allVolumes.isEmpty) {
    return ResolvedComicExtras(
      mainVolumes: allVolumes,
      groups: [
        for (final g in extraGroups)
          ResolvedComicExtraGroup(group: g, volumes: const []),
      ],
      volumeToGroupId: const {},
    );
  }

  final existingIds = <String>{for (final v in allVolumes) v.id};
  final volToGroup = <String, String>{};
  for (final g in extraGroups) {
    for (final vid in g.volumeIds) {
      if (existingIds.contains(vid) && !volToGroup.containsKey(vid)) {
        volToGroup[vid] = g.id;
      }
    }
  }

  final mainVolumes = <ComicVolume>[];
  final perGroup = <String, List<ComicVolume>>{
    for (final g in extraGroups) g.id: <ComicVolume>[],
  };

  for (final v in allVolumes) {
    final gid = volToGroup[v.id];
    if (gid != null && perGroup.containsKey(gid)) {
      perGroup[gid]!.add(v);
    } else {
      mainVolumes.add(v);
    }
  }

  return ResolvedComicExtras(
    mainVolumes: mainVolumes,
    groups: [
      for (final g in extraGroups)
        ResolvedComicExtraGroup(
          group: g,
          volumes: perGroup[g.id] ?? const [],
        ),
    ],
    volumeToGroupId: volToGroup,
  );
}
