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
    this.scope = 'needs_input',
    this.showDetails = true,
    this.blockedIds = const [],
    this.unreadIds = const [],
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
  final String scope;
  final bool showDetails;

  /// The sessions behind the two counts, so that a background push can tell a session
  /// it has counted from a new one.
  final List<String> blockedIds;
  final List<String> unreadIds;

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

  /// Returns an inactive marker carrying the current user prefs so native background
  /// push handlers stay in sync even when no Live Activity is currently displayed.
  static LiveActivitySummary inactiveWithPrefs({
    String scope = 'needs_input',
    bool showDetails = true,
  }) =>
      LiveActivitySummary(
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
        scope: scope,
        showDetails: showDetails,
      );

  /// Computes a deterministic Live Activity state from live host terminals.
  /// Respects user-selected [scope] (`needs_input`, `alerts`, `all`, `pinned`) and [showDetails] privacy toggle.
  static LiveActivitySummary fromHost({
    required bool enabled,
    required String connectionState,
    required String? hostId,
    required String hostName,
    required List<HostTerminalInfo> terminals,
    required Set<String> pinnedIds,
    String? selectedTerminalId,
    String scope = 'needs_input',
    bool showDetails = true,
  }) {
    final none = inactiveWithPrefs(scope: scope, showDetails: showDetails);
    if (!enabled ||
        hostId == null ||
        hostId.isEmpty ||
        connectionState != 'connected') {
      return none;
    }

    final live = terminals.where(SessionClassifier.isLive).toList();
    if (live.isEmpty) return none;

    final pool = scope == 'pinned'
        ? live.where((t) => pinnedIds.contains(t.address)).toList()
        : live;
    if (pool.isEmpty) return none;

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
      // The alerts scope hides running agents, so one would show here as finished.
      if (SessionClassifier.isUnread(t) &&
          !(scope == 'alerts' && SessionClassifier.isBusy(t))) {
        unread.add(t);
      }
      if (pinnedIds.contains(t.address)) {
        pinned.add(t);
      }
    }

    if (scope == 'needs_input') {
      if (blocked.isEmpty) return none;
    } else if (scope == 'alerts') {
      if (blocked.isEmpty && unread.isEmpty) return none;
    } else if (scope == 'pinned') {
      if (pinned.isEmpty) return none;
    } else {
      if (blocked.isEmpty && working.isEmpty && unread.isEmpty && pinned.isEmpty) {
        return none;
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
    } else if (scope != 'alerts' && scope != 'needs_input' && working.isNotEmpty) {
      headline = working.first;
      status = 'working';
    } else if (scope != 'needs_input' && unread.isNotEmpty) {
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

    final effectiveWorking =
        (scope == 'alerts' || scope == 'needs_input') ? 0 : working.length;
    final effectiveUnread = scope == 'needs_input' ? 0 : unread.length;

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
                : _defaultDetailFor(status, effectiveWorking, blocked.length, effectiveUnread))
        : _defaultDetailFor(status, effectiveWorking, blocked.length, effectiveUnread);
    final detail = _clip(rawDetail, 110);

    final String chip;
    if (blocked.isNotEmpty) {
      if (status == 'error' && blocked.length == 1) {
        chip = 'Error';
      } else if (blocked.length > 99) {
        chip = '99+!';
      } else {
        chip = blocked.length > 1 ? '${blocked.length} wait' : 'Action';
      }
    } else if (effectiveWorking > 0) {
      if (effectiveWorking > 99) {
        chip = '99+ run';
      } else {
        chip = effectiveWorking > 1 ? '$effectiveWorking live' : 'Active';
      }
    } else if (effectiveUnread > 0) {
      if (effectiveUnread > 99) {
        chip = '99+ ok';
      } else {
        chip = effectiveUnread > 1 ? '$effectiveUnread done' : 'Done';
      }
    } else {
      chip = 'Pinned';
    }

    return LiveActivitySummary(
      active: true,
      hostId: hostId,
      hostName: displayHost,
      workingCount: effectiveWorking,
      blockedCount: blocked.length,
      unreadCount: effectiveUnread,
      headlineTitle: title,
      headlineStatus: status,
      headlineDetail: detail,
      targetTerminalId: headline.address,
      shortChipText: _clip(chip, 7),
      scope: scope,
      showDetails: showDetails,
      blockedIds: [for (final t in blocked) t.address],
      unreadIds: scope == 'needs_input'
          ? const []
          : [for (final t in unread) t.address],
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
    'scope': scope,
    'show_details': showDetails,
    'blocked_ids': blockedIds,
    'unread_ids': unreadIds,
  };

  /// Stable equality signature used to deduplicate native channel calls.
  String get dedupeKey =>
      '$active|$hostId|$hostName|$workingCount|$blockedCount|$unreadCount|$headlineTitle|$headlineStatus|$headlineDetail|$targetTerminalId|$shortChipText|$scope|$showDetails|$blockedIds|$unreadIds';
}

/// Bridges [LiveActivitySummary] updates to native iOS ActivityKit Dynamic Island
/// and Android 16/17 Promoted Live Updates over the existing `io.nullhex.rawtty/push` channel.
class LiveActivityService {
  LiveActivityService({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('io.nullhex.rawtty/push');

  final MethodChannel _channel;
  String? _lastKey;
  String? _lastSyncedPrefKey;
  bool _wasActive = false;
  bool _wasDisabled = false;
  Future<void>? _tail;

  /// Runs native calls one at a time, so each one is decided from what the previous one
  /// left behind.
  Future<void> _serialised(Future<void> Function() call) {
    final prev = _tail;
    return _tail = prev == null ? call() : prev.then((_) => call());
  }

  Future<void> sync(LiveActivitySummary summary) =>
      _serialised(() => _sync(summary));

  Future<void> end({
    bool disabled = false,
    String? scope,
    bool? showDetails,
  }) =>
      _serialised(
        () => _end(disabled: disabled, scope: scope, showDetails: showDetails),
      );

  Future<void> _sync(LiveActivitySummary summary) async {
    final key = summary.dedupeKey;
    final prefKey = '${summary.scope}|${summary.showDetails}';
    final prefsChanged = _lastSyncedPrefKey != prefKey;
    final reEnabling = _wasDisabled;
    final isFirstSync = _lastKey == null;
    if (key == _lastKey && !reEnabling && !prefsChanged) return;
    if (!summary.active &&
        !_wasActive &&
        !reEnabling &&
        !isFirstSync &&
        !prefsChanged) {
      _lastKey = key;
      return;
    }
    try {
      if (summary.active) {
        // Also when it is not shown, the native side keeps the counts until it is told to end.
        _lastKey = null;
        final ok = await _channel.invokeMethod<bool>(
          'updateLiveActivity',
          summary.toChannelMap(),
        );
        // Only cache the dedupe key when native accepted the update (e.g. ActivityKit
        // rejects Activity.request while backgrounded, so returning to foreground retries).
        if (ok == true) {
          _lastKey = key;
          _lastSyncedPrefKey = prefKey;
          _wasActive = true;
          _wasDisabled = false;
        }
      } else {
        await _channel.invokeMethod<void>(
          'endLiveActivity',
          {
            'disabled': false,
            'scope': summary.scope,
            'show_details': summary.showDetails,
          },
        );
        _lastKey = key;
        _lastSyncedPrefKey = prefKey;
        _wasActive = false;
        _wasDisabled = false;
      }
    } on MissingPluginException {
      // Expected in unit tests and non-mobile desktop targets.
    } catch (_) {
      // Best-effort: live activity disabled in OS settings or unsupported OS version.
    }
  }

  Future<void> _end({
    required bool disabled,
    required String? scope,
    required bool? showDetails,
  }) async {
    final prefKey = (scope != null && showDetails != null)
        ? '$scope|$showDetails'
        : null;
    final prefsChanged = prefKey != null && _lastSyncedPrefKey != prefKey;
    if (!disabled && !_wasActive && _lastKey == null && !prefsChanged) return;
    if (disabled && _wasDisabled && !_wasActive && !prefsChanged) return;
    _wasActive = false;
    _wasDisabled = disabled;
    if (prefKey != null) {
      _lastSyncedPrefKey = prefKey;
    }
    _lastKey = (scope != null && showDetails != null)
        ? LiveActivitySummary.inactiveWithPrefs(
            scope: scope,
            showDetails: showDetails,
          ).dedupeKey
        : LiveActivitySummary.inactive.dedupeKey;
    final args = <String, dynamic>{'disabled': disabled};
    if (scope != null) args['scope'] = scope;
    if (showDetails != null) args['show_details'] = showDetails;
    try {
      await _channel.invokeMethod<void>('endLiveActivity', args);
    } on MissingPluginException {
      // Expected in tests.
    } catch (_) {}
  }
}
