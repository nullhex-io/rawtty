import 'dart:io';

import 'package:material_ui/material_ui.dart';

/// Monospace font preset bundled with rawtty (plus native System Mono).
class RawttyFontPreset {
  const RawttyFontPreset({
    required this.id,
    required this.label,
    required this.subtitle,
    required this.assetFamily,
  });

  final String id;
  final String label;
  final String subtitle;

  /// `null` resolves to platform native monospace (`Menlo` on Apple, `monospace` elsewhere).
  final String? assetFamily;

  String resolveFamily() {
    if (assetFamily != null) return assetFamily!;
    return (Platform.isIOS || Platform.isMacOS) ? 'Menlo' : 'monospace';
  }

  static const List<RawttyFontPreset> all = [
    RawttyFontPreset(
      id: 'system',
      label: 'System Mono',
      subtitle: 'Menlo / Roboto Mono',
      assetFamily: null,
    ),
    RawttyFontPreset(
      id: 'jetbrains',
      label: 'JetBrains Mono',
      subtitle: 'Crisp tall x-height',
      assetFamily: 'JetBrainsMono',
    ),
    RawttyFontPreset(
      id: 'firacode',
      label: 'Fira Code',
      subtitle: 'Clean geometric glyphs',
      assetFamily: 'FiraCode',
    ),
    RawttyFontPreset(
      id: 'ibmplex',
      label: 'IBM Plex Mono',
      subtitle: 'High-clarity mobile mono',
      assetFamily: 'IBMPlexMono',
    ),
    RawttyFontPreset(
      id: 'inconsolata',
      label: 'Inconsolata',
      subtitle: 'Compact narrow columns',
      assetFamily: 'Inconsolata',
    ),
    RawttyFontPreset(
      id: 'spacemono',
      label: 'Space Mono',
      subtitle: 'Retro terminal character',
      assetFamily: 'SpaceMono',
    ),
  ];

  static RawttyFontPreset byId(String id) {
    for (final f in all) {
      if (f.id == id) return f;
    }
    return all.first;
  }
}

/// Curated color theme governing both the Impeller terminal canvas and app chrome.
class RawttyThemePreset {
  const RawttyThemePreset({
    required this.id,
    required this.label,
    required this.isLight,
    required this.terminalBg,
    required this.terminalFg,
    required this.cursorColor,
    required this.scaffoldBg,
    required this.sidebarBg,
    required this.surfaceBg,
    required this.surfaceAltBg,
    required this.borderColor,
    required this.accentColor,
    required this.secondaryAccent,
    required this.textPrimary,
    required this.textMuted,
    required this.swatchColors,
  });

  final String id;
  final String label;
  final bool isLight;
  final Color terminalBg;
  final Color terminalFg;
  final Color cursorColor;
  final Color scaffoldBg;
  final Color sidebarBg;
  final Color surfaceBg;
  final Color surfaceAltBg;
  final Color borderColor;
  final Color accentColor;
  final Color secondaryAccent;
  final Color textPrimary;
  final Color textMuted;
  final List<Color> swatchColors;

  ThemeData toMaterialTheme() {
    final base = isLight
        ? ThemeData.light(useMaterial3: true)
        : ThemeData.dark(useMaterial3: true);
    final scheme = isLight
        ? ColorScheme.light(
            primary: accentColor,
            secondary: secondaryAccent,
            secondaryContainer: surfaceAltBg,
            onSecondaryContainer: textPrimary,
            surface: surfaceBg,
            error: const Color(0xFFDC2626),
          )
        : ColorScheme.dark(
            primary: accentColor,
            secondary: secondaryAccent,
            secondaryContainer: surfaceAltBg,
            onSecondaryContainer: textPrimary,
            surface: surfaceBg,
            error: const Color(0xFFF43F5E),
          );
    return base.copyWith(
      scaffoldBackgroundColor: scaffoldBg,
      colorScheme: scheme,
      dividerColor: borderColor,
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surfaceBg,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: borderColor),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: borderColor),
        ),
      ),
    );
  }

  static const List<RawttyThemePreset> all = [
    RawttyThemePreset(
      id: 'midnight',
      label: 'Midnight',
      isLight: false,
      terminalBg: Color(0xFF0C0E12),
      terminalFg: Color(0xFFE6EAF0),
      cursorColor: Color(0xFF38BDF8),
      scaffoldBg: Color(0xFF0C0E12),
      sidebarBg: Color(0xFF11151D),
      surfaceBg: Color(0xFF131822),
      surfaceAltBg: Color(0xFF1A2130),
      borderColor: Color(0xFF232C3B),
      accentColor: Color(0xFF38BDF8),
      secondaryAccent: Color(0xFF4ADE80),
      textPrimary: Color(0xFFE8ECF2),
      textMuted: Color(0xFF8B98AB),
      swatchColors: [Color(0xFF0C0E12), Color(0xFF38BDF8), Color(0xFF4ADE80)],
    ),
    RawttyThemePreset(
      id: 'oled',
      label: 'OLED Black',
      isLight: false,
      terminalBg: Color(0xFF000000),
      terminalFg: Color(0xFFEDEDED),
      cursorColor: Color(0xFF38BDF8),
      scaffoldBg: Color(0xFF000000),
      sidebarBg: Color(0xFF07080A),
      surfaceBg: Color(0xFF0B0D10),
      surfaceAltBg: Color(0xFF14181F),
      borderColor: Color(0xFF1E242E),
      accentColor: Color(0xFF38BDF8),
      secondaryAccent: Color(0xFF22C55E),
      textPrimary: Color(0xFFF3F4F6),
      textMuted: Color(0xFF8492A6),
      swatchColors: [Color(0xFF000000), Color(0xFF38BDF8), Color(0xFF22C55E)],
    ),
    RawttyThemePreset(
      id: 'tokyo_night',
      label: 'Tokyo Night',
      isLight: false,
      terminalBg: Color(0xFF1A1B26),
      terminalFg: Color(0xFFC0CAF5),
      cursorColor: Color(0xFF7AA2F7),
      scaffoldBg: Color(0xFF16161E),
      sidebarBg: Color(0xFF1A1B26),
      surfaceBg: Color(0xFF1F2335),
      surfaceAltBg: Color(0xFF292E42),
      borderColor: Color(0xFF333952),
      accentColor: Color(0xFF7AA2F7),
      secondaryAccent: Color(0xFF9ECE6A),
      textPrimary: Color(0xFFC0CAF5),
      textMuted: Color(0xFF7882A4),
      swatchColors: [Color(0xFF1A1B26), Color(0xFF7AA2F7), Color(0xFFBB9AF7)],
    ),
    RawttyThemePreset(
      id: 'catppuccin',
      label: 'Catppuccin',
      isLight: false,
      terminalBg: Color(0xFF1E1E2E),
      terminalFg: Color(0xFFCDD6F4),
      cursorColor: Color(0xFFF5E0DC),
      scaffoldBg: Color(0xFF181825),
      sidebarBg: Color(0xFF1E1E2E),
      surfaceBg: Color(0xFF242437),
      surfaceAltBg: Color(0xFF313244),
      borderColor: Color(0xFF45475A),
      accentColor: Color(0xFF89B4FA),
      secondaryAccent: Color(0xFFA6E3A1),
      textPrimary: Color(0xFFCDD6F4),
      textMuted: Color(0xFF9399B2),
      swatchColors: [Color(0xFF1E1E2E), Color(0xFFCBA6F7), Color(0xFFA6E3A1)],
    ),
    RawttyThemePreset(
      id: 'gruvbox',
      label: 'Gruvbox',
      isLight: false,
      terminalBg: Color(0xFF1D2021),
      terminalFg: Color(0xFFEBDBB2),
      cursorColor: Color(0xFFFABD2F),
      scaffoldBg: Color(0xFF1D2021),
      sidebarBg: Color(0xFF242728),
      surfaceBg: Color(0xFF282828),
      surfaceAltBg: Color(0xFF3C3836),
      borderColor: Color(0xFF504945),
      accentColor: Color(0xFFFABD2F),
      secondaryAccent: Color(0xFFB8BB26),
      textPrimary: Color(0xFFEBDBB2),
      textMuted: Color(0xFFA89984),
      swatchColors: [Color(0xFF1D2021), Color(0xFFFABD2F), Color(0xFFFE8019)],
    ),
    RawttyThemePreset(
      id: 'dracula',
      label: 'Dracula',
      isLight: false,
      terminalBg: Color(0xFF282A36),
      terminalFg: Color(0xFFF8F8F2),
      cursorColor: Color(0xFFFF79C6),
      scaffoldBg: Color(0xFF21222C),
      sidebarBg: Color(0xFF282A36),
      surfaceBg: Color(0xFF2E303E),
      surfaceAltBg: Color(0xFF383A4E),
      borderColor: Color(0xFF44475A),
      accentColor: Color(0xFFBD93F9),
      secondaryAccent: Color(0xFF50FA7B),
      textPrimary: Color(0xFFF8F8F2),
      textMuted: Color(0xFF8F99BC),
      swatchColors: [Color(0xFF282A36), Color(0xFFBD93F9), Color(0xFFFF79C6)],
    ),
    RawttyThemePreset(
      id: 'solarized',
      label: 'Solarized',
      isLight: false,
      terminalBg: Color(0xFF002B36),
      terminalFg: Color(0xFF93A1A1),
      cursorColor: Color(0xFF2AA198),
      scaffoldBg: Color(0xFF00212B),
      sidebarBg: Color(0xFF002B36),
      surfaceBg: Color(0xFF073642),
      surfaceAltBg: Color(0xFF0E4452),
      borderColor: Color(0xFF1B5363),
      accentColor: Color(0xFF2AA198),
      secondaryAccent: Color(0xFF859900),
      textPrimary: Color(0xFFEEE8D5),
      textMuted: Color(0xFF839496),
      swatchColors: [Color(0xFF002B36), Color(0xFF2AA198), Color(0xFFB58900)],
    ),
    RawttyThemePreset(
      id: 'nord',
      label: 'Nord',
      isLight: false,
      terminalBg: Color(0xFF2E3440),
      terminalFg: Color(0xFFE5E9F0),
      cursorColor: Color(0xFF88C0D0),
      scaffoldBg: Color(0xFF272C36),
      sidebarBg: Color(0xFF2E3440),
      surfaceBg: Color(0xFF3B4252),
      surfaceAltBg: Color(0xFF434C5E),
      borderColor: Color(0xFF4C566A),
      accentColor: Color(0xFF88C0D0),
      secondaryAccent: Color(0xFFA3BE8C),
      textPrimary: Color(0xFFECEFF4),
      textMuted: Color(0xFF9AA5B8),
      swatchColors: [Color(0xFF2E3440), Color(0xFF88C0D0), Color(0xFFA3BE8C)],
    ),
    RawttyThemePreset(
      id: 'daylight',
      label: 'Daylight',
      isLight: true,
      terminalBg: Color(0xFFF8FAFC),
      terminalFg: Color(0xFF0F172A),
      cursorColor: Color(0xFF0284C7),
      scaffoldBg: Color(0xFFF1F5F9),
      sidebarBg: Color(0xFFE2E8F0),
      surfaceBg: Color(0xFFFFFFFF),
      surfaceAltBg: Color(0xFFEFF4FA),
      borderColor: Color(0xFFCBD5E1),
      accentColor: Color(0xFF0284C7),
      secondaryAccent: Color(0xFF16A34A),
      textPrimary: Color(0xFF0F172A),
      textMuted: Color(0xFF475569),
      swatchColors: [Color(0xFFF8FAFC), Color(0xFF0284C7), Color(0xFF16A34A)],
    ),
  ];

  static RawttyThemePreset byId(String id) {
    for (final t in all) {
      if (t.id == id) return t;
    }
    return all.first;
  }
}

/// Atmospheric gradient / wallpaper backdrop styles for the terminal viewport.
class RawttyBackdropPreset {
  const RawttyBackdropPreset({
    required this.id,
    required this.label,
    required this.colors,
    required this.lightColors,
  });

  final String id;
  final String label;
  final List<Color> colors;
  final List<Color> lightColors;

  List<Color> colorsFor(RawttyThemePreset theme) =>
      theme.isLight ? lightColors : colors;

  static const List<RawttyBackdropPreset> gradients = [
    RawttyBackdropPreset(
      id: 'solid',
      label: 'Solid',
      colors: [],
      lightColors: [],
    ),
    RawttyBackdropPreset(
      id: 'aurora',
      label: 'Aurora',
      colors: [Color(0xFF071A2F), Color(0xFF0E293B), Color(0xFF1E1338)],
      lightColors: [Color(0xFFE0F2FE), Color(0xFFECFDF5), Color(0xFFEDE9FE)],
    ),
    RawttyBackdropPreset(
      id: 'ember',
      label: 'Ember',
      colors: [Color(0xFF1A0E0C), Color(0xFF2D1610), Color(0xFF121018)],
      lightColors: [Color(0xFFFFF7ED), Color(0xFFFEF3C7), Color(0xFFFCE7F3)],
    ),
    RawttyBackdropPreset(
      id: 'ocean',
      label: 'Deep Sea',
      colors: [Color(0xFF04101D), Color(0xFF0A2440), Color(0xFF071422)],
      lightColors: [Color(0xFFEFF6FF), Color(0xFFDBEAFE), Color(0xFFE0F2FE)],
    ),
    RawttyBackdropPreset(
      id: 'matrix',
      label: 'Phosphor',
      colors: [Color(0xFF031109), Color(0xFF082716), Color(0xFF040D08)],
      lightColors: [Color(0xFFECFDF5), Color(0xFFD1FAE5), Color(0xFFF0FDF4)],
    ),
  ];

  static RawttyBackdropPreset byId(String id) {
    for (final g in gradients) {
      if (g.id == id) return g;
    }
    return gradients.first;
  }
}

/// Renders either a solid theme backdrop, a smooth atmospheric gradient, or a dimmed custom photo
/// behind the transparent default-background cells of `TerminalCanvasWidget`.
class TerminalBackdropLayer extends StatelessWidget {
  const TerminalBackdropLayer({
    super.key,
    required this.theme,
    required this.backdropId,
    required this.backgroundDim,
    this.customImagePath,
    this.hasCustomImage = false,
    required this.child,
  });

  final RawttyThemePreset theme;
  final String backdropId;
  final double backgroundDim;
  final String? customImagePath;
  final bool hasCustomImage;
  final Widget child;

  static bool isCustomBackdropActive({
    required String backdropId,
    required bool hasCustomImage,
  }) {
    if (backdropId == 'image') return hasCustomImage;
    return backdropId != 'solid' &&
        RawttyBackdropPreset.byId(backdropId).colors.isNotEmpty;
  }

  @override
  Widget build(BuildContext context) {
    final dim = backgroundDim.clamp(0.35, 0.95);
    if (backdropId == 'image' &&
        hasCustomImage &&
        customImagePath != null &&
        customImagePath!.isNotEmpty) {
      final file = File(customImagePath!);
      final cacheW = (MediaQuery.sizeOf(context).width *
              MediaQuery.devicePixelRatioOf(context))
          .round()
          .clamp(360, 2400);
      final scrimColor = theme.isLight
          ? Colors.white.withValues(alpha: dim)
          : Colors.black.withValues(alpha: dim);
      return Stack(
        fit: StackFit.expand,
        children: [
          Image.file(
            file,
            fit: BoxFit.cover,
            cacheWidth: cacheW,
            filterQuality: FilterQuality.medium,
            errorBuilder: (_, _, _) => ColoredBox(color: theme.terminalBg),
          ),
          ColoredBox(color: scrimColor),
          child,
        ],
      );
    }

    final preset = RawttyBackdropPreset.byId(backdropId);
    final gradColors = preset.colorsFor(theme);
    if (gradColors.isNotEmpty) {
      final scrimAlpha = ((dim - 0.35) * 0.85).clamp(0.0, 0.65);
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: gradColors,
          ),
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: theme.terminalBg.withValues(alpha: scrimAlpha),
          ),
          child: child,
        ),
      );
    }

    return ColoredBox(color: theme.terminalBg, child: child);
  }
}
