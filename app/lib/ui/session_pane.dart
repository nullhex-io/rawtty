import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/terminal_input_adapter.dart';
import '../state/host_controller.dart';
import '../storage/app_state_store.dart';
import '../storage/native_vault.dart';
import '../terminal/terminal_canvas.dart';
import 'chat_view.dart';

/// Hoisted dual-mode active session viewport (Raw VT | Chat Activity) with:
/// - Ultra-dense 28dp 1-line header starting flush at `y = 0` (zero wasted top chrome)
/// - Full-bleed `libghostty-vt` Impeller Canvas + compact 1-row keybar
/// - Clear transient `Reconnecting...` banner vs permanent `Session Ended` / `Auth Failed` /
///   `Host Key Mismatch` overlays (never leaves a dead frozen terminal looking live!)
class SessionPane extends StatefulWidget {
  const SessionPane({
    super.key,
    required this.store,
    required this.controller,
    required this.isWideSplit,
    required this.isSidebarCollapsed,
    required this.onToggleSidebar,
    required this.onShowSessions,
    required this.onOpenRepairHost,
  });

  final AppStateStore store;
  final HostController controller;
  final bool isWideSplit;
  final bool isSidebarCollapsed;
  final VoidCallback onToggleSidebar;
  final VoidCallback onShowSessions;
  final VoidCallback onOpenRepairHost;

  @override
  State<SessionPane> createState() => _SessionPaneState();
}

class _SessionPaneState extends State<SessionPane> {
  final FocusNode _focusNode = FocusNode();
  late final TerminalInputAdapter _input;
  bool _pickingImage = false;

  @override
  void initState() {
    super.initState();
    _input = FlutterTextInputAdapter();
    _input.attach(
      onBytes: (bytes) => widget.controller.sendRawBytes(bytes),
      onStateChanged: () {
        if (mounted) setState(() {});
      },
      isBracketedPaste: () =>
          widget.controller.terminalViewModel.bracketedPaste,
      isAppCursorKeys: () =>
          widget.controller.terminalViewModel.appCursorKeys,
    );
  }

  @override
  void dispose() {
    _input.detach();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _pasteFromClipboard() async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final img = await widget.store.vault.getClipboardImage();
      if (img != null) {
        await _uploadAndPasteImage(img);
        return;
      }
    } catch (e) {
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(content: Text('Clipboard image failed: $e')),
      );
      return;
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && text.isNotEmpty) {
      _input.sendPasteText(text);
    }
  }

  Future<void> _pickAndPasteImage() async {
    if (_pickingImage || widget.controller.uploadingImage) return;
    _pickingImage = true;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final img = await widget.store.vault.pickImage();
      if (img == null || !mounted) return;
      await _uploadAndPasteImage(img);
    } catch (e) {
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(content: Text('Image pick failed: $e')),
      );
    } finally {
      _pickingImage = false;
    }
  }

  Future<void> _uploadAndPasteImage(NativeImagePayload img) async {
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
            content: Text('Uploaded ${img.name} for $targetTid (switched session; not pasted)'),
          ),
        );
        return;
      }
      final token = HostController.formatShellPathForPaste(remotePath);
      if (token.isNotEmpty) {
        _input.sendPasteText('$token ');
        messenger?.showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text('Pasted image: ${img.name}'),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(content: Text('Image upload failed: $e')),
      );
    }
  }

  void _adjustFontSize(double delta) {
    widget.store.updatePrefs(
      (p) => p.copyWith(fontSize: (p.fontSize + delta).clamp(8.0, 22.0)),
    );
  }

  Color _connDot(String state) {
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

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.store,
        widget.controller,
        widget.controller.terminalViewModel,
      ]),
      builder: (context, _) {
        final ctrl = widget.controller;
        final prefs = widget.store.prefs;
        final term = ctrl.selectedTerminal;
        final isChat = prefs.viewMode == SessionViewMode.chat;
        final kbOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
        final bottomSafe = MediaQuery.viewPaddingOf(context).bottom;

        if (ctrl.selectedTerminalId == null) {
          return _EmptySessionPlaceholder(
            showToggleButton: !widget.isWideSplit || widget.isSidebarCollapsed,
            isWideSplit: widget.isWideSplit,
            onToggleSidebar: widget.onShowSessions,
            connectionState: ctrl.connectionState,
            connectionDetail: ctrl.connectionDetail,
            onRetry: ctrl.retryConnection,
          );
        }

        final title = term != null
            ? SessionClassifier.displayTitle(term)
            : ctrl.selectedTerminalId!;

        return Column(
          children: [
            // Compact 28dp top header flush at y = 0 (no wasted 56dp AppBar)
            Container(
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              color: const Color(0xFF131822),
              child: Row(
                children: [
                  Tooltip(
                    message: widget.isWideSplit
                        ? (widget.isSidebarCollapsed
                            ? 'Show session list'
                            : 'Hide session list')
                        : 'Open sessions',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: widget.onToggleSidebar,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 6, top: 2, bottom: 2),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              !widget.isWideSplit
                                  ? Icons.menu
                                  : (widget.isSidebarCollapsed
                                      ? Icons.view_sidebar_outlined
                                      : Icons.keyboard_double_arrow_left),
                              size: 16,
                              color: (!widget.isWideSplit || widget.isSidebarCollapsed)
                                  ? const Color(0xFFCBD5E1)
                                  : const Color(0xFF9AA7B8),
                            ),
                            if ((!widget.isWideSplit || widget.isSidebarCollapsed) &&
                                ctrl.totalAttentionCount > 0)
                              Container(
                                margin: const EdgeInsets.only(left: 2),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 0.5,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFEF4444),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  '${ctrl.totalAttentionCount}',
                                  style: const TextStyle(
                                    fontSize: 9,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: _connDot(ctrl.connectionState),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFFE8ECF2),
                      ),
                    ),
                  ),
                  // 1-tap Raw VT | Chat mode pill
                  Container(
                    height: 20,
                    decoration: BoxDecoration(
                      color: const Color(0xFF0C0E12),
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(color: const Color(0xFF232C3B)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _ModeTab(
                          label: 'VT',
                          active: !isChat,
                          onTap: () => widget.store.updatePrefs(
                            (p) => p.copyWith(viewMode: SessionViewMode.vt),
                          ),
                        ),
                        _ModeTab(
                          label: 'Chat',
                          active: isChat,
                          onTap: () => widget.store.updatePrefs(
                            (p) => p.copyWith(viewMode: SessionViewMode.chat),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!isChat) ...[
                    const SizedBox(width: 6),
                    Text(
                      '${ctrl.cols}x${ctrl.rows}',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF7DD3FC),
                      ),
                    ),
                    const SizedBox(width: 4),
                    GestureDetector(
                      onTap: () => _adjustFontSize(-1.0),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 3),
                        child: Text(
                          'A-',
                          style: TextStyle(fontSize: 10, color: Color(0xFF9AA7B8)),
                        ),
                      ),
                    ),
                    GestureDetector(
                      onTap: () => _adjustFontSize(1.0),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 3),
                        child: Text(
                          'A+',
                          style: TextStyle(fontSize: 10, color: Color(0xFF9AA7B8)),
                        ),
                      ),
                    ),
                  ],
                  GestureDetector(
                    onTap: ctrl.retryConnection,
                    child: const Padding(
                      padding: EdgeInsets.only(left: 4),
                      child: Icon(
                        Icons.refresh,
                        size: 14,
                        color: Color(0xFF9AA7B8),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // Transient Reconnecting Banner (non-blocking, preserves terminal view!)
            if (ctrl.connectionState == 'reconnecting' ||
                ctrl.connectionState == 'connecting')
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                color: const Color(0xFF33220B),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 11,
                      height: 11,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: Color(0xFFFBBF24),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        ctrl.connectionDetail.isNotEmpty
                            ? ctrl.connectionDetail
                            : 'Reconnecting... keystrokes paused',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11,
                          color: Color(0xFFFDE68A),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            // Main Viewport: Chat Activity OR Raw VT + Disconnect/Ended Overlays
            Expanded(
              child: Stack(
                children: [
                  if (isChat)
                    ChatActivityView(
                      store: widget.store,
                      controller: ctrl,
                      onSwitchToVt: () => widget.store.updatePrefs(
                        (p) => p.copyWith(viewMode: SessionViewMode.vt),
                      ),
                      onBackToSessions: widget.onShowSessions,
                    )
                  else
                    Focus(
                      focusNode: _focusNode,
                      autofocus: true,
                      onKeyEvent: (_, event) => _input.handleHardwareKey(event)
                          ? KeyEventResult.handled
                          : KeyEventResult.ignored,
                      child: Column(
                        children: [
                          Expanded(
                            child: TerminalCanvasWidget(
                              viewModel: ctrl.terminalViewModel,
                              fontSize: prefs.fontSize,
                              onGridSizeChanged: (c, r) =>
                                  ctrl.updateViewportGrid(c, r),
                              onTap: () {
                                _focusNode.requestFocus();
                                _input.showKeyboard();
                              },
                              onScrollLines: ctrl.scrollTerminal,
                            ),
                          ),
                          // Compact 1-row dark keybar
                          Container(
                            width: double.infinity,
                            color: const Color(0xFF131822),
                            padding: EdgeInsets.only(
                              top: 3,
                              bottom: kbOpen ? 3 : (3 + bottomSafe),
                              left: 4,
                              right: 4,
                            ),
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  _KeyChip(
                                    label: 'Esc',
                                    onTap: () => _input.sendSpecialKey(
                                      TerminalSpecialKey.escape,
                                    ),
                                  ),
                                  _KeyChip(
                                    label: 'Tab',
                                    onTap: () => _input.sendSpecialKey(
                                      TerminalSpecialKey.tab,
                                    ),
                                  ),
                                  _KeyChip(
                                    label: 'Ctrl',
                                    active: _input.ctrlActive,
                                    onTap: _input.toggleStickyCtrl,
                                  ),
                                  _KeyChip(
                                    label: '←',
                                    onTap: () => _input.sendSpecialKey(
                                      TerminalSpecialKey.left,
                                    ),
                                  ),
                                  _KeyChip(
                                    label: '↓',
                                    onTap: () => _input.sendSpecialKey(
                                      TerminalSpecialKey.down,
                                    ),
                                  ),
                                  _KeyChip(
                                    label: '↑',
                                    onTap: () => _input.sendSpecialKey(
                                      TerminalSpecialKey.up,
                                    ),
                                  ),
                                  _KeyChip(
                                    label: '→',
                                    onTap: () => _input.sendSpecialKey(
                                      TerminalSpecialKey.right,
                                    ),
                                  ),
                                  _KeyChip(
                                    label: '^C',
                                    danger: true,
                                    onTap: () => unawaited(ctrl.interruptActiveTerminal()),
                                  ),
                                  _KeyChip(label: 'Paste', onTap: _pasteFromClipboard),
                                  _KeyChip(
                                    label: ctrl.uploadingImage ? 'Img…' : 'Img',
                                    active: ctrl.uploadingImage,
                                    onTap: _pickAndPasteImage,
                                  ),
                                  _KeyChip(
                                    label: _input.isAttached ? 'KB▼' : 'KB▲',
                                    onTap: () {
                                      if (_input.isAttached) {
                                        _input.hideKeyboard();
                                      } else {
                                        _focusNode.requestFocus();
                                        _input.showKeyboard();
                                      }
                                    },
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  // Permanent disconnect / auth failure / host key mismatch / session ended overlay
                  if (!isChat &&
                      (ctrl.terminalEndedReason != null ||
                          ctrl.connectionState == 'disconnected' ||
                          ctrl.connectionState == 'auth_failed' ||
                          ctrl.connectionState == 'host_key_mismatch'))
                    _TerminalStateOverlay(
                      connectionState: ctrl.connectionState,
                      detail: ctrl.terminalEndedReason ??
                          (ctrl.connectionDetail.isNotEmpty
                              ? ctrl.connectionDetail
                              : 'Connection closed'),
                      exitCode: ctrl.terminalEndedExitCode,
                      onOpenSessions: widget.onShowSessions,
                      onRetry: ctrl.retryConnection,
                      onRepairHost: widget.onOpenRepairHost,
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _ModeTab extends StatelessWidget {
  const _ModeTab({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: active ? const Color(0xFF2563EB) : Colors.transparent,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            color: active ? Colors.white : const Color(0xFF8B98AB),
          ),
        ),
      ),
    );
  }
}

class _KeyChip extends StatelessWidget {
  const _KeyChip({
    required this.label,
    required this.onTap,
    this.active = false,
    this.danger = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final bg = active
        ? const Color(0xFF2563EB)
        : danger
            ? const Color(0xFF7F1D1D)
            : const Color(0xFF1F2736);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2.5),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(5),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(5),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              child: Text(
                label,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TerminalStateOverlay extends StatelessWidget {
  const _TerminalStateOverlay({
    required this.connectionState,
    required this.detail,
    required this.exitCode,
    required this.onOpenSessions,
    required this.onRetry,
    required this.onRepairHost,
  });

  final String connectionState;
  final String detail;
  final int? exitCode;
  final VoidCallback onOpenSessions;
  final VoidCallback onRetry;
  final VoidCallback onRepairHost;

  @override
  Widget build(BuildContext context) {
    final isAuth = connectionState == 'auth_failed';
    final isPin = connectionState == 'host_key_mismatch';
    final isDisconnected = connectionState == 'disconnected' && exitCode == null;
    final headline = isPin
        ? 'SSH Host Key Mismatch'
        : isAuth
            ? 'Authentication Rejected'
            : isDisconnected
                ? 'Disconnected'
                : exitCode != null
                    ? 'Session Ended (exit $exitCode)'
                    : 'Session Ended';

    return Positioned.fill(
      child: Container(
        color: const Color(0xCC0C0E12),
        alignment: Alignment.center,
        padding: const EdgeInsets.all(20),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 360),
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: const Color(0xFF151922),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: isPin || isAuth
                  ? const Color(0xFFEF4444)
                  : const Color(0xFF334155),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isPin
                    ? Icons.gpp_bad_outlined
                    : isAuth
                        ? Icons.key_off_outlined
                        : Icons.terminal,
                size: 32,
                color: isPin || isAuth
                    ? const Color(0xFFF87171)
                    : const Color(0xFF94A3B8),
              ),
              const SizedBox(height: 10),
              Text(
                headline,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFFE8ECF2),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                detail,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12, color: Color(0xFF9AA7B8)),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  OutlinedButton.icon(
                    onPressed: onOpenSessions,
                    icon: const Icon(Icons.list_alt, size: 16),
                    label: const Text('Sessions'),
                  ),
                  if (isAuth || isPin)
                    FilledButton.icon(
                      onPressed: onRepairHost,
                      icon: const Icon(Icons.qr_code_scanner, size: 16),
                      label: const Text('Re-pair / Fix'),
                    )
                  else
                    FilledButton.tonalIcon(
                      onPressed: onRetry,
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text('Reconnect'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptySessionPlaceholder extends StatelessWidget {
  const _EmptySessionPlaceholder({
    required this.showToggleButton,
    required this.isWideSplit,
    required this.onToggleSidebar,
    required this.connectionState,
    required this.connectionDetail,
    required this.onRetry,
  });

  final bool showToggleButton;
  final bool isWideSplit;
  final VoidCallback onToggleSidebar;
  final String connectionState;
  final String connectionDetail;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        if (showToggleButton)
          Container(
            height: 32,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            color: const Color(0xFF131822),
            child: Row(
              children: [
                GestureDetector(
                  onTap: onToggleSidebar,
                  child: Icon(
                    isWideSplit ? Icons.view_sidebar_outlined : Icons.menu,
                    size: 18,
                    color: const Color(0xFF9AA7B8),
                  ),
                ),
                const SizedBox(width: 8),
                const Text(
                  'rawtty',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFE8ECF2),
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.terminal, size: 40, color: Color(0xFF334155)),
                  const SizedBox(height: 10),
                  Text(
                    connectionDetail.isNotEmpty
                        ? connectionDetail
                        : 'Select a session to attach',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 13, color: Color(0xFF8B98AB)),
                  ),
                  if (showToggleButton) ...[
                    const SizedBox(height: 14),
                    FilledButton.tonalIcon(
                      onPressed: onToggleSidebar,
                      icon: Icon(
                        isWideSplit ? Icons.view_sidebar_outlined : Icons.menu,
                        size: 16,
                      ),
                      label: Text(isWideSplit ? 'Show Session List' : 'Open Sessions'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
