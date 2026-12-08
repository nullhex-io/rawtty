import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/deep_link_router.dart';
import '../pairing/manual_host_sheet.dart';
import '../pairing/qr_pair_screen.dart';
import '../push/push_debug_drawer.dart';
import '../push/push_service.dart';
import '../state/host_controller.dart';
import '../storage/app_state_store.dart';
import 'layout_traits.dart';
import 'session_pane.dart';
import 'session_sidebar.dart';

/// Root adaptive foldable & iPhone Duo shell.
///
/// Key invariants:
/// - Reads root `MediaQuery.viewPadding` and `viewInsets` OUTSIDE any `SafeArea` so asymmetric
///   iPhone Duo right-edge Dynamic Island/status icons NEVER cover text on any screen.
/// - Hoists [SessionPane] under a stable [GlobalKey] across folded <-> unfolded transitions so
///   active session, scrollback, IME focus, and composer drafts survive fold/unfold intact.
/// - Renders the non-focusable [DuoQuickRail] strictly inside the unused right-edge column
///   below Wi-Fi/battery (`top >= 236pt`) and above `viewInsets.bottom` on folded iPhone Duo.
class RawttyShell extends StatefulWidget {
  const RawttyShell({
    super.key,
    required this.store,
    required this.controller,
    required this.pushService,
    required this.deepLinkRouter,
  });

  final AppStateStore store;
  final HostController controller;
  final PushService pushService;
  final DeepLinkRouter deepLinkRouter;

  @override
  State<RawttyShell> createState() => _RawttyShellState();
}

class _RawttyShellState extends State<RawttyShell> with WidgetsBindingObserver {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final GlobalKey _sessionPaneKey = GlobalKey(debugLabel: 'hoisted_session_pane');

  bool _wasWideSplit = false;
  bool _drawerOpen = false;
  bool _sidebarCollapsed = false;
  double? _draggingSidebarWidth;
  String? _lastSyncedPushKey;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.deepLinkRouter.addListener(_handleDeepLink);
    widget.pushService.addListener(_onPushUpdated);
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.deepLinkRouter.removeListener(_handleDeepLink);
    widget.pushService.removeListener(_onPushUpdated);
    super.dispose();
  }

  Future<void> _bootstrap() async {
    await widget.store.load();
    if (!mounted) return;

    final pendingTid = widget.deepLinkRouter.consumeTerminalId();
    final hosts = widget.store.hosts;
    if (hosts.isNotEmpty) {
      final preferred =
          widget.store.hostById(widget.store.prefs.lastHostId) ?? hosts.first;
      await widget.controller.selectHost(
        preferred,
        initialTerminalId: pendingTid ?? widget.store.prefs.lastTerminalId,
      );
    }
  }

  void _handleDeepLink() {
    final tid = widget.deepLinkRouter.consumeTerminalId();
    if (tid == null || tid.isEmpty) return;
    if (widget.controller.activeHost != null) {
      unawaited(widget.controller.selectTerminal(tid));
    } else if (widget.store.hosts.isNotEmpty) {
      unawaited(
        widget.controller.selectHost(
          widget.store.hosts.first,
          initialTerminalId: tid,
        ),
      );
    }
  }

  void _onPushUpdated() {
    // Auto-sync rotated APNs/FCM token over SSH whenever host is enrolled with rawtty-gate.
    final host = widget.controller.activeHost;
    final token = widget.pushService.pushToken;
    if (token.isNotEmpty && host != null && host.deviceId.isNotEmpty) {
      final key = '${host.id}:$token';
      if (_lastSyncedPushKey == key) return;
      _lastSyncedPushKey = key;
      unawaited(
        widget.controller.syncPushTokenToActiveHost().then((ok) {
          if (!ok && _lastSyncedPushKey == key) {
            _lastSyncedPushKey = null;
          }
        }),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.controller.onAppLifecycleChanged(foreground: true);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      widget.controller.onAppLifecycleChanged(foreground: false);
    }
  }

  Future<void> _openQrPair() async {
    _scaffoldKey.currentState?.closeDrawer();
    final paired = await Navigator.of(context).push<SavedHost>(
      MaterialPageRoute(
        builder: (_) => QrPairScreen(
          store: widget.store,
          pushService: widget.pushService,
        ),
      ),
    );
    if (paired != null && mounted) {
      await widget.controller.selectHost(paired);
    }
  }

  Future<void> _openManualHost([SavedHost? existing]) async {
    _scaffoldKey.currentState?.closeDrawer();
    final saved = await Navigator.of(context).push<SavedHost>(
      MaterialPageRoute(
        builder: (_) => ManualHostSheet(
          store: widget.store,
          existing: existing,
        ),
      ),
    );
    if (saved != null && mounted) {
      await widget.controller.selectHost(saved);
    }
  }

  void _openPushDrawer() {
    _scaffoldKey.currentState?.closeDrawer();
    _scaffoldKey.currentState?.openEndDrawer();
  }

  void _openSessionsDrawer() {
    final st = _scaffoldKey.currentState;
    if (st != null && !st.isDrawerOpen) {
      st.openDrawer();
    }
  }

  void _toggleSessionsDrawer() {
    final st = _scaffoldKey.currentState;
    if (st == null) return;
    if (st.isDrawerOpen) {
      st.closeDrawer();
    } else {
      st.openDrawer();
    }
  }

  @override
  Widget build(BuildContext context) {
    final traits = LayoutTraits.fromContext(
      context,
      wasWideSplit: _wasWideSplit,
    );
    _wasWideSplit = traits.isWideSplit;
    if (traits.isWideSplit && _drawerOpen) {
      _drawerOpen = false;
    }

    return ListenableBuilder(
      listenable: Listenable.merge([widget.store, widget.controller]),
      builder: (context, _) {
        if (!widget.store.loaded) {
          return const Scaffold(
            backgroundColor: Color(0xFF0C0E12),
            body: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          );
        }

        final hasHosts = widget.store.hosts.isNotEmpty;
        final sidebarWidth = traits.clampSidebarWidth(
          _draggingSidebarWidth ?? widget.store.prefs.sidebarWidth,
        );

        final hoistedSessionPane = KeyedSubtree(
          key: _sessionPaneKey,
          child: SessionPane(
            store: widget.store,
            controller: widget.controller,
            isWideSplit: traits.isWideSplit,
            isSidebarCollapsed: _sidebarCollapsed,
            onToggleSidebar: traits.isWideSplit
                ? () => setState(() => _sidebarCollapsed = !_sidebarCollapsed)
                : _toggleSessionsDrawer,
            onShowSessions: traits.isWideSplit
                ? () => setState(() => _sidebarCollapsed = false)
                : _openSessionsDrawer,
            onOpenRepairHost: () =>
                _openManualHost(widget.controller.activeHost),
          ),
        );

        Widget buildSidebar({required bool inDrawer}) => SessionSidebar(
          store: widget.store,
          controller: widget.controller,
          isInDrawer: inDrawer,
          onCollapseSidebar: !inDrawer
              ? () => setState(() => _sidebarCollapsed = true)
              : null,
          onSelectTerminal: (tid) {
            if (inDrawer) {
              _scaffoldKey.currentState?.closeDrawer();
            }
            unawaited(
              widget.controller.selectTerminal(tid, autoDefaultView: true),
            );
          },
          onOpenQrPair: _openQrPair,
          onOpenManualHost: _openManualHost,
          onOpenPushDrawer: _openPushDrawer,
        );

        final Widget mainArea;
        if (!hasHosts) {
          mainArea = _WelcomeScreen(
            onPairQr: _openQrPair,
            onManualHost: () => _openManualHost(),
            onPushDrawer: _openPushDrawer,
            warning: widget.store.loadWarning,
          );
        } else if (traits.isWideSplit && !_sidebarCollapsed) {
          mainArea = Row(
            children: [
              SizedBox(
                width: sidebarWidth,
                child: buildSidebar(inDrawer: false),
              ),
              // Draggable hinge-safe split divider
              MouseRegion(
                cursor: SystemMouseCursors.resizeColumn,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragUpdate: (d) {
                    setState(() {
                      _draggingSidebarWidth = traits.clampSidebarWidth(
                        (_draggingSidebarWidth ??
                                widget.store.prefs.sidebarWidth) +
                            d.delta.dx,
                      );
                    });
                  },
                  onHorizontalDragEnd: (_) {
                    final committed = _draggingSidebarWidth;
                    if (committed != null) {
                      widget.store.updatePrefs(
                        (p) => p.copyWith(sidebarWidth: committed),
                      );
                    }
                    setState(() => _draggingSidebarWidth = null);
                  },
                  onHorizontalDragCancel: () {
                    setState(() => _draggingSidebarWidth = null);
                  },
                  child: Container(
                    width: 8,
                    color: const Color(0xFF0C0E12),
                    alignment: Alignment.center,
                    child: Container(
                      width: 2,
                      height: 36,
                      decoration: BoxDecoration(
                        color: const Color(0xFF2B3548),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(child: hoistedSessionPane),
            ],
          );
        } else {
          mainArea = hoistedSessionPane;
        }

        return Stack(
          children: [
            Scaffold(
              key: _scaffoldKey,
              backgroundColor: const Color(0xFF0C0E12),
              resizeToAvoidBottomInset: true,
              onDrawerChanged: (open) {
                if (_drawerOpen != open) {
                  setState(() => _drawerOpen = open);
                }
              },
              drawer: traits.isWideSplit
                  ? null
                  : Drawer(
                      width: (traits.usableWidth * 0.84).clamp(260.0, 340.0),
                      backgroundColor: const Color(0xFF11151D),
                      child: Padding(
                        padding: EdgeInsets.only(
                          left: traits.viewPadding.left,
                          top: traits.viewPadding.top,
                          bottom: traits.viewPadding.bottom,
                        ),
                        child: buildSidebar(inDrawer: true),
                      ),
                    ),
              endDrawer: PushDebugDrawer(pushService: widget.pushService),
              // Root viewPadding applied ONCE so Dynamic Island/right-bar NEVER overlaps content
              // and vertical top space (`top == 0` on Duo) starts cleanly edge-to-edge.
              body: Padding(
                padding: EdgeInsets.fromLTRB(
                  traits.viewPadding.left,
                  traits.viewPadding.top,
                  traits.viewPadding.right,
                  0,
                ),
                child: Column(
                  children: [
                    if (hasHosts && widget.store.loadWarning != null)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        color: const Color(0xFF33220B),
                        child: Text(
                          widget.store.loadWarning!,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFFFDE68A),
                          ),
                        ),
                      ),
                    Expanded(child: mainArea),
                  ],
                ),
              ),
            ),
            // iPhone Duo Quick Rail in the unused OS status strip:
            // - Folded cover & unfolded horizontal: vertical rail below Wi-Fi/battery & above keyboard.
            // - Unfolded vertical: horizontal rail in the empty top-left strip beside clock/Island.
            if (hasHosts && traits.hasDuoRail)
              Positioned.fromRect(
                rect: traits.duoRailRect!,
                child: _DuoQuickRail(
                  axis: traits.duoRailAxis!,
                  maxSlots: traits.duoRailMaxSlots,
                  isWideSplit: traits.isWideSplit,
                  attentionCount: widget.controller.totalAttentionCount,
                  isTabsActive: traits.isWideSplit ? !_sidebarCollapsed : _drawerOpen,
                  isChatMode: widget.store.prefs.viewMode == SessionViewMode.chat,
                  onToggleSessions: traits.isWideSplit
                      ? () => setState(() => _sidebarCollapsed = !_sidebarCollapsed)
                      : _toggleSessionsDrawer,
                  onToggleViewMode: () {
                    final next =
                        widget.store.prefs.viewMode == SessionViewMode.chat
                            ? SessionViewMode.vt
                            : SessionViewMode.chat;
                    widget.store.updatePrefs((p) => p.copyWith(viewMode: next));
                  },
                  onSendEsc: () => widget.controller.sendRawBytes(const [0x1b]),
                  onSendTab: () => widget.controller.sendRawBytes(const [0x09]),
                  onLongPressInterrupt: () {
                    HapticFeedback.mediumImpact();
                    unawaited(widget.controller.interruptActiveTerminal());
                  },
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Thumb-reachable rail placed strictly inside the unused iPhone Duo status strip:
/// - Vertical rail (folded cover & unfolded horizontal) below Wi-Fi/battery & above keyboard.
/// - Horizontal rail (unfolded vertical) in the empty top-left strip beside clock/Dynamic Island.
///
/// All controls are non-focusable (`canRequestFocus: false`) so tapping them never drops
/// the terminal's soft keyboard, and `^C` requires a deliberate long-press + haptic.
class _DuoQuickRail extends StatelessWidget {
  const _DuoQuickRail({
    required this.axis,
    required this.maxSlots,
    required this.isWideSplit,
    required this.attentionCount,
    required this.isTabsActive,
    required this.isChatMode,
    required this.onToggleSessions,
    required this.onToggleViewMode,
    required this.onSendEsc,
    required this.onSendTab,
    required this.onLongPressInterrupt,
  });

  final DuoRailAxis axis;
  final int maxSlots;
  final bool isWideSplit;
  final int attentionCount;
  final bool isTabsActive;
  final bool isChatMode;
  final VoidCallback onToggleSessions;
  final VoidCallback onToggleViewMode;
  final VoidCallback onSendEsc;
  final VoidCallback onSendTab;
  final VoidCallback onLongPressInterrupt;

  @override
  Widget build(BuildContext context) {
    final isHorizontal = axis == DuoRailAxis.horizontalTop;
    final items = <Widget>[
      // Slot 1: Tabs drawer toggle (folded) OR Sidebar hide/show toggle (unfolded)
      _DuoRailButton(
        icon: isWideSplit
            ? (isTabsActive
                ? Icons.keyboard_double_arrow_left
                : Icons.view_sidebar_outlined)
            : Icons.layers_outlined,
        label: isWideSplit ? (isTabsActive ? 'Hide' : 'List') : 'Tabs',
        active: isTabsActive,
        badgeCount: attentionCount,
        compactHorizontal: isHorizontal,
        onTap: onToggleSessions,
      ),
      if (maxSlots >= 2)
        _DuoRailButton(
          icon: isChatMode ? Icons.terminal : Icons.chat_bubble_outline,
          label: isChatMode ? 'VT' : 'Chat',
          active: isChatMode,
          compactHorizontal: isHorizontal,
          onTap: onToggleViewMode,
        ),
      if (maxSlots >= 3)
        _DuoRailButton(
          icon: Icons.keyboard_return,
          label: 'Esc',
          compactHorizontal: isHorizontal,
          onTap: onSendEsc,
        ),
      if (maxSlots >= 5)
        _DuoRailButton(
          icon: Icons.keyboard_tab,
          label: 'Tab',
          compactHorizontal: isHorizontal,
          onTap: onSendTab,
        ),
      if (maxSlots >= 4)
        _DuoRailButton(
          icon: Icons.stop_circle_outlined,
          label: 'Hold ^C',
          danger: true,
          compactHorizontal: isHorizontal,
          onLongPress: onLongPressInterrupt,
        ),
    ];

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
                    for (int i = 0; i < items.length; i++) ...[
                      if (i > 0) const SizedBox(width: 6),
                      items[i],
                    ],
                  ],
                ),
              )
            : Column(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  for (final w in items) ...[
                    w,
                    const SizedBox(height: 6),
                  ],
                ],
              ),
      ),
    );
  }
}

class _DuoRailButton extends StatelessWidget {
  const _DuoRailButton({
    required this.icon,
    required this.label,
    this.badgeCount = 0,
    this.active = false,
    this.danger = false,
    this.compactHorizontal = false,
    this.onTap,
    this.onLongPress,
  });

  final IconData icon;
  final String label;
  final int badgeCount;
  final bool active;
  final bool danger;
  final bool compactHorizontal;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final bg = danger
        ? const Color(0xFF3F1519)
        : active
            ? const Color(0xFF1A2F4F)
            : const Color(0xFF151A24);
    final border = danger
        ? const Color(0xFF991B1B)
        : active
            ? const Color(0xFF38BDF8)
            : const Color(0xFF252E3F);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        onLongPress: onLongPress,
        child: Container(
          width: compactHorizontal ? 68 : 64,
          height: compactHorizontal ? 46 : 44,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: border),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    icon,
                    size: 17,
                    color: danger
                        ? const Color(0xFFFCA5A5)
                        : active
                            ? const Color(0xFF7DD3FC)
                            : const Color(0xFFD5DCE6),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    label,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 8.5,
                      fontWeight: FontWeight.w700,
                      color: danger
                          ? const Color(0xFFFCA5A5)
                          : const Color(0xFF94A3B8),
                    ),
                  ),
                ],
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
    );
  }
}

class _WelcomeScreen extends StatelessWidget {
  const _WelcomeScreen({
    required this.onPairQr,
    required this.onManualHost,
    required this.onPushDrawer,
    this.warning,
  });

  final VoidCallback onPairQr;
  final VoidCallback onManualHost;
  final VoidCallback onPushDrawer;
  final String? warning;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(24),
          children: [
            Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: const Color(0xFF151A24),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: const Color(0xFF263042)),
                  ),
                  alignment: Alignment.center,
                  child: const Text(
                    '>_',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF4ADE80),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'rawtty',
                        style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFFE8ECF2),
                        ),
                      ),
                      Text(
                        'Native herdr-core terminal by nullhex',
                        style: TextStyle(fontSize: 12, color: Color(0xFF8B98AB)),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 22),
            if (warning != null) ...[
              Container(
                padding: const EdgeInsets.all(12),
                margin: const EdgeInsets.only(bottom: 14),
                decoration: BoxDecoration(
                  color: const Color(0xFF33220B),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFF59E0B)),
                ),
                child: Text(
                  warning!,
                  style: const TextStyle(fontSize: 12, color: Color(0xFFFDE68A)),
                ),
              ),
            ],
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF131822),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFF232C3B)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Connect your first host',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFE8ECF2),
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Run `rawtty pair` on your machine for 1-scan QR enrollment over SSH with hardware-backed keys, or add a host manually with fingerprint verification.',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: Color(0xFF9AA7B8),
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 16),
                  SizedBox(
                    height: 48,
                    child: FilledButton.icon(
                      onPressed: onPairQr,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: const Text('Pair Host via QR'),
                    ),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 44,
                    child: OutlinedButton.icon(
                      onPressed: onManualHost,
                      icon: const Icon(Icons.add),
                      label: const Text('Add Host Manually (TOFU)'),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextButton.icon(
                    onPressed: onPushDrawer,
                    icon: const Icon(Icons.notifications_outlined, size: 17),
                    label: const Text('Push Identity & Notifications'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
