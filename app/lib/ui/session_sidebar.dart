import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/rust_bridge.dart';
import '../state/host_controller.dart';
import '../storage/app_state_store.dart';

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
    this.isInDrawer = false,
    this.onCollapseSidebar,
  });

  final AppStateStore store;
  final HostController controller;
  final void Function(String terminalId) onSelectTerminal;
  final VoidCallback onOpenQrPair;
  final void Function([SavedHost? existing]) onOpenManualHost;
  final VoidCallback onOpenPushDrawer;
  final bool isInDrawer;
  final VoidCallback? onCollapseSidebar;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([store, controller]),
      builder: (context, _) {
        final prefs = store.prefs;
        final liveTerms =
            controller.terminals.where(SessionClassifier.isLive).toList();
        final agentCount = liveTerms.where(SessionClassifier.isAgent).length;
        final termCount = liveTerms.length - agentCount;
        final visible = controller.visibleTerminals;
        final groups = controller.visibleSpaceGroups;

        return Container(
          color: const Color(0xFF11151D),
          child: Column(
            children: [
              _HostHeader(
                store: store,
                controller: controller,
                onOpenQrPair: onOpenQrPair,
                onOpenManualHost: onOpenManualHost,
                onOpenPushDrawer: onOpenPushDrawer,
                onNewSession: () => _showNewSessionSheet(context),
                onCollapseSidebar: isInDrawer ? null : onCollapseSidebar,
              ),
              const Divider(height: 1, color: Color(0xFF1F2736)),
              // Filter bar: Agents | Terminals | All
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
                child: Row(
                  children: [
                    _FilterChipBtn(
                      label: 'Agents',
                      count: agentCount,
                      selected: prefs.filterMode == SessionFilterMode.agents,
                      onTap: () => store.updatePrefs(
                        (p) => p.copyWith(filterMode: SessionFilterMode.agents),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _FilterChipBtn(
                      label: 'Terms',
                      count: termCount,
                      selected: prefs.filterMode == SessionFilterMode.terminals,
                      onTap: () => store.updatePrefs(
                        (p) => p.copyWith(filterMode: SessionFilterMode.terminals),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _FilterChipBtn(
                      label: 'All',
                      count: liveTerms.length,
                      selected: prefs.filterMode == SessionFilterMode.all,
                      onTap: () => store.updatePrefs(
                        (p) => p.copyWith(filterMode: SessionFilterMode.all),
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
                              ? const Color(0xFF162742)
                              : const Color(0xFF171D28),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: prefs.showSpaces
                                ? const Color(0xFF38BDF8)
                                : const Color(0xFF252E3F),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.workspaces_outline,
                              size: 13,
                              color: prefs.showSpaces
                                  ? const Color(0xFF7DD3FC)
                                  : const Color(0xFF8B98AB),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              'Spaces',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: prefs.showSpaces
                                    ? const Color(0xFFBAE6FD)
                                    : const Color(0xFF8B98AB),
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
                              onTap: () => store.updatePrefs(
                                (p) => p.copyWith(sortMode: SessionSortMode.attention),
                              ),
                            ),
                            const SizedBox(width: 4),
                            _SortPill(
                              label: 'Busy',
                              selected: prefs.sortMode == SessionSortMode.busy,
                              onTap: () => store.updatePrefs(
                                (p) => p.copyWith(sortMode: SessionSortMode.busy),
                              ),
                            ),
                            const SizedBox(width: 4),
                            _SortPill(
                              label: 'Recent',
                              selected: prefs.sortMode == SessionSortMode.recent,
                              onTap: () => store.updatePrefs(
                                (p) => p.copyWith(sortMode: SessionSortMode.recent),
                              ),
                            ),
                            const SizedBox(width: 4),
                            _SortPill(
                              label: 'A-Z',
                              selected: prefs.sortMode == SessionSortMode.name,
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
              const Divider(height: 1, color: Color(0xFF1F2736)),
              Expanded(
                child: _buildListBody(context, visible, groups, prefs),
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
          term: visible[i],
          selected: visible[i].address == controller.selectedTerminalId,
          onTap: () => onSelectTerminal(visible[i].address),
          onInterrupt: () => unawaited(
            controller.interruptTerminal(visible[i].address).catchError((_) => ''),
          ),
          onKill: () => unawaited(
            controller.killTerminal(visible[i].address).catchError((_) {}),
          ),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      itemCount: groups.length,
      itemBuilder: (context, gi) {
        final g = groups[gi];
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
                      color: const Color(0xFF64748B),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        g.name.toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.8,
                          color: Color(0xFF8B98AB),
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
                  term: t,
                  selected: t.address == controller.selectedTerminalId,
                  onTap: () => onSelectTerminal(t.address),
                  onInterrupt: () => unawaited(
                    controller.interruptTerminal(t.address).catchError((_) => ''),
                  ),
                  onKill: () => unawaited(
                    controller.killTerminal(t.address).catchError((_) {}),
                  ),
                ),
              ),
            const SizedBox(height: 4),
          ],
        );
      },
    );
  }

  Future<void> _showNewSessionSheet(BuildContext context) async {
    if (controller.connectionState != 'connected') return;
    final cmdCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final cwdCtrl = TextEditingController();
    List<RemoteTemplateInfo> templates = const [];
    try {
      templates = await controller.listTemplates();
    } catch (_) {}
    if (!context.mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF151922),
      builder: (ctx) {
        final bottomInset = MediaQuery.viewInsetsOf(ctx).bottom;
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
              if (templates.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: templates
                      .map(
                        (tpl) => ActionChip(
                          label: Text(tpl.name),
                          onPressed: () {
                            cmdCtrl.text = tpl.name;
                          },
                        ),
                      )
                      .toList(),
                ),
              ],
              const SizedBox(height: 10),
              TextField(
                controller: cmdCtrl,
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
                      controller: nameCtrl,
                      autocorrect: false,
                      style: const TextStyle(color: Color(0xFFE6EAF0), fontSize: 13),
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
                      controller: cwdCtrl,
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
                  final messenger = ScaffoldMessenger.maybeOf(context);
                  final cmd = cmdCtrl.text.trim();
                  final name = nameCtrl.text.trim();
                  final cwd = cwdCtrl.text.trim();
                  Navigator.of(ctx).pop();
                  try {
                    await controller.createNewTerminal(
                      commandOrTemplate: cmd,
                      name: name.isEmpty ? null : name,
                      cwd: cwd.isEmpty ? null : cwd,
                    );
                  } catch (e) {
                    messenger?.showSnackBar(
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
      },
    );
  }
}

class _HostHeader extends StatelessWidget {
  const _HostHeader({
    required this.store,
    required this.controller,
    required this.onOpenQrPair,
    required this.onOpenManualHost,
    required this.onOpenPushDrawer,
    required this.onNewSession,
    this.onCollapseSidebar,
  });

  final AppStateStore store;
  final HostController controller;
  final VoidCallback onOpenQrPair;
  final void Function([SavedHost? existing]) onOpenManualHost;
  final VoidCallback onOpenPushDrawer;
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
    await store.deleteHost(target.id);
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
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFFE8ECF2),
                          ),
                        ),
                        if (controller.connectionRoute.isNotEmpty)
                          Text(
                            controller.connectionRoute,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 9.5,
                              color: Color(0xFF64748B),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const Icon(Icons.unfold_more, size: 16, color: Color(0xFF64748B)),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: 'New Session',
            visualDensity: VisualDensity.compact,
            onPressed: controller.connectionState == 'connected'
                ? onNewSession
                : null,
            icon: const Icon(Icons.add_box_outlined, size: 18, color: Color(0xFF9AA7B8)),
          ),
          IconButton(
            tooltip: 'Push & Identity',
            visualDensity: VisualDensity.compact,
            onPressed: onOpenPushDrawer,
            icon: const Icon(Icons.notifications_outlined, size: 18, color: Color(0xFF9AA7B8)),
          ),
          if (onCollapseSidebar != null)
            IconButton(
              tooltip: 'Hide session list',
              visualDensity: VisualDensity.compact,
              onPressed: onCollapseSidebar,
              icon: const Icon(
                Icons.keyboard_double_arrow_left,
                size: 18,
                color: Color(0xFF9AA7B8),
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
    required this.onTap,
  });

  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(
            color: selected ? const Color(0xFF1D2940) : const Color(0xFF171D28),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: selected ? const Color(0xFF3B82F6) : const Color(0xFF232B3A),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: selected ? Colors.white : const Color(0xFF9AA7B8),
                ),
              ),
              const SizedBox(width: 4),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 10,
                  color: selected
                      ? const Color(0xFF93C5FD)
                      : const Color(0xFF64748B),
                ),
              ),
            ],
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
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF232E42) : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? const Color(0xFFE8ECF2) : const Color(0xFF7B889B),
          ),
        ),
      ),
    );
  }
}

class _SessionTile extends StatelessWidget {
  const _SessionTile({
    required this.term,
    required this.selected,
    required this.onTap,
    required this.onInterrupt,
    required this.onKill,
  });

  final HostTerminalInfo term;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onInterrupt;
  final VoidCallback onKill;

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

    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: selected
            ? const Color(0xFF17253B)
            : (attention ? const Color(0xFF231819) : const Color(0xFF151A24)),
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
                    ? const Color(0xFF3B82F6)
                    : (attention
                        ? const Color(0xFF92400E)
                        : const Color(0xFF1F2736)),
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
                              ? const Color(0xFFE8ECF2)
                              : const Color(0xFF64748B),
                        ),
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
      ),
    );
  }

  void _showQuickMenu(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF151922),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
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
    );
  }
}
