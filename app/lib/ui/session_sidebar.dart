import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/rust_bridge.dart';
import '../state/host_controller.dart';
import '../storage/app_state_store.dart';
import '../theme/rawtty_theme.dart';
import 'changes_sheet.dart';

/// Polished Sessions sidebar / drawer featuring:
/// - Host switcher + connection health + QR Pair / Manual Host / New Session / Push settings
/// - Segmented filter: Agents | Terminals | All (with live counts)
/// - Toggleable Spaces grouping (from `doc.get("herdr-app")`)
/// - Status-aware sorting: Attention (blocked/stopped first) | Busy | Recent | Name
class SessionSidebar extends StatelessWidget {
  const SessionSidebar({
    super.key,
    required this.store,
    required this.controller,
    required this.onSelectTerminal,
    required this.onOpenQrPair,
    required this.onOpenManualHost,
    required this.onOpenPushDrawer,
    required this.onOpenSettings,
    this.isInDrawer = false,
    this.onCollapseSidebar,
  });

  final AppStateStore store;
  final HostController controller;
  final void Function(String terminalId) onSelectTerminal;
  final VoidCallback onOpenQrPair;
  final void Function([SavedHost? existing]) onOpenManualHost;
  final VoidCallback onOpenPushDrawer;
  final VoidCallback onOpenSettings;
  final bool isInDrawer;
  final VoidCallback? onCollapseSidebar;

  Future<void> _interrupt(BuildContext context, String terminalId) =>
      _tellIfFailed(context, 'Could not interrupt the session', () async {
        if (await controller.interruptTerminal(terminalId) == 'offline') {
          throw 'Not connected to the host.';
        }
      });

  Future<void> _kill(BuildContext context, String terminalId) => _tellIfFailed(
    context,
    'Could not end the session',
    () => controller.killTerminal(terminalId),
  );

  Future<void> _tellIfFailed(
    BuildContext context,
    String failure,
    Future<void> Function() action,
  ) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await action();
    } catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text('$failure: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([store, controller]),
      builder: (context, _) {
        final prefs = store.prefs;
        final theme = RawttyThemePreset.byId(prefs.themeId);
        final liveTerms =
            controller.terminals.where(SessionClassifier.isLive).toList();
        final agentCount = liveTerms.where(SessionClassifier.isAgent).length;
        final termCount = liveTerms.length - agentCount;
        final visible = controller.visibleTerminals;
        final groups = controller.visibleSpaceGroups;

        return Container(
          color: theme.sidebarBg,
          child: Column(
            children: [
              _HostHeader(
                theme: theme,
                store: store,
                controller: controller,
                onOpenQrPair: onOpenQrPair,
                onOpenManualHost: onOpenManualHost,
                onOpenPushDrawer: onOpenPushDrawer,
                onOpenSettings: onOpenSettings,
                onNewSession: () => showNewSessionSheet(context, controller),
                onCollapseSidebar: isInDrawer ? null : onCollapseSidebar,
              ),
              Divider(height: 1, color: theme.borderColor),
              // Filter bar: Agents | Terminals | All
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
                child: Row(
                  children: [
                    _FilterChipBtn(
                      label: 'Agents',
                      count: agentCount,
                      selected: prefs.filterMode == SessionFilterMode.agents,
                      theme: theme,
                      onTap: () => store.updatePrefs(
                        (p) => p.copyWith(filterMode: SessionFilterMode.agents),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _FilterChipBtn(
                      label: 'Terms',
                      count: termCount,
                      selected: prefs.filterMode == SessionFilterMode.terminals,
                      theme: theme,
                      onTap: () => store.updatePrefs(
                        (p) => p.copyWith(filterMode: SessionFilterMode.terminals),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _FilterChipBtn(
                      label: 'All',
                      count: liveTerms.length,
                      selected: prefs.filterMode == SessionFilterMode.all,
                      theme: theme,
                      onTap: () => store.updatePrefs(
                        (p) => p.copyWith(filterMode: SessionFilterMode.all),
                      ),
                    ),
                    const Spacer(),
                    Tooltip(
                      message: 'Search all sessions',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => showSessionSearchSheet(
                          context,
                          store,
                          controller,
                          onSelectTerminal,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                          child: Icon(Icons.search, size: 17, color: theme.textMuted),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // Spaces toggle + Sort selector
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                child: Row(
                  children: [
                    GestureDetector(
                      onTap: () => store.updatePrefs(
                        (p) => p.copyWith(showSpaces: !p.showSpaces),
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: prefs.showSpaces
                              ? theme.accentColor.withValues(alpha: 0.16)
                              : theme.surfaceBg,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: prefs.showSpaces
                                ? theme.accentColor
                                : theme.borderColor,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.workspaces_outline,
                              size: 13,
                              color: prefs.showSpaces
                                  ? theme.accentColor
                                  : theme.textMuted,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              'Spaces',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: prefs.showSpaces
                                    ? theme.accentColor
                                    : theme.textMuted,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _SortPill(
                              label: 'Attention',
                              selected: prefs.sortMode == SessionSortMode.attention,
                              theme: theme,
                              onTap: () => store.updatePrefs(
                                (p) => p.copyWith(sortMode: SessionSortMode.attention),
                              ),
                            ),
                            const SizedBox(width: 4),
                            _SortPill(
                              label: 'Busy',
                              selected: prefs.sortMode == SessionSortMode.busy,
                              theme: theme,
                              onTap: () => store.updatePrefs(
                                (p) => p.copyWith(sortMode: SessionSortMode.busy),
                              ),
                            ),
                            const SizedBox(width: 4),
                            _SortPill(
                              label: 'Recent',
                              selected: prefs.sortMode == SessionSortMode.recent,
                              theme: theme,
                              onTap: () => store.updatePrefs(
                                (p) => p.copyWith(sortMode: SessionSortMode.recent),
                              ),
                            ),
                            const SizedBox(width: 4),
                            _SortPill(
                              label: 'A-Z',
                              selected: prefs.sortMode == SessionSortMode.name,
                              theme: theme,
                              onTap: () => store.updatePrefs(
                                (p) => p.copyWith(sortMode: SessionSortMode.name),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: theme.borderColor),
              Expanded(
                child: _buildListBody(context, visible, groups, prefs, theme),
              ),
              if (controller.connectionState == 'connected' ||
                  controller.usageSnapshot != null)
                _UsageFooterBar(
                  theme: theme,
                  store: store,
                  controller: controller,
                  inDrawer: isInDrawer,
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildListBody(
    BuildContext context,
    List<HostTerminalInfo> visible,
    List<SessionSpaceGroup> groups,
    AppPreferences prefs,
    RawttyThemePreset theme,
  ) {
    if (store.hosts.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.terminal, size: 36, color: Color(0xFF475569)),
              const SizedBox(height: 10),
              const Text(
                'No hosts paired yet',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFFE6EAF0),
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'Run `rawtty pair` on your machine or add an SSH host.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: Color(0xFF8B98AB)),
              ),
              const SizedBox(height: 14),
              FilledButton.icon(
                onPressed: onOpenQrPair,
                icon: const Icon(Icons.qr_code_scanner, size: 16),
                label: const Text('Pair with QR'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () => onOpenManualHost(),
                icon: const Icon(Icons.add, size: 16),
                label: const Text('Add Manually'),
              ),
            ],
          ),
        ),
      );
    }

    if (visible.isEmpty) {
      final offline = controller.connectionState != 'connected';
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                offline
                    ? controller.connectionDetail.isNotEmpty
                        ? controller.connectionDetail
                        : 'Connecting...'
                    : 'No matching sessions',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12, color: Color(0xFF8B98AB)),
              ),
              if (offline) ...[
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: controller.retryConnection,
                  icon: const Icon(Icons.refresh, size: 15),
                  label: const Text('Retry'),
                ),
              ],
            ],
          ),
        ),
      );
    }

    if (!prefs.showSpaces) {
      return ListView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        itemCount: visible.length,
        itemBuilder: (context, i) => _SessionTile(
          theme: theme,
          term: visible[i],
          selected: visible[i].address == controller.selectedTerminalId,
          pinned: controller.isTerminalPinned(visible[i].address),
          swipe: !isInDrawer,
          onTap: () => onSelectTerminal(visible[i].address),
          onTogglePin: () => controller.togglePinTerminal(visible[i].address),
          onMarkRead: () => controller.markTerminalRead(visible[i].address),
          onInterrupt: () => unawaited(_interrupt(context, visible[i].address)),
          onKill: () => unawaited(_kill(context, visible[i].address)),
          onShowChanges: () => showChangesSheet(context, theme, controller, visible[i]),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      itemCount: groups.length,
      itemBuilder: (context, gi) {
        final g = groups[gi];
        final isPinnedGroup = g.id == '__pinned__';
        final collapsed = prefs.collapsedSpaces.contains(g.id);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              onTap: () {
                final next = Set<String>.from(prefs.collapsedSpaces);
                if (collapsed) {
                  next.remove(g.id);
                } else {
                  next.add(g.id);
                }
                store.updatePrefs((p) => p.copyWith(collapsedSpaces: next));
              },
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Row(
                  children: [
                    Icon(
                      collapsed ? Icons.chevron_right : Icons.expand_more,
                      size: 15,
                      color: isPinnedGroup
                          ? theme.accentColor
                          : const Color(0xFF64748B),
                    ),
                    const SizedBox(width: 4),
                    if (isPinnedGroup) ...[
                      Icon(
                        Icons.push_pin,
                        size: 11,
                        color: theme.accentColor,
                      ),
                      const SizedBox(width: 4),
                    ],
                    Expanded(
                      child: Text(
                        g.name.toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.8,
                          color: isPinnedGroup
                              ? theme.accentColor
                              : const Color(0xFF8B98AB),
                        ),
                      ),
                    ),
                    if (g.attentionCount > 0)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        margin: const EdgeInsets.only(right: 6),
                        decoration: BoxDecoration(
                          color: const Color(0xFF7F1D1D),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          '${g.attentionCount}',
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFFFCA5A5),
                          ),
                        ),
                      ),
                    Text(
                      '${g.terminals.length}',
                      style: const TextStyle(
                        fontSize: 10,
                        color: Color(0xFF64748B),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (!collapsed)
              ...g.terminals.map(
                (t) => _SessionTile(
                  theme: theme,
                  term: t,
                  selected: t.address == controller.selectedTerminalId,
                  pinned: controller.isTerminalPinned(t.address),
                  swipe: !isInDrawer,
                  onTap: () => onSelectTerminal(t.address),
                  onTogglePin: () => controller.togglePinTerminal(t.address),
                  onMarkRead: () => controller.markTerminalRead(t.address),
                  onInterrupt: () => unawaited(_interrupt(context, t.address)),
                  onKill: () => unawaited(_kill(context, t.address)),
                  onShowChanges: () => showChangesSheet(context, theme, controller, t),
                ),
              ),
            const SizedBox(height: 4),
          ],
        );
      },
    );
  }

}

/// Theme-aware color scale for AI provider quota meters.
Color usageMeterColor(int pct) {
  if (pct >= 85) return const Color(0xFFF43F5E);
  if (pct >= 65) return const Color(0xFFF59E0B);
  return const Color(0xFF22C55E);
}

String _formatUsageReset(HostUsageWindow w) {
  if (w.resetLabel != null && w.resetLabel!.trim().isNotEmpty) {
    return 'resets ${w.resetLabel!.trim()}';
  }
  final dt = w.resetAt;
  if (dt == null) return '';
  final diff = dt.toLocal().difference(DateTime.now());
  if (diff.isNegative) return 'resetting';
  if (diff.inDays >= 1) {
    final h = diff.inHours % 24;
    return h > 0 ? 'in ${diff.inDays}d ${h}h' : 'in ${diff.inDays}d';
  }
  if (diff.inHours >= 1) {
    final m = diff.inMinutes % 60;
    return m > 0 ? 'in ${diff.inHours}h ${m}m' : 'in ${diff.inHours}h';
  }
  return 'in ${diff.inMinutes.clamp(1, 59)}m';
}

String _formatUsageAge(DateTime? updatedAt) {
  if (updatedAt == null) return '';
  final diff = DateTime.now().difference(updatedAt);
  if (diff.inSeconds < 60) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
  return '${diff.inHours}h ago';
}

/// Opens the New Session modal sheet from either the sidebar header or unfolded Duo quick rail.
Future<void> showNewSessionSheet(
  BuildContext context,
  HostController controller,
) async {
  if (controller.connectionState != 'connected') return;
  List<RemoteTemplateInfo> templates = const [];
  try {
    templates = await controller.listTemplates();
  } catch (_) {}
  if (!context.mounted) return;

  final messenger = ScaffoldMessenger.maybeOf(context);
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF151922),
    builder: (ctx) => _NewSessionSheetBody(
      controller: controller,
      templates: templates,
      messenger: messenger,
    ),
  );
}

class _NewSessionSheetBody extends StatefulWidget {
  const _NewSessionSheetBody({
    required this.controller,
    required this.templates,
    this.messenger,
  });

  final HostController controller;
  final List<RemoteTemplateInfo> templates;
  final ScaffoldMessengerState? messenger;

  @override
  State<_NewSessionSheetBody> createState() => _NewSessionSheetBodyState();
}

class _NewSessionSheetBodyState extends State<_NewSessionSheetBody> {
  final TextEditingController _cmdCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _cwdCtrl = TextEditingController();

  @override
  void dispose() {
    _cmdCtrl.dispose();
    _nameCtrl.dispose();
    _cwdCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'New Session',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: Color(0xFFE6EAF0),
            ),
          ),
          if (widget.templates.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: widget.templates
                  .map(
                    (tpl) => ActionChip(
                      label: Text(tpl.name),
                      onPressed: () {
                        _cmdCtrl.text = tpl.name;
                      },
                    ),
                  )
                  .toList(),
            ),
          ],
          const SizedBox(height: 10),
          TextField(
            controller: _cmdCtrl,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(
              fontFamily: 'monospace',
              color: Color(0xFFE6EAF0),
              fontSize: 13,
            ),
            decoration: const InputDecoration(
              labelText: 'Template or Command (blank = shell)',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _nameCtrl,
                  autocorrect: false,
                  style: const TextStyle(
                    color: Color(0xFFE6EAF0),
                    fontSize: 13,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Name (optional)',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _cwdCtrl,
                  autocorrect: false,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    color: Color(0xFFE6EAF0),
                    fontSize: 12,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Working dir (optional)',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () async {
              final cmd = _cmdCtrl.text.trim();
              final name = _nameCtrl.text.trim();
              final cwd = _cwdCtrl.text.trim();
              Navigator.of(context).pop();
              try {
                await widget.controller.createNewTerminal(
                  commandOrTemplate: cmd,
                  name: name.isEmpty ? null : name,
                  cwd: cwd.isEmpty ? null : cwd,
                );
              } catch (e) {
                widget.messenger?.showSnackBar(
                  SnackBar(content: Text('Failed to start session: $e')),
                );
              }
            },
            icon: const Icon(Icons.play_arrow),
            label: const Text('Start Session'),
          ),
        ],
      ),
    );
  }
}

/// Search over the names and recent text of every live session; a tap on a result opens
/// that session.
Future<void> showSessionSearchSheet(
  BuildContext context,
  AppStateStore store,
  HostController controller,
  void Function(String terminalId) onSelectTerminal,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => _SessionSearchSheet(
      theme: RawttyThemePreset.byId(store.prefs.themeId),
      controller: controller,
      onSelectTerminal: onSelectTerminal,
    ),
  );
}

class _SessionSearchSheet extends StatefulWidget {
  const _SessionSearchSheet({
    required this.theme,
    required this.controller,
    required this.onSelectTerminal,
  });

  final RawttyThemePreset theme;
  final HostController controller;
  final void Function(String terminalId) onSelectTerminal;

  @override
  State<_SessionSearchSheet> createState() => _SessionSearchSheetState();
}

class _SessionSearchSheetState extends State<_SessionSearchSheet> {
  ({List<SessionSearchHit> hits, int unread})? _result;
  bool _searching = false;
  int _run = 0;

  Future<void> _search(String query) async {
    if (query.trim().isEmpty) return;
    final run = ++_run;
    setState(() => _searching = true);
    final result = await widget.controller.searchSessions(query);
    // A newer search owns the list.
    if (!mounted || run != _run) return;
    setState(() {
      _result = result;
      _searching = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final result = _result;
    final muted = TextStyle(fontSize: 12, color: theme.textMuted);
    return Container(
      decoration: BoxDecoration(
        color: theme.surfaceBg,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        border: Border(top: BorderSide(color: theme.borderColor)),
      ),
      padding: EdgeInsets.fromLTRB(
        16,
        12,
        16,
        12 +
            math.max(
              MediaQuery.viewPaddingOf(context).bottom,
              MediaQuery.viewInsetsOf(context).bottom,
            ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            autofocus: true,
            textInputAction: TextInputAction.search,
            onSubmitted: _search,
            style: TextStyle(fontSize: 14, color: theme.textPrimary),
            decoration: InputDecoration(
              isDense: true,
              hintText: 'Search names and recent text of all sessions',
              hintStyle: TextStyle(fontSize: 13, color: theme.textMuted),
              prefixIcon: Icon(Icons.search, size: 18, color: theme.textMuted),
            ),
          ),
          const SizedBox(height: 8),
          if (_searching)
            Text('Searching…', style: muted)
          else if (result != null) ...[
            if (result.hits.isEmpty) Text('No session matches.', style: muted),
            if (result.unread > 0)
              Text(
                result.unread == 1
                    ? '1 session could not be read.'
                    : '${result.unread} sessions could not be read.',
                style: muted,
              ),
          ],
          if (!_searching && result != null)
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: result.hits.length,
                itemBuilder: (_, i) {
                  final hit = result.hits[i];
                  // The most recent matches say the most about where the session is now.
                  final shown = hit.lines.length > 3
                      ? hit.lines.sublist(hit.lines.length - 3)
                      : hit.lines;
                  return InkWell(
                    onTap: () {
                      Navigator.of(context).pop();
                      widget.onSelectTerminal(hit.terminal.address);
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  SessionClassifier.displayTitle(hit.terminal),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    color: theme.textPrimary,
                                  ),
                                ),
                              ),
                              if (hit.lines.length > 3)
                                Text('${hit.lines.length} lines', style: muted),
                            ],
                          ),
                          for (final line in shown)
                            Text(
                              line,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: muted,
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// Opens a live AI Provider Quota sheet (accessible even when the sidebar is hidden).
Future<void> showUsageDetailsSheet(
  BuildContext context,
  AppStateStore store,
  HostController controller,
) async {
  if (controller.usageSnapshot == null &&
      controller.connectionState == 'connected' &&
      !controller.refreshingUsage) {
    unawaited(controller.refreshUsage(forceRefresh: true));
  }
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    // Above an open keyboard the sheet can reach the top: keep it clear of the status strips.
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) {
      return ListenableBuilder(
        listenable: Listenable.merge([store, controller]),
        builder: (ctx, _) {
          final theme = RawttyThemePreset.byId(store.prefs.themeId);
          final snap = controller.usageSnapshot;
          final hidden = store.prefs.hiddenUsageProviders;
          final refreshing = controller.refreshingUsage;
          final bottomSafe = MediaQuery.viewPaddingOf(ctx).bottom;
          final kbInset = MediaQuery.viewInsetsOf(ctx).bottom;

          return Container(
            decoration: BoxDecoration(
              color: theme.surfaceBg,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
              border: Border(top: BorderSide(color: theme.borderColor)),
            ),
            padding: EdgeInsets.fromLTRB(
              16,
              14,
              16,
              16 + math.max(bottomSafe, kbInset),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.speed, size: 18, color: theme.accentColor),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'AI Provider Usage',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: theme.textPrimary,
                            ),
                          ),
                          Text(
                            snap != null
                                ? (_formatUsageAge(snap.updatedAt).isNotEmpty
                                    ? 'Updated ${_formatUsageAge(snap.updatedAt)} on ${controller.coreName}'
                                    : 'Cached on ${controller.coreName}')
                                : (refreshing
                                    ? 'Checking providers on ${controller.coreName}...'
                                    : 'No usage data cached yet'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: theme.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    TextButton.icon(
                      onPressed: (refreshing ||
                              controller.connectionState != 'connected')
                          ? null
                          : () => unawaited(
                                controller.refreshUsage(forceRefresh: true),
                              ),
                      icon: refreshing
                          ? const SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(strokeWidth: 1.8),
                            )
                          : Icon(Icons.refresh, size: 15, color: theme.accentColor),
                      label: Text(
                        refreshing ? 'Checking…' : 'Refresh',
                        style: TextStyle(fontSize: 12, color: theme.accentColor),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (snap == null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                      controller.connectionState != 'connected'
                          ? 'Connect to your host to load AI quota usage.'
                          : (refreshing
                              ? 'Reading Gemini, Claude, Codex, and Muse quotas...'
                              : 'Run `rawtty usage --publish` on your host or tap Refresh.'),
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: theme.textMuted),
                    ),
                  )
                else
                  // Flexible: above an open keyboard the list takes the height left and scrolls.
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 360),
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final p in snap.providers) ...[
                              Container(
                                margin: const EdgeInsets.only(bottom: 10),
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: theme.scaffoldBg,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: theme.borderColor),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _UsageProviderHeader(
                                      provider: p,
                                      hidden: hidden.contains(p.id),
                                      theme: theme,
                                      fontSize: 12.5,
                                      onToggle: () => _toggleUsageProvider(store, p.id),
                                    ),
                                    // The sheet is the full view: a provider hidden from the
                                    // sidebar keeps its figures here.
                                    for (final w in p.windows) ...[
                                      _UsageWindowRow(
                                        window: w,
                                        theme: theme,
                                        resetMaxWidth: 110,
                                      ),
                                      const SizedBox(height: 4),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      );
    },
  );
}

void _toggleUsageProvider(AppStateStore store, String id) {
  store.updatePrefs((p) {
    final next = Set<String>.from(p.hiddenUsageProviders);
    if (!next.remove(id)) next.add(id);
    return p.copyWith(hiddenUsageProviders: next);
  });
}

/// A provider's name and the eye that picks whether it shows in the sidebar's quota row and
/// counts towards the rail's peak figure. The whole row is the tap target.
class _UsageProviderHeader extends StatelessWidget {
  const _UsageProviderHeader({
    required this.provider,
    required this.hidden,
    required this.theme,
    required this.fontSize,
    required this.onToggle,
  });

  final HostUsageProvider provider;
  final bool hidden;
  final RawttyThemePreset theme;
  final double fontSize;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: hidden
          ? 'Show ${provider.name} in the sidebar'
          : 'Hide ${provider.name} from the sidebar',
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onToggle,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  provider.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: fontSize,
                    fontWeight: FontWeight.w700,
                    color: hidden ? theme.textMuted : theme.textPrimary,
                  ),
                ),
              ),
              Icon(
                hidden ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                size: 15,
                color: hidden ? theme.textMuted : theme.accentColor,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UsageWindowRow extends StatelessWidget {
  const _UsageWindowRow({
    required this.window,
    required this.theme,
    this.resetMaxWidth = 74,
  });

  final HostUsageWindow window;
  final RawttyThemePreset theme;
  final double resetMaxWidth;

  @override
  Widget build(BuildContext context) {
    final resetText = _formatUsageReset(window);
    final col = usageMeterColor(window.usedPercent);
    return Row(
      children: [
        SizedBox(
          width: 30,
          child: Text(
            window.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 10,
              color: theme.textMuted,
            ),
          ),
        ),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: (window.usedPercent / 100.0).clamp(0.0, 1.0),
              minHeight: 5,
              backgroundColor: theme.surfaceAltBg,
              valueColor: AlwaysStoppedAnimation(col),
            ),
          ),
        ),
        const SizedBox(width: 6),
        SizedBox(
          width: 34,
          child: Text(
            '${window.usedPercent}%',
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 10,
              fontWeight: FontWeight.w700,
              color: col,
            ),
          ),
        ),
        if (resetText.isNotEmpty) ...[
          const SizedBox(width: 5),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: resetMaxWidth),
            child: Text(
              resetText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 9.5,
                color: theme.textMuted,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _HostHeader extends StatelessWidget {
  const _HostHeader({
    required this.theme,
    required this.store,
    required this.controller,
    required this.onOpenQrPair,
    required this.onOpenManualHost,
    required this.onOpenPushDrawer,
    required this.onOpenSettings,
    required this.onNewSession,
    this.onCollapseSidebar,
  });

  final RawttyThemePreset theme;
  final AppStateStore store;
  final HostController controller;
  final VoidCallback onOpenQrPair;
  final void Function([SavedHost? existing]) onOpenManualHost;
  final VoidCallback onOpenPushDrawer;
  final VoidCallback onOpenSettings;
  final VoidCallback onNewSession;
  final VoidCallback? onCollapseSidebar;

  Color _dotColor(String state) {
    switch (state) {
      case 'connected':
        return const Color(0xFF22C55E);
      case 'connecting':
      case 'reconnecting':
        return const Color(0xFFF59E0B);
      case 'auth_failed':
      case 'host_key_mismatch':
        return const Color(0xFFEF4444);
      default:
        return const Color(0xFF64748B);
    }
  }

  Future<void> _confirmDeleteHost(BuildContext context, SavedHost target) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF151922),
        title: Text('Remove ${target.name}?'),
        content: const Text(
          'This removes the saved host and deletes its SSH private key from this device. '
          'You can re-pair anytime with `rawtty pair`.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (controller.activeHost?.id == target.id) {
      await controller.disconnectActiveHost();
    }
    try {
      await store.deleteHost(target.id);
    } catch (e) {
      messenger?.showSnackBar(
        SnackBar(content: Text('Could not fully remove ${target.name}: $e')),
      );
    }
    if (store.hosts.isNotEmpty && controller.activeHost == null) {
      unawaited(controller.selectHost(store.hosts.first));
    }
  }

  @override
  Widget build(BuildContext context) {
    final host = controller.activeHost;
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: _dotColor(controller.connectionState),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: PopupMenuButton<String>(
              padding: EdgeInsets.zero,
              color: const Color(0xFF171D28),
              onSelected: (val) {
                if (val == '__pair__') {
                  onOpenQrPair();
                } else if (val == '__manual__') {
                  onOpenManualHost();
                } else if (val.startsWith('edit:')) {
                  final id = val.substring(5);
                  final h = store.hostById(id);
                  if (h != null) onOpenManualHost(h);
                } else if (val.startsWith('del:')) {
                  final id = val.substring(4);
                  final targetHost = store.hostById(id);
                  if (targetHost != null) {
                    unawaited(_confirmDeleteHost(context, targetHost));
                  }
                } else {
                  final h = store.hostById(val);
                  if (h != null) unawaited(controller.selectHost(h));
                }
              },
              itemBuilder: (ctx) => [
                for (final h in store.hosts)
                  PopupMenuItem(
                    value: h.id,
                    child: Row(
                      children: [
                        Icon(
                          h.needsRepair
                              ? Icons.warning_amber_rounded
                              : Icons.dns_outlined,
                          size: 15,
                          color: h.needsRepair
                              ? const Color(0xFFF59E0B)
                              : const Color(0xFF7DD3FC),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            h.needsRepair ? '${h.name} (Re-pair)' : h.name,
                            style: const TextStyle(color: Color(0xFFE6EAF0)),
                          ),
                        ),
                      ],
                    ),
                  ),
                const PopupMenuDivider(),
                const PopupMenuItem(
                  value: '__pair__',
                  child: Row(
                    children: [
                      Icon(Icons.qr_code_scanner, size: 16, color: Color(0xFF4ADE80)),
                      SizedBox(width: 8),
                      Text('Pair Host via QR', style: TextStyle(color: Color(0xFFE6EAF0))),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: '__manual__',
                  child: Row(
                    children: [
                      Icon(Icons.add, size: 16, color: Color(0xFF7DD3FC)),
                      SizedBox(width: 8),
                      Text('Add Host Manually', style: TextStyle(color: Color(0xFFE6EAF0))),
                    ],
                  ),
                ),
                if (host != null) ...[
                  PopupMenuItem(
                    value: 'edit:${host.id}',
                    child: const Row(
                      children: [
                        Icon(Icons.edit_outlined, size: 16, color: Color(0xFF9AA7B8)),
                        SizedBox(width: 8),
                        Text('Edit Current Host', style: TextStyle(color: Color(0xFFE6EAF0))),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'del:${host.id}',
                    child: const Row(
                      children: [
                        Icon(Icons.delete_outline, size: 16, color: Color(0xFFF87171)),
                        SizedBox(width: 8),
                        Text('Remove Current Host', style: TextStyle(color: Color(0xFFFCA5A5))),
                      ],
                    ),
                  ),
                ],
              ],
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          host?.name ?? 'rawtty',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: theme.textPrimary,
                          ),
                        ),
                        if (controller.connectionRoute.isNotEmpty)
                          Text(
                            controller.connectionRoute,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 9.5,
                              color: theme.textMuted,
                            ),
                          ),
                      ],
                    ),
                  ),
                  Icon(Icons.unfold_more, size: 16, color: theme.textMuted),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: 'New Session',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 32),
            onPressed: controller.connectionState == 'connected'
                ? onNewSession
                : null,
            icon: Icon(Icons.add_box_outlined, size: 18, color: theme.textMuted),
          ),
          IconButton(
            tooltip: 'Settings',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 32),
            onPressed: onOpenSettings,
            icon: Icon(Icons.tune, size: 17, color: theme.textMuted),
          ),
          IconButton(
            tooltip: 'Push & Identity',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 32),
            onPressed: onOpenPushDrawer,
            icon: Icon(Icons.notifications_outlined, size: 17, color: theme.textMuted),
          ),
          if (onCollapseSidebar != null)
            IconButton(
              tooltip: 'Hide session list',
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 32),
              onPressed: onCollapseSidebar,
              icon: Icon(
                Icons.keyboard_double_arrow_left,
                size: 18,
                color: theme.textMuted,
              ),
            ),
        ],
      ),
    );
  }
}

/// Compact live AI provider usage bar pinned at the bottom of the sessions sidebar/drawer.
/// Collapsed: single dense row of color-coded quota pills (`Gemini 10%/32%`, `Claude 83%`, `Codex 7%`).
/// Expanded: progress bars per window with reset countdowns and 1-tap Refresh. Tapping a
/// provider's name there hides it from the collapsed row, or shows it again.
class _UsageFooterBar extends StatefulWidget {
  const _UsageFooterBar({
    required this.theme,
    required this.store,
    required this.controller,
    required this.inDrawer,
  });

  final RawttyThemePreset theme;
  final AppStateStore store;
  final HostController controller;
  final bool inDrawer;

  @override
  State<_UsageFooterBar> createState() => _UsageFooterBarState();
}

class _UsageFooterBarState extends State<_UsageFooterBar> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final snap = widget.controller.usageSnapshot;
    final hidden = widget.store.prefs.hiddenUsageProviders;
    final shown = snap == null
        ? const <HostUsageProvider>[]
        : [
            for (final p in snap.providers)
              if (!hidden.contains(p.id)) p,
          ];
    final refreshing = widget.controller.refreshingUsage;
    final kbOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final bottomSafe =
        (widget.inDrawer || kbOpen) ? 0.0 : MediaQuery.viewPaddingOf(context).bottom;

    return Container(
      decoration: BoxDecoration(
        color: theme.surfaceBg,
        border: Border(top: BorderSide(color: theme.borderColor)),
      ),
      padding: EdgeInsets.only(bottom: bottomSafe),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_expanded && snap != null)
            Container(
              constraints: const BoxConstraints(maxHeight: 220),
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
              decoration: BoxDecoration(
                color: theme.scaffoldBg,
                border: Border(bottom: BorderSide(color: theme.borderColor, width: 0.5)),
              ),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            _formatUsageAge(snap.updatedAt).isNotEmpty
                                ? 'QUOTA · ${_formatUsageAge(snap.updatedAt)}'
                                : 'QUOTA',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.7,
                              color: theme.textMuted,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        GestureDetector(
                          onTap: refreshing
                              ? null
                              : () => unawaited(
                                    widget.controller.refreshUsage(forceRefresh: true),
                                  ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (refreshing)
                                const SizedBox(
                                  width: 11,
                                  height: 11,
                                  child: CircularProgressIndicator(strokeWidth: 1.5),
                                )
                              else
                                Icon(Icons.refresh, size: 13, color: theme.accentColor),
                              const SizedBox(width: 4),
                              Text(
                                refreshing ? 'Checking…' : 'Refresh',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: theme.accentColor,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    for (final p in snap.providers) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 7),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _UsageProviderHeader(
                              provider: p,
                              hidden: hidden.contains(p.id),
                              theme: theme,
                              fontSize: 11,
                              onToggle: () => _toggleUsageProvider(widget.store, p.id),
                            ),
                            if (!hidden.contains(p.id))
                              for (final w in p.windows) ...[
                                _UsageWindowRow(
                                  window: w,
                                  theme: theme,
                                  resetMaxWidth: 74,
                                ),
                                const SizedBox(height: 3),
                              ],
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              if (snap == null) {
                unawaited(widget.controller.refreshUsage(forceRefresh: true));
              } else {
                setState(() => _expanded = !_expanded);
              }
            },
            child: Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: [
                  if (snap == null) ...[
                    Icon(Icons.speed, size: 13, color: theme.textMuted),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        refreshing ? 'Loading usage…' : 'AI Usage · tap to load',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10.5, color: theme.textMuted),
                      ),
                    ),
                    if (refreshing)
                      const SizedBox(
                        width: 11,
                        height: 11,
                        child: CircularProgressIndicator(strokeWidth: 1.5),
                      )
                    else
                      Icon(Icons.refresh, size: 13, color: theme.textMuted),
                  ] else ...[
                    Expanded(
                      child: shown.isEmpty
                          ? Text(
                              'AI Usage · all hidden',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 10.5, color: theme.textMuted),
                            )
                          : SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  for (final p in shown) ...[
                                    _UsageMiniPill(
                                      provider: p,
                                      color: usageMeterColor(p.maxUsedPercent),
                                      theme: theme,
                                    ),
                                    const SizedBox(width: 5),
                                  ],
                                ],
                              ),
                          ),
                    ),
                    Icon(
                      _expanded ? Icons.expand_more : Icons.expand_less,
                      size: 15,
                      color: theme.textMuted,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _UsageMiniPill extends StatelessWidget {
  const _UsageMiniPill({
    required this.provider,
    required this.color,
    required this.theme,
  });

  final HostUsageProvider provider;
  final Color color;
  final RawttyThemePreset theme;

  @override
  Widget build(BuildContext context) {
    final pctSummary = provider.windows.map((w) => '${w.usedPercent}%').join('/');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            provider.name,
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w600,
              color: theme.textPrimary,
            ),
          ),
          const SizedBox(width: 4),
          Text(
            pctSummary,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 9.5,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _FilterChipBtn extends StatelessWidget {
  const _FilterChipBtn({
    required this.label,
    required this.count,
    required this.selected,
    required this.theme,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool selected;
  final RawttyThemePreset theme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(
            color: selected
                ? theme.accentColor.withValues(alpha: 0.16)
                : theme.surfaceBg,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: selected ? theme.accentColor : theme.borderColor,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    label,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: selected ? theme.textPrimary : theme.textMuted,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '$count',
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 10,
                      color: selected ? theme.accentColor : theme.textMuted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SortPill extends StatelessWidget {
  const _SortPill({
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
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? theme.surfaceAltBg : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? theme.textPrimary : theme.textMuted,
          ),
        ),
      ),
    );
  }
}

class _SessionTile extends StatelessWidget {
  const _SessionTile({
    required this.theme,
    required this.term,
    required this.selected,
    required this.pinned,
    required this.swipe,
    required this.onTap,
    required this.onTogglePin,
    required this.onMarkRead,
    required this.onInterrupt,
    required this.onKill,
    required this.onShowChanges,
  });

  final RawttyThemePreset theme;
  final HostTerminalInfo term;
  final bool selected;
  final bool pinned;

  /// Whether the row takes swipes: right to mark read or pin, left to interrupt.
  final bool swipe;
  final VoidCallback onTap;
  final VoidCallback onTogglePin;
  final VoidCallback onMarkRead;
  final VoidCallback onInterrupt;
  final VoidCallback onKill;
  final VoidCallback onShowChanges;

  Color _statusColor() {
    if (term.state != 'live') return const Color(0xFF475569);
    switch (term.statusState) {
      case 'blocked':
        return const Color(0xFFF59E0B);
      case 'error':
        return const Color(0xFFF43F5E);
      case 'working':
        return const Color(0xFF38BDF8);
      case 'done':
        return const Color(0xFF22C55E);
      default:
        return const Color(0xFF64748B);
    }
  }

  String _statusLabel() {
    if (term.state != 'live') return term.state.toUpperCase();
    if (term.statusState == 'blocked' && (term.statusKind ?? '').isNotEmpty) {
      return term.statusKind!.toUpperCase();
    }
    if (term.statusState != null && term.statusState!.isNotEmpty) {
      return term.statusState!.toUpperCase();
    }
    return SessionClassifier.isAgent(term) ? 'AGENT' : 'SHELL';
  }

  @override
  Widget build(BuildContext context) {
    final unread = term.state == 'live' && SessionClassifier.isUnread(term);
    final attention = SessionClassifier.needsAttention(term);
    final statusCol = _statusColor();
    final title = SessionClassifier.displayTitle(term);
    final subtitle = (term.statusMsg ?? '').trim().isNotEmpty
        ? term.statusMsg!.trim()
        : (term.statusTitle ?? '').trim().isNotEmpty
            ? term.statusTitle!.trim()
            : (term.foregroundName ?? term.cwd);

    Widget hint(String label, IconData icon, Alignment align) => Container(
      alignment: align,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: theme.textMuted),
          const SizedBox(width: 6),
          Text(label, style: TextStyle(fontSize: 12, color: theme.textMuted)),
        ],
      ),
    );

    final row = Material(
        color: selected
            ? theme.accentColor.withValues(alpha: 0.16)
            : (attention
                ? const Color(0xFFF59E0B).withValues(alpha: 0.12)
                : theme.surfaceBg),
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          onTap: onTap,
          onLongPress: () => _showQuickMenu(context),
          borderRadius: BorderRadius.circular(9),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: selected
                    ? theme.accentColor
                    : (attention ? const Color(0xFFD97706) : theme.borderColor),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: statusCol,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: unread || selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: term.state == 'live'
                              ? theme.textPrimary
                              : theme.textMuted,
                        ),
                      ),
                    ),
                    if (pinned)
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: Icon(
                          Icons.push_pin,
                          size: 11.5,
                          color: theme.accentColor,
                        ),
                      ),
                    if (unread)
                      Container(
                        width: 7,
                        height: 7,
                        margin: const EdgeInsets.only(right: 6),
                        decoration: const BoxDecoration(
                          color: Color(0xFF38BDF8),
                          shape: BoxShape.circle,
                        ),
                      ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: statusCol.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        _statusLabel(),
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                          color: statusCol,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Text(
                      term.address,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10,
                        color: Color(0xFF64748B),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 10.5,
                          color: Color(0xFF8B98AB),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      // Not in the drawer: a row's swipe would take the drag that closes it, in both
      // directions.
      child: !swipe
          ? row
          : Dismissible(
              key: ValueKey('swipe-${term.address}'),
              direction: term.state == 'live'
                  ? DismissDirection.horizontal
                  : DismissDirection.startToEnd,
              dismissThresholds: const {
                DismissDirection.startToEnd: 0.3,
                DismissDirection.endToStart: 0.3,
              },
              // The row stays: a swipe only runs its action.
              confirmDismiss: (direction) async {
                if (direction == DismissDirection.endToStart) {
                  onInterrupt();
                } else if (unread) {
                  onMarkRead();
                } else {
                  onTogglePin();
                }
                return false;
              },
              background: unread
                  ? hint('Mark read', Icons.done, Alignment.centerLeft)
                  : hint(
                      pinned ? 'Unpin' : 'Pin',
                      Icons.push_pin_outlined,
                      Alignment.centerLeft,
                    ),
              secondaryBackground: hint(
                'Interrupt',
                Icons.stop_circle_outlined,
                Alignment.centerRight,
              ),
              child: row,
            ),
    );
  }

  void _showQuickMenu(BuildContext context) {
    // Dismiss any open soft keyboard (Chat TextField or Raw VT TextInputConnection) AND
    // pad above viewInsets.bottom so the Pin/Interrupt/Kill menu never hides behind the keyboard.
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(
      SystemChannels.textInput.invokeMethod<void>('TextInput.hide').catchError((_) {}),
    );
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF151922),
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: Icon(
                  pinned ? Icons.push_pin_outlined : Icons.push_pin,
                  color: theme.accentColor,
                ),
                title: Text(
                  pinned ? 'Unpin Session' : 'Pin Session',
                  style: const TextStyle(color: Color(0xFFE6EAF0)),
                ),
                onTap: () {
                  Navigator.of(ctx).pop();
                  onTogglePin();
                },
              ),
              ListTile(
                leading: Icon(Icons.difference_outlined, color: theme.accentColor),
                title: const Text('Changes', style: TextStyle(color: Color(0xFFE6EAF0))),
                subtitle: const Text(
                  'Uncommitted work in its folder',
                  style: TextStyle(fontSize: 11.5, color: Color(0xFF94A3B8)),
                ),
                onTap: () {
                  Navigator.of(ctx).pop();
                  onShowChanges();
                },
              ),
              ListTile(
                leading: const Icon(Icons.stop_circle_outlined, color: Color(0xFFF59E0B)),
                title: const Text('Interrupt (Esc / Ctrl-C)', style: TextStyle(color: Color(0xFFE6EAF0))),
                onTap: () {
                  Navigator.of(ctx).pop();
                  onInterrupt();
                },
              ),
              ListTile(
                leading: const Icon(Icons.close, color: Color(0xFFEF4444)),
                title: const Text('Kill Session', style: TextStyle(color: Color(0xFFFCA5A5))),
                onTap: () {
                  Navigator.of(ctx).pop();
                  onKill();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
