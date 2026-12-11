import 'package:material_ui/material_ui.dart';

import '../theme/rawtty_theme.dart';
import 'layout_traits.dart';

/// Lays rail buttons out in the iPhone Duo's status strip: a row beside the clock on the
/// unfolded vertical posture, otherwise a bottom-anchored column. Never takes focus, so an
/// open keyboard stays open.
class DuoRailLayout extends StatelessWidget {
  const DuoRailLayout({super.key, required this.axis, required this.children});

  final DuoRailAxis axis;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final isHorizontal = axis == DuoRailAxis.horizontalTop;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      child: Material(
        color: Colors.transparent,
        child: isHorizontal
            ? Align(
                alignment: Alignment.centerLeft,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (int i = 0; i < children.length; i++) ...[
                      if (i > 0) const SizedBox(width: 6),
                      children[i],
                    ],
                  ],
                ),
              )
            // Bottom-anchored; above an open keyboard the buttons share what height there is.
            : LayoutBuilder(
                builder: (context, constraints) => Column(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    for (final w in children) ...[
                      SizedBox(
                        height: (constraints.maxHeight / children.length - 6.0)
                            .clamp(0.0, 44.0),
                        child: w,
                      ),
                      const SizedBox(height: 6),
                    ],
                  ],
                ),
              ),
      ),
    );
  }
}

class DuoRailButton extends StatelessWidget {
  const DuoRailButton({
    super.key,
    required this.theme,
    required this.icon,
    required this.label,
    this.badgeCount = 0,
    this.active = false,
    this.enabled = true,
    this.accentTint,
    this.compactHorizontal = false,
    this.onTap,
  });

  final RawttyThemePreset theme;
  final IconData icon;
  final String label;
  final int badgeCount;
  final bool active;
  final bool enabled;
  final Color? accentTint;
  final bool compactHorizontal;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final tint = accentTint;
    final bg = tint != null
        ? tint.withValues(alpha: 0.16)
        : active
        ? theme.accentColor.withValues(alpha: 0.22)
        : theme.surfaceBg;
    final border = tint != null
        ? tint.withValues(alpha: 0.65)
        : active
        ? theme.accentColor
        : theme.borderColor;
    final iconColor = tint ?? (active ? theme.accentColor : theme.textPrimary);
    final labelColor = tint ?? (active ? theme.accentColor : theme.textMuted);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      child: Opacity(
        opacity: enabled ? 1.0 : 0.42,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? onTap : null,
          child: Container(
            width: compactHorizontal ? 68 : 64,
            // The vertical rail sets the height (44pt, less above an open keyboard).
            height: compactHorizontal ? 46 : null,
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: border),
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                // Scales down when the rail gives the button less than its full height.
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 17, color: iconColor),
                      const SizedBox(height: 1),
                      Text(
                        label,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 8.5,
                          fontWeight: FontWeight.w700,
                          color: labelColor,
                        ),
                      ),
                    ],
                  ),
                ),
                if (badgeCount > 0)
                  Positioned(
                    top: 3,
                    right: 5,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 0.5,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEF4444),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        badgeCount > 99 ? '99+' : '$badgeCount',
                        style: const TextStyle(
                          fontSize: 8.5,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
