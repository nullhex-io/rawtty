import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/rust_bridge.dart';
import '../push/live_activity_service.dart';
import '../push/push_service.dart';
import '../storage/app_state_store.dart';
import '../terminal/terminal_view_model.dart';

enum PromptDeliveryState { sending, waitingForDraft, delivered, unknown, failed }

/// Where a page from the host is, from the tap to its closing.
enum _HostPageState { none, opening, cancelled, shown }

class ActivityEntry {
  const ActivityEntry({
    required this.id,
    required this.timestamp,
    required this.kind,
    required this.text,
    this.status,
    this.deliveryState,
    this.turn = 0,
  });

  final String id;
  final DateTime timestamp;

  /// One of: "user_prompt", "status", "system".
  final String kind;
  final String text;
  final String? status;
  final PromptDeliveryState? deliveryState;
  final int turn;

  ActivityEntry copyWith({
    PromptDeliveryState? deliveryState,
    String? text,
    String? status,
  }) {
    return ActivityEntry(
      id: id,
      timestamp: timestamp,
      kind: kind,
      text: text ?? this.text,
      status: status ?? this.status,
      deliveryState: deliveryState ?? this.deliveryState,
      turn: turn,
    );
  }
}

class SessionSpaceGroup {
  const SessionSpaceGroup({
    required this.id,
    required this.name,
    required this.terminals,
    required this.attentionCount,
  });

  final String id;
  final String name;
  final List<HostTerminalInfo> terminals;
  final int attentionCount;
}

class HostUsageWindow {
  const HostUsageWindow({
    required this.label,
    required this.usedPercent,
    this.resetAt,
    this.resetLabel,
  });

  final String label;
  final int usedPercent;
  final DateTime? resetAt;
  final String? resetLabel;
}

class HostUsageProvider {
  const HostUsageProvider({
    required this.id,
    required this.name,
    required this.windows,
  });

  final String id;
  final String name;
  final List<HostUsageWindow> windows;

  int get maxUsedPercent {
    var m = 0;
    for (final w in windows) {
      if (w.usedPercent > m) m = w.usedPercent;
    }
    return m;
  }
}

class HostUsageSnapshot {
  const HostUsageSnapshot({
    this.updatedAt,
    required this.providers,
  });

  final DateTime? updatedAt;
  final List<HostUsageProvider> providers;

  int get peakUsedPercent => peakUsedPercentShown(const {}) ?? 0;

  /// Highest used percent among the providers not in [hidden]; null when none of them is shown.
  int? peakUsedPercentShown(Set<String> hidden) {
    int? m;
    for (final p in providers) {
      if (hidden.contains(p.id)) continue;
      final pm = p.maxUsedPercent;
      if (m == null || pm > m) m = pm;
    }
    return m;
  }

  static HostUsageSnapshot? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return null;
      final ms = (decoded['updated_at_ms'] as num?)?.toInt() ?? 0;
      final rawProviders = decoded['providers'];
      if (rawProviders is! List) return null;
      final providers = <HostUsageProvider>[];
      for (final item in rawProviders) {
        if (item is! Map<String, dynamic>) continue;
        final id = (item['id'] as String?)?.trim() ?? '';
        final name = (item['name'] as String?)?.trim() ?? id;
        final rawWins = item['windows'];
        if (id.isEmpty || rawWins is! List) continue;
        final windows = <HostUsageWindow>[];
        for (final w in rawWins) {
          if (w is! Map<String, dynamic>) continue;
          final label = (w['label'] as String?)?.trim() ?? '';
          final pct = (w['used_percent'] as num?)?.round();
          if (label.isEmpty || pct == null) continue;
          final resetStr = w['reset_at'] as String?;
          final resetAt = resetStr != null ? DateTime.tryParse(resetStr) : null;
          final resetLabel = w['reset_label'] as String?;
          windows.add(
            HostUsageWindow(
              label: label,
              usedPercent: pct.clamp(0, 1000),
              resetAt: resetAt,
              resetLabel: resetLabel,
            ),
          );
        }
        if (windows.isNotEmpty) {
          providers.add(HostUsageProvider(id: id, name: name, windows: windows));
        }
      }
      if (providers.isEmpty) return null;
      return HostUsageSnapshot(
        updatedAt: ms > 0 ? DateTime.fromMillisecondsSinceEpoch(ms) : null,
        providers: providers,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Pure helpers for classifying, filtering, sorting, and grouping `herdr-core` sessions.
class SessionClassifier {
  static const _knownAgentBins = {
    'claude',
    'agy',
    'antigravity',
    'codex',
    'opencode',
    'aider',
    'goose',
    'cursor-agent',
  };

  static bool isLive(HostTerminalInfo t) => t.state == 'live';

  /// Active agent classifier: requires a live terminal with an active OSC 7501 status,
  /// a configured agent template, or a known agent foreground binary.
  /// Intentionally excludes `finished` terminals and shells (`bash`/`python3`) whose
  /// historical `reported == true` flag persisted after an earlier agent exited.
  static bool isAgent(HostTerminalInfo t) {
    if (!isLive(t)) return false;
    if (t.statusState != null && t.statusState!.isNotEmpty) return true;
    if (t.template != null && t.template!.isNotEmpty) return true;
    final fg = (t.foregroundName ?? '').toLowerCase();
    return _knownAgentBins.contains(fg);
  }

  static bool needsAttention(HostTerminalInfo t) {
    if (!isLive(t)) return false;
    return t.statusState == 'blocked' || t.statusState == 'error';
  }

  static bool isUnread(HostTerminalInfo t) {
    return isAgent(t) && t.turn > t.seenTurn;
  }

  static bool isBusy(HostTerminalInfo t) {
    return isLive(t) && t.statusState == 'working';
  }

  static String displayTitle(HostTerminalInfo t) {
    if (t.name != null && t.name!.trim().isNotEmpty) return t.name!.trim();
    if (t.title.trim().isNotEmpty) return t.title.trim();
    if (t.whereLabel != null && t.whereLabel!.trim().isNotEmpty) {
      return t.whereLabel!.trim();
    }
    return t.address;
  }

  static List<HostTerminalInfo> filterAndSort(
    List<HostTerminalInfo> all, {
    required SessionFilterMode filter,
    required SessionSortMode sort,
    bool includeFinished = false,
    Set<String> pinnedIds = const {},
  }) {
    final filtered = all.where((t) {
      if (!includeFinished && !isLive(t)) return false;
      switch (filter) {
        case SessionFilterMode.agents:
          return isAgent(t);
        case SessionFilterMode.terminals:
          return isLive(t) && !isAgent(t);
        case SessionFilterMode.all:
          return true;
      }
    }).toList();

    int attentionRank(HostTerminalInfo t) {
      if (t.state != 'live') return 5;
      if (t.statusState == 'blocked' || t.statusState == 'error') return 0;
      if (t.statusState == 'working') return 1;
      if (t.statusState == 'done' && isUnread(t)) return 2;
      if (isUnread(t)) return 2;
      if (t.statusState == 'done' || t.statusState == 'idle') return 3;
      return 4;
    }

    int busyRank(HostTerminalInfo t) {
      if (t.state != 'live') return 4;
      if (t.statusState == 'working') return 0;
      if (t.statusState == 'blocked' || t.statusState == 'error') return 1;
      if (isUnread(t)) return 2;
      return 3;
    }

    BigInt recency(HostTerminalInfo t) => t.statusMs ?? t.createdMs;

    filtered.sort((a, b) {
      if (pinnedIds.isNotEmpty) {
        final pa = pinnedIds.contains(a.address);
        final pb = pinnedIds.contains(b.address);
        if (pa != pb) return pa ? -1 : 1;
      }
      int cmp = 0;
      switch (sort) {
        case SessionSortMode.attention:
          cmp = attentionRank(a).compareTo(attentionRank(b));
          if (cmp == 0) cmp = recency(b).compareTo(recency(a));
        case SessionSortMode.busy:
          cmp = busyRank(a).compareTo(busyRank(b));
          if (cmp == 0) cmp = recency(b).compareTo(recency(a));
        case SessionSortMode.recent:
          cmp = recency(b).compareTo(recency(a));
        case SessionSortMode.name:
          cmp = displayTitle(a).toLowerCase().compareTo(
            displayTitle(b).toLowerCase(),
          );
      }
      return cmp != 0 ? cmp : a.address.compareTo(b.address);
    });
    return filtered;
  }

  static List<SessionSpaceGroup> groupBySpaces(
    List<HostTerminalInfo> sorted,
    List<HostSpaceInfo> spaces, {
    Set<String> pinnedIds = const {},
  }) {
    final pinnedList = <HostTerminalInfo>[];
    final bySpace = <String, List<HostTerminalInfo>>{};
    for (final t in sorted) {
      if (pinnedIds.contains(t.address)) {
        pinnedList.add(t);
        continue;
      }
      final sid = (t.spaceId != null && t.spaceId!.isNotEmpty)
          ? t.spaceId!
          : '__other__';
      bySpace.putIfAbsent(sid, () => []).add(t);
    }

    final groups = <SessionSpaceGroup>[];
    if (pinnedList.isNotEmpty) {
      groups.add(
        SessionSpaceGroup(
          id: '__pinned__',
          name: 'Pinned',
          terminals: pinnedList,
          attentionCount: pinnedList
              .where((t) => needsAttention(t) || isUnread(t))
              .length,
        ),
      );
    }
    final seenIds = <String>{};
    for (final sp in spaces) {
      final list = bySpace[sp.id];
      if (list == null || list.isEmpty) continue;
      seenIds.add(sp.id);
      groups.add(
        SessionSpaceGroup(
          id: sp.id,
          name: sp.name,
          terminals: list,
          attentionCount: list
              .where((t) => needsAttention(t) || isUnread(t))
              .length,
        ),
      );
    }

    for (final entry in bySpace.entries) {
      if (seenIds.contains(entry.key)) continue;
      final list = entry.value;
      final label = entry.key == '__other__'
          ? 'Other'
          : (list.first.whereLabel?.split('/').first.trim() ?? entry.key);
      groups.add(
        SessionSpaceGroup(
          id: entry.key,
          name: label,
          terminals: list,
          attentionCount: list
              .where((t) => needsAttention(t) || isUnread(t))
              .length,
        ),
      );
    }
    return groups;
  }
}

/// A live session whose name, folder or recent text contains a search query.
class SessionSearchHit {
  const SessionSearchHit(this.terminal, this.lines);

  final HostTerminalInfo terminal;

  /// The matching lines of its text, oldest first; empty when only the name matched.
  final List<String> lines;
}

/// Manages the active multiplexed host connection, live terminal/Space table,
/// hoisted active terminal/chat state, composer drafts, and monotonic `herdr.seen`.
class HostController extends ChangeNotifier {
  HostController({
    required this.store,
    required this.pushService,
    LiveActivityService? liveActivityService,
  }) : _liveActivity = liveActivityService ?? LiveActivityService() {
    store.addListener(_onStoreChanged);
  }

  final AppStateStore store;
  final PushService pushService;
  final LiveActivityService _liveActivity;

  final TerminalViewModel terminalViewModel = TerminalViewModel();

  SavedHost? _activeHost;
  StreamSubscription<HostEvent>? _hostSub;

  String _connectionState = 'disconnected';
  String _connectionRoute = '';
  String _connectionDetail = '';
  DateTime? _lastSyncAt;
  String _coreName = '';

  List<HostTerminalInfo> _terminals = const [];
  List<HostSpaceInfo> _spaces = const [];

  String? _selectedTerminalId;
  String? _previousTerminalId;
  BigInt _activeAttachGen = BigInt.zero;

  // The Raw VT grid can show scrollback and the core does not report when. So after any
  // scroll the view counts as not live until input or a fresh attach has snapped it back
  // and a snapshot has arrived since.
  bool _viewScrolled = false;
  bool _awaitingSnapshot = false;

  /// True while the terminal grid shows the live screen, not scrollback. Errs towards false.
  bool get viewIsLive => !_viewScrolled && !_awaitingSnapshot;

  /// True after the user scrolled Raw VT and before input or a re-attach brought it back.
  bool get viewScrolled => _viewScrolled;

  // Sessions whose permission prompt was answered from the prompt bar, with the session's
  // turn at that prompt. Kept here, not in the bar, so leaving and returning to the session
  // cannot offer a second answer. An entry goes when its session stops being blocked or its
  // turn moves, which the host does for every new prompt, also for one queued right behind
  // the answered one. (Status events carry no time, so `statusMs` cannot tell them apart.)
  final Map<String, BigInt> _answeredPrompts = <String, BigInt>{};

  bool permissionAnswered(String terminalId) => _answeredPrompts.containsKey(terminalId);

  void markPermissionAnswered(String terminalId) {
    for (final t in _terminals) {
      if (t.address == terminalId) _answeredPrompts[terminalId] = t.turn;
    }
    notifyListeners();
  }

  void _pruneAnsweredPrompts() {
    _answeredPrompts.removeWhere(
      (id, turn) => !_terminals.any(
        (t) => t.address == id && t.statusState == 'blocked' && t.turn == turn,
      ),
    );
  }

  /// True while the open session is attached watch-only: the host keeps the terminal at the
  /// size another device gave it and takes no typing from this one until [takeOver].
  bool get watching => _watching;
  bool _watching = false;

  /// Ends watching: attaches again as the viewer that types and owns the terminal's size.
  /// A key pressed while watching does this and is itself not typed.
  void takeOver() {
    if (!_watching || _connectionState != 'connected') return;
    _watching = false;
    _activeAttachGen = BigInt.zero;
    _attachInFlightTid = null;
    notifyListeners();
    _reattachSelected();
  }

  void _resetWatching() => _watching = store.prefs.watchFirst;

  /// True when [sendRawBytes] would send, not drop.
  bool get canSendInput =>
      sendRawBytesOverride != null ||
      (_activeHost != null &&
          _selectedTerminalId != null &&
          _connectionState == 'connected' &&
          _activeAttachGen != BigInt.zero &&
          !_watching &&
          _terminalEndedReason == null);
  String? _attachInFlightTid;
  int _cols = 80;
  int _rows = 24;
  bool _isForeground = true;

  // The host sizes a terminal for the viewer that attached last, and a push wakes a hidden app
  // long enough to reconnect. So a hidden app holds no terminal until it is shown again.
  bool _hidden = false;

  String? _terminalEndedReason;
  int? _terminalEndedExitCode;

  final Map<String, String> _composerDrafts = {};
  final Map<String, List<ActivityEntry>> _activities = {};
  final Map<String, String> _readBackfill = {};
  final Map<String, BigInt> _localHighWaterSeen = {};
  String? _pendingSeenTid;
  BigInt? _pendingSeenTurn;
  bool _sendingPrompt = false;
  bool _uploadingImage = false;
  bool _refreshingUsage = false;
  int _usageRefreshGen = 0;
  HostUsageSnapshot? _usageSnapshot;
  Timer? _seenDwellTimer;
  Timer? _draftWaitTimer;

  @visibleForTesting
  Future<String> Function(
    String hostId,
    String terminalId,
    String name,
    Uint8List bytes,
  )? putFileOverride;

  @visibleForTesting
  void Function(List<int> bytes)? sendRawBytesOverride;

  /// Called in place of the bridge with the terminal being attached, or null for a detach.
  @visibleForTesting
  void Function(String? terminalId)? attachOverride;

  @visibleForTesting
  Future<void> Function(List<int> bytes)? hostSendInputOverride;

  @visibleForTesting
  Future<PromptSendOutcome> Function(String terminalId, String text)?
      sendPromptOverride;

  /// Tail of the in-flight input sends. Each bridge call runs on a Rust thread pool, so two
  /// calls issued back to back can execute out of order; chaining keeps keystrokes in order.
  Future<void> _inputSendChain = Future<void>.value();

  SavedHost? get activeHost => _activeHost;
  String get connectionState => _connectionState;
  String get connectionRoute => _connectionRoute;
  String get connectionDetail => _connectionDetail;
  DateTime? get lastSyncAt => _lastSyncAt;
  String get coreName => _coreName.isNotEmpty ? _coreName : (_activeHost?.name ?? '');

  List<HostTerminalInfo> get terminals => _terminals;
  List<HostSpaceInfo> get spaces => _spaces;
  String? get selectedTerminalId => _selectedTerminalId;
  BigInt get activeAttachGen => _activeAttachGen;
  int get cols => _cols;
  int get rows => _rows;
  bool get sendingPrompt => _sendingPrompt;
  bool get uploadingImage => _uploadingImage;
  bool get refreshingUsage => _refreshingUsage;
  HostUsageSnapshot? get usageSnapshot => _usageSnapshot;
  String? get terminalEndedReason => _terminalEndedReason;
  int? get terminalEndedExitCode => _terminalEndedExitCode;

  String? get previousLiveTerminalId {
    final prev = _previousTerminalId;
    if (prev == null || prev == _selectedTerminalId) return null;
    final exists = _terminals.any(
      (t) => t.address == prev && SessionClassifier.isLive(t),
    );
    return exists ? prev : null;
  }

  /// Resolves the next terminal to jump to:
  /// 1) Highest-priority live session needing attention (blocked/error/unread) other than current.
  /// 2) Otherwise, the next live session in the current filtered list (or all live sessions).
  String? resolveNextTargetTerminalId() {
    final live = SessionClassifier.filterAndSort(
      _terminals,
      filter: SessionFilterMode.all,
      sort: SessionSortMode.attention,
    );
    if (live.isEmpty) return null;

    for (final t in live) {
      if (t.address == _selectedTerminalId) continue;
      if (SessionClassifier.needsAttention(t) || SessionClassifier.isUnread(t)) {
        return t.address;
      }
    }

    final pool = visibleTerminals.length > 1 ? visibleTerminals : live;
    if (pool.isEmpty) return null;
    final curIdx = pool.indexWhere((t) => t.address == _selectedTerminalId);
    if (curIdx < 0) {
      return pool.first.address;
    }
    final next = pool[(curIdx + 1) % pool.length].address;
    return next == _selectedTerminalId ? null : next;
  }

  Future<bool> selectNextAttentionOrLiveTerminal() async {
    final target = resolveNextTargetTerminalId();
    if (target == null) return false;
    await selectTerminal(target, autoDefaultView: true);
    return true;
  }

  Future<bool> selectPreviousTerminal() async {
    final prev = previousLiveTerminalId;
    if (prev == null) return false;
    await selectTerminal(prev, autoDefaultView: true);
    return true;
  }

  HostTerminalInfo? get selectedTerminal {
    final tid = _selectedTerminalId;
    if (tid == null) return null;
    for (final t in _terminals) {
      if (t.address == tid) return t;
    }
    return null;
  }

  int get totalAttentionCount => _terminals
      .where((t) => SessionClassifier.needsAttention(t) || (t.state == 'live' && SessionClassifier.isUnread(t)))
      .length;

  int get otherAttentionCount => _terminals
      .where(
        (t) =>
            t.address != _selectedTerminalId &&
            (SessionClassifier.needsAttention(t) ||
                (t.state == 'live' && SessionClassifier.isUnread(t))),
      )
      .length;

  int get blockedCount =>
      _terminals.where((t) => SessionClassifier.needsAttention(t)).length;

  static String pinKey(String hostId, String terminalId) => '$hostId::$terminalId';

  Set<String> get activeHostPinnedIds {
    final hostId = _activeHost?.id;
    if (hostId == null || hostId.isEmpty) return const {};
    final prefix = '$hostId::';
    final out = <String>{};
    for (final key in store.prefs.pinnedTerminals) {
      if (key.startsWith(prefix)) {
        out.add(key.substring(prefix.length));
      }
    }
    return out;
  }

  bool isTerminalPinned(String terminalId) {
    final hostId = _activeHost?.id;
    if (hostId == null || hostId.isEmpty) return false;
    return store.prefs.pinnedTerminals.contains(pinKey(hostId, terminalId));
  }

  void togglePinTerminal(String terminalId) {
    final hostId = _activeHost?.id;
    if (hostId == null || hostId.isEmpty || terminalId.isEmpty) return;
    final key = pinKey(hostId, terminalId);
    final next = Set<String>.from(store.prefs.pinnedTerminals);
    if (!next.remove(key)) {
      next.add(key);
    }
    store.updatePrefs((p) => p.copyWith(pinnedTerminals: next));
  }

  void _pruneDeadPinsForActiveHost() {
    final hostId = _activeHost?.id;
    if (hostId == null || hostId.isEmpty || _terminals.isEmpty) return;
    final prefix = '$hostId::';
    final known = _terminals.map((t) => t.address).toSet();
    final current = store.prefs.pinnedTerminals;
    final pruned = current.where((k) {
      if (!k.startsWith(prefix)) return true;
      return known.contains(k.substring(prefix.length));
    }).toSet();
    if (pruned.length != current.length) {
      store.updatePrefs((p) => p.copyWith(pinnedTerminals: pruned));
    }
  }

  List<HostTerminalInfo> get visibleTerminals => SessionClassifier.filterAndSort(
    _terminals,
    filter: store.prefs.filterMode,
    sort: store.prefs.sortMode,
    pinnedIds: activeHostPinnedIds,
  );

  List<SessionSpaceGroup> get visibleSpaceGroups =>
      SessionClassifier.groupBySpaces(
        visibleTerminals,
        _spaces,
        pinnedIds: activeHostPinnedIds,
      );

  String draftFor(String terminalId) => _composerDrafts[terminalId] ?? '';

  void setDraft(String terminalId, String text) {
    _composerDrafts[terminalId] = text;
  }

  List<ActivityEntry> activitiesFor(String terminalId) =>
      List.unmodifiable(_activities[terminalId] ?? const []);

  String backfillTextFor(String terminalId) => _readBackfill[terminalId] ?? '';

  Future<void> selectHost(SavedHost host, {String? initialTerminalId}) async {
    final switchingHost = _activeHost?.id != host.id;
    if (switchingHost) {
      await disconnectActiveHost();
    }
    _activeHost = host;
    store.updatePrefs(
      (p) => p.copyWith(
        lastHostId: host.id,
        // Session ids repeat across hosts.
        clearLastTerminalId: p.lastHostId != host.id,
      ),
    );

    if (host.needsRepair) {
      _connectionState = 'auth_failed';
      _connectionDetail =
          'SSH key missing from device Keychain/Keystore. Re-pair this host.';
      notifyListeners();
      return;
    }

    // Before the wait below, in which a tapped notification may pick another session.
    if (initialTerminalId != null && initialTerminalId.isNotEmpty) {
      // A retry of the open session keeps it taken over.
      if (_selectedTerminalId != initialTerminalId) _resetWatching();
      _selectedTerminalId = initialTerminalId;
    }

    final privPem = await store.loadHostPrivateKey(host);
    if (privPem == null || privPem.isEmpty) {
      _connectionState = 'auth_failed';
      _connectionDetail =
          'SSH key unavailable in secure vault. Re-pair this host.';
      notifyListeners();
      return;
    }

    _connectionState = 'connecting';
    _connectionDetail = 'Connecting to ${host.name}...';
    notifyListeners();

    final cfg = HostConfig(
      routes: host.routes,
      username: host.username,
      privateKeyPem: privPem,
      passphrase: null,
      expectedHostKeySha256: host.hostKeyPins.join(','),
      remoteCommand: host.remoteCommand,
    );

    await _hostSub?.cancel();
    // The new connection starts with nothing attached.
    _activeAttachGen = BigInt.zero;
    _attachInFlightTid = null;
    _hostSub = RawttyBridge.connectHost(hostId: host.id, config: cfg).listen(
      _onHostEvent,
      onError: (Object err) {
        _connectionState = 'disconnected';
        _connectionDetail = err.toString();
        notifyListeners();
      },
    );
  }

  Future<void> disconnectActiveHost() async {
    // Session ids repeat across hosts, so nothing remembered about one may carry over.
    _answeredPrompts.clear();
    _viewScrolled = false;
    _awaitingSnapshot = false;
    _seenDwellTimer?.cancel();
    _draftWaitTimer?.cancel();
    await _hostSub?.cancel();
    _hostSub = null;
    final prev = _activeHost;
    if (prev != null) {
      unawaited(RawttyBridge.disconnectHost(prev.id).catchError((_) {}));
    }
    _activeHost = null;
    _connectionState = 'disconnected';
    _connectionRoute = '';
    _connectionDetail = '';
    _coreName = '';
    _lastSyncAt = null;
    _terminals = const [];
    _spaces = const [];
    _selectedTerminalId = null;
    _previousTerminalId = null;
    _activeAttachGen = BigInt.zero;
    _attachInFlightTid = null;
    _terminalEndedReason = null;
    _terminalEndedExitCode = null;
    _pendingSeenTid = null;
    _pendingSeenTurn = null;
    _composerDrafts.clear();
    _activities.clear();
    _readBackfill.clear();
    _localHighWaterSeen.clear();
    _usageRefreshGen++;
    _usageSnapshot = null;
    _refreshingUsage = false;
    terminalViewModel.reset();
    unawaited(_liveActivity.end());
    notifyListeners();
  }

  void retryConnection() {
    final h = _activeHost;
    if (h == null) return;
    if (_connectionState == 'disconnected' ||
        _connectionState == 'auth_failed' ||
        _connectionState == 'host_key_mismatch') {
      unawaited(selectHost(h, initialTerminalId: _selectedTerminalId));
    } else {
      unawaited(RawttyBridge.reconnectHost(h.id).catchError((_) {}));
    }
  }

  /// [hidden] is false while the app has only lost focus and is still on screen.
  void onAppLifecycleChanged({required bool foreground, bool hidden = false}) {
    if (_hostPageState == _HostPageState.shown) {
      // On Android the page is an activity of its own, so Flutter reports `paused` behind it
      // although the app was not left. The page itself reports when the app is.
      foreground = false;
      hidden = false;
    }
    if (hidden) cancelHostPageOpening();
    _isForeground = foreground;
    final wasHidden = _hidden;
    _hidden = hidden;
    final h = _activeHost;
    if (hidden && !wasHidden && h != null) {
      _activeAttachGen = BigInt.zero;
      _attachInFlightTid = null;
      // Coming back, as after a notification, must not take the size from the device in use.
      _resetWatching();
      final detach = attachOverride;
      if (detach != null) {
        detach(null);
      } else {
        unawaited(RawttyBridge.detachHostTerminal(h.id).catchError((_) {}));
      }
      notifyListeners();
    }
    if (!foreground) {
      _seenDwellTimer?.cancel();
      unawaited(store.flushNow());
    } else if (h != null && _connectionState == 'connected') {
      // 4 s liveness probe catches silent half-open sockets immediately after iOS/Android resume!
      unawaited(RawttyBridge.pingHost(h.id).catchError((_) {}));
    }
    if (wasHidden && !hidden) {
      // On screen again, focused or not.
      if (_selectedTerminalId == null) {
        _selectDefaultTerminal();
      } else {
        _reattachSelected();
      }
    }
    if (foreground) {
      // Another device may have sized the terminal while this one was away. With watching
      // switched on, this device takes the size back only by typing.
      if (!store.prefs.watchFirst) _sendViewportGrid();
      _scheduleSeenMarkIfEligible();
      _syncLiveActivity();
    }
  }

  Future<void> selectTerminal(
    String terminalId, {
    bool autoDefaultView = false,
  }) async {
    final host = _activeHost;
    if (host == null) return;
    if (_selectedTerminalId == terminalId && _activeAttachGen != BigInt.zero) {
      _scheduleSeenMarkIfEligible();
      return;
    }

    // Opening a session, as a tap on a notification does, is use of the app.
    _hidden = false;
    _seenDwellTimer?.cancel();
    _pendingSeenTid = null;
    _pendingSeenTurn = null;
    if (_selectedTerminalId != null && _selectedTerminalId != terminalId) {
      _previousTerminalId = _selectedTerminalId;
    }
    _selectedTerminalId = terminalId;
    _activeAttachGen = BigInt.zero;
    _attachInFlightTid = null;
    _resetWatching();
    _terminalEndedReason = null;
    _terminalEndedExitCode = null;
    terminalViewModel.reset();
    store.updatePrefs((p) => p.copyWith(lastTerminalId: terminalId));

    // Default plain shells to Raw VT; honor user's `agentDefaultView` setting for live agents.
    final info = selectedTerminal;
    if (autoDefaultView && info != null) {
      if (!SessionClassifier.isAgent(info)) {
        store.updatePrefs((p) => p.copyWith(viewMode: SessionViewMode.vt));
      } else {
        switch (store.prefs.agentDefaultView) {
          case 'vt':
            store.updatePrefs((p) => p.copyWith(viewMode: SessionViewMode.vt));
          case 'chat':
            store.updatePrefs((p) => p.copyWith(viewMode: SessionViewMode.chat));
          default:
            break;
        }
      }
    }

    if (info != null && info.state != 'live') {
      _terminalEndedReason = info.reason ?? info.state;
      _terminalEndedExitCode = info.exitCode;
      notifyListeners();
      unawaited(refreshBackfill(terminalId));
      return;
    }

    notifyListeners();
    if (_connectionState == 'connected') {
      _attachInFlightTid = terminalId;
      try {
        await RawttyBridge.attachHostTerminal(
          hostId: host.id,
          terminalId: terminalId,
          cols: _cols,
          rows: _rows,
          resumed: false,
          observe: _watching,
        );
      } catch (_) {
        if (_attachInFlightTid == terminalId) {
          _attachInFlightTid = null;
        }
        rethrow;
      }
      _scheduleSeenMarkIfEligible();
      _syncLiveActivity();
    }
  }

  /// Shows, and when [apply] is true also puts on the clipboard, text that a program in the
  /// session on screen copied. The text is null when it was too large to take.
  void Function(String? text, {required bool apply})? onHostCopy;
  String? _lastTypedTid;
  DateTime _lastTypedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastCopyAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastCopyAppliedAt = DateTime.fromMillisecondsSinceEpoch(0);
  String? _lastCopyText;

  void _noteTyping() {
    _lastTypedTid = _selectedTerminalId;
    _lastTypedAt = DateTime.now();
  }

  /// Any output can ask for a copy, a printed log included. Only one that follows the user's
  /// own typing here replaces the clipboard by itself; others wait for a tap.
  void _onHostCopy(HostEvent ev) {
    if (!_isForeground ||
        !canSendInput ||
        ev.terminalAddress != _selectedTerminalId ||
        ev.attachGen != _activeAttachGen) {
      return;
    }
    final now = DateTime.now();
    // Some programs send the same copy in more than one form.
    if (ev.detail == _lastCopyText &&
        now.difference(_lastCopyAt) < const Duration(seconds: 1)) {
      return;
    }
    _lastCopyAt = now;
    _lastCopyText = ev.detail;
    final apply = ev.detail != null &&
        _lastTypedTid == _selectedTerminalId &&
        now.difference(_lastTypedAt) <= const Duration(seconds: 3) &&
        now.difference(_lastCopyAppliedAt) >= const Duration(seconds: 1);
    if (apply) _lastCopyAppliedAt = now;
    onHostCopy?.call(ev.detail, apply: apply);
  }

  void updateViewportGrid(int cols, int rows) {
    // Sent even when unchanged: a terminal view that comes back takes the size for this device.
    _cols = cols;
    _rows = rows;
    _sendViewportGrid();
  }

  /// With no terminal picked yet: the saved one if it is live, else the live one that most
  /// needs attention.
  void _selectDefaultTerminal() {
    final prefTid = store.prefs.lastTerminalId;
    final livePrefExists = prefTid != null &&
        _terminals.any(
          (t) => t.address == prefTid && SessionClassifier.isLive(t),
        );
    if (livePrefExists) {
      unawaited(selectTerminal(prefTid));
    } else {
      final sortedLive = SessionClassifier.filterAndSort(
        _terminals,
        filter: SessionFilterMode.all,
        sort: SessionSortMode.attention,
      );
      if (sortedLive.isNotEmpty) {
        unawaited(selectTerminal(sortedLive.first.address));
      }
    }
  }

  /// Attaches the selected live terminal again when no attach is held or on its way.
  void _reattachSelected() {
    final host = _activeHost;
    final cur = selectedTerminal;
    if (host == null ||
        cur == null ||
        cur.state != 'live' ||
        _connectionState != 'connected' ||
        _activeAttachGen != BigInt.zero ||
        _attachInFlightTid == cur.address) {
      return;
    }
    final targetTid = cur.address;
    _attachInFlightTid = targetTid;
    final attach = attachOverride;
    if (attach != null) {
      attach(targetTid);
      return;
    }
    unawaited(
      RawttyBridge.attachHostTerminal(
        hostId: host.id,
        terminalId: targetTid,
        cols: _cols,
        rows: _rows,
        resumed: true,
        observe: _watching,
      ).catchError((_) {
        if (_attachInFlightTid == targetTid) {
          _attachInFlightTid = null;
        }
      }),
    );
  }

  /// The host sizes a terminal for the viewer that last sent its size or typed.
  void _sendViewportGrid() {
    final cols = _cols;
    final rows = _rows;
    final host = _activeHost;
    final tid = _selectedTerminalId;
    if (host == null || tid == null || _activeAttachGen == BigInt.zero) return;
    // Chat mode never resizes the shared desktop terminal, and neither does watching.
    if (store.prefs.viewMode == SessionViewMode.chat || _watching) return;
    unawaited(
      RawttyBridge.hostSendResize(
        hostId: host.id,
        terminalId: tid,
        attachGen: _activeAttachGen,
        cols: cols,
        rows: rows,
      ).catchError((_) {}),
    );
  }

  void sendRawBytes(List<int> bytes) {
    final override = sendRawBytesOverride;
    if (override != null) {
      override(bytes);
      return;
    }
    final host = _activeHost;
    final tid = _selectedTerminalId;
    if (_watching) {
      // The host types nothing from a watching viewer. A key ends watching; it is not
      // held for later, when the screen it was meant for may have changed.
      if (bytes.isNotEmpty) takeOver();
      return;
    }
    if (host == null ||
        tid == null ||
        _connectionState != 'connected' ||
        _activeAttachGen == BigInt.zero ||
        _terminalEndedReason != null) {
      return;
    }
    if (bytes.isNotEmpty && _viewScrolled) {
      // The core snaps a scrolled-back view to the live screen on input and repaints.
      _viewScrolled = false;
      _awaitingSnapshot = true;
    }
    if (bytes.isNotEmpty) _noteTyping();
    final hostId = host.id;
    final attachGen = _activeAttachGen;
    final send = hostSendInputOverride;
    _inputSendChain = _inputSendChain
        .then(
          (_) => send != null
              ? send(bytes)
              : RawttyBridge.hostSendInput(
                  hostId: hostId,
                  terminalId: tid,
                  attachGen: attachGen,
                  data: bytes,
                ),
        )
        .catchError((_) {});
  }

  void scrollTerminal(int deltaLines) {
    final host = _activeHost;
    if (host == null) return;
    if (deltaLines != 0 && !_viewScrolled) {
      _viewScrolled = true;
      notifyListeners();
    }
    unawaited(
      RawttyBridge.hostScrollTerminal(host.id, deltaLines).catchError((_) {}),
    );
  }

  /// Scrolls the history kept on this phone, never the program. For a selection dragged to
  /// the edge of the screen.
  void scrollHistory(int deltaLines) {
    final host = _activeHost;
    if (host == null) return;
    // Only up: scrolling down cannot leave the live screen.
    if (deltaLines < 0 && !_viewScrolled) {
      _viewScrolled = true;
      notifyListeners();
    }
    unawaited(
      RawttyBridge.hostScrollHistory(host.id, deltaLines).catchError((_) {}),
    );
  }

  /// Brings a view scrolled back on this phone to the live screen, typing nothing, for Chat,
  /// which reads the grid as the live screen. Not waiting for a snapshot: none comes when the
  /// view was already at the bottom.
  void showLiveScreen() {
    // A full-screen program hides the history; it is still scrolled when the program leaves.
    if (!_viewScrolled || terminalViewModel.altScreen) return;
    scrollHistory(1 << 30);
    _viewScrolled = false;
    notifyListeners();
  }

  /// Text of the open session between two cells, both included, with the rows numbered as in
  /// [TerminalSnapshot.historyTop]. Throws a message to show when it cannot be read.
  Future<String> selectionText(
    int epoch,
    int startRow,
    int startCol,
    int endRow,
    int endCol,
  ) async {
    final host = _activeHost;
    if (host == null) throw 'The session is not connected';
    return RawttyBridge.hostSelectionText(
      hostId: host.id,
      epoch: epoch,
      startRow: startRow,
      startCol: startCol,
      endRow: endRow,
      endCol: endCol,
    );
  }

  Future<String> interruptTerminal(String terminalId) async {
    final host = _activeHost;
    if (host == null || _connectionState != 'connected') {
      return 'offline';
    }
    return RawttyBridge.hostInterruptTerminal(
      hostId: host.id,
      terminalId: terminalId,
    );
  }

  /// Marks a session's finished turns as seen without opening it.
  void markTerminalRead(String terminalId) {
    final host = _activeHost;
    if (host == null || _connectionState != 'connected') return;
    for (final t in _terminals) {
      if (t.address != terminalId) continue;
      final turn = t.turn;
      unawaited(
        RawttyBridge.hostMarkSeen(
          hostId: host.id,
          terminalId: terminalId,
          turn: turn,
        ).then((_) {
          final prev = _localHighWaterSeen[terminalId] ?? BigInt.zero;
          if (turn > prev) _localHighWaterSeen[terminalId] = turn;
        }).catchError((_) {}),
      );
      return;
    }
  }

  Future<String> interruptActiveTerminal() async {
    final tid = _selectedTerminalId;
    if (tid == null) return 'offline';
    return interruptTerminal(tid);
  }

  /// Single-flight prompt submission via `terminal.send` (NEVER auto-retried!).
  /// Returns `true` if accepted and dispatched (so composer may clear), `false` if blocked.
  Future<bool> sendChatPrompt(String rawText) async {
    final text = rawText.trim();
    final host = _activeHost;
    final tid = _selectedTerminalId;
    if (text.isEmpty ||
        _sendingPrompt ||
        host == null ||
        tid == null ||
        _connectionState != 'connected') {
      return false;
    }

    // Safety invariant: block free-text send when agent is blocked on permission/question/auth.
    final info = selectedTerminal;
    if (info != null &&
        (info.statusState == 'blocked' ||
            const {'permission', 'question', 'auth'}.contains(info.statusKind) ||
            terminalViewModel.altScreen)) {
      return false;
    }

    _noteTyping();
    _sendingPrompt = true;
    _composerDrafts[tid] = '';
    final entryId = 'u-${DateTime.now().microsecondsSinceEpoch}';
    final list = _activities.putIfAbsent(tid, () => []);
    list.add(
      ActivityEntry(
        id: entryId,
        timestamp: DateTime.now(),
        kind: 'user_prompt',
        text: text,
        deliveryState: PromptDeliveryState.sending,
        turn: (info?.turn ?? BigInt.zero).toInt(),
      ),
    );
    notifyListeners();

    // If `draft_wait` holds the send for >800 ms, surface explicit waiting state.
    _draftWaitTimer?.cancel();
    _draftWaitTimer = Timer(const Duration(milliseconds: 800), () {
      _updateActivity(tid, entryId, (e) {
        if (e.deliveryState == PromptDeliveryState.sending) {
          return e.copyWith(deliveryState: PromptDeliveryState.waitingForDraft);
        }
        return e;
      });
    });

    var accepted = true;
    try {
      final sendPrompt = sendPromptOverride;
      final res = sendPrompt != null
          ? await sendPrompt(tid, text)
          : await RawttyBridge.hostSendPrompt(
              hostId: host.id,
              terminalId: tid,
              text: text,
            );
      _draftWaitTimer?.cancel();
      // "blocked"/"rejected" mean the host refused the text; only a lost reply is unknown.
      final state = res.delivered
          ? PromptDeliveryState.delivered
          : (res.status == 'delivery_unknown'
              ? PromptDeliveryState.unknown
              : PromptDeliveryState.failed);
      _updateActivity(tid, entryId, (e) => e.copyWith(deliveryState: state));
      accepted = state != PromptDeliveryState.failed;
    } catch (err) {
      _draftWaitTimer?.cancel();
      final msg = err.toString().toLowerCase();
      final state = msg.contains('disconnect') || msg.contains('timed out')
          ? PromptDeliveryState.unknown
          : PromptDeliveryState.failed;
      _updateActivity(tid, entryId, (e) => e.copyWith(deliveryState: state));
      accepted = state != PromptDeliveryState.failed;
    } finally {
      // A refused send was not delivered: keep the text so the user can retry it.
      if (!accepted && (_composerDrafts[tid] ?? '').isEmpty) {
        _composerDrafts[tid] = rawText;
      }
      _sendingPrompt = false;
      notifyListeners();
    }
    return accepted;
  }

  /// Test seam for [gitChanges]: stands in for asking the host.
  @visibleForTesting
  Future<HostGitChanges> Function(String cwd)? gitChangesOverride;

  /// The uncommitted work in [term]'s folder on the host, as git reports it there.
  Future<HostGitChanges> gitChanges(HostTerminalInfo term) async {
    final override = gitChangesOverride;
    if (override != null) return override(term.cwd);
    final host = _activeHost;
    if (host == null || _connectionState != 'connected') {
      throw StateError('Not connected to the host.');
    }
    return RawttyBridge.hostGitChanges(hostId: host.id, cwd: term.cwd);
  }

  /// The file at [path] on the host; a relative one is looked for in [term]'s folder.
  Future<HostFile> readFile(HostTerminalInfo? term, String path) async {
    final host = _activeHost;
    if (host == null || _connectionState != 'connected') {
      throw 'Not connected to the host.';
    }
    return RawttyBridge.hostReadFile(
      hostId: host.id,
      cwd: term?.cwd ?? '',
      path: path,
    );
  }

  /// Test seam for [searchSessions]: stands in for reading a terminal's text from the host.
  @visibleForTesting
  Future<String> Function(String terminalId)? readTerminalTextOverride;

  /// Looks for [query] as one phrase, ignoring case, in the name, folder and last 500
  /// lines of every live session. `unread` counts the sessions whose text could not be read.
  Future<({List<SessionSearchHit> hits, int unread})> searchSessions(String query) async {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return (hits: const <SessionSearchHit>[], unread: 0);
    final host = _activeHost;
    final read = readTerminalTextOverride;
    // Without a connection the names are still searched and every text counts as unread.
    final connected = host != null && _connectionState == 'connected';
    var unread = 0;
    final found = await Future.wait(
      _terminals.where(SessionClassifier.isLive).map((t) async {
        var text = '';
        try {
          if (read != null) {
            text = await read(t.address);
          } else if (connected) {
            text = await RawttyBridge.hostReadTerminalText(
              hostId: host.id,
              terminalId: t.address,
              lines: 500,
            );
          } else {
            unread++;
          }
        } catch (_) {
          unread++;
        }
        final lines = [
          for (final line in text.split('\n'))
            if (line.toLowerCase().contains(q)) line.trim(),
        ];
        final named = SessionClassifier.displayTitle(t).toLowerCase().contains(q) ||
            t.cwd.toLowerCase().contains(q);
        return named || lines.isNotEmpty ? SessionSearchHit(t, lines) : null;
      }),
    );
    return (hits: found.nonNulls.toList(), unread: unread);
  }

  Future<bool> refreshBackfill(String terminalId, {int lines = 300}) async {
    final host = _activeHost;
    if (host == null || _connectionState != 'connected') return false;
    try {
      final text = await RawttyBridge.hostReadTerminalText(
        hostId: host.id,
        terminalId: terminalId,
        lines: lines,
      );
      _readBackfill[terminalId] = text;
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> refreshUsage({bool forceRefresh = true}) async {
    final host = _activeHost;
    if (host == null || _connectionState != 'connected' || _refreshingUsage) {
      return;
    }
    final targetHostId = host.id;
    final gen = ++_usageRefreshGen;
    _refreshingUsage = true;
    notifyListeners();
    try {
      final raw = await RawttyBridge.hostGetUsage(
        hostId: targetHostId,
        forceRefresh: forceRefresh,
      );
      if (_activeHost?.id != targetHostId || _usageRefreshGen != gen) {
        return;
      }
      final parsed = HostUsageSnapshot.tryParse(raw);
      if (parsed != null) {
        _usageSnapshot = parsed;
      }
    } catch (_) {
      // Best-effort: host may not have rawtty usage collectors installed.
    } finally {
      if (_usageRefreshGen == gen) {
        _refreshingUsage = false;
        notifyListeners();
      }
    }
  }

  Future<List<RemoteTemplateInfo>> listTemplates() async {
    final host = _activeHost;
    if (host == null || _connectionState != 'connected') return const [];
    return RawttyBridge.hostListTemplates(host.id);
  }

  Future<String> createNewTerminal({
    required String commandOrTemplate,
    String? cwd,
    String? name,
    String? spaceId,
  }) async {
    final host = _activeHost;
    if (host == null || _connectionState != 'connected') throw 'Not connected to the host.';
    final address = await RawttyBridge.hostCreateTerminal(
      hostId: host.id,
      commandOrTemplate: commandOrTemplate,
      cwd: cwd,
      name: name,
      spaceId: spaceId,
    );
    try {
      await selectTerminal(address);
    } catch (_) {
      // It was started and is in the list, so opening it is not a failure to start.
    }
    return address;
  }

  Future<void> killTerminal(String terminalId) async {
    final host = _activeHost;
    if (host == null || _connectionState != 'connected') throw 'Not connected to the host.';
    await RawttyBridge.hostKillTerminal(hostId: host.id, terminalId: terminalId);
    if (isTerminalPinned(terminalId)) {
      togglePinTerminal(terminalId);
    }
  }

  /// Formats a remote file path so shells and coding-agent CLIs receive a valid single token.
  static String formatShellPathForPaste(String remotePath) {
    final trimmed = remotePath.trim();
    if (trimmed.isEmpty) return '';
    final safeBare = RegExp(r'^[A-Za-z0-9_./:@%+=,-]+$');
    if (safeBare.hasMatch(trimmed)) return trimmed;
    final escaped = trimmed.replaceAll("'", r"'\''");
    return "'$escaped'";
  }

  /// Uploads an image or another file beside the active live terminal via `herdr-core`'s `terminal.put` RPC
  /// and returns its remote path on the terminal's machine (types nothing into the PTY).
  Future<String> putFileToActiveTerminal({
    required String name,
    required Uint8List bytes,
  }) async {
    final host = _activeHost;
    final tid = _selectedTerminalId;
    if (host == null || tid == null || _connectionState != 'connected') {
      throw StateError('Not connected to a live session');
    }
    if (bytes.isEmpty) {
      throw StateError('The file is empty');
    }
    if (bytes.length > 8 * 1024 * 1024) {
      throw StateError('The file is larger than 8 MB');
    }
    if (_uploadingImage) {
      throw StateError('Another upload is still running');
    }

    _uploadingImage = true;
    notifyListeners();
    try {
      final override = putFileOverride;
      if (override != null) {
        return await override(host.id, tid, name, bytes);
      }
      final outcome = await RawttyBridge.hostPutFile(
        hostId: host.id,
        terminalId: tid,
        name: name,
        data: bytes,
      );
      return outcome.path;
    } finally {
      _uploadingImage = false;
      notifyListeners();
    }
  }

  Future<bool> syncPushTokenToActiveHost() async {
    final host = _activeHost;
    if (host == null ||
        host.deviceId.isEmpty ||
        pushService.pushToken.isEmpty ||
        pushService.platform.isEmpty) {
      return false;
    }
    final privPem = await store.loadHostPrivateKey(host);
    if (privPem == null || privPem.isEmpty) return false;
    try {
      final cfg = HostConfig(
        routes: host.routes,
        username: host.username,
        privateKeyPem: privPem,
        passphrase: null,
        expectedHostKeySha256: host.hostKeyPins.join(','),
        remoteCommand: 'update-push',
      );
      final resRaw = await RawttyBridge.updatePushOverSsh(
        config: cfg,
        updateJson: jsonEncode({
          'platform': pushService.platform,
          'push_token': pushService.pushToken,
          if (pushService.publicKeyB64.isNotEmpty)
            'push_pubkey_b64': pushService.publicKeyB64,
        }),
      );
      final res = jsonDecode(resRaw) as Map<String, dynamic>;
      if (res['ok'] == true) {
        await store.markPushEnrolled(host.id);
        return true;
      }
    } catch (_) {}
    return false;
  }

  _HostPageState _hostPageState = _HostPageState.none;

  /// Shows [page], served on the active host's loopback, and completes when it has closed. The
  /// tunnel to it exists only in between. Throws a message for the user if it cannot open.
  /// [onReady] runs just before the page covers the app.
  Future<void> openHostPage(Uri page, {required VoidCallback onReady}) async {
    final host = _activeHost;
    if (host == null || _hostPageState != _HostPageState.none) return;
    if (host.deviceId.isEmpty) {
      // A key added by hand may run the tunnel command in a shell instead of the gate.
      throw 'Pages open only on a host that was paired with `rawtty pair`.';
    }
    _hostPageState = _HostPageState.opening;
    try {
      final privPem = await store.loadHostPrivateKey(host);
      if (privPem == null || privPem.isEmpty) {
        throw 'SSH key unavailable in secure vault. Re-pair this host.';
      }
      if (_hostPageState == _HostPageState.cancelled) return;
      await RawttyBridge.openHostTunnel(
        config: HostConfig(
          routes: host.routes,
          username: host.username,
          privateKeyPem: privPem,
          passphrase: null,
          expectedHostKeySha256: host.hostKeyPins.join(','),
          remoteCommand: '',
        ),
        port: page.port,
      );
      if (_hostPageState == _HostPageState.cancelled) return;
      _hostPageState = _HostPageState.shown;
      onAppLifecycleChanged(foreground: false);
      onReady();
      // The tunnel always listens on 127.0.0.1, but not on every phone on ::1.
      final address = page.host == '::1' ? page.replace(host: '127.0.0.1') : page;
      var leftApp = false;
      try {
        leftApp = await store.vault.openHostPage('$address');
      } finally {
        _hostPageState = _HostPageState.none;
        onAppLifecycleChanged(foreground: !leftApp, hidden: leftApp);
      }
    } catch (_) {
      if (_hostPageState != _HostPageState.cancelled) rethrow;
    } finally {
      await RawttyBridge.closeHostTunnel().catchError((_) {});
      _hostPageState = _HostPageState.none;
    }
  }

  void cancelHostPageOpening() {
    if (_hostPageState != _HostPageState.opening) return;
    _hostPageState = _HostPageState.cancelled;
    unawaited(RawttyBridge.closeHostTunnel().catchError((_) {}));
  }

  void _onHostEvent(HostEvent ev) {
    switch (ev.kind) {
      case 'connection_state':
        _connectionState = ev.state ?? 'disconnected';
        // The grid keeps the pre-drop screen until the re-attach's first snapshot.
        if (_connectionState != 'connected') _awaitingSnapshot = true;
        _connectionRoute = ev.route ?? _connectionRoute;
        _connectionDetail = ev.detail ?? '';
        terminalViewModel.applyEvent(
          TerminalEvent(
            kind: 'connection_status',
            state: _connectionState,
            route: _connectionRoute,
            detail: _connectionDetail,
          ),
        );
        if (_connectionState == 'connected') {
          _lastSyncAt = DateTime.now();
        }
        _syncLiveActivity();
        notifyListeners();

      case 'state_sync':
        _lastSyncAt = DateTime.now();
        if (ev.coreName != null && ev.coreName!.isNotEmpty) {
          _coreName = ev.coreName!;
        }
        _terminals = ev.terminals;
        _pruneAnsweredPrompts();
        _spaces = ev.spaces;
        _pruneDeadPinsForActiveHost();

        if (_selectedTerminalId == null && _terminals.isNotEmpty) {
          // A hidden app picks its terminal when it is shown.
          if (!_hidden) _selectDefaultTerminal();
        } else if (_selectedTerminalId != null &&
            _connectionState == 'connected') {
          final cur = selectedTerminal;
          if (cur == null) {
            _terminalEndedReason = 'Session no longer exists on host';
            _terminalEndedExitCode = null;
            _activeAttachGen = BigInt.zero;
          } else if (cur.state != 'live') {
            _terminalEndedReason = cur.reason?.isNotEmpty == true
                ? cur.reason
                : 'Session ${cur.state}';
            _terminalEndedExitCode = cur.exitCode;
            _activeAttachGen = BigInt.zero;
          } else if (!_hidden) {
            _reattachSelected();
          }
        }
        _scheduleSeenMarkIfEligible();
        _syncLiveActivity();
        notifyListeners();

      case 'attach_ready':
        // A watch-only attach that was still on its way when this device took over: the
        // attach that types follows it.
        if (!_watching && ev.detail == 'observe') break;
        if (ev.terminalAddress == _selectedTerminalId && !_hidden) {
          _activeAttachGen = ev.attachGen;
          // A fresh attach starts at the live screen, once its first snapshot replaces the grid.
          _viewScrolled = false;
          _awaitingSnapshot = true;
          _attachInFlightTid = null;
          _terminalEndedReason = null;
          _terminalEndedExitCode = null;
          // Sync current viewport grid if device folded/rotated while attach was in flight.
          if (_activeHost != null &&
              store.prefs.viewMode != SessionViewMode.chat &&
              !_watching) {
            unawaited(
              RawttyBridge.hostSendResize(
                hostId: _activeHost!.id,
                terminalId: ev.terminalAddress!,
                attachGen: ev.attachGen,
                cols: _cols,
                rows: _rows,
              ).catchError((_) {}),
            );
          }
          notifyListeners();
        }

      case 'terminal_snapshot':
        if (ev.terminalAddress == _selectedTerminalId &&
            ev.attachGen == _activeAttachGen &&
            ev.snapshot != null) {
          _awaitingSnapshot = false;
          terminalViewModel.applyEvent(
            TerminalEvent(kind: 'snapshot', snapshot: ev.snapshot),
          );
        }

      case 'clipboard':
        _onHostCopy(ev);

      case 'terminal_ended':
        if (ev.terminalAddress == _selectedTerminalId) {
          _terminalEndedReason = ev.detail ?? 'ended';
          _terminalEndedExitCode = ev.exitCode;
          _activeAttachGen = BigInt.zero;
          _attachInFlightTid = null;
          notifyListeners();
        }

      case 'activity':
        final tid = ev.terminalAddress;
        if (tid != null && tid.isNotEmpty) {
          final list = _activities.putIfAbsent(tid, () => []);
          list.add(
            ActivityEntry(
              id: 's-${DateTime.now().microsecondsSinceEpoch}',
              timestamp: DateTime.now(),
              kind: 'status',
              status: ev.state,
              text: ev.detail?.isNotEmpty == true
                  ? ev.detail!
                  : (ev.state ?? 'updated'),
              turn: ev.turn.toInt(),
            ),
          );
          if (list.length > 80) {
            list.removeRange(0, list.length - 80);
          }
          notifyListeners();
        }

      case 'usage_sync':
        final parsed = HostUsageSnapshot.tryParse(ev.detail ?? '');
        if (parsed != null) {
          _usageSnapshot = parsed;
          notifyListeners();
        }
    }
  }

  /// Monotonic integer `herdr.seen` update: waits 1 s while foreground, live, and visible
  /// so accidental launches or reconnect flashes never suppress unread badges/pushes.
  void _scheduleSeenMarkIfEligible() {
    if (!_isForeground || _connectionState != 'connected') {
      _seenDwellTimer?.cancel();
      _pendingSeenTid = null;
      _pendingSeenTurn = null;
      return;
    }
    final host = _activeHost;
    final term = selectedTerminal;
    if (host == null || term == null) {
      _seenDwellTimer?.cancel();
      _pendingSeenTid = null;
      _pendingSeenTurn = null;
      return;
    }
    final highWater = _localHighWaterSeen[term.address] ?? BigInt.zero;
    final effectiveSeen = term.seenTurn > highWater ? term.seenTurn : highWater;
    if (term.turn <= effectiveSeen) return;

    final targetTurn = term.turn;
    final targetTid = term.address;
    // Do NOT restart the 1 s dwell timer if we are already counting down for this exact turn.
    if (_seenDwellTimer?.isActive == true &&
        _pendingSeenTid == targetTid &&
        _pendingSeenTurn == targetTurn) {
      return;
    }

    _seenDwellTimer?.cancel();
    _pendingSeenTid = targetTid;
    _pendingSeenTurn = targetTurn;
    _seenDwellTimer = Timer(const Duration(seconds: 1), () {
      _pendingSeenTid = null;
      _pendingSeenTurn = null;
      if (!_isForeground ||
          _connectionState != 'connected' ||
          _selectedTerminalId != targetTid) {
        return;
      }
      unawaited(
        RawttyBridge.hostMarkSeen(
          hostId: host.id,
          terminalId: targetTid,
          turn: targetTurn,
        ).then((_) {
          final prev = _localHighWaterSeen[targetTid] ?? BigInt.zero;
          if (targetTurn > prev) {
            _localHighWaterSeen[targetTid] = targetTurn;
          }
        }).catchError((_) {}),
      );
    });
  }

  void _updateActivity(
    String tid,
    String id,
    ActivityEntry Function(ActivityEntry) transform,
  ) {
    final list = _activities[tid];
    if (list == null) return;
    final idx = list.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    list[idx] = transform(list[idx]);
    notifyListeners();
  }

  @visibleForTesting
  void debugHostEvent(HostEvent ev) => _onHostEvent(ev);

  @visibleForTesting
  void debugSeedSession({
    required String connectionState,
    SavedHost? activeHost,
    List<HostTerminalInfo> terminals = const [],
    List<HostSpaceInfo> spaces = const [],
    String? selectedTerminalId,
    String? previousTerminalId,
    HostUsageSnapshot? usageSnapshot,
    String? terminalEndedReason,
    int? terminalEndedExitCode,
    BigInt? activeAttachGen,
  }) {
    if (activeHost != null) {
      _activeHost = activeHost;
    }
    if (activeAttachGen != null) {
      _activeAttachGen = activeAttachGen;
    }
    _connectionState = connectionState;
    _terminals = terminals;
    _pruneAnsweredPrompts();
    _spaces = spaces;
    _selectedTerminalId = selectedTerminalId;
    if (previousTerminalId != null) {
      _previousTerminalId = previousTerminalId;
    }
    if (usageSnapshot != null) {
      _usageSnapshot = usageSnapshot;
    }
    _terminalEndedReason = terminalEndedReason;
    _terminalEndedExitCode = terminalEndedExitCode;
    _lastSyncAt = DateTime.now();
    notifyListeners();
  }

  void _onStoreChanged() {
    _syncLiveActivity();
  }

  void _syncLiveActivity() {
    if (!store.prefs.liveActivityEnabled) {
      unawaited(
        _liveActivity.end(
          disabled: true,
          scope: store.prefs.liveActivityScope,
          showDetails: store.prefs.liveActivityShowDetails,
        ),
      );
      return;
    }
    // Preserve active Dynamic Island / Capsule when OS suspends background SSH sockets;
    // background E2E pushes (iOS NSE / Android FCM) will continue updating it on-device.
    if (!_isForeground && _connectionState != 'connected') {
      return;
    }
    final summary = LiveActivitySummary.fromHost(
      enabled: store.prefs.liveActivityEnabled,
      connectionState: _connectionState,
      hostId: _activeHost?.id,
      hostName: coreName,
      terminals: _terminals,
      pinnedIds: activeHostPinnedIds,
      selectedTerminalId: _selectedTerminalId,
      scope: store.prefs.liveActivityScope,
      showDetails: store.prefs.liveActivityShowDetails,
    );
    unawaited(_liveActivity.sync(summary));
  }

  @override
  void dispose() {
    store.removeListener(_onStoreChanged);
    _seenDwellTimer?.cancel();
    _draftWaitTimer?.cancel();
    _hostSub?.cancel();
    terminalViewModel.dispose();
    super.dispose();
  }
}
