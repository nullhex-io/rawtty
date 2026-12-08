import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../core/rust_bridge.dart';
import '../state/host_controller.dart';
import '../storage/app_state_store.dart';
import '../storage/native_vault.dart';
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
    required this.store,
    required this.controller,
    required this.onSwitchToVt,
    required this.onBackToSessions,
  });

  final AppStateStore store;
  final HostController controller;
  final VoidCallback onSwitchToVt;
  final VoidCallback onBackToSessions;

  @override
  State<ChatActivityView> createState() => _ChatActivityViewState();
}

class _ChatActivityViewState extends State<ChatActivityView> {
  final TextEditingController _composerCtrl = TextEditingController();
  String? _boundTerminalId;
  bool _pickingImage = false;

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

  void _insertUploadedPathIntoComposer(String remotePath) {
    final token = HostController.formatShellPathForPaste(remotePath);
    if (token.isEmpty) return;
    final current = _composerCtrl.text;
    final needsSpace = current.isNotEmpty && !current.endsWith(' ') && !current.endsWith('\n');
    final next = '$current${needsSpace ? ' ' : ''}$token ';
    _composerCtrl.text = next;
    _composerCtrl.selection = TextSelection.collapsed(offset: next.length);
    final tid = widget.controller.selectedTerminalId;
    if (tid != null) {
      widget.controller.setDraft(tid, next);
    }
  }

  Future<void> _attachImage(NativeImagePayload img) async {
    final targetTid = widget.controller.selectedTerminalId;
    if (targetTid == null) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final remotePath = await widget.controller.putImageToActiveTerminal(
        name: img.name,
        bytes: img.bytes,
      );
      if (!mounted) return;
      if (widget.controller.selectedTerminalId != targetTid) {
        messenger?.showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 3),
            content: Text('Uploaded ${img.name} for $targetTid (switched session; not inserted)'),
          ),
        );
        return;
      }
      _insertUploadedPathIntoComposer(remotePath);
      messenger?.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text('Attached image: ${img.name}'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(content: Text('Image upload failed: $e')),
      );
    }
  }

  Future<void> _pasteClipboardImage() async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final img = await widget.store.vault.getClipboardImage();
      if (img == null) {
        if (!mounted) return;
        messenger?.showSnackBar(
          const SnackBar(content: Text('No image found on clipboard')),
        );
        return;
      }
      await _attachImage(img);
    } catch (e) {
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(content: Text('Clipboard image failed: $e')),
      );
    }
  }

  Future<void> _pickPhotoImage() async {
    if (_pickingImage || widget.controller.uploadingImage) return;
    _pickingImage = true;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final img = await widget.store.vault.pickImage();
      if (img == null || !mounted) return;
      await _attachImage(img);
    } catch (e) {
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(content: Text('Image pick failed: $e')),
      );
    } finally {
      _pickingImage = false;
    }
  }

  Future<void> _onKeyboardInsertedImage(KeyboardInsertedContent content) async {
    final data = content.data;
    if (data == null || data.isEmpty) return;
    final mime = content.mimeType.toLowerCase();
    final ext = mime.contains('png')
        ? 'png'
        : mime.contains('webp')
            ? 'webp'
            : mime.contains('gif')
                ? 'gif'
                : 'jpg';
    await _attachImage(NativeImagePayload(name: 'paste.$ext', bytes: data));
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
                uploadingImage: ctrl.uploadingImage,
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
                onPasteImage: () => unawaited(_pasteClipboardImage()),
                onPickImage: () => unawaited(_pickPhotoImage()),
                onKeyboardContentInserted: (c) =>
                    unawaited(_onKeyboardInsertedImage(c)),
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
    required this.uploadingImage,
    required this.onChanged,
    required this.onSend,
    required this.onInterrupt,
    required this.onPasteImage,
    required this.onPickImage,
    required this.onKeyboardContentInserted,
  });

  final TextEditingController controller;
  final bool sending;
  final bool uploadingImage;
  final ValueChanged<String> onChanged;
  final VoidCallback onSend;
  final VoidCallback onInterrupt;
  final VoidCallback onPasteImage;
  final VoidCallback onPickImage;
  final ValueChanged<KeyboardInsertedContent> onKeyboardContentInserted;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    final kbOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Container(
      padding: EdgeInsets.fromLTRB(6, 8, 10, kbOpen ? 8 : (8 + bottomInset)),
      color: const Color(0xFF131822),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          IconButton(
            tooltip: 'Stop / Interrupt',
            visualDensity: VisualDensity.compact,
            onPressed: onInterrupt,
            icon: const Icon(Icons.stop_circle_outlined, color: Color(0xFFF87171)),
          ),
          PopupMenuButton<String>(
            tooltip: 'Paste or pick image',
            enabled: !uploadingImage && !sending,
            color: const Color(0xFF171D28),
            onSelected: (choice) {
              if (choice == 'clipboard') {
                onPasteImage();
              } else if (choice == 'photos') {
                onPickImage();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'clipboard',
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.content_paste, size: 16, color: Color(0xFF7DD3FC)),
                    SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        'Paste clipboard image',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: Color(0xFFE6EAF0)),
                      ),
                    ),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'photos',
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.photo_library_outlined, size: 16, color: Color(0xFF7DD3FC)),
                    SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        'Choose from Photos',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: Color(0xFFE6EAF0)),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            icon: uploadingImage
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(
                    Icons.add_photo_alternate_outlined,
                    color: Color(0xFF9AA7B8),
                  ),
          ),
          Expanded(
            child: TextField(
              controller: controller,
              enabled: !sending,
              minLines: 1,
              maxLines: 4,
              onChanged: onChanged,
              contentInsertionConfiguration: ContentInsertionConfiguration(
                allowedMimeTypes: const [
                  'image/png',
                  'image/jpeg',
                  'image/webp',
                  'image/gif',
                ],
                onContentInserted: onKeyboardContentInserted,
              ),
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
