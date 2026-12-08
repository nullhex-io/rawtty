import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../core/rust_bridge.dart';
import '../state/host_controller.dart';
import '../terminal/terminal_view_model.dart';

/// Pluggable data-source contract for Chat View (Option 3C):
/// Milestone 1 ships [HerdrActivityDataSource] using universal `herdr-core` status/events +
/// `libghostty-vt` primary screen extraction, keeping a clean seam for future adapters.
abstract class ChatDataSource {
  List<ActivityEntry> entriesFor(String terminalId);
  List<String> screenLines(TerminalViewModel vm, String backfillFallback);
}

class HerdrActivityDataSource implements ChatDataSource {
  const HerdrActivityDataSource(this.controller);

  final HostController controller;

  @override
  List<ActivityEntry> entriesFor(String terminalId) =>
      controller.activitiesFor(terminalId);

  @override
  List<String> screenLines(TerminalViewModel vm, String backfillFallback) {
    final lines = <String>[];
    for (final row in vm.gridRows) {
      if (row.isEmpty) {
        lines.add('');
        continue;
      }
      final sb = StringBuffer();
      var col = 0;
      for (final run in row) {
        while (col < run.startCol) {
          sb.write(' ');
          col++;
        }
        sb.write(run.text);
        col = run.startCol + run.colSpan;
      }
      lines.add(sb.toString().trimRight());
    }
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    if (lines.isEmpty && backfillFallback.trim().isNotEmpty) {
      return backfillFallback.split('\n');
    }
    return lines;
  }
}

/// Toggleable Agent Activity & Safe Composer view alongside Raw VT.
///
/// Safety invariants:
/// - Free-text `terminal.send` composer is DISABLED whenever `status.state == 'blocked'`
///   (permission/question/auth picker) OR alternate screen is active (`htop`/`vim`/pickers),
///   preventing Enter from approving a highlighted default option!
/// - Instead surfaces live VT prompt peek + explicit raw-key strip (`↑`, `↓`, `Enter`, `Esc`,
///   `y`, `n`, `Tab`) sent over the bound attach epoch + `Interrupt` + `Open in Raw VT`.
class ChatActivityView extends StatefulWidget {
  const ChatActivityView({
    super.key,
    required this.controller,
    required this.onSwitchToVt,
    required this.onBackToSessions,
  });

  final HostController controller;
  final VoidCallback onSwitchToVt;
  final VoidCallback onBackToSessions;

  @override
  State<ChatActivityView> createState() => _ChatActivityViewState();
}

class _ChatActivityViewState extends State<ChatActivityView> {
  final TextEditingController _composerCtrl = TextEditingController();
  String? _boundTerminalId;

  @override
  void dispose() {
    _composerCtrl.dispose();
    super.dispose();
  }

  void _syncDraftBinding(String? tid) {
    if (tid == _boundTerminalId) return;
    if (_boundTerminalId != null) {
      widget.controller.setDraft(_boundTerminalId!, _composerCtrl.text);
    }
    _boundTerminalId = tid;
    _composerCtrl.text = tid != null ? widget.controller.draftFor(tid) : '';
    _composerCtrl.selection = TextSelection.collapsed(
      offset: _composerCtrl.text.length,
    );
  }

  bool _isBlockedOrPicker(HostTerminalInfo? term, TerminalViewModel vm) {
    if (vm.altScreen) return true;
    if (term == null) return false;
    if (term.statusState == 'blocked') return true;
    return const {'permission', 'question', 'auth'}.contains(term.statusKind);
  }

  String _formatClock(DateTime? dt) {
    if (dt == null) return '--:--';
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.controller,
        widget.controller.terminalViewModel,
      ]),
      builder: (context, _) {
        final ctrl = widget.controller;
        final vm = ctrl.terminalViewModel;
        final term = ctrl.selectedTerminal;
        final tid = ctrl.selectedTerminalId;
        _syncDraftBinding(tid);

        final dataSource = HerdrActivityDataSource(ctrl);
        final entries = tid != null ? dataSource.entriesFor(tid) : const <ActivityEntry>[];
        final lines = dataSource.screenLines(
          vm,
          tid != null ? ctrl.backfillTextFor(tid) : '',
        );

        final isLive = ctrl.connectionState == 'connected' &&
            ctrl.terminalEndedReason == null &&
            (term == null || term.state == 'live');
        final blockedOrAlt = _isBlockedOrPicker(term, vm);

        return Column(
          children: [
            // Live OSC 7501 status card
            if (term != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                color: const Color(0xFF131822),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        _StatusBadge(
                          state: term.state != 'live'
                              ? term.state
                              : (term.statusState ?? 'idle'),
                          kind: term.statusKind,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            (term.statusMsg ?? '').trim().isNotEmpty
                                ? term.statusMsg!.trim()
                                : (term.statusTitle ?? '').trim().isNotEmpty
                                    ? term.statusTitle!.trim()
                                    : (term.statusApp ?? 'Live session'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFFCBD5E1),
                            ),
                          ),
                        ),
                        if (!isLive)
                          Text(
                            'as of ${_formatClock(ctrl.lastSyncAt)}',
                            style: const TextStyle(
                              fontSize: 10,
                              color: Color(0xFFF59E0B),
                            ),
                          )
                        else
                          Text(
                            'turn ${term.turn}',
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10,
                              color: Color(0xFF64748B),
                            ),
                          ),
                      ],
                    ),
                    if (term.statusProgress != null &&
                        term.statusProgress! >= 0 &&
                        term.statusProgress! <= 100) ...[
                      const SizedBox(height: 6),
                      LinearProgressIndicator(
                        value: term.statusProgress! / 100.0,
                        minHeight: 3,
                        backgroundColor: const Color(0xFF1E293B),
                      ),
                    ],
                  ],
                ),
              ),
            const Divider(height: 1, color: Color(0xFF1F2736)),
            // Main activity + live screen excerpt feed
            Expanded(
              child: Opacity(
                opacity: isLive ? 1.0 : 0.72,
                child: ListView(
                  padding: const EdgeInsets.all(12),
                  children: [
                    // Live cleaned terminal screen card
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF10141C),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: blockedOrAlt
                              ? const Color(0xFFF59E0B)
                              : const Color(0xFF222B3B),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                vm.altScreen
                                    ? 'INTERACTIVE TUI (ALT SCREEN)'
                                    : (blockedOrAlt
                                        ? 'AGENT PROMPT - ACTION REQUIRED'
                                        : 'LIVE OUTPUT SNAPSHOT'),
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 0.8,
                                  color: blockedOrAlt
                                      ? const Color(0xFFFBBF24)
                                      : const Color(0xFF7DD3FC),
                                ),
                              ),
                              const Spacer(),
                              if (tid != null && isLive)
                                GestureDetector(
                                  onTap: () => unawaited(ctrl.refreshBackfill(tid)),
                                  child: const Text(
                                    'Refresh',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: Color(0xFF7DD3FC),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          SelectableText(
                            lines.isEmpty
                                ? '(waiting for terminal output...)'
                                : lines.skip(lines.length > 36 ? lines.length - 36 : 0).join('\n'),
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              height: 1.32,
                              color: Color(0xFFE2E8F0),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (entries.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      const Text(
                        'RECENT ACTIVITY',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.8,
                          color: Color(0xFF64748B),
                        ),
                      ),
                      const SizedBox(height: 6),
                      ...entries.reversed.take(20).map(
                        (e) => _ActivityRow(entry: e),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const Divider(height: 1, color: Color(0xFF1F2736)),
            // Bottom composer OR Safe Blocked/Alt-Screen Control Bar
            if (!isLive)
              _OfflineChatBar(
                reason: ctrl.terminalEndedReason ?? ctrl.connectionDetail,
                onRetry: ctrl.retryConnection,
                onBackToSessions: widget.onBackToSessions,
              )
            else if (blockedOrAlt)
              _SafePromptControlBar(
                isAltScreen: vm.altScreen,
                onSendBytes: ctrl.sendRawBytes,
                onInterrupt: () => unawaited(ctrl.interruptActiveTerminal()),
                onOpenVt: widget.onSwitchToVt,
              )
            else
              _SafeComposerBar(
                controller: _composerCtrl,
                sending: ctrl.sendingPrompt,
                onChanged: (v) {
                  if (tid != null) ctrl.setDraft(tid, v);
                },
                onSend: () async {
                  final text = _composerCtrl.text;
                  if (text.trim().isEmpty) return;
                  final accepted = await ctrl.sendChatPrompt(text);
                  if (accepted && mounted && _composerCtrl.text == text) {
                    _composerCtrl.clear();
                  }
                },
                onInterrupt: () => unawaited(ctrl.interruptActiveTerminal()),
              ),
          ],
        );
      },
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.state, this.kind});

  final String state;
  final String? kind;

  @override
  Widget build(BuildContext context) {
    final Color color;
    switch (state) {
      case 'blocked':
        color = const Color(0xFFF59E0B);
      case 'error':
        color = const Color(0xFFF43F5E);
      case 'working':
        color = const Color(0xFF38BDF8);
      case 'done':
        color = const Color(0xFF22C55E);
      default:
        color = const Color(0xFF64748B);
    }
    final text = (state == 'blocked' && (kind ?? '').isNotEmpty)
        ? 'BLOCKED: ${kind!.toUpperCase()}'
        : state.toUpperCase();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _ActivityRow extends StatelessWidget {
  const _ActivityRow({required this.entry});

  final ActivityEntry entry;

  String _deliveryLabel(PromptDeliveryState s) {
    switch (s) {
      case PromptDeliveryState.sending:
        return 'Sending...';
      case PromptDeliveryState.waitingForDraft:
        return 'Waiting for desktop draft...';
      case PromptDeliveryState.delivered:
        return 'Delivered';
      case PromptDeliveryState.unknown:
        return 'Delivery unknown - check Raw VT';
      case PromptDeliveryState.failed:
        return 'Send failed';
    }
  }

  @override
  Widget build(BuildContext context) {
    final isUser = entry.kind == 'user_prompt';
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: isUser ? const Color(0xFF17253B) : const Color(0xFF141923),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isUser ? const Color(0xFF2563EB) : const Color(0xFF1F2736),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                isUser ? 'You' : (entry.status?.toUpperCase() ?? 'EVENT'),
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  color: isUser
                      ? const Color(0xFF93C5FD)
                      : const Color(0xFF94A3B8),
                ),
              ),
              const Spacer(),
              if (entry.deliveryState != null)
                Text(
                  _deliveryLabel(entry.deliveryState!),
                  style: TextStyle(
                    fontSize: 10,
                    color: entry.deliveryState == PromptDeliveryState.delivered
                        ? const Color(0xFF4ADE80)
                        : const Color(0xFFFBBF24),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            entry.text,
            style: const TextStyle(fontSize: 12.5, color: Color(0xFFE6EAF0)),
          ),
        ],
      ),
    );
  }
}

class _SafePromptControlBar extends StatelessWidget {
  const _SafePromptControlBar({
    required this.isAltScreen,
    required this.onSendBytes,
    required this.onInterrupt,
    required this.onOpenVt,
  });

  final bool isAltScreen;
  final void Function(List<int> bytes) onSendBytes;
  final VoidCallback onInterrupt;
  final VoidCallback onOpenVt;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
      color: const Color(0xFF1A1610),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.shield_outlined, size: 15, color: Color(0xFFFBBF24)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  isAltScreen
                      ? 'Full-screen TUI active - free-text send disabled.'
                      : 'Agent is waiting on a prompt - use explicit keys or Raw VT.',
                  style: const TextStyle(fontSize: 11, color: Color(0xFFFDE68A)),
                ),
              ),
              TextButton(
                onPressed: onOpenVt,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: const Text('Open Raw VT'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _RawKeyBtn('↑', () => onSendBytes(const [0x1b, 0x5b, 0x41])),
                _RawKeyBtn('↓', () => onSendBytes(const [0x1b, 0x5b, 0x42])),
                _RawKeyBtn('Enter', () => onSendBytes(const [0x0d])),
                _RawKeyBtn('Esc', () => onSendBytes(const [0x1b])),
                _RawKeyBtn('Tab', () => onSendBytes(const [0x09])),
                _RawKeyBtn('y', () => onSendBytes(utf8.encode('y'))),
                _RawKeyBtn('n', () => onSendBytes(utf8.encode('n'))),
                _RawKeyBtn(
                  'Stop ^C',
                  onInterrupt,
                  bg: const Color(0xFF7F1D1D),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _RawKeyBtn extends StatelessWidget {
  const _RawKeyBtn(this.label, this.onTap, {this.bg = const Color(0xFF232B3A)});

  final String label;
  final VoidCallback onTap;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            child: Text(
              label,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SafeComposerBar extends StatelessWidget {
  const _SafeComposerBar({
    required this.controller,
    required this.sending,
    required this.onChanged,
    required this.onSend,
    required this.onInterrupt,
  });

  final TextEditingController controller;
  final bool sending;
  final ValueChanged<String> onChanged;
  final VoidCallback onSend;
  final VoidCallback onInterrupt;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    final kbOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Container(
      padding: EdgeInsets.fromLTRB(10, 8, 10, kbOpen ? 8 : (8 + bottomInset)),
      color: const Color(0xFF131822),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          IconButton(
            tooltip: 'Stop / Interrupt',
            onPressed: onInterrupt,
            icon: const Icon(Icons.stop_circle_outlined, color: Color(0xFFF87171)),
          ),
          Expanded(
            child: TextField(
              controller: controller,
              enabled: !sending,
              minLines: 1,
              maxLines: 4,
              onChanged: onChanged,
              style: const TextStyle(fontSize: 13.5, color: Color(0xFFE6EAF0)),
              decoration: InputDecoration(
                hintText: 'Message agent...',
                hintStyle: const TextStyle(color: Color(0xFF64748B)),
                filled: true,
                fillColor: const Color(0xFF0C0E12),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: const BorderSide(color: Color(0xFF242E40)),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: sending ? null : onSend,
            style: FilledButton.styleFrom(
              minimumSize: const Size(44, 40),
              padding: const EdgeInsets.symmetric(horizontal: 14),
            ),
            child: sending
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.arrow_upward, size: 18),
          ),
        ],
      ),
    );
  }
}

class _OfflineChatBar extends StatelessWidget {
  const _OfflineChatBar({
    required this.reason,
    required this.onRetry,
    required this.onBackToSessions,
  });

  final String reason;
  final VoidCallback onRetry;
  final VoidCallback onBackToSessions;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      color: const Color(0xFF1B1517),
      child: Row(
        children: [
          const Icon(Icons.link_off, size: 16, color: Color(0xFFFCA5A5)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              reason.isEmpty ? 'Session disconnected' : reason,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, color: Color(0xFFFCA5A5)),
            ),
          ),
          TextButton(onPressed: onBackToSessions, child: const Text('Sessions')),
          FilledButton.tonal(onPressed: onRetry, child: const Text('Retry')),
        ],
      ),
    );
  }
}
