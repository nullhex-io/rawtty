import 'dart:math' as math;
import 'dart:ui';

import 'package:material_ui/material_ui.dart';

enum DuoRailAxis { verticalRight, verticalLeft, horizontalTop }

/// Responsive geometry computed from root `MediaQuery.viewPadding` and `viewInsets`
/// BEFORE any `SafeArea` consumes them.
///
/// Guarantees:
/// - Asymmetric iPhone Duo Dynamic Island/status strip is respected once at root in EVERY
///   posture (folded cover, unfolded horizontal `2853x2007`, and unfolded vertical `2007x2853`).
/// - Hysteresis split-pane threshold (`>= 640pt` open, `< 600pt` compact) keeps unfolded
///   vertical Duo (`669pt`) in wide-split even when opened directly into vertical posture,
///   while folded cover screens (`~390-440pt`) stay compact.
/// - Unfolded resizable sidebar snaps clear of physical hinge `displayFeatures`.
/// - iPhone Duo Quick Rail populates the otherwise-empty system status strip cleanly:
///   - Folded cover & unfolded horizontal: vertical rail strictly below Wi-Fi/battery (`top >= 232pt` folded, `179pt` unfolded)
///     and above `viewInsets.bottom`.
///   - Unfolded vertical: horizontal rail strictly in the empty top-left strip (`x = 10..width-224pt`)
///     beside the top-right clock/Wi-Fi/Dynamic Island cluster.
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
    required this.duoRailAxis,
    required this.sideKeyStrip,
    required this.sideKeySpare,
  });

  final Size windowSize;
  final EdgeInsets viewPadding;
  final EdgeInsets viewInsets;
  final double usableWidth;
  final bool isWideSplit;
  final double? hingeLeft;
  final double? hingeRight;

  /// Non-null on iPhone Duo postures where the OS reserves a wide status/Island strip
  /// (vertical right/left strip `>= 60pt`, or unfolded vertical top strip `>= 68pt`).
  final Rect? duoRailRect;
  final DuoRailAxis? duoRailAxis;

  /// The column (about 38dp on a Honor Magic V) that a side camera cutout reserves on a tall
  /// landscape window and that the app otherwise leaves empty, in global logical coordinates,
  /// clear of the status bar, the keyboard and the camera hole. The Raw VT keybar moves into it.
  /// Null when the window has no such column or it is too short for three keys.
  final Rect? sideKeyStrip;

  /// The shorter run of that column above the camera hole, when [sideKeyStrip] is the run
  /// below it and this one too has room for three keys. Null otherwise.
  final Rect? sideKeySpare;

  bool get hasDuoRail => duoRailRect != null && duoRailMaxSlots > 0;

  bool get isHorizontalDuoRail => duoRailAxis == DuoRailAxis.horizontalTop;

  int get duoRailMaxSlots {
    final rect = duoRailRect;
    if (rect == null) return 0;
    if (duoRailAxis == DuoRailAxis.horizontalTop) {
      final w = rect.width;
      if (w >= 368.0) return 5;
      if (w >= 294.0) return 4;
      if (w >= 220.0) return 3;
      if (w >= 146.0) return 2;
      if (w >= 72.0) return 1;
      return 0;
    }
    // A button is 44pt with a 6pt gap and shrinks to 28pt before one is dropped. With the
    // keyboard open there are four at most, so Last, which needs five, is left out.
    return (rect.height / duoRailMinPitch).floor().clamp(0, viewInsets.bottom > 0 ? 4 : 5);
  }

  /// Least height of one vertical rail button plus its gap.
  static const double duoRailMinPitch = 34.0;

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

    // Hysteresis around 620pt keeps unfolded vertical Duo (669pt) in wide split in either
    // entry posture while folded cover screens (~390-440pt) remain compact drawer mode.
    final isWideSplit = wasWideSplit
        ? usableWidth >= 600.0
        : usableWidth >= 640.0;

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

    Rect? duoRailRect;
    DuoRailAxis? duoRailAxis;
    // Measured on the device: the clock, Focus and battery cluster ends at 157pt on the folded
    // cover and at 104pt unfolded, and the system draws a dark backdrop 10pt past it. A Live
    // Activity or timer in the Dynamic Island pushes the cluster 65pt further down (measured
    // folded; a recording pill, 25pt). The app is not told, so that room is always kept.
    final statusClusterClearance = isWideSplit ? 179.0 : 232.0;
    // Above the keyboard every point goes to the buttons, which end in a 6pt gap already.
    final railBottomGap = viewInsets.bottom > 0 ? 2.0 : 8.0;
    const topRightClusterClearance = 224.0;

    if (viewPadding.right >= 60.0 &&
        viewPadding.left <= 4.0 &&
        viewPadding.top <= 4.0 &&
        windowSize.height >= 500.0) {
      // Folded Duo cover (`1398x2034`) AND unfolded horizontal Duo (`2853x2007`):
      // strictly asymmetric right-edge status/Island strip (`left <= 4pt`, tall viewport >= 500pt);
      // excludes symmetric landscape phones (e.g. iPhone Pro `852x393pt` with left == right == 59-62pt).
      final bottomInset = math.max(viewInsets.bottom, viewPadding.bottom);
      final top = statusClusterClearance;
      final bottom = windowSize.height - bottomInset - railBottomGap;
      if (bottom > top) {
        duoRailRect = Rect.fromLTRB(
          windowSize.width - viewPadding.right + 4.0,
          top,
          windowSize.width - 4.0,
          bottom,
        );
        duoRailAxis = DuoRailAxis.verticalRight;
      }
    } else if (viewPadding.left >= 60.0 &&
        viewPadding.right <= 4.0 &&
        viewPadding.top <= 4.0 &&
        windowSize.height >= 500.0) {
      // Rotated 180° with strictly asymmetric status/Island column on the left edge.
      final bottomInset = math.max(viewInsets.bottom, viewPadding.bottom);
      final top = statusClusterClearance;
      final bottom = windowSize.height - bottomInset - railBottomGap;
      if (bottom > top) {
        duoRailRect = Rect.fromLTRB(
          4.0,
          top,
          viewPadding.left - 4.0,
          bottom,
        );
        duoRailAxis = DuoRailAxis.verticalLeft;
      }
    } else if (viewPadding.top >= 68.0 &&
        windowSize.width >= 580.0 &&
        viewPadding.right <= 4.0 &&
        viewPadding.left <= 4.0) {
      // Unfolded vertical Duo (`2007x2853`, 669x951pt): clock + Wi-Fi/battery + Dynamic Island
      // sit in top-right ~196pt; populate the empty top-left strip cleanly!
      final right = windowSize.width - topRightClusterClearance;
      if (right > 90.0) {
        duoRailRect = Rect.fromLTRB(
          10.0,
          12.0,
          right,
          viewPadding.top - 10.0,
        );
        duoRailAxis = DuoRailAxis.horizontalTop;
      }
    }

    // Anchored on the reported cutout itself, so a side navigation bar never qualifies and
    // neither does an iPhone Duo strip (iOS reports no cutout); those carry the Quick Rail.
    Rect? sideKeyStrip;
    Rect? sideKeySpare;
    if (duoRailRect == null &&
        isWideSplit &&
        windowSize.width > windowSize.height &&
        windowSize.height >= 500.0) {
      for (final df in displayFeatures) {
        // A hole inside the status bar does not make a side column.
        if (df.type != DisplayFeatureType.cutout ||
            df.bounds.bottom <= viewPadding.top) {
          continue;
        }
        final onLeft = viewPadding.left >= 30.0 &&
            df.bounds.right <= viewPadding.left + 0.5;
        final onRight = viewPadding.right >= 30.0 &&
            df.bounds.left >= windowSize.width - viewPadding.right - 0.5;
        if (!onLeft && !onRight) continue;
        var top = viewPadding.top + 4.0;
        var bottom = windowSize.height -
            math.max(viewInsets.bottom, viewPadding.bottom) -
            4.0;
        // Keep whichever side of the camera hole leaves the taller run of keys.
        final spareTop = top;
        double? spareBottom;
        if (df.bounds.top - top >= bottom - df.bounds.bottom) {
          bottom = math.min(bottom, df.bounds.top - 4.0);
        } else {
          spareBottom = df.bounds.top - 4.0;
          top = math.max(top, df.bounds.bottom + 4.0);
        }
        Rect column(double top, double bottom) => onLeft
            ? Rect.fromLTRB(0.0, top, viewPadding.left, bottom)
            : Rect.fromLTRB(
                windowSize.width - viewPadding.right,
                top,
                windowSize.width,
                bottom,
              );
        // Each key is 38dp tall; with room for fewer than three the row above the
        // keyboard serves better.
        if (bottom - top >= 114.0) {
          sideKeyStrip = column(top, bottom);
          if (spareBottom != null && spareBottom - spareTop >= 114.0) {
            sideKeySpare = column(spareTop, spareBottom);
          }
        }
        break;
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
      duoRailAxis: duoRailAxis,
      sideKeyStrip: sideKeyStrip,
      sideKeySpare: sideKeySpare,
    );
  }

  static LayoutTraits fromContext(
    BuildContext context, {
    required bool wasWideSplit,
  }) {
    final mq = MediaQuery.of(context);
    return compute(
      windowSize: mq.size,
      viewPadding: mq.viewPadding,
      viewInsets: mq.viewInsets,
      displayFeatures: mq.displayFeatures,
      wasWideSplit: wasWideSplit,
    );
  }
}
