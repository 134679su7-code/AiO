import 'dart:ui' show FontFeature;

/// Tabular numerals feature so aligned chapter/episode numbers stay visually uniform.
const List<FontFeature> kTabularFigures = [FontFeature.tabularFigures()];

/// Result of parsing a chapter/volume title with strict, high-precision rules.
///
/// Only explicit, unambiguous chapter/episode prefixes are split into [number]
/// and [title]; normal prose titles (e.g. `序章 启程`, `后记`, `三体世界`,
/// `2077年的雨`, `第一印象`, `第一节课`) keep `number == null` and remain
/// untouched verbatim.
class ParsedChapterTitle {
  final String? volumePrefix;
  final String? number;
  final String title;

  const ParsedChapterTitle({
    this.volumePrefix,
    this.number,
    required this.title,
  });

  /// Canonical display format:
  /// - Volume + chapter: `卷2 · 1 重逢` or `卷2 · 1`
  /// - Number + title: `66 逃亡` or `12.5 特典`
  /// - Pure number (no subtitle): `66`
  /// - Unnumbered prose title: verbatim `title`
  String format() {
    if (number == null || number!.isEmpty) return title;
    final prefix = (volumePrefix != null && volumePrefix!.isNotEmpty)
        ? '$volumePrefix · $number'
        : number!;
    return title.isEmpty ? prefix : '$prefix $title';
  }
}

final RegExp _reVolAndCh = RegExp(
  r'^(?:正文\s*)?第\s*([0-9]+(?:\.[0-9]+)?|[零〇一二三四五六七八九十百千万两兩]+)\s*[卷部篇集册冊]\s+第\s*([0-9]+(?:\.[0-9]+)?|[零〇一二三四五六七八九十百千万两兩]+)\s*[章节節回话話集幕](?:[\s:：·\-—_、\.]+(.*))?$',
);

// `章 / 回 / 话 / 話` are overwhelmingly unambiguous chapter/episode markers even without a space after them.
final RegExp _reCnStrictMarker = RegExp(
  r'^(?:正文\s*)?第\s*([0-9]+(?:\.[0-9]+)?|[零〇一二三四五六七八九十百千万两兩]+)\s*[章回话話](?:[\s:：·\-—_、\.]*(.*))?$',
);

// `节 / 節 / 集 / 幕 / 卷 / 篇` require either end-of-string or an explicit separator
// so normal words like `第一节课` / `第一幕剧` are never misparsed.
final RegExp _reCnSepMarker = RegExp(
  r'^(?:正文\s*)?第\s*([0-9]+(?:\.[0-9]+)?|[零〇一二三四五六七八九十百千万两兩]+)\s*[节節集幕卷篇](?:$|[\s:：·\-—_、\.]+(.*))$',
);

final RegExp _reEnMarker = RegExp(
  r'^(?:Chapter|Ch\.?|Episode|Ep\.?)\s*([0-9]+(?:\.[0-9]+)?)(?:$|[\s:：·\-—_\.]+(.*))$',
  caseSensitive: false,
);

final RegExp _rePureNumber = RegExp(r'^([0-9]+(?:\.[0-9]+)?)$');

final RegExp _reNumPunctTitle = RegExp(
  r'^([0-9]{1,5}(?:\.[0-9]+)?)\s*[\.、:：\-—_]+\s*(.+)$',
);

final RegExp _reNumSpaceTitle = RegExp(
  r'^([0-9]{1,5}(?:\.[0-9]+)?)\s+(.+)$',
);

final RegExp _reLeadingPunct = RegExp(r'^[\s:：·\-—_、\.]+');

// Guard ONLY true Chinese quantity expressions (e.g. `2077 年的雨`, `3 天的约定`, `3 天前`),
// NEVER blocking normal titles that merely begin with `人` (`人间`), `天` (`天庭`), or `百` (`百鸟朝凤`).
final RegExp _reUnsafeMeasure = RegExp(
  r'^(?:小时|分钟|公里|千米|厘米|毫米|公斤|年|月|日|天|秒|岁|米|斤|克|吨|元|块|万|亿|%|％)(?:$|的|前|后|内|里|中|来|多|余|左右|以上|以下)',
);

/// Normalizes an Arabic integer or decimal string by removing redundant leading zeros
/// while preserving decimal precision (`001` -> `1`, `012.5` -> `12.5`, `00` -> `0`).
String? _normalizeArabicNumber(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return null;
  final dot = s.indexOf('.');
  if (dot < 0) {
    final stripped = s.replaceFirst(RegExp(r'^0+(?=[0-9])'), '');
    return stripped.isEmpty ? '0' : stripped;
  }
  final intPart = s.substring(0, dot).replaceFirst(RegExp(r'^0+(?=[0-9])'), '');
  final fracPart = s.substring(dot + 1);
  if (fracPart.isEmpty) return intPart.isEmpty ? '0' : intPart;
  return '${intPart.isEmpty ? '0' : intPart}.$fracPart';
}

/// Strictly parses Chinese numerals (`一`..`九万九千九百九十九` and digit-by-digit `二零四`).
/// Returns `null` if the string is not a valid Chinese numeral.
String? _parseChineseOrArabicNumber(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return null;
  if (RegExp(r'^[0-9]+(?:\.[0-9]+)?$').hasMatch(s)) {
    return _normalizeArabicNumber(s);
  }

  const digits = <String, int>{
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '兩': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  const units = <String, int>{
    '十': 10,
    '百': 100,
    '千': 1000,
    '万': 10000,
  };

  final chars = s.split('');
  final hasUnit = chars.any(units.containsKey);
  if (!hasUnit) {
    // Digit-by-digit form like `二零四` -> `204`
    int val = 0;
    for (final c in chars) {
      final d = digits[c];
      if (d == null) return null;
      val = val * 10 + d;
    }
    return val.toString();
  }

  int total = 0;
  int section = 0;
  int currentDigit = 0;
  bool hasCurrentDigit = false;

  for (final c in chars) {
    if (digits.containsKey(c)) {
      final d = digits[c]!;
      if (d == 0) {
        hasCurrentDigit = false;
        currentDigit = 0;
      } else {
        currentDigit = d;
        hasCurrentDigit = true;
      }
    } else if (units.containsKey(c)) {
      final u = units[c]!;
      if (u == 10000) {
        section += hasCurrentDigit ? currentDigit : 0;
        if (section == 0) section = 1;
        total += section * 10000;
        section = 0;
        currentDigit = 0;
        hasCurrentDigit = false;
      } else {
        final factor = hasCurrentDigit ? currentDigit : 1;
        section += factor * u;
        currentDigit = 0;
        hasCurrentDigit = false;
      }
    } else {
      return null;
    }
  }
  total += section + (hasCurrentDigit ? currentDigit : 0);
  return total.toString();
}

String _cleanRestTitle(String? raw) {
  if (raw == null) return '';
  return raw.trim().replaceFirst(_reLeadingPunct, '').trim();
}

/// Parses an explicit Chinese/English chapter marker only (used both directly and
/// to unwrap redundant outer sorting prefixes like `001 - 第1话 初遇`).
ParsedChapterTitle? _parseExplicitMarkerOnly(String s) {
  final mVol = _reVolAndCh.firstMatch(s);
  if (mVol != null) {
    final volNum = _parseChineseOrArabicNumber(mVol.group(1)!);
    final chNum = _parseChineseOrArabicNumber(mVol.group(2)!);
    if (volNum != null && chNum != null) {
      return ParsedChapterTitle(
        volumePrefix: '卷$volNum',
        number: chNum,
        title: _cleanRestTitle(mVol.group(3)),
      );
    }
  }

  final mCn1 = _reCnStrictMarker.firstMatch(s);
  if (mCn1 != null) {
    final numStr = _parseChineseOrArabicNumber(mCn1.group(1)!);
    if (numStr != null) {
      return ParsedChapterTitle(
        number: numStr,
        title: _cleanRestTitle(mCn1.group(2)),
      );
    }
  }

  final mCn2 = _reCnSepMarker.firstMatch(s);
  if (mCn2 != null) {
    final numStr = _parseChineseOrArabicNumber(mCn2.group(1)!);
    if (numStr != null) {
      return ParsedChapterTitle(
        number: numStr,
        title: _cleanRestTitle(mCn2.group(2)),
      );
    }
  }

  final mEn = _reEnMarker.firstMatch(s);
  if (mEn != null) {
    final numStr = _normalizeArabicNumber(mEn.group(1)!);
    if (numStr != null) {
      return ParsedChapterTitle(
        number: numStr,
        title: _cleanRestTitle(mEn.group(2)),
      );
    }
  }

  return null;
}

bool _isFourDigitYear(String numStr) {
  if (numStr.contains('.')) return false;
  final v = int.tryParse(numStr);
  return v != null && v >= 1900 && v <= 2100;
}

bool _startsWithUnsafeMeasure(String rest) {
  return _reUnsafeMeasure.hasMatch(rest);
}

ParsedChapterTitle? _parseInnerNumericPrefix(String rest) {
  final explicit = _parseExplicitMarkerOnly(rest);
  if (explicit != null) return explicit;

  final mPunct = _reNumPunctTitle.firstMatch(rest);
  if (mPunct != null) {
    final rawN = mPunct.group(1)!;
    final tail = mPunct.group(2)!.trim();
    final n = _normalizeArabicNumber(rawN);
    if (n != null && tail.isNotEmpty && !(_isFourDigitYear(n) && tail.startsWith('年'))) {
      return ParsedChapterTitle(number: n, title: tail);
    }
  }
  final mSpace = _reNumSpaceTitle.firstMatch(rest);
  if (mSpace != null) {
    final rawN = mSpace.group(1)!;
    final tail = mSpace.group(2)!.trim();
    final n = _normalizeArabicNumber(rawN);
    if (n != null &&
        tail.isNotEmpty &&
        !(_isFourDigitYear(n) && tail.startsWith('年')) &&
        (rawN.startsWith('0') || !_startsWithUnsafeMeasure(tail))) {
      return ParsedChapterTitle(number: n, title: tail);
    }
  }
  return null;
}

/// Strictly parses a chapter/volume title into optional volume prefix, chapter number,
/// and pure title. Unrecognized or ambiguous titles are preserved verbatim.
ParsedChapterTitle parseUnifiedChapterTitle(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return const ParsedChapterTitle(title: '');

  // 1. Explicit Chinese / English chapter/episode prefixes
  final explicit = _parseExplicitMarkerOnly(s);
  if (explicit != null) return explicit;

  // 2. Pure number (e.g. `001` -> `1`, `012.5` -> `12.5`, `1984` -> `1984`)
  final mPure = _rePureNumber.firstMatch(s);
  if (mPure != null) {
    final numStr = _normalizeArabicNumber(mPure.group(1)!);
    if (numStr != null) {
      return ParsedChapterTitle(number: numStr, title: '');
    }
  }

  // 3. Leading number + explicit punctuation separator (e.g. `001 - 迷宫干`, `66. 逃亡`, `051 - 411 百鸟朝凤新年会`)
  final mPunct = _reNumPunctTitle.firstMatch(s);
  if (mPunct != null) {
    final rawNum = mPunct.group(1)!;
    final numStr = _normalizeArabicNumber(rawNum);
    final rest = mPunct.group(2)!.trim();
    if (numStr != null && rest.isNotEmpty) {
      if (!rawNum.startsWith('0') && _isFourDigitYear(numStr) && rest.startsWith('年')) {
        return ParsedChapterTitle(title: s);
      }
      // Unwrap redundant sorting prefix when inner title already has an explicit chapter marker
      final nested = _parseExplicitMarkerOnly(rest);
      if (nested != null && (nested.number == numStr || rawNum.startsWith('0'))) {
        return nested;
      }
      // Unwrap outer zero-padded disk sorting prefix when inner title already starts with its real number
      if (rawNum.startsWith('0')) {
        final inner = _parseInnerNumericPrefix(rest);
        if (inner != null) return inner;
      }
      return ParsedChapterTitle(number: numStr, title: rest);
    }
  }

  // 4. Leading number + whitespace separator (zero-padded prefixes like `001 人间有神兽` always normalize!)
  final mSpace = _reNumSpaceTitle.firstMatch(s);
  if (mSpace != null) {
    final rawNum = mSpace.group(1)!;
    final numStr = _normalizeArabicNumber(rawNum);
    final rest = mSpace.group(2)!.trim();
    if (numStr != null && rest.isNotEmpty) {
      if (!rawNum.startsWith('0') &&
          ((_isFourDigitYear(numStr) && rest.startsWith('年')) ||
              _startsWithUnsafeMeasure(rest))) {
        return ParsedChapterTitle(title: s);
      }
      final nested = _parseExplicitMarkerOnly(rest);
      if (nested != null && (nested.number == numStr || rawNum.startsWith('0'))) {
        return nested;
      }
      return ParsedChapterTitle(number: numStr, title: rest);
    }
  }

  // 5. High-precision fallback: keep untouched verbatim
  return ParsedChapterTitle(title: s);
}

/// Formats any chapter/volume title into the unified `数字 标题名` / `数字` format,
/// preserving unnumbered or prose titles verbatim.
String formatUnifiedChapterTitle(String raw) {
  return parseUnifiedChapterTitle(raw).format();
}

/// Strips any recognized leading chapter number prefix for manual sequential renumbering,
/// keeping the pure subtitle (`第66章 逃亡` -> `逃亡`, `第66章` -> `''`, `后记` -> `'后记'`).
String extractPureChapterSubtitle(String raw) {
  final parsed = parseUnifiedChapterTitle(raw);
  return parsed.number != null ? parsed.title : raw.trim();
}

/// Formats a manually renumbered chapter entry (`seq` = 1, 2, 3...) while stripping
/// any old leading chapter number so it never doubles up (`1 逃亡` or `1`).
String formatSequentiallyRenumberedTitle(int seq, String existingTitle) {
  final subtitle = extractPureChapterSubtitle(existingTitle);
  return subtitle.isEmpty ? '$seq' : '$seq $subtitle';
}

/// Suggests the next chapter number string when appending a new chapter without a heading.
/// Continues from the last chapter that has a parsed numeric index (e.g. `70` -> `'71'`,
/// `12.5 特典` -> `'13'`), falling back to `existingTitles.length + 1`.
String nextSequentialChapterNumber(List<String> existingTitles) {
  for (var i = existingTitles.length - 1; i >= 0; i--) {
    final parsed = parseUnifiedChapterTitle(existingTitles[i]);
    final numStr = parsed.number;
    if (numStr != null && numStr.isNotEmpty) {
      final v = double.tryParse(numStr);
      if (v != null && v >= 0) {
        return '${v.floor() + 1}';
      }
    }
  }
  return '${existingTitles.length + 1}';
}
