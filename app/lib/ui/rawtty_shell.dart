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
import '../theme/rawtty_theme.dart';
import 'layout_traits.dart';
import 'session_pane.dart';
import 'session_sidebar.dart';
import 'settings_sheet.dart';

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
    if (hosts.isNotEmpty && widget.controller.activeHost == null) {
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

  Future<void> _openSettings() async {
    _scaffoldKey.currentState?.closeDrawer();
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => SettingsScreen(
          store: widget.store,
          onOpenPushDrawer: _openPushDrawer,
        ),
      ),
    );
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
        final theme = RawttyThemePreset.byId(widget.store.prefs.themeId);
        if (!widget.store.loaded) {
          return Scaffold(
            backgroundColor: theme.scaffoldBg,
            body: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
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
            onOpenSettings: _openSettings,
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
          onOpenSettings: _openSettings,
        );

        final Widget mainArea;
        if (!hasHosts) {
          mainArea = _WelcomeScreen(
            theme: theme,
            onPairQr: _openQrPair,
            onManualHost: () => _openManualHost(),
            onPushDrawer: _openPushDrawer,
            onOpenSettings: _openSettings,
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
                    color: theme.scaffoldBg,
                    alignment: Alignment.center,
                    child: Container(
                      width: 2,
                      height: 36,
                      decoration: BoxDecoration(
                        color: theme.borderColor,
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
              backgroundColor: theme.scaffoldBg,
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
                      backgroundColor: theme.sidebarBg,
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
            if (hasHosts && traits.hasDuoRail && widget.store.prefs.showDuoRail)
              Positioned.fromRect(
                rect: traits.duoRailRect!,
                child: _DuoQuickRail(
                  theme: theme,
                  axis: traits.duoRailAxis!,
                  maxSlots: traits.duoRailMaxSlots,
                  isWideSplit: traits.isWideSplit,
                  isConnected: widget.controller.connectionState == 'connected',
                  attentionCount: widget.controller.totalAttentionCount,
                  otherAttentionCount: widget.controller.otherAttentionCount,
                  isTabsActive: traits.isWideSplit ? !_sidebarCollapsed : _drawerOpen,
                  isChatMode: widget.store.prefs.viewMode == SessionViewMode.chat,
                  hasNextTarget:
                      widget.controller.resolveNextTargetTerminalId() != null,
                  hasPreviousTarget:
                      widget.controller.previousLiveTerminalId != null,
                  peakUsagePercent: widget.controller.peakUsagePercent,
                  onToggleSessions: traits.isWideSplit
                      ? () => setState(() => _sidebarCollapsed = !_sidebarCollapsed)
                      : _toggleSessionsDrawer,
                  onJumpNext: () => unawaited(
                    widget.controller.selectNextAttentionOrLiveTerminal(),
                  ),
                  onJumpPrevious: () => unawaited(
                    widget.controller.selectPreviousTerminal(),
                  ),
                  onNewSession: () => unawaited(
                    showNewSessionSheet(context, widget.controller),
                  ),
                  onOpenUsage: () => unawaited(
                    showUsageDetailsSheet(context, widget.store, widget.controller),
                  ),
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
                    if (widget.store.prefs.hapticsEnabled) {
                      HapticFeedback.mediumImpact();
                    }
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
    required this.theme,
    required this.axis,
    required this.maxSlots,
    required this.isWideSplit,
    required this.isConnected,
    required this.attentionCount,
    required this.otherAttentionCount,
    required this.isTabsActive,
    required this.isChatMode,
    required this.hasNextTarget,
    required this.hasPreviousTarget,
    required this.peakUsagePercent,
    required this.onToggleSessions,
    required this.onJumpNext,
    required this.onJumpPrevious,
    required this.onNewSession,
    required this.onOpenUsage,
    required this.onToggleViewMode,
    required this.onSendEsc,
    required this.onSendTab,
    required this.onLongPressInterrupt,
  });

  final RawttyThemePreset theme;
  final DuoRailAxis axis;
  final int maxSlots;
  final bool isWideSplit;
  final bool isConnected;
  final int attentionCount;
  final int otherAttentionCount;
  final bool isTabsActive;
  final bool isChatMode;
  final bool hasNextTarget;
  final bool hasPreviousTarget;
  final int? peakUsagePercent;
  final VoidCallback onToggleSessions;
  final VoidCallback onJumpNext;
  final VoidCallback onJumpPrevious;
  final VoidCallback onNewSession;
  final VoidCallback onOpenUsage;
  final VoidCallback onToggleViewMode;
  final VoidCallback onSendEsc;
  final VoidCallback onSendTab;
  final VoidCallback onLongPressInterrupt;

  @override
  Widget build(BuildContext context) {
    final isHorizontal = axis == DuoRailAxis.horizontalTop;
    final items = <Widget>[];

    if (isWideSplit) {
      // Unfolded Duo (horizontal right rail & vertical top rail): zero duplication with
      // SessionPane header/keybar — dedicated session & workspace shortcuts!
      items.add(
        _DuoRailButton(
          theme: theme,
          icon: isTabsActive
              ? Icons.keyboard_double_arrow_left
              : Icons.view_sidebar_outlined,
          label: isTabsActive ? 'Hide' : 'List',
          active: isTabsActive,
          badgeCount: maxSlots == 1 ? attentionCount : 0,
          compactHorizontal: isHorizontal,
          onTap: onToggleSessions,
        ),
      );
      if (maxSlots >= 2) {
        items.add(
          _DuoRailButton(
            theme: theme,
            icon: otherAttentionCount > 0 ? Icons.bolt : Icons.skip_next_rounded,
            label: otherAttentionCount > 0 ? 'Next !' : 'Next',
            badgeCount: otherAttentionCount,
            accentTint: otherAttentionCount > 0 ? const Color(0xFFF59E0B) : null,
            enabled: hasNextTarget,
            compactHorizontal: isHorizontal,
            onTap: hasNextTarget ? onJumpNext : null,
          ),
        );
      }
      if (maxSlots >= 3) {
        items.add(
          _DuoRailButton(
            theme: theme,
            icon: Icons.swap_horiz,
            label: 'Last',
            enabled: hasPreviousTarget,
            compactHorizontal: isHorizontal,
            onTap: hasPreviousTarget ? onJumpPrevious : null,
          ),
        );
      }
      if (maxSlots >= 4) {
        final peak = peakUsagePercent;
        items.add(
          _DuoRailButton(
            theme: theme,
            icon: Icons.speed,
            label: peak != null ? '$peak%' : 'Usage',
            accentTint: peak != null ? usageMeterColor(peak) : null,
            enabled: isConnected || peak != null,
            compactHorizontal: isHorizontal,
            onTap: (isConnected || peak != null) ? onOpenUsage : null,
          ),
        );
      }
      if (maxSlots >= 5) {
        items.add(
          _DuoRailButton(
            theme: theme,
            icon: Icons.add_box_outlined,
            label: 'New +',
            enabled: isConnected,
            compactHorizontal: isHorizontal,
            onTap: isConnected ? onNewSession : null,
          ),
        );
      }
    } else {
      // Folded cover screen: compact one-handed drawer + quick terminal keys.
      items.add(
        _DuoRailButton(
          theme: theme,
          icon: Icons.layers_outlined,
          label: 'Tabs',
          active: isTabsActive,
          badgeCount: attentionCount,
          compactHorizontal: isHorizontal,
          onTap: onToggleSessions,
        ),
      );
      if (maxSlots >= 2) {
        items.add(
          _DuoRailButton(
            theme: theme,
            icon: isChatMode ? Icons.terminal : Icons.chat_bubble_outline,
            label: isChatMode ? 'VT' : 'Chat',
            active: isChatMode,
            compactHorizontal: isHorizontal,
            onTap: onToggleViewMode,
          ),
        );
      }
      if (maxSlots >= 3) {
        items.add(
          _DuoRailButton(
            theme: theme,
            icon: Icons.keyboard_return,
            label: 'Esc',
            compactHorizontal: isHorizontal,
            onTap: onSendEsc,
          ),
        );
      }
      if (maxSlots >= 5) {
        items.add(
          _DuoRailButton(
            theme: theme,
            icon: Icons.keyboard_tab,
            label: 'Tab',
            compactHorizontal: isHorizontal,
            onTap: onSendTab,
          ),
        );
      }
      if (maxSlots >= 4) {
        items.add(
          _DuoRailButton(
            theme: theme,
            icon: Icons.stop_circle_outlined,
            label: 'Hold ^C',
            danger: true,
            compactHorizontal: isHorizontal,
            onLongPress: onLongPressInterrupt,
          ),
        );
      }
    }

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
    required this.theme,
    required this.icon,
    required this.label,
    this.badgeCount = 0,
    this.active = false,
    this.danger = false,
    this.enabled = true,
    this.accentTint,
    this.compactHorizontal = false,
    this.onTap,
    this.onLongPress,
  });

  final RawttyThemePreset theme;
  final IconData icon;
  final String label;
  final int badgeCount;
  final bool active;
  final bool danger;
  final bool enabled;
  final Color? accentTint;
  final bool compactHorizontal;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final tint = accentTint;
    final bg = danger
        ? const Color(0xFF3F1519)
        : tint != null
            ? tint.withValues(alpha: 0.16)
            : active
                ? theme.accentColor.withValues(alpha: 0.22)
                : theme.surfaceBg;
    final border = danger
        ? const Color(0xFF991B1B)
        : tint != null
            ? tint.withValues(alpha: 0.65)
            : active
                ? theme.accentColor
                : theme.borderColor;
    final iconColor = danger
        ? const Color(0xFFFCA5A5)
        : tint ?? (active ? theme.accentColor : theme.textPrimary);
    final labelColor = danger
        ? const Color(0xFFFCA5A5)
        : tint ?? (active ? theme.accentColor : theme.textMuted);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      child: Opacity(
        opacity: enabled ? 1.0 : 0.42,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? onTap : null,
          onLongPress: enabled ? onLongPress : null,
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
                    Icon(icon, size: 17, color: iconColor),
                    const SizedBox(height: 1),
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 8.5,
                        fontWeight: FontWeight.w700,
                        color: labelColor,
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
      ),
    );
  }
}

class _WelcomeScreen extends StatelessWidget {
  const _WelcomeScreen({
    required this.theme,
    required this.onPairQr,
    required this.onManualHost,
    required this.onPushDrawer,
    required this.onOpenSettings,
    this.warning,
  });

  final RawttyThemePreset theme;
  final VoidCallback onPairQr;
  final VoidCallback onManualHost;
  final VoidCallback onPushDrawer;
  final VoidCallback onOpenSettings;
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
                    color: theme.surfaceBg,
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: theme.borderColor),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    '>_',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: theme.secondaryAccent,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'rawtty',
                        style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          color: theme.textPrimary,
                        ),
                      ),
                      Text(
                        'Native herdr-core terminal by nullhex',
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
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
                color: theme.surfaceBg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: theme.borderColor),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Connect your first host',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: theme.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Run `rawtty pair` on your machine for 1-scan QR enrollment over SSH with hardware-backed keys, or add a host manually with fingerprint verification.',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: theme.textMuted,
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
                    onPressed: onOpenSettings,
                    icon: const Icon(Icons.tune, size: 17),
                    label: const Text('Appearance & Terminal Settings'),
                  ),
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
