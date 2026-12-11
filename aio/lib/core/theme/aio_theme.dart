import 'dart:io';

import 'package:material_ui/material_ui.dart';

class AioMotion {
  static const Duration fast = Duration(milliseconds: 180);
  static const Duration medium = Duration(milliseconds: 280);
  static const Duration slow = Duration(milliseconds: 420);
  static const Curve smooth = Curves.easeOutCubic;
}

class NovelReaderPalette {
  final String id;
  final String label;
  final Color bg;
  final Color text;
  final Color muted;
  final Color surface;
  final bool isDark;
  /// Subtle background texture: 'none' | 'parchment' | 'linen' | 'night_grain'
  final String texture;

  const NovelReaderPalette({
    required this.id,
    required this.label,
    required this.bg,
    required this.text,
    required this.muted,
    required this.surface,
    required this.isDark,
    this.texture = 'none',
  });

  static const pure = NovelReaderPalette(
    id: 'pure',
    label: '纯白',
    bg: Color(0xFFFFFFFF),
    text: Color(0xFF1C1D20),
    muted: Color(0xFF787C86),
    surface: Color(0xFFF3F4F6),
    isDark: false,
  );

  static const paper = NovelReaderPalette(
    id: 'paper',
    label: '纸韵暖白',
    bg: Color(0xFFF6F2E9),
    text: Color(0xFF26231F),
    muted: Color(0xFF7A7368),
    surface: Color(0xFFEEE8DC),
    isDark: false,
    texture: 'parchment',
  );

  static const sage = NovelReaderPalette(
    id: 'sage',
    label: '护眼松绿',
    bg: Color(0xFFE5EFE3),
    text: Color(0xFF1F2B22),
    muted: Color(0xFF5F7063),
    surface: Color(0xFFD7E5D5),
    isDark: false,
    texture: 'linen',
  );

  static const mist = NovelReaderPalette(
    id: 'mist',
    label: '静谧浅灰',
    bg: Color(0xFFECEFF3),
    text: Color(0xFF1E2024),
    muted: Color(0xFF6E7480),
    surface: Color(0xFFE0E4EA),
    isDark: false,
  );

  static const oled = NovelReaderPalette(
    id: 'oled',
    label: '纯黑',
    bg: Color(0xFF000000),
    text: Color(0xFFCFCBC2),
    muted: Color(0xFF6E7078),
    surface: Color(0xFF121316),
    isDark: true,
  );

  static const ink = NovelReaderPalette(
    id: 'ink',
    label: '纯粹深墨',
    bg: Color(0xFF111215),
    text: Color(0xFFDAD7CF),
    muted: Color(0xFF7E8088),
    surface: Color(0xFF1B1D22),
    isDark: true,
  );

  static const slate = NovelReaderPalette(
    id: 'slate',
    label: '夜幕板岩',
    bg: Color(0xFF1A1E27),
    text: Color(0xFFD7DCE6),
    muted: Color(0xFF838A9A),
    surface: Color(0xFF242936),
    isDark: true,
    texture: 'night_grain',
  );

  static const List<NovelReaderPalette> all = [
    pure,
    paper,
    sage,
    mist,
    oled,
    ink,
    slate,
  ];

  static NovelReaderPalette byId(String id) {
    return all.firstWhere((e) => e.id == id, orElse: () => paper);
  }
}

class AioTheme {
  static const Color _lightBg = Color(0xFFF7F5F0);
  static const Color _lightSurface = Color(0xFFFFFFFF);
  static const Color _lightSurfaceAlt = Color(0xFFEFECE4);
  static const Color _lightInk = Color(0xFF1B1B1E);
  static const Color _lightMuted = Color(0xFF75726B);
  static const Color _lightAccent = Color(0xFF007AFF);

  static const Color _darkBg = Color(0xFF0F1013);
  static const Color _darkSurface = Color(0xFF17191E);
  static const Color _darkSurfaceAlt = Color(0xFF20232B);
  static const Color _darkInk = Color(0xFFEDEBE4);
  static const Color _darkMuted = Color(0xFF8C8F98);
  static const Color _darkAccent = Color(0xFF0A84FF);

  static List<String> get cjkFallback => Platform.isWindows
      ? const ['Microsoft YaHei UI', 'Microsoft YaHei', 'Noto Sans SC', 'SimHei']
      : const ['Noto Sans CJK SC', 'Source Han Sans CN', 'sans-serif'];

  static ThemeData light({String? customFont}) {
    final scheme = ColorScheme.fromSeed(
      seedColor: _lightAccent,
      brightness: Brightness.light,
      surface: _lightSurface,
    ).copyWith(
      primary: _lightAccent,
      surface: _lightSurface,
      surfaceContainerHighest: _lightSurfaceAlt,
      onSurface: _lightInk,
      onSurfaceVariant: _lightMuted,
      outlineVariant: const Color(0xFFE5E0D6),
    );
    return _baseTheme(scheme, _lightBg, customFont: customFont);
  }

  static ThemeData dark({String? customFont}) {
    final scheme = ColorScheme.fromSeed(
      seedColor: _darkAccent,
      brightness: Brightness.dark,
      surface: _darkSurface,
    ).copyWith(
      primary: _darkAccent,
      surface: _darkSurface,
      surfaceContainerHighest: _darkSurfaceAlt,
      onSurface: _darkInk,
      onSurfaceVariant: _darkMuted,
      outlineVariant: const Color(0xFF272B34),
    );
    return _baseTheme(scheme, _darkBg, customFont: customFont);
  }

  static ThemeData _baseTheme(
    ColorScheme scheme,
    Color scaffoldBg, {
    String? customFont,
  }) {
    final primaryFont = (customFont != null && customFont.isNotEmpty)
        ? customFont
        : 'RobotoMono';
    final fallback = (customFont != null && customFont.isNotEmpty)
        ? ['RobotoMono', ...cjkFallback]
        : cjkFallback;

    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      fontFamily: primaryFont,
      fontFamilyFallback: fallback,
      scaffoldBackgroundColor: scaffoldBg,
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          color: scheme.onSurface,
          fontSize: 22,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.3,
        ),
      ),
      cardTheme: CardThemeData(
        color: scheme.surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.7)),
        ),
      ),
      chipTheme: ChipThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        side: BorderSide(color: scheme.outlineVariant),
        backgroundColor: scheme.surface,
        selectedColor: scheme.primary.withValues(alpha: 0.14),
        labelStyle: TextStyle(fontSize: 13, color: scheme.onSurface),
      ),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant.withValues(alpha: 0.6),
        thickness: 1,
        space: 1,
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 3,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
        activeTrackColor: scheme.primary,
        inactiveTrackColor: scheme.outlineVariant,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: scheme.brightness == Brightness.dark
            ? const Color(0xF020232C)
            : const Color(0xF7FFFFFF),
        contentTextStyle: TextStyle(
          color: scheme.onSurface,
          fontSize: 13,
          fontWeight: FontWeight.w500,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: scheme.brightness == Brightness.dark
                ? Colors.white.withValues(alpha: 0.12)
                : const Color(0xFFE3DED4),
          ),
        ),
        elevation: 6,
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: AioSlidePageTransitionsBuilder(),
          TargetPlatform.windows: AioFadeThroughPageTransitionsBuilder(),
        },
      ),
    );
  }
}

/// Crisp opaque horizontal slide page transition for Android (phone & tablet):
/// incoming page slides cleanly from the right at full opacity while the outgoing
/// page shifts gently left with subtle parallax — zero semi-transparent overlap.
class AioSlidePageTransitionsBuilder extends PageTransitionsBuilder {
  const AioSlidePageTransitionsBuilder();

  @override
  Duration get transitionDuration => const Duration(milliseconds: 260);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 230);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final enterSlide = animation.drive(
      Tween<Offset>(
        begin: const Offset(1.0, 0.0),
        end: Offset.zero,
      ).chain(CurveTween(curve: Curves.easeOutCubic)),
    );
    final exitSlide = secondaryAnimation.drive(
      Tween<Offset>(
        begin: Offset.zero,
        end: const Offset(-0.24, 0.0),
      ).chain(CurveTween(curve: Curves.easeOutCubic)),
    );

    return SlideTransition(
      position: exitSlide,
      child: SlideTransition(
        position: enterSlide,
        child: child,
      ),
    );
  }
}

/// Strictly sequential fade-through page transition for desktop:
/// outgoing page fades out to 0 BEFORE incoming page begins fading in,
/// eliminating semi-transparent double-exposure overlap at every frame.
class AioFadeThroughPageTransitionsBuilder extends PageTransitionsBuilder {
  const AioFadeThroughPageTransitionsBuilder();

  @override
  Duration get transitionDuration => const Duration(milliseconds: 220);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 200);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return _AioFadeThroughTransition(
      animation: animation,
      secondaryAnimation: secondaryAnimation,
      child: child,
    );
  }
}

class _AioFadeThroughTransition extends StatefulWidget {
  final Animation<double> animation;
  final Animation<double> secondaryAnimation;
  final Widget child;

  const _AioFadeThroughTransition({
    required this.animation,
    required this.secondaryAnimation,
    required this.child,
  });

  @override
  State<_AioFadeThroughTransition> createState() =>
      _AioFadeThroughTransitionState();
}

class _AioFadeThroughTransitionState extends State<_AioFadeThroughTransition> {
  late CurvedAnimation _enterOpacity;
  late Animation<Offset> _enterSlide;
  late CurvedAnimation _exitProgress;
  late Animation<double> _exitOpacity;

  @override
  void initState() {
    super.initState();
    _initAnimations();
  }

  void _initAnimations() {
    _enterOpacity = CurvedAnimation(
      parent: widget.animation,
      curve: const Interval(0.32, 1.0, curve: Curves.easeOutCubic),
      reverseCurve: const Interval(0.68, 1.0, curve: Curves.easeInCubic),
    );
    _enterSlide = Tween<Offset>(
      begin: const Offset(0, 0.012),
      end: Offset.zero,
    ).animate(_enterOpacity);

    _exitProgress = CurvedAnimation(
      parent: widget.secondaryAnimation,
      curve: const Interval(0.0, 0.32, curve: Curves.easeOut),
      reverseCurve: const Interval(0.0, 0.68, curve: Curves.easeInCubic),
    );
    _exitOpacity =
        Tween<double>(begin: 1.0, end: 0.0).animate(_exitProgress);
  }

  @override
  void didUpdateWidget(covariant _AioFadeThroughTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation ||
        oldWidget.secondaryAnimation != widget.secondaryAnimation) {
      _enterOpacity.dispose();
      _exitProgress.dispose();
      _initAnimations();
    }
  }

  @override
  void dispose() {
    _enterOpacity.dispose();
    _exitProgress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _exitOpacity,
      child: FadeTransition(
        opacity: _enterOpacity,
        child: SlideTransition(
          position: _enterSlide,
          child: widget.child,
        ),
      ),
    );
  }
}
