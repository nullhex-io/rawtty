import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../storage/app_state_store.dart';
import '../theme/rawtty_theme.dart';
import 'duo_rail.dart';
import 'keybar_editor.dart';
import 'layout_traits.dart';

/// Full-featured Appearance & Terminal Settings screen with live preview:
/// - Bundled developer monospace fonts (`JetBrains Mono`, `Fira Code`, `IBM Plex Mono`,
///   `Inconsolata`, `Space Mono`, `System Mono`)
/// - Font size & line height sliders
/// - 9 curated dark/OLED/light terminal + chrome color themes
/// - Terminal backdrops (Solid, atmospheric gradients, or custom photo wallpaper with dimming)
/// - Cursor style, bottom keybar, iPhone Duo rail, haptics, and default agent view
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.store,
    this.onOpenPushDrawer,
  });

  final AppStateStore store;
  final VoidCallback? onOpenPushDrawer;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _pickingWallpaper = false;

  // Section headers the Duo rail jumps to.
  final GlobalKey _fontKey = GlobalKey();
  final GlobalKey _themeKey = GlobalKey();
  final GlobalKey _alertsKey = GlobalKey();
  final GlobalKey _controlsKey = GlobalKey();

  void _jumpTo(GlobalKey key) {
    final ctx = key.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  Future<void> _pickWallpaper() async {
    if (_pickingWallpaper) return;
    _pickingWallpaper = true;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final img = await widget.store.vault.pickImage();
      if (img == null || !mounted) return;
      final ext = img.name.toLowerCase().endsWith('.png') ? 'png' : 'jpg';
      await widget.store.saveCustomBackground(img.bytes, ext: ext);
      if (!mounted) return;
      messenger?.showSnackBar(
        const SnackBar(
          duration: Duration(seconds: 2),
          content: Text('Updated terminal background photo'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(content: Text('Could not set background photo: $e')),
      );
    } finally {
      _pickingWallpaper = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final prefs = widget.store.prefs;
        final theme = RawttyThemePreset.byId(prefs.themeId);
        final font = RawttyFontPreset.byId(prefs.fontId);
        final bgPath = widget.store.customBackgroundPath;
        final hasSavedPhoto = widget.store.hasCustomBackground;
        final showDimSlider = prefs.backdropId != 'solid';
        // iPhone Duo: Back and the section jumps sit in the status strip, as the main rail does.
        final traits = LayoutTraits.fromContext(context, wasWideSplit: false);
        final railOn = traits.hasDuoRail && prefs.showDuoRail;

        return Scaffold(
          backgroundColor: theme.scaffoldBg,
          body: Stack(
            children: [
              if (railOn)
                Positioned.fromRect(
                  rect: traits.duoRailRect!,
                  child: DuoRailLayout(
                    axis: traits.duoRailAxis!,
                    children: <(IconData, String, VoidCallback)>[
                      (Icons.arrow_back, 'Back', () => Navigator.of(context).pop()),
                      (Icons.text_fields, 'Font', () => _jumpTo(_fontKey)),
                      (Icons.palette_outlined, 'Theme', () => _jumpTo(_themeKey)),
                      (Icons.notifications_none, 'Alerts', () => _jumpTo(_alertsKey)),
                      (Icons.keyboard_outlined, 'Keys', () => _jumpTo(_controlsKey)),
                    ].take(traits.duoRailMaxSlots).map((b) {
                      return DuoRailButton(
                        theme: theme,
                        icon: b.$1,
                        label: b.$2,
                        compactHorizontal: traits.isHorizontalDuoRail,
                        onTap: b.$3,
                      );
                    }).toList(),
                  ),
                ),
              SafeArea(
            child: Column(
              children: [
                // Compact top bar
                Container(
                  height: 46,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: theme.surfaceBg,
                    border: Border(bottom: BorderSide(color: theme.borderColor)),
                  ),
                  child: Row(
                    children: [
                      if (railOn)
                        const SizedBox(width: 8)
                      else
                        IconButton(
                          tooltip: 'Back',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: Icon(
                            Icons.arrow_back,
                            size: 20,
                            color: theme.textPrimary,
                          ),
                        ),
                      Text(
                        'Settings',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: theme.textPrimary,
                        ),
                      ),
                      const Spacer(),
                      TextButton.icon(
                        onPressed: () async {
                          final ok = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              backgroundColor: theme.surfaceBg,
                              title: Text(
                                'Reset settings?',
                                style: TextStyle(color: theme.textPrimary),
                              ),
                              content: Text(
                                  'This resets the font, theme, background, cursor, keyboard, haptics and controls to '
                                  'their defaults${hasSavedPhoto ? ' and removes your background photo' : ''}.',
                                style: TextStyle(color: theme.textMuted),
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.of(ctx).pop(false),
                                  child: const Text('Cancel'),
                                ),
                                FilledButton(
                                  onPressed: () => Navigator.of(ctx).pop(true),
                                  child: const Text('Reset'),
                                ),
                              ],
                            ),
                          );
                          if (ok != true) return;
                          await widget.store.resetAppearanceDefaults();
                          if (!context.mounted) return;
                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                            const SnackBar(
                              duration: Duration(seconds: 2),
                              content: Text('Reset settings to defaults'),
                            ),
                          );
                        },
                        icon: Icon(Icons.restart_alt, size: 16, color: theme.textMuted),
                        label: Text(
                          'Reset',
                          style: TextStyle(fontSize: 12, color: theme.textMuted),
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      // Not a lazy list: every section is built, so the rail can jump to any.
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(14, 14, 14, 28),
                        child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // Live Terminal Preview
                          _LivePreviewCard(
                            theme: theme,
                            fontFamily: font.resolveFamily(),
                            fontSize: prefs.fontSize,
                            lineHeight: prefs.lineHeight,
                            backdropId: prefs.backdropId,
                            backgroundDim: prefs.backgroundDim,
                            customBackgroundPath: bgPath,
                            hasCustomImage: hasSavedPhoto,
                            cursorStyle: prefs.cursorStyle,
                          ),
                          const SizedBox(height: 18),

                          // 1. Font Family
                          KeyedSubtree(
                            key: _fontKey,
                            child: _SectionHeader(title: 'FONT FAMILY', theme: theme),
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: RawttyFontPreset.all.map((f) {
                              final selected = f.id == prefs.fontId;
                              return _FontCard(
                                preset: f,
                                selected: selected,
                                theme: theme,
                                onTap: () => widget.store.updatePrefs(
                                  (p) => p.copyWith(fontId: f.id),
                                ),
                              );
                            }).toList(),
                          ),
                          const SizedBox(height: 18),

                          // 2. Font Size & Line Height
                          _SectionHeader(title: 'TYPOGRAPHY', theme: theme),
                          const SizedBox(height: 8),
                          _CardContainer(
                            theme: theme,
                            child: Column(
                              children: [
                                _SliderRow(
                                  label: 'Font Size',
                                  valueText: '${prefs.fontSize.toStringAsFixed(1)} pt',
                                  value: prefs.fontSize.clamp(8.0, 22.0),
                                  min: 8.0,
                                  max: 22.0,
                                  divisions: 28,
                                  theme: theme,
                                  onChanged: (v) => widget.store.updatePrefs(
                                    (p) => p.copyWith(
                                      fontSize: (v * 2).round() / 2.0,
                                    ),
                                  ),
                                ),
                                Divider(height: 12, color: theme.borderColor),
                                _SliderRow(
                                  label: 'Line Height',
                                  valueText: '${prefs.lineHeight.toStringAsFixed(2)}x',
                                  value: prefs.lineHeight.clamp(1.0, 1.45),
                                  min: 1.0,
                                  max: 1.45,
                                  divisions: 9,
                                  theme: theme,
                                  onChanged: (v) => widget.store.updatePrefs(
                                    (p) => p.copyWith(
                                      lineHeight: (v * 20).round() / 20.0,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 18),

                          // 3. Color Themes
                          KeyedSubtree(
                            key: _themeKey,
                            child: _SectionHeader(title: 'COLOR THEME', theme: theme),
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: RawttyThemePreset.all.map((t) {
                              final selected = t.id == prefs.themeId;
                              return _ThemeSwatchCard(
                                preset: t,
                                selected: selected,
                                activeTheme: theme,
                                onTap: () => widget.store.updatePrefs(
                                  (p) => p.copyWith(themeId: t.id),
                                ),
                              );
                            }).toList(),
                          ),
                          const SizedBox(height: 18),

                          // 4. Terminal Background (Gradients + Custom Photo + Dimming)
                          _SectionHeader(title: 'TERMINAL BACKGROUND', theme: theme),
                          const SizedBox(height: 8),
                          _CardContainer(
                            theme: theme,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    ...RawttyBackdropPreset.gradients.map((g) {
                                      final selected = prefs.backdropId == g.id;
                                      final gradCols = g.colorsFor(theme);
                                      return _BackdropChip(
                                        label: g.label,
                                        colors: gradCols.isEmpty
                                            ? [theme.terminalBg, theme.terminalBg]
                                            : gradCols,
                                        selected: selected,
                                        theme: theme,
                                        onTap: () => widget.store.updatePrefs(
                                          (p) => p.copyWith(backdropId: g.id),
                                        ),
                                      );
                                    }),
                                    if (hasSavedPhoto)
                                      _BackdropChip(
                                        label: 'Photo',
                                        colors: [theme.accentColor, theme.surfaceAltBg],
                                        selected: prefs.backdropId == 'image',
                                        theme: theme,
                                        onTap: () => widget.store.updatePrefs(
                                          (p) => p.copyWith(backdropId: 'image'),
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 12),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    FilledButton.tonalIcon(
                                      onPressed: _pickWallpaper,
                                      icon: const Icon(Icons.photo_library_outlined, size: 16),
                                      label: Text(
                                        hasSavedPhoto
                                            ? 'Change Background Photo'
                                            : 'Choose Background Photo',
                                      ),
                                    ),
                                    if (hasSavedPhoto)
                                      OutlinedButton.icon(
                                        onPressed: () => unawaited(
                                          widget.store.clearCustomBackground(),
                                        ),
                                        icon: const Icon(Icons.delete_outline, size: 16),
                                        label: const Text('Remove Photo'),
                                      ),
                                  ],
                                ),
                                if (showDimSlider) ...[
                                  Divider(height: 18, color: theme.borderColor),
                                  _SliderRow(
                                    label: 'Background Dimming',
                                    valueText: '${(prefs.backgroundDim * 100).round()}%',
                                    value: prefs.backgroundDim.clamp(0.35, 0.95),
                                    min: 0.35,
                                    max: 0.95,
                                    divisions: 12,
                                    theme: theme,
                                    onChanged: (v) => widget.store.updatePrefs(
                                      (p) => p.copyWith(backgroundDim: v),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 18),

                          // 5. Live Notifications (Dynamic Island & Android Capsule)
                          KeyedSubtree(
                            key: _alertsKey,
                            child: _SectionHeader(
                              title: 'LIVE NOTIFICATIONS',
                              theme: theme,
                            ),
                          ),
                          const SizedBox(height: 8),
                          _CardContainer(
                            theme: theme,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _SwitchRow(
                                  title: 'Live Activity (Island / Capsule)',
                                  subtitle:
                                      'Show live agent status in Dynamic Island & Android status chip',
                                  value: prefs.liveActivityEnabled,
                                  theme: theme,
                                  onChanged: (v) => widget.store.updatePrefs(
                                    (p) => p.copyWith(liveActivityEnabled: v),
                                  ),
                                ),
                                if (prefs.liveActivityEnabled) ...[
                                  Divider(height: 16, color: theme.borderColor),
                                  Text(
                                    'When to Show',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: theme.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: const [
                                      ('needs_input', 'Needs Input'),
                                      ('alerts', 'Input & Done'),
                                      ('all', 'All Active'),
                                      ('pinned', 'Pinned Only'),
                                    ].map((opt) {
                                      final selected =
                                          prefs.liveActivityScope == opt.$1;
                                      return _ChoicePill(
                                        label: opt.$2,
                                        selected: selected,
                                        theme: theme,
                                        onTap: () => widget.store.updatePrefs(
                                          (p) => p.copyWith(
                                            liveActivityScope: opt.$1,
                                          ),
                                        ),
                                      );
                                    }).toList(),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    switch (prefs.liveActivityScope) {
                                      'needs_input' =>
                                        'Only appears when an agent is blocked waiting for you or errored.',
                                      'alerts' =>
                                        'Appears when an agent needs input, errors, or finishes a turn.',
                                      'pinned' =>
                                        'Only tracks sessions you explicitly pinned.',
                                      _ =>
                                        'Stays live while any agent is running, waiting, unread, or pinned.',
                                    },
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: theme.textMuted,
                                    ),
                                  ),
                                  Divider(height: 16, color: theme.borderColor),
                                  _SwitchRow(
                                    title: 'Show Session Details on Lock Screen',
                                    subtitle:
                                        'Off hides host/session names and shows status counts only',
                                    value: prefs.liveActivityShowDetails,
                                    theme: theme,
                                    onChanged: (v) => widget.store.updatePrefs(
                                      (p) => p.copyWith(
                                        liveActivityShowDetails: v,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 18),

                          // 6. Cursor & Controls
                          KeyedSubtree(
                            key: _controlsKey,
                            child: _SectionHeader(title: 'TERMINAL & CONTROLS', theme: theme),
                          ),
                          const SizedBox(height: 8),
                          _CardContainer(
                            theme: theme,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Cursor Style',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: theme.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: const [
                                    ('auto', 'Auto (TUI)'),
                                    ('block', 'Block'),
                                    ('bar', 'Bar'),
                                    ('underline', 'Underline'),
                                  ].map((opt) {
                                    final selected = prefs.cursorStyle == opt.$1;
                                    return _ChoicePill(
                                      label: opt.$2,
                                      selected: selected,
                                      theme: theme,
                                      onTap: () => widget.store.updatePrefs(
                                        (p) => p.copyWith(cursorStyle: opt.$1),
                                      ),
                                    );
                                  }).toList(),
                                ),
                                Divider(height: 18, color: theme.borderColor),
                                Text(
                                  'Default View for Agent Sessions',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: theme.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: const [
                                    ('remember', 'Remember Last'),
                                    ('vt', 'Always Raw VT'),
                                    ('chat', 'Always Chat'),
                                  ].map((opt) {
                                    final selected = prefs.agentDefaultView == opt.$1;
                                    return _ChoicePill(
                                      label: opt.$2,
                                      selected: selected,
                                      theme: theme,
                                      onTap: () => widget.store.updatePrefs(
                                        (p) => p.copyWith(agentDefaultView: opt.$1),
                                      ),
                                    );
                                  }).toList(),
                                ),
                                Divider(height: 18, color: theme.borderColor),
                                Text(
                                  'Keyboard Autocorrect',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: theme.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: const [
                                    ('off', 'Off'),
                                    ('chat', 'Chat Only'),
                                    ('all', 'Chat & VT'),
                                  ].map((opt) {
                                    final selected =
                                        prefs.keyboardAutocorrect == opt.$1;
                                    return _ChoicePill(
                                      label: opt.$2,
                                      selected: selected,
                                      theme: theme,
                                      onTap: () => widget.store.updatePrefs(
                                        (p) => p.copyWith(
                                          keyboardAutocorrect: opt.$1,
                                        ),
                                      ),
                                    );
                                  }).toList(),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  switch (prefs.keyboardAutocorrect) {
                                    'off' =>
                                      'Raw keystrokes everywhere (no autocorrect or predictive bar).',
                                    'all' =>
                                      'Autocorrect & suggestions active in both Chat View and Raw VT.',
                                    _ =>
                                      'Autocorrect & suggestions in Chat View; raw keys in Raw VT.',
                                  },
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: theme.textMuted,
                                  ),
                                ),
                                Divider(height: 18, color: theme.borderColor),
                                _SwitchRow(
                                  title: 'Bottom Terminal Keybar',
                                  subtitle: 'Esc, Tab, Ctrl, arrows, Paste and other keys',
                                  value: prefs.showKeybar,
                                  theme: theme,
                                  onChanged: (v) => widget.store.updatePrefs(
                                    (p) => p.copyWith(showKeybar: v),
                                  ),
                                ),
                                if (prefs.showKeybar)
                                  Align(
                                    alignment: Alignment.centerLeft,
                                    child: _ChoicePill(
                                      label: 'Choose keys',
                                      selected: false,
                                      theme: theme,
                                      onTap: () => Navigator.of(context).push(
                                        MaterialPageRoute<void>(
                                          builder: (_) =>
                                              KeybarEditorScreen(store: widget.store),
                                        ),
                                      ),
                                    ),
                                  ),
                                Divider(height: 12, color: theme.borderColor),
                                _SwitchRow(
                                  title: 'iPhone Duo Quick Rail',
                                  subtitle: 'Thumb controls in unused status-bar strip',
                                  value: prefs.showDuoRail,
                                  theme: theme,
                                  onChanged: (v) => widget.store.updatePrefs(
                                    (p) => p.copyWith(showDuoRail: v),
                                  ),
                                ),
                                Divider(height: 12, color: theme.borderColor),
                                _SwitchRow(
                                  title: 'Haptic Feedback',
                                  subtitle: 'Tactile buzz on Hold ^C and quick controls',
                                  value: prefs.hapticsEnabled,
                                  theme: theme,
                                  onChanged: (v) => widget.store.updatePrefs(
                                    (p) => p.copyWith(hapticsEnabled: v),
                                  ),
                                ),
                                Divider(height: 12, color: theme.borderColor),
                                _SwitchRow(
                                  title: 'Keep Screen On',
                                  subtitle: 'No dimming or locking while rawtty is open',
                                  value: prefs.keepScreenOn,
                                  theme: theme,
                                  onChanged: (v) => widget.store.updatePrefs(
                                    (p) => p.copyWith(keepScreenOn: v),
                                  ),
                                ),
                                Divider(height: 12, color: theme.borderColor),
                                _SwitchRow(
                                  title: 'Watch Without Resizing',
                                  subtitle:
                                      'Open sessions at the size another device gave them; typing takes over',
                                  value: prefs.watchFirst,
                                  theme: theme,
                                  onChanged: (v) => widget.store.updatePrefs(
                                    (p) => p.copyWith(watchFirst: v),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (widget.onOpenPushDrawer != null) ...[
                            const SizedBox(height: 18),
                            _CardContainer(
                              theme: theme,
                              // Own Material: the card paints a background, which would hide the ink.
                              child: Material(
                                type: MaterialType.transparency,
                                child: ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                leading: Icon(
                                  Icons.notifications_outlined,
                                  color: theme.accentColor,
                                ),
                                title: Text(
                                  'Push Notifications & Device Identity',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: theme.textPrimary,
                                  ),
                                ),
                                subtitle: Text(
                                  'View E2E device key, APNs/FCM token, and push status',
                                  style: TextStyle(fontSize: 11, color: theme.textMuted),
                                ),
                                trailing: Icon(
                                  Icons.chevron_right,
                                  color: theme.textMuted,
                                ),
                                onTap: () {
                                  Navigator.of(context).pop();
                                  widget.onOpenPushDrawer?.call();
                                },
                              ),
                              ),
                            ),
                          ],
                        ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _LivePreviewCard extends StatelessWidget {
  const _LivePreviewCard({
    required this.theme,
    required this.fontFamily,
    required this.fontSize,
    required this.lineHeight,
    required this.backdropId,
    required this.backgroundDim,
    required this.customBackgroundPath,
    required this.hasCustomImage,
    required this.cursorStyle,
  });

  final RawttyThemePreset theme;
  final String fontFamily;
  final double fontSize;
  final double lineHeight;
  final String backdropId;
  final double backgroundDim;
  final String? customBackgroundPath;
  final bool hasCustomImage;
  final String cursorStyle;

  @override
  Widget build(BuildContext context) {
    final baseStyle = TextStyle(
      fontFamily: fontFamily,
      fontSize: fontSize,
      height: lineHeight,
      color: theme.terminalFg,
    );
    final cursorWidget = switch (cursorStyle) {
      'bar' => Container(
          width: 2,
          height: fontSize * lineHeight,
          color: theme.cursorColor,
        ),
      'underline' => Container(
          width: fontSize * 0.62,
          height: 2,
          margin: EdgeInsets.only(top: fontSize * lineHeight - 2),
          color: theme.cursorColor,
        ),
      _ => Container(
          width: fontSize * 0.62,
          height: fontSize * lineHeight,
          color: theme.cursorColor.withValues(alpha: 0.55),
        ),
    };

    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: theme.borderColor),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 24,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              color: theme.surfaceBg,
              child: Row(
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: theme.secondaryAccent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'PREVIEW · ${theme.label}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: fontFamily,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: theme.textMuted,
                      ),
                    ),
                  ),
                  Text(
                    '${fontSize.toStringAsFixed(1)}pt · ${lineHeight.toStringAsFixed(2)}x',
                    style: TextStyle(
                      fontFamily: fontFamily,
                      fontSize: 10,
                      color: theme.accentColor,
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(
              height: 118,
              child: TerminalBackdropLayer(
                theme: theme,
                backdropId: backdropId,
                backgroundDim: backgroundDim,
                customImagePath: customBackgroundPath,
                hasCustomImage: hasCustomImage,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: ClipRect(
                    // Cut off, not shrunk, where a large font does not fit.
                    child: OverflowBox(
                      maxWidth: double.infinity,
                      maxHeight: double.infinity,
                      alignment: Alignment.centerLeft,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          RichText(
                            maxLines: 1,
                            overflow: TextOverflow.clip,
                            text: TextSpan(
                              style: baseStyle,
                              children: [
                                TextSpan(
                                  text: 'dex ',
                                  style: TextStyle(
                                    color: theme.secondaryAccent,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                TextSpan(
                                  text: '~/rawtty ',
                                  style: TextStyle(color: theme.accentColor),
                                ),
                                const TextSpan(text: 'git:(main)'),
                              ],
                            ),
                          ),
                          Text(
                            'fn connect(host: &str) -> Result<()>',
                            maxLines: 1,
                            overflow: TextOverflow.clip,
                            style: baseStyle,
                          ),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '> ',
                                style: baseStyle.copyWith(
                                  color: theme.accentColor,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              Text(
                                '0O1lI != === => ',
                                maxLines: 1,
                                overflow: TextOverflow.clip,
                                style: baseStyle,
                              ),
                              cursorWidget,
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, required this.theme});

  final String title;
  final RawttyThemePreset theme;

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: TextStyle(
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.9,
        color: theme.textMuted,
      ),
    );
  }
}

class _CardContainer extends StatelessWidget {
  const _CardContainer({required this.theme, required this.child});

  final RawttyThemePreset theme;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.surfaceBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.borderColor),
      ),
      child: child,
    );
  }
}

class _FontCard extends StatelessWidget {
  const _FontCard({
    required this.preset,
    required this.selected,
    required this.theme,
    required this.onTap,
  });

  final RawttyFontPreset preset;
  final bool selected;
  final RawttyThemePreset theme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final family = preset.resolveFamily();
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 158,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: selected ? theme.surfaceAltBg : theme.surfaceBg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? theme.accentColor : theme.borderColor,
            width: selected ? 1.5 : 1.0,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              preset.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: family,
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: 3),
            Text(
              'Aa 0O 1lI =>',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: family,
                fontSize: 11,
                color: theme.accentColor,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              preset.subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10, color: theme.textMuted),
            ),
          ],
        ),
      ),
    );
  }
}

class _ThemeSwatchCard extends StatelessWidget {
  const _ThemeSwatchCard({
    required this.preset,
    required this.selected,
    required this.activeTheme,
    required this.onTap,
  });

  final RawttyThemePreset preset;
  final bool selected;
  final RawttyThemePreset activeTheme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 106,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: preset.terminalBg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? activeTheme.accentColor : activeTheme.borderColor,
            width: selected ? 2.0 : 1.0,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                for (final c in preset.swatchColors)
                  Container(
                    width: 11,
                    height: 11,
                    margin: const EdgeInsets.only(right: 4),
                    decoration: BoxDecoration(
                      color: c,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: preset.isLight
                            ? Colors.black26
                            : Colors.white24,
                        width: 0.7,
                      ),
                    ),
                  ),
                const Spacer(),
                if (selected)
                  Icon(Icons.check_circle, size: 13, color: preset.accentColor),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              preset.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: preset.terminalFg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BackdropChip extends StatelessWidget {
  const _BackdropChip({
    required this.label,
    required this.colors,
    required this.selected,
    required this.theme,
    required this.onTap,
  });

  final String label;
  final List<Color> colors;
  final bool selected;
  final RawttyThemePreset theme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? theme.surfaceAltBg : theme.scaffoldBg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected ? theme.accentColor : theme.borderColor,
            width: selected ? 1.5 : 1.0,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: colors,
                ),
                border: Border.all(color: theme.borderColor),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: theme.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChoicePill extends StatelessWidget {
  const _ChoicePill({
    required this.label,
    required this.selected,
    required this.theme,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final RawttyThemePreset theme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? theme.accentColor.withValues(alpha: 0.22)
              : theme.scaffoldBg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected ? theme.accentColor : theme.borderColor,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: selected ? theme.accentColor : theme.textMuted,
          ),
        ),
      ),
    );
  }
}

class _SliderRow extends StatelessWidget {
  const _SliderRow({
    required this.label,
    required this.valueText,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.theme,
    required this.onChanged,
  });

  final String label;
  final String valueText;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final RawttyThemePreset theme;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Row(
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: theme.textPrimary,
              ),
            ),
            const Spacer(),
            Text(
              valueText,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: theme.accentColor,
              ),
            ),
          ],
        ),
        Slider(
          value: value,
          min: min,
          max: max,
          divisions: divisions,
          onChanged: onChanged,
        ),
      ],
    );
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.theme,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final RawttyThemePreset theme;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: theme.textPrimary,
                ),
              ),
              Text(
                subtitle,
                style: TextStyle(fontSize: 11, color: theme.textMuted),
              ),
            ],
          ),
        ),
        Switch(value: value, onChanged: onChanged),
      ],
    );
  }
}
