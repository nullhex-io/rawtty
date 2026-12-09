import 'dart:async';

import 'package:flutter/services.dart';

import '../core/rust_bridge.dart';
import '../state/host_controller.dart';

/// Immutable snapshot rendered in iOS Dynamic Island / Lock Screen Live Activity
/// and Android 16/17 Promoted Ongoing Live Updates (Magic Capsule / status chip).
class LiveActivitySummary {
  const LiveActivitySummary({
    required this.active,
    required this.hostId,
    required this.hostName,
    required this.workingCount,
    required this.blockedCount,
    required this.unreadCount,
    required this.headlineTitle,
    required this.headlineStatus,
    required this.headlineDetail,
    required this.targetTerminalId,
    required this.shortChipText,
    this.showDetails = true,
  });

  final bool active;
  final String hostId;
  final String hostName;
  final int workingCount;
  final int blockedCount;
  final int unreadCount;
  final String headlineTitle;
  final String headlineStatus;
  final String headlineDetail;
  final String targetTerminalId;

  /// Ultra-compact <= 7-character label for iOS Dynamic Island trailing pill
  /// and Android 16 `setShortCriticalText(...)` status-bar chip.
  final String shortChipText;
  final bool showDetails;

  static const LiveActivitySummary inactive = LiveActivitySummary(
    active: false,
    hostId: '',
    hostName: '',
    workingCount: 0,
    blockedCount: 0,
    unreadCount: 0,
    headlineTitle: '',
    headlineStatus: 'idle',
    headlineDetail: '',
    targetTerminalId: '',
    shortChipText: '',
  );

  /// Computes a deterministic Live Activity state from live host terminals.
  /// Respects user-selected [scope] (`all`, `alerts`, `pinned`) and [showDetails] privacy toggle.
  static LiveActivitySummary fromHost({
    required bool enabled,
    required String connectionState,
    required String? hostId,
    required String hostName,
    required List<HostTerminalInfo> terminals,
    required Set<String> pinnedIds,
    String? selectedTerminalId,
    String scope = 'all',
    bool showDetails = true,
  }) {
    if (!enabled ||
        hostId == null ||
        hostId.isEmpty ||
        connectionState != 'connected') {
      return inactive;
    }

    final live = terminals.where(SessionClassifier.isLive).toList();
    if (live.isEmpty) return inactive;

    final pool = scope == 'pinned'
        ? live.where((t) => pinnedIds.contains(t.address)).toList()
        : live;
    if (pool.isEmpty) return inactive;

    final blocked = <HostTerminalInfo>[];
    final working = <HostTerminalInfo>[];
    final unread = <HostTerminalInfo>[];
    final pinned = <HostTerminalInfo>[];

    for (final t in pool) {
      if (SessionClassifier.needsAttention(t)) {
        blocked.add(t);
      } else if (SessionClassifier.isBusy(t)) {
        working.add(t);
      }
      if (SessionClassifier.isUnread(t)) {
        unread.add(t);
      }
      if (pinnedIds.contains(t.address)) {
        pinned.add(t);
      }
    }

    if (scope == 'alerts') {
      if (blocked.isEmpty && unread.isEmpty) return inactive;
    } else if (scope == 'pinned') {
      if (pinned.isEmpty) return inactive;
    } else {
      if (blocked.isEmpty && working.isEmpty && unread.isEmpty && pinned.isEmpty) {
        return inactive;
      }
    }

    int byRecencyDesc(HostTerminalInfo a, HostTerminalInfo b) {
      final ra = a.statusMs ?? a.createdMs;
      final rb = b.statusMs ?? b.createdMs;
      final c = rb.compareTo(ra);
      return c != 0 ? c : a.address.compareTo(b.address);
    }

    blocked.sort(byRecencyDesc);
    working.sort(byRecencyDesc);
    unread.sort(byRecencyDesc);
    pinned.sort(byRecencyDesc);

    final HostTerminalInfo headline;
    final String status;
    if (blocked.isNotEmpty) {
      headline = blocked.first;
      status = headline.statusState == 'error' ? 'error' : 'blocked';
    } else if (scope != 'alerts' && working.isNotEmpty) {
      headline = working.first;
      status = 'working';
    } else if (unread.isNotEmpty) {
      headline = unread.first;
      status = 'done';
    } else {
      // Fall back to currently selected pinned session if present, else top pinned.
      headline = pinned.firstWhere(
        (t) => t.address == selectedTerminalId,
        orElse: () => pinned.first,
      );
      status = (headline.statusState != null && headline.statusState!.isNotEmpty)
          ? headline.statusState!
          : 'idle';
    }

    final displayHost = showDetails
        ? _clip(hostName.isNotEmpty ? hostName : 'rawtty', 24)
        : 'rawtty';
    final title = showDetails
        ? _clip(SessionClassifier.displayTitle(headline), 42)
        : 'Active Agents';
    final rawDetail = showDetails
        ? ((headline.statusMsg ?? '').trim().isNotEmpty
            ? headline.statusMsg!.trim()
            : (headline.statusTitle ?? '').trim().isNotEmpty
                ? headline.statusTitle!.trim()
                : _defaultDetailFor(status, working.length, blocked.length, unread.length))
        : _defaultDetailFor(status, working.length, blocked.length, unread.length);
    final detail = _clip(rawDetail, 110);

    final effectiveWorking = scope == 'alerts' ? 0 : working.length;
    final String chip;
    if (blocked.isNotEmpty && effectiveWorking > 0) {
      chip = '${blocked.length}! $effectiveWorking▶';
    } else if (blocked.isNotEmpty) {
      chip = '${blocked.length}!';
    } else if (effectiveWorking > 0) {
      chip = '$effectiveWorking▶';
    } else if (unread.isNotEmpty) {
      chip = '${unread.length}✓';
    } else {
      chip = 'PIN';
    }

    return LiveActivitySummary(
      active: true,
      hostId: hostId,
      hostName: displayHost,
      workingCount: effectiveWorking,
      blockedCount: blocked.length,
      unreadCount: unread.length,
      headlineTitle: title,
      headlineStatus: status,
      headlineDetail: detail,
      targetTerminalId: headline.address,
      shortChipText: _clip(chip, 7),
      showDetails: showDetails,
    );
  }

  static String _defaultDetailFor(
    String status,
    int workingCount,
    int blockedCount,
    int unreadCount,
  ) {
    switch (status) {
      case 'blocked':
        return 'Waiting for your confirmation';
      case 'error':
        return 'Agent reported an error';
      case 'working':
        return workingCount > 1
            ? '$workingCount agents running'
            : 'Agent is working';
      case 'done':
        return unreadCount > 1
            ? '$unreadCount finished turns ready'
            : 'Turn finished';
      default:
        return blockedCount > 0 ? 'Needs attention' : 'Pinned session live';
    }
  }

  static String _clip(String text, int maxChars) {
    final clean = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.length <= maxChars) return clean;
    if (maxChars <= 1) return clean.substring(0, maxChars);
    return '${clean.substring(0, maxChars - 1)}…';
  }

  Map<String, dynamic> toChannelMap() => {
    'active': active,
    'host_id': hostId,
    'host_name': hostName,
    'working_count': workingCount,
    'blocked_count': blockedCount,
    'unread_count': unreadCount,
    'headline_title': headlineTitle,
    'headline_status': headlineStatus,
    'headline_detail': headlineDetail,
    'target_terminal_id': targetTerminalId,
    'short_chip_text': shortChipText,
    'show_details': showDetails,
  };

  /// Stable equality signature used to deduplicate native channel calls.
  String get dedupeKey =>
      '$active|$hostId|$hostName|$workingCount|$blockedCount|$unreadCount|$headlineTitle|$headlineStatus|$headlineDetail|$targetTerminalId|$shortChipText|$showDetails';
}

/// Bridges [LiveActivitySummary] updates to native iOS ActivityKit Dynamic Island
/// and Android 16/17 Promoted Live Updates over the existing `io.nullhex.rawtty/push` channel.
class LiveActivityService {
  LiveActivityService({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('io.nullhex.rawtty/push');

  final MethodChannel _channel;
  String? _lastKey;
  bool _wasActive = false;
  bool _wasDisabled = false;

  Future<void> sync(LiveActivitySummary summary) async {
    final key = summary.dedupeKey;
    final reEnabling = _wasDisabled;
    final isFirstSync = _lastKey == null;
    if (key == _lastKey && !reEnabling) return;
    if (!summary.active && !_wasActive && !reEnabling && !isFirstSync) {
      _lastKey = key;
      return;
    }
    try {
      if (summary.active) {
        final ok = await _channel.invokeMethod<bool>(
          'updateLiveActivity',
          summary.toChannelMap(),
        );
        // Only cache the dedupe key when native accepted the update (e.g. ActivityKit
        // rejects Activity.request while backgrounded, so returning to foreground retries).
        if (ok == true) {
          _lastKey = key;
          _wasActive = true;
          _wasDisabled = false;
        }
      } else {
        await _channel.invokeMethod<void>(
          'endLiveActivity',
          {'disabled': false},
        );
        _lastKey = key;
        _wasActive = false;
        _wasDisabled = false;
      }
    } on MissingPluginException {
      // Expected in unit tests and non-mobile desktop targets.
    } catch (_) {
      // Best-effort: live activity disabled in OS settings or unsupported OS version.
    }
  }

  Future<void> end({bool disabled = false}) async {
    if (!disabled && !_wasActive && _lastKey == null) return;
    if (disabled && _wasDisabled && !_wasActive) return;
    _wasActive = false;
    _wasDisabled = disabled;
    _lastKey = LiveActivitySummary.inactive.dedupeKey;
    try {
      await _channel.invokeMethod<void>(
        'endLiveActivity',
        {'disabled': disabled},
      );
    } on MissingPluginException {
      // Expected in tests.
    } catch (_) {}
  }
}
