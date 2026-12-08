import 'dart:math' as math;
import 'dart:ui';

import 'package:material_ui/material_ui.dart';

/// Responsive geometry computed from root `MediaQuery.viewPadding` and `viewInsets`
/// BEFORE any `SafeArea` consumes them.
///
/// Guarantees:
/// - Asymmetric iPhone Duo right-edge Dynamic Island/status column is respected once at root.
/// - Hysteresis split-pane threshold (`>= 700pt` open, `<= 660pt` compact) avoids flicker.
/// - Unfolded resizable sidebar snaps clear of physical hinge `displayFeatures`.
/// - iPhone Duo Right Quick Rail sits strictly below the right-edge Wi-Fi/battery cluster
///   (`top >= 235pt`) and above `viewInsets.bottom`, collapsing cleanly if height shrinks.
class LayoutTraits {
  const LayoutTraits({
    required this.windowSize,
    required this.viewPadding,
    required this.viewInsets,
    required this.usableWidth,
    required this.isWideSplit,
    required this.hingeLeft,
    required this.hingeRight,
    required this.duoRailRect,
  });

  final Size windowSize;
  final EdgeInsets viewPadding;
  final EdgeInsets viewInsets;
  final double usableWidth;
  final bool isWideSplit;
  final double? hingeLeft;
  final double? hingeRight;

  /// Non-null only on compact/folded devices with a vertical right-edge status column
  /// (iPhone Duo cover screen: `viewPadding.right >= 60pt` and `viewPadding.top <= 4pt`).
  final Rect? duoRailRect;

  bool get hasDuoRail => duoRailRect != null && duoRailRect!.height >= 52.0;

  int get duoRailMaxSlots {
    final h = duoRailRect?.height ?? 0;
    if (h >= 200.0) return 4;
    if (h >= 150.0) return 3;
    if (h >= 100.0) return 2;
    if (h >= 52.0) return 1;
    return 0;
  }

  /// Clamps a persisted or dragged sidebar width so it stays usable and never sits on a hinge.
  double clampSidebarWidth(double desired) {
    final maxAllowed = math.min(400.0, usableWidth * 0.45);
    final upper = math.max(210.0, maxAllowed);
    var clamped = desired.clamp(210.0, upper).toDouble();
    if (hingeLeft != null && hingeRight != null) {
      final hL = hingeLeft! - viewPadding.left;
      final hR = hingeRight! - viewPadding.left;
      const margin = 12.0;
      if (clamped > hL - margin && clamped < hR + margin) {
        clamped = (hL - margin).clamp(210.0, upper).toDouble();
      }
    }
    return clamped;
  }

  static LayoutTraits compute({
    required Size windowSize,
    required EdgeInsets viewPadding,
    required EdgeInsets viewInsets,
    required List<DisplayFeature> displayFeatures,
    required bool wasWideSplit,
  }) {
    final usableWidth = math.max(
      0.0,
      windowSize.width - viewPadding.left - viewPadding.right,
    );

    // Hysteresis around 680pt prevents flicker during small window/inset adjustments.
    final isWideSplit = wasWideSplit
        ? usableWidth >= 660.0
        : usableWidth >= 700.0;

    double? hingeLeft;
    double? hingeRight;
    for (final df in displayFeatures) {
      if (df.type == DisplayFeatureType.hinge ||
          df.type == DisplayFeatureType.fold) {
        // Vertical hinge splitting left/right halves.
        if (df.bounds.height > df.bounds.width && df.bounds.left > 100) {
          hingeLeft = df.bounds.left;
          hingeRight = df.bounds.right;
          break;
        }
      }
    }

    // iPhone Duo cover screen signature: asymmetric vertical right status/Island column
    // (`right >= 60pt`) with zero top inset (`top <= 4pt`) in compact drawer mode.
    Rect? duoRailRect;
    if (!isWideSplit && viewPadding.right >= 60.0 && viewPadding.top <= 4.0) {
      const statusClusterClearance = 236.0;
      final bottomInset = math.max(viewInsets.bottom, viewPadding.bottom);
      final top = statusClusterClearance;
      final bottom = windowSize.height - bottomInset - 8.0;
      if (bottom > top) {
        duoRailRect = Rect.fromLTRB(
          windowSize.width - viewPadding.right + 4.0,
          top,
          windowSize.width - 4.0,
          bottom,
        );
      }
    }

    return LayoutTraits(
      windowSize: windowSize,
      viewPadding: viewPadding,
      viewInsets: viewInsets,
      usableWidth: usableWidth,
      isWideSplit: isWideSplit,
      hingeLeft: hingeLeft,
      hingeRight: hingeRight,
      duoRailRect: duoRailRect,
    );
  }

  static LayoutTraits fromContext(
    BuildContext context, {
    required bool wasWideSplit,
  }) {
    return compute(
      windowSize: MediaQuery.sizeOf(context),
      viewPadding: MediaQuery.viewPaddingOf(context),
      viewInsets: MediaQuery.viewInsetsOf(context),
      displayFeatures: MediaQuery.displayFeaturesOf(context),
      wasWideSplit: wasWideSplit,
    );
  }
}
