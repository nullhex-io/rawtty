import 'dart:async';
import 'dart:ui' show DisplayFeatureType;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:flutter/services.dart';

import '../core/rust_bridge.dart';
import '../core/screen_prompt.dart';
import '../core/terminal_input_adapter.dart';
import '../state/host_controller.dart';
import '../storage/app_state_store.dart';
import '../storage/native_vault.dart';
import '../terminal/terminal_canvas.dart';
import '../theme/rawtty_theme.dart';
import 'chat_view.dart';
import 'file_viewer.dart';
import 'keybar_keys.dart';
import 'message_composer.dart';
import 'open_link.dart';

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
    this.sideKeyStrip,
    this.sideKeySpare,
    required this.isSidebarCollapsed,
    required this.onToggleSidebar,
    required this.onShowSessions,
    required this.onOpenRepairHost,
    required this.onOpenSettings,
    required this.foldKeyboard,
    this.keyboardCover = 0,
  });

  final AppStateStore store;
  final HostController controller;
  final bool isWideSplit;

  /// [LayoutTraits.sideKeyStrip]: where the keybar goes instead of its row, when non-null.
  /// Under a status bar the header's buttons go there too and the session name is drawn in
  /// the status bar, so the header row gives its height to the session.
  final Rect? sideKeyStrip;

  /// [LayoutTraits.sideKeySpare]: holds the header's first three buttons when non-null.
  final Rect? sideKeySpare;
  final bool isSidebarCollapsed;
  final VoidCallback onToggleSidebar;
  final VoidCallback onShowSessions;
  final VoidCallback onOpenRepairHost;
  final VoidCallback onOpenSettings;

  /// Notifies when the Raw VT keyboard should close (Settings or the session list is opening).
  final Listenable foldKeyboard;

  /// [TerminalCanvasWidget.keyboardCover].
  final double keyboardCover;

  @override
  State<SessionPane> createState() => _SessionPaneState();
}

class _SessionPaneState extends State<SessionPane> {
  final FocusNode _focusNode = FocusNode();
  late final TerminalInputAdapter _input;
  bool _picking = false;
  bool _showNavOverlay = false;
  final OverlayPortalController _sideKeysPortal = OverlayPortalController();
  double _navRight = 10.0;
  double _navBottom = 10.0;
  String? _lastInputTerminalId;

  // The message field above the keys, and the height it takes from the terminal.
  final FocusNode _composerFocus = FocusNode();
  bool _composerOpen = false;
  double _composerHeight = 0;
  bool _wasWatching = false;
  SessionViewMode? _lastViewMode;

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
    widget.foldKeyboard.addListener(_foldKeyboard);
    _lastInputTerminalId = widget.controller.selectedTerminalId;
    _syncAutocorrect();
    widget.store.addListener(_syncAutocorrect);
    widget.controller.addListener(_onControllerChanged);
    widget.controller.onHostCopy = _showHostCopy;
  }

  void _showHostCopy(String? text, {required bool apply}) {
    // Settings or a sheet covers the session, so it is not what the user is looking at.
    if (ModalRoute.of(context)?.isCurrent == false) return;
    final term = widget.controller.selectedTerminal;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (term == null || messenger == null) return;
    final name = SessionClassifier.displayTitle(term);
    // The start alone could pass for all of it, a line end can run a command when pasted, and
    // invisible or direction-changing characters could make the text read as something else.
    final raw = text ?? '';
    final visible =
        raw.replaceAll(RegExp('[\u200b-\u200f\u202a-\u202e\u2060-\u2069\ufeff]'), '');
    final flat = visible.replaceAll('\n', ' ⏎ ').trim().replaceAll(RegExp(r'\s+'), ' ').characters;
    final cut = flat.length > 40;
    final lines = '\n'.allMatches(raw.trimRight()).length + 1;
    final size = lines > 1 ? '$lines lines' : '${raw.runes.length} characters';
    final preview = '${flat.take(40)}${cut ? '…' : ''}'
        '${cut || visible.length != raw.length ? ' ($size)' : ''}';
    if (text != null && apply) unawaited(Clipboard.setData(ClipboardData(text: text)));
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: Duration(seconds: text != null && !apply ? 6 : 2),
          persist: false,
          content: Text(
            text == null
                ? 'The text $name copied is too large for the phone'
                : apply
                ? 'Copied from $name: $preview'
                : '$name wants to copy: $preview',
          ),
          action: text == null || apply
              ? null
              : SnackBarAction(
                  label: 'Copy',
                  onPressed: () => unawaited(Clipboard.setData(ClipboardData(text: text))),
                ),
        ),
      );
  }

  void _syncAutocorrect() {
    final prefs = widget.store.prefs;
    // Only close the VT keyboard on an actual VT -> Chat view switch, not unrelated prefs changes.
    if (_lastViewMode == SessionViewMode.vt &&
        prefs.viewMode == SessionViewMode.chat &&
        _input.isAttached) {
      _input.hideKeyboard();
    }
    _lastViewMode = prefs.viewMode;
    _input.setAutocorrect(prefs.keyboardAutocorrect == 'all');
  }

  void _foldKeyboard() {
    if (_input.isAttached) _input.hideKeyboard();
    _composerFocus.unfocus();
  }

  void _toggleComposer() {
    final typing = _composerFocus.hasFocus;
    setState(() => _composerOpen = !_composerOpen);
    if (_composerOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _composerOpen) _composerFocus.requestFocus();
      });
    } else {
      _focusNode.requestFocus();
      if (typing) _input.showKeyboard();
    }
  }

  static bool _isBlocked(HostTerminalInfo? term) =>
      term != null &&
      (term.statusState == 'blocked' ||
          const {'permission', 'question', 'auth'}.contains(term.statusKind));

  /// Pastes [text] into the terminal and presses Enter. Not while the agent waits for an
  /// answer: the Enter would give it one, such as Approve.
  ///
  /// It is not sent through the host's `terminal.send`: that waits up to a minute when there is
  /// text at the prompt already, and Chat's use of it refuses a full-screen program.
  void _sendLine(String text) {
    final ctrl = widget.controller;
    if (_isBlocked(ctrl.selectedTerminal)) {
      throw StateError('Not sent: the agent is waiting for an answer to its question.');
    }
    if (!ctrl.canSendInput) {
      ctrl.takeOver();
      throw StateError('Not sent: the session is not ready. Try again.');
    }
    _input.sendPasteText(text.trimRight());
    _sendSpecialWithHaptic(TerminalSpecialKey.enter);
  }

  void _onControllerChanged() {
    final tid = widget.controller.selectedTerminalId;
    if (tid != _lastInputTerminalId) {
      _lastInputTerminalId = tid;
      _input.resetInputState();
      if (_input.ctrlActive) _input.toggleStickyCtrl();
    }
    if (widget.controller.watching) {
      _wasWatching = true;
    } else if (_wasWatching && widget.controller.canSendInput) {
      // Keys pressed up to now were not typed. The keyboard must not count them as text on
      // the host, or a later correction would delete what is really there.
      _wasWatching = false;
      _input.resetInputState();
    }
  }

  @override
  void didUpdateWidget(covariant SessionPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.store, widget.store)) {
      oldWidget.store.removeListener(_syncAutocorrect);
      widget.store.addListener(_syncAutocorrect);
      _syncAutocorrect();
    }
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      oldWidget.controller.onHostCopy = null;
      widget.controller.addListener(_onControllerChanged);
      widget.controller.onHostCopy = _showHostCopy;
      _lastInputTerminalId = widget.controller.selectedTerminalId;
      _input.resetInputState();
    }
  }

  @override
  void dispose() {
    widget.store.removeListener(_syncAutocorrect);
    widget.controller.removeListener(_onControllerChanged);
    if (widget.controller.onHostCopy == _showHostCopy) widget.controller.onHostCopy = null;
    widget.foldKeyboard.removeListener(_foldKeyboard);
    _input.detach();
    _composerFocus.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// Whether the session that is open now still is when the returned function is called.
  bool Function() _sameSession() {
    final ctrl = widget.controller;
    final host = ctrl.activeHost?.id;
    final tid = ctrl.selectedTerminalId;
    return () => mounted && ctrl.activeHost?.id == host && ctrl.selectedTerminalId == tid;
  }

  Future<void> _pasteFromClipboard() async {
    final same = _sameSession();
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final img = await widget.store.vault.getClipboardImage();
      if (!same()) return;
      if (img != null) {
        await _uploadAndPaste(img);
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
    if (text != null && text.isNotEmpty && same()) {
      _input.sendPasteText(text);
    }
  }

  Future<void> _pickAndPaste(Future<NativeImagePayload?> Function() pick) async {
    if (_picking || widget.controller.uploadingImage) return;
    _picking = true;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final same = _sameSession();
    try {
      final file = await pick();
      if (file == null || !mounted) return;
      if (!same()) throw 'another session was opened';
      await _uploadAndPaste(file);
    } catch (e) {
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(content: Text('Could not send it: ${attachErrorText(e)}')),
      );
    } finally {
      _picking = false;
    }
  }

  Future<void> _uploadAndPaste(NativeImagePayload img) async {
    final targetTid = widget.controller.selectedTerminalId;
    if (targetTid == null) return;
    final same = _sameSession();
    final messenger = ScaffoldMessenger.maybeOf(context);
    // Pasting is typing: take over now, so the session is ready when the upload is done.
    widget.controller.takeOver();
    try {
      final remotePath = await widget.controller.putFileToActiveTerminal(
        name: img.name,
        bytes: img.bytes,
      );
      if (!mounted) return;
      if (!same()) {
        messenger?.showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 3),
            content: Text('Uploaded ${img.name} for $targetTid (switched session; not pasted)'),
          ),
        );
        return;
      }
      if (!widget.controller.canSendInput) {
        messenger?.showSnackBar(
          SnackBar(content: Text('Uploaded ${img.name}, but the session was not ready; not pasted')),
        );
        return;
      }
      final token = HostController.formatShellPathForPaste(remotePath);
      if (token.isNotEmpty) {
        _input.sendPasteText('$token ');
        messenger?.showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text('Uploaded: ${img.name}'),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(content: Text('Upload failed: ${attachErrorText(e)}')),
      );
    }
  }

  void _sendSpecialWithHaptic(TerminalSpecialKey key) {
    if (widget.store.prefs.hapticsEnabled) {
      HapticFeedback.selectionClick();
    }
    _input.sendSpecialKey(key);
  }

  /// Arrow keys for a tap on the prompt's text: rows first, then columns.
  void _pressArrowKeys(int right, int down) {
    for (var i = down.abs(); i > 0; i--) {
      _input.sendSpecialKey(down < 0 ? TerminalSpecialKey.up : TerminalSpecialKey.down);
    }
    for (var i = right.abs(); i > 0; i--) {
      _input.sendSpecialKey(right < 0 ? TerminalSpecialKey.left : TerminalSpecialKey.right);
    }
  }

  /// A link shown as a label hides where it goes: show the address and ask first.
  Future<void> _confirmOpenUrl(String url) async {
    // Asks by itself, with the address.
    if (hostPageUri(url) != null) return _openUrl(url);
    final theme = RawttyThemePreset.byId(widget.store.prefs.themeId);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: theme.surfaceBg,
        title: Text(
          'Open link?',
          style: TextStyle(fontSize: 16, color: theme.textPrimary),
        ),
        content: SelectableText(
          url,
          style: TextStyle(fontSize: 13, color: theme.textMuted),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Open'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await _openUrl(url);
  }

  Future<void> _openUrl(String url) => openTappedLink(
    context,
    store: widget.store,
    controller: widget.controller,
    url: url,
  );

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

  /// The header's buttons as keys of the side strip ([columnWidth] set) or of the keybar.
  /// In the strip the first three are kept in view. In the keybar VT, Chat and pin are, and
  /// the sessions toggle while the list is hidden.
  List<Widget> _headerChips(
    HostController ctrl,
    RawttyThemePreset theme, {
    double? columnWidth,
    required bool isChat,
    required bool isPinned,
    required bool showSettings,
  }) {
    void setMode(SessionViewMode mode) =>
        widget.store.updatePrefs((p) => p.copyWith(viewMode: mode));
    return [
      _KeyChip(
        label: '',
        icon: widget.isSidebarCollapsed
            ? Icons.view_sidebar_outlined
            : Icons.keyboard_double_arrow_left,
        badge: widget.isSidebarCollapsed && ctrl.totalAttentionCount > 0
            ? '${ctrl.totalAttentionCount}'
            : null,
        tooltip:
            widget.isSidebarCollapsed ? 'Show session list' : 'Hide session list',
        theme: theme,
        columnWidth: columnWidth,
        onTap: widget.onToggleSidebar,
      ),
      _KeyChip(
        label: 'VT',
        theme: theme,
        columnWidth: columnWidth,
        active: !isChat,
        onTap: () => setMode(SessionViewMode.vt),
      ),
      _KeyChip(
        label: 'Chat',
        theme: theme,
        columnWidth: columnWidth,
        active: isChat,
        onTap: () => setMode(SessionViewMode.chat),
      ),
      _KeyChip(
        label: '',
        icon: isPinned ? Icons.push_pin : Icons.push_pin_outlined,
        tooltip: isPinned ? 'Unpin session' : 'Pin session',
        theme: theme,
        columnWidth: columnWidth,
        active: isPinned,
        onTap: () => ctrl.togglePinTerminal(ctrl.selectedTerminalId!),
      ),
      _KeyChip(
        label: '',
        icon: Icons.refresh,
        tooltip: 'Reconnect',
        theme: theme,
        columnWidth: columnWidth,
        onTap: ctrl.retryConnection,
      ),
      if (showSettings)
        _KeyChip(
          label: '',
          icon: Icons.tune,
          tooltip: 'Settings',
          theme: theme,
          columnWidth: columnWidth,
          onTap: widget.onOpenSettings,
        ),
      // Last, so that it comes and goes without moving the keys above.
      if (ctrl.selectedTerminal?.tasks.isNotEmpty ?? false)
        _KeyChip(
          label: '',
          icon: Icons.account_tree_outlined,
          badge: '${ctrl.selectedTerminal!.tasks.length}',
          tooltip: 'Subagents and background tasks',
          theme: theme,
          columnWidth: columnWidth,
          onTap: () => _showTasksSheet(context, widget.store, ctrl),
        ),
    ];
  }

  /// The session's name in the status bar, where the root view padding leaves it empty.
  Widget _statusBarName(
    BuildContext context,
    HostController ctrl,
    RawttyThemePreset theme,
    String title,
  ) {
    final width = MediaQuery.sizeOf(context).width;
    final padding = MediaQuery.viewPaddingOf(context);
    // Measured on a Honor Magic V6: the system's clock and icons end at 28% and start again
    // at 79% of the width (77% in portrait, after the camera hole), and the handle that moves
    // the window is in the middle. Android keeps taps here for itself.
    final left = width * 0.54;
    // A cutout on the right pushes the system's icons in by its width.
    var right = width * 0.78 - padding.right;
    for (final f in MediaQuery.displayFeaturesOf(context)) {
      if (f.type == DisplayFeatureType.cutout &&
          f.bounds.top < padding.top &&
          f.bounds.left > left &&
          f.bounds.left - 4 < right) {
        right = f.bounds.left - 4;
      }
    }
    return Positioned.fromRect(
      rect: Rect.fromLTRB(left, 0, right, padding.top),
      child: IgnorePointer(
        child: Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: _connDot(ctrl.connectionState),
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: RawttyFontPreset.byId(widget.store.prefs.fontId).resolveFamily(),
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: theme.textPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The keybar keys, shared by the row above the keyboard and the side-strip column
  /// ([columnWidth] set).
  List<Widget> _keyChips(
    HostController ctrl,
    RawttyThemePreset theme,
    bool isBlocked, {
    double? columnWidth,
  }) {
    return [
      for (final key in KeybarKey.resolve(widget.store.prefs.keybarKeys))
        _KeyChip(
          label: switch (key.id) {
            'img' || 'file' when ctrl.uploadingImage => '${key.label}…',
            'kb' when _input.isAttached => 'KB▼',
            _ => key.label,
          },
          icon: key.icon,
          tooltip: key.name,
          theme: theme,
          columnWidth: columnWidth,
          active: switch (key.id) {
            'ctrl' => _input.ctrlActive,
            'enter' => isBlocked,
            'pad' => _showNavOverlay,
            'msg' => _composerOpen,
            'img' || 'file' => ctrl.uploadingImage,
            _ => false,
          },
          danger: key.id == 'ctrl-c',
          onTap: () => _onKeybarKey(key),
        ),
    ];
  }

  void _onKeybarKey(KeybarKey key) {
    final vault = widget.store.vault;
    if (key.key case final special?) {
      _sendSpecialWithHaptic(special);
    } else if (key.bytes case final bytes?) {
      // The keyboard buffer must not keep words that the key may have changed.
      _input.resetInputState();
      _input.sendRawBytes(bytes);
    } else if (key.text case final text?) {
      if (!key.runs) {
        _input.sendPasteText(text);
        return;
      }
      try {
        _sendLine(text);
      } on StateError catch (e) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(e.message)));
      }
    } else {
      switch (key.id) {
        case 'ctrl':
          _input.toggleStickyCtrl();
        case 'pad':
          setState(() => _showNavOverlay = !_showNavOverlay);
        case 'ctrl-c':
          // ^C clears the agent's line, so the keyboard buffer must not keep its words.
          _input.resetInputState();
          unawaited(
            interruptOrTell(
              context,
              widget.controller,
              widget.controller.selectedTerminalId,
            ),
          );
        case 'paste':
          unawaited(_pasteFromClipboard());
        case 'msg':
          _toggleComposer();
        case 'img':
          unawaited(_pickAndPaste(vault.pickImage));
        case 'file':
          unawaited(_pickAndPaste(vault.pickFile));
        case 'kb':
          if (_input.isAttached) {
            _input.hideKeyboard();
          } else {
            _focusNode.requestFocus();
            _input.showKeyboard();
          }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.store,
        widget.controller,
      ]),
      builder: (context, _) {
        final ctrl = widget.controller;
        final prefs = widget.store.prefs;
        final theme = RawttyThemePreset.byId(prefs.themeId);
        final fontFamily = RawttyFontPreset.byId(prefs.fontId).resolveFamily();
        final bgPath = widget.store.customBackgroundPath;
        final term = ctrl.selectedTerminal;
        final isChat = prefs.viewMode == SessionViewMode.chat;
        final kbOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
        final bottomSafe = MediaQuery.viewPaddingOf(context).bottom;
        // Permanent disconnect / auth failure / host key mismatch / session ended.
        final sessionDown = ctrl.terminalEndedReason != null ||
            ctrl.connectionState == 'disconnected' ||
            ctrl.connectionState == 'auth_failed' ||
            ctrl.connectionState == 'host_key_mismatch';
        // A dead session's keys stay in the row, under its overlay, not live beside it.
        final sideStrip = sessionDown ? null : widget.sideKeyStrip;
        // An OverlayPortal that unmounts (fold, no session) takes the
        // controller's shown state with it, so set it again before the next one mounts.
        if (!_sideKeysPortal.isShowing) _sideKeysPortal.show();

        if (ctrl.selectedTerminalId == null) {
          return _EmptySessionPlaceholder(
            theme: theme,
            showToggleButton: !widget.isWideSplit || widget.isSidebarCollapsed,
            isWideSplit: widget.isWideSplit,
            onToggleSidebar: widget.onShowSessions,
            onOpenSettings: widget.onOpenSettings,
            connectionState: ctrl.connectionState,
            connectionDetail: ctrl.connectionDetail,
            onRetry: ctrl.retryConnection,
          );
        }

        final title = term != null
            ? SessionClassifier.displayTitle(term)
            : ctrl.selectedTerminalId!;
        final isPinned = ctrl.isTerminalPinned(ctrl.selectedTerminalId!);
        final isBlocked = _isBlocked(term);

        final hasCustomBackdrop = TerminalBackdropLayer.isCustomBackdropActive(
          backdropId: prefs.backdropId,
          hasCustomImage: widget.store.hasCustomBackground,
        );

        final showHeaderSettings = !widget.isWideSplit || widget.isSidebarCollapsed;

        final strip = widget.sideKeyStrip;
        final spare = widget.sideKeySpare;
        final statusBarHeight = MediaQuery.viewPaddingOf(context).top;
        // The name needs a status bar to sit in; without one the header row stays.
        final headerInStrip = strip != null && statusBarHeight >= 24.0;
        final keybarKeys = KeybarKey.resolve(prefs.keybarKeys);
        // Its key is the only way to close the field.
        final showComposer = _composerOpen &&
            !sessionDown &&
            prefs.showKeybar &&
            keybarKeys.any((k) => k.id == 'msg');
        if (!showComposer) _composerHeight = 0;
        final sideKeys = prefs.showKeybar && sideStrip != null && !isChat;
        // An unfolded Android phone in portrait: the name goes to the status bar and the
        // buttons to the keybar. Chat and a dead session have no keybar to use, so the row
        // stays there.
        final headerInKeybar = strip == null &&
            widget.isWideSplit &&
            prefs.showKeybar &&
            !isChat &&
            !sessionDown &&
            defaultTargetPlatform == TargetPlatform.android &&
            MediaQuery.orientationOf(context) == Orientation.portrait &&
            statusBarHeight >= 24.0;

        // Built here: an overlay child's own context can have another MediaQuery.
        final statusBarName = headerInStrip || headerInKeybar
            ? _statusBarName(context, ctrl, theme, title)
            : null;
        final headerKeys = headerInKeybar
            ? _headerChips(
                ctrl,
                theme,
                isChat: isChat,
                isPinned: isPinned,
                showSettings: showHeaderSettings,
              )
            : const <Widget>[];

        return Column(
          children: [
            // The strip and the status bar lie outside this pane, in the root view padding.
            if (strip != null && (headerInStrip || sideKeys))
              OverlayPortal(
                controller: _sideKeysPortal,
                overlayChildBuilder: (context) {
                  final header = headerInStrip
                      ? _headerChips(
                          ctrl,
                          theme,
                          columnWidth: strip.width,
                          isChat: isChat,
                          isPinned: isPinned,
                          showSettings: showHeaderSettings,
                        )
                      : const <Widget>[];
                  final keys = sideKeys
                      ? _keyChips(ctrl, theme, isBlocked, columnWidth: strip.width)
                      : const <Widget>[];
                  // The sessions toggle and the view switch stay in view: above the
                  // camera hole when there is room, else at the top of a strip that can
                  // still show three keys under them. Otherwise they scroll like the rest.
                  final fixed = spare != null || strip.height >= 228.0
                      ? header.take(3).toList()
                      : const <Widget>[];
                  final scrolled = header.skip(fixed.length).toList();
                  return Stack(
                    children: [
                      ?statusBarName,
                      if (spare != null)
                        Positioned.fromRect(
                          rect: spare,
                          child: Column(children: fixed),
                        ),
                      Positioned.fromRect(
                        rect: strip,
                        child: Column(
                          children: [
                            if (spare == null) ...fixed,
                            Expanded(
                              child: LayoutBuilder(
                                // Bottom-anchored: the first keys sit nearest the keyboard
                                // and the thumb; the rest scroll if the strip is short.
                                builder: (context, box) => SingleChildScrollView(
                                  reverse: keys.isNotEmpty,
                                  child: ConstrainedBox(
                                    constraints:
                                        BoxConstraints(minHeight: box.maxHeight),
                                    child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Column(children: scrolled),
                                        Column(children: keys.reversed.toList()),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
                child: const SizedBox.shrink(),
              )
            else if (headerInKeybar)
              OverlayPortal(
                controller: _sideKeysPortal,
                overlayChildBuilder: (_) => Stack(children: [?statusBarName]),
                child: const SizedBox.shrink(),
              ),
            // Clean 36dp top header with comfortable touch targets (font sizing lives in Settings)
            if (!headerInStrip && !headerInKeybar)
            Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: theme.surfaceBg,
                border: Border(bottom: BorderSide(color: theme.borderColor, width: 0.5)),
              ),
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
                        padding: const EdgeInsets.fromLTRB(2, 6, 8, 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              !widget.isWideSplit
                                  ? Icons.menu
                                  : (widget.isSidebarCollapsed
                                      ? Icons.view_sidebar_outlined
                                      : Icons.keyboard_double_arrow_left),
                              size: 18,
                              color: (!widget.isWideSplit || widget.isSidebarCollapsed)
                                  ? theme.textPrimary
                                  : theme.textMuted,
                            ),
                            if ((!widget.isWideSplit || widget.isSidebarCollapsed) &&
                                ctrl.totalAttentionCount > 0)
                              Container(
                                margin: const EdgeInsets.only(left: 3),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4.5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFEF4444),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  '${ctrl.totalAttentionCount}',
                                  style: const TextStyle(
                                    fontSize: 9.5,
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
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: _connDot(ctrl.connectionState),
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
                        fontFamily: fontFamily,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                  Tooltip(
                    message: isPinned ? 'Unpin session' : 'Pin session',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => ctrl.togglePinTerminal(ctrl.selectedTerminalId!),
                      child: SizedBox(
                        width: 34,
                        height: 34,
                        child: Icon(
                          isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                          size: 16,
                          color: isPinned ? theme.accentColor : theme.textMuted,
                        ),
                      ),
                    ),
                  ),
                  if (term?.tasks.isNotEmpty ?? false)
                    Tooltip(
                      message: 'Subagents and background tasks',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _showTasksSheet(context, widget.store, ctrl),
                        child: SizedBox(
                          height: 34,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(width: 6),
                              Icon(
                                Icons.account_tree_outlined,
                                size: 16,
                                color: theme.textMuted,
                              ),
                              const SizedBox(width: 3),
                              Text(
                                '${term!.tasks.length}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: theme.textMuted,
                                ),
                              ),
                              const SizedBox(width: 6),
                            ],
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(width: 2),
                  // 1-tap Raw VT | Chat mode pill
                  Container(
                    height: 26,
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(
                      color: theme.scaffoldBg,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: theme.borderColor),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _ModeTab(
                          label: 'VT',
                          active: !isChat,
                          theme: theme,
                          onTap: () => widget.store.updatePrefs(
                            (p) => p.copyWith(viewMode: SessionViewMode.vt),
                          ),
                        ),
                        _ModeTab(
                          label: 'Chat',
                          active: isChat,
                          theme: theme,
                          onTap: () => widget.store.updatePrefs(
                            (p) => p.copyWith(viewMode: SessionViewMode.chat),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 2),
                  Tooltip(
                    message: 'Reconnect',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: ctrl.retryConnection,
                      child: SizedBox(
                        width: 34,
                        height: 34,
                        child: Icon(
                          Icons.refresh,
                          size: 17,
                          color: theme.textMuted,
                        ),
                      ),
                    ),
                  ),
                  if (showHeaderSettings)
                    Tooltip(
                      message: 'Settings',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.onOpenSettings,
                        child: SizedBox(
                          width: 34,
                          height: 34,
                          child: Icon(
                            Icons.tune,
                            size: 17,
                            color: theme.textMuted,
                          ),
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
                      // Keys typed in the message field pass through here too.
                      onKeyEvent: (_, event) =>
                          !_composerFocus.hasFocus && _input.handleHardwareKey(event)
                          ? KeyEventResult.handled
                          : KeyEventResult.ignored,
                      child: Column(
                        children: [
                          Expanded(
                            child: LayoutBuilder(
                              builder: (context, constraints) {
                                const padW = 156.0;
                                const padH = 144.0;
                                final maxRight =
                                    (constraints.maxWidth - padW - 6.0)
                                        .clamp(6.0, double.infinity);
                                final maxBottom =
                                    (constraints.maxHeight - padH - 6.0)
                                        .clamp(6.0, double.infinity);
                                final clampedRight =
                                    _navRight.clamp(6.0, maxRight);
                                final clampedBottom =
                                    _navBottom.clamp(6.0, maxBottom);

                                return Stack(
                                  children: [
                                    TerminalBackdropLayer(
                                      theme: theme,
                                      backdropId: prefs.backdropId,
                                      backgroundDim: prefs.backgroundDim,
                                      customImagePath: bgPath,
                                      hasCustomImage:
                                          widget.store.hasCustomBackground,
                                      child: TerminalCanvasWidget(
                                        viewModel: ctrl.terminalViewModel,
                                        sessionKey: ctrl.selectedTerminalId,
                                        fontSize: prefs.fontSize,
                                        fontFamily: fontFamily,
                                        lineHeight: prefs.lineHeight,
                                        theme: theme,
                                        cursorStyleOverride: prefs.cursorStyle,
                                        transparentDefaultBg: hasCustomBackdrop,
                                        hapticsEnabled: prefs.hapticsEnabled,
                                        // Also once taken over: this device then leaves the
                                        // size to another one that takes it back.
                                        fitWidth: ctrl.watching || prefs.watchFirst,
                                        // The field below was laid out first, so its height
                                        // is known here.
                                        keyboardCover: widget.keyboardCover + _composerHeight,
                                        onCursorRect: _input.setCursorRect,
                                        onGridSizeChanged: (c, r) =>
                                            ctrl.updateViewportGrid(c, r),
                                        onTap: () {
                                          _focusNode.requestFocus();
                                          _input.showKeyboard();
                                        },
                                        onArrowKeys: _pressArrowKeys,
                                        onScrollLines: ctrl.scrollTerminal,
                                        onScrollHistory: ctrl.scrollHistory,
                                        onSelectionText: ctrl.selectionText,
                                        onOpenUrl: (url) =>
                                            unawaited(_openUrl(url)),
                                        onOpenLabelLink: (url) =>
                                            unawaited(_confirmOpenUrl(url)),
                                        onOpenPath: (path) {
                                          _foldKeyboard();
                                          unawaited(
                                            showFileViewer(context, theme, ctrl, path),
                                          );
                                        },
                                        // With the key bar hidden a tap is the only way to
                                        // the keyboard, so it stays when no cursor shows.
                                        tapOpensWithoutCursor: !prefs.showKeybar ||
                                            !(prefs.keybarKeys?.contains('kb') ?? true),
                                      ),
                                    ),
                                    if (ctrl.watching)
                                      Positioned(
                                        top: 6,
                                        right: 6,
                                        child: Tooltip(
                                          message: 'Take the terminal for this device',
                                          child: GestureDetector(
                                            onTap: ctrl.takeOver,
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 8,
                                                vertical: 4,
                                              ),
                                              decoration: BoxDecoration(
                                                color: theme.surfaceBg,
                                                borderRadius: BorderRadius.circular(6),
                                                border: Border.all(color: theme.borderColor),
                                              ),
                                              child: Text(
                                                'Watching · tap to take over',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: theme.textMuted,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    if (_showNavOverlay)
                                      Positioned(
                                        right: clampedRight,
                                        bottom: clampedBottom,
                                        child: GestureDetector(
                                          onPanUpdate: (d) {
                                            setState(() {
                                              // Several moves can come before the next build.
                                              _navRight =
                                                  (_navRight.clamp(6.0, maxRight) - d.delta.dx)
                                                      .clamp(6.0, maxRight);
                                              _navBottom =
                                                  (_navBottom.clamp(6.0, maxBottom) - d.delta.dy)
                                                      .clamp(6.0, maxBottom);
                                            });
                                          },
                                          child: _TerminalNavOverlay(
                                            theme: theme,
                                            highlightEnter: isBlocked,
                                            onSpecialKey: _sendSpecialWithHaptic,
                                            onClose: () => setState(
                                              () => _showNavOverlay = false,
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                );
                              },
                            ),
                          ),
                          if (!sessionDown)
                            _PromptBar(
                              key: ValueKey('prompt-${ctrl.selectedTerminalId}'),
                              controller: ctrl,
                              theme: theme,
                              haptics: prefs.hapticsEnabled,
                            ),
                          if (showComposer)
                            _HeightReporter(
                              onHeight: (h) => _composerHeight = h,
                              // The key bar below keeps clear of the home indicator.
                              child: MediaQuery.removeViewPadding(
                                context: context,
                                removeBottom: true,
                                child: MessageComposer(
                                  store: widget.store,
                                  controller: ctrl,
                                  terminalId: ctrl.selectedTerminalId,
                                  focusNode: _composerFocus,
                                  hint: 'Message…',
                                  onSend: (text) async {
                                    _sendLine(text);
                                    return true;
                                  },
                                ),
                              ),
                            ),
                          // Compact themed keybar (toggleable in Settings): a column in the unused
                          // side strip beside a camera cutout when the window has one, else 1 row here.
                          if (prefs.showKeybar && sideStrip != null)
                            // The row no longer holds the terminal clear of the home
                            // indicator, so keep that gap here.
                            SizedBox(height: kbOpen ? 0 : bottomSafe)
                          else if (prefs.showKeybar)
                          Container(
                            width: double.infinity,
                            decoration: BoxDecoration(
                              color: theme.surfaceBg,
                              border: Border(
                                top: BorderSide(color: theme.borderColor, width: 0.5),
                              ),
                            ),
                            padding: EdgeInsets.only(
                              top: 3,
                              bottom: kbOpen ? 3 : (3 + bottomSafe),
                              left: 4,
                              right: 4,
                            ),
                            child: Row(
                              children: [
                                // The open session list has its own button to hide it.
                                if (headerInKeybar && widget.isSidebarCollapsed)
                                  headerKeys.first,
                                Expanded(
                                  child: SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: Row(
                                      children: [
                                        ..._keyChips(ctrl, theme, isBlocked),
                                        ...headerKeys.skip(4),
                                      ],
                                    ),
                                  ),
                                ),
                                // VT, Chat and pin stay in view; the rest scrolls.
                                ...headerKeys.skip(1).take(3),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  // Permanent disconnect / auth failure / host key mismatch / session ended overlay
                  if (!isChat && sessionDown)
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

/// Tells [onHeight] its child's height during layout, before a flexible sibling is laid out.
class _HeightReporter extends SingleChildRenderObjectWidget {
  const _HeightReporter({required this.onHeight, required super.child});

  final ValueSetter<double> onHeight;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderHeightReporter(onHeight);

  @override
  void updateRenderObject(BuildContext context, _RenderHeightReporter renderObject) =>
      renderObject.onHeight = onHeight;
}

class _RenderHeightReporter extends RenderProxyBox {
  _RenderHeightReporter(this.onHeight);

  ValueSetter<double> onHeight;

  @override
  void performLayout() {
    super.performLayout();
    onHeight(size.height);
  }
}

/// What the selected session's program reports on besides itself: its subagents and
/// background tasks, in the program's own words. The list follows the host while open.
void _showTasksSheet(BuildContext context, AppStateStore store, HostController ctrl) {
  // The session it was opened for, also when another one is selected meanwhile.
  final terminalId = ctrl.selectedTerminalId;
  showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => ListenableBuilder(
      listenable: ctrl,
      builder: (ctx, _) {
        final theme = RawttyThemePreset.byId(store.prefs.themeId);
        final tasks = ctrl.terminals
                .where((t) => t.address == terminalId)
                .firstOrNull
                ?.tasks ??
            const <HostTaskInfo>[];
        return Container(
          decoration: BoxDecoration(
            color: theme.surfaceBg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
            border: Border(top: BorderSide(color: theme.borderColor)),
          ),
          padding: EdgeInsets.fromLTRB(16, 14, 16, 16 + MediaQuery.viewPaddingOf(ctx).bottom),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Subagents and background tasks',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              if (tasks.isEmpty)
                Text(
                  'None running now.',
                  style: TextStyle(fontSize: 12.5, color: theme.textMuted),
                ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: tasks.length,
                  itemBuilder: (_, i) {
                    final t = tasks[i];
                    final name = t.title.isNotEmpty ? t.title : t.id;
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  name,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 12.5, color: theme.textPrimary),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                t.state,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: switch (t.state) {
                                    'working' => theme.accentColor,
                                    'blocked' || 'error' => const Color(0xFFEF4444),
                                    _ => theme.textMuted,
                                  },
                                ),
                              ),
                            ],
                          ),
                          if (t.msg.isNotEmpty)
                            Text(
                              t.msg,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}

class _ModeTab extends StatelessWidget {
  const _ModeTab({
    required this.label,
    required this.active,
    required this.theme,
    required this.onTap,
  });

  final String label;
  final bool active;
  final RawttyThemePreset theme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2.5),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? const Color(0xFF2563EB) : Colors.transparent,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: active ? Colors.white : theme.textMuted,
          ),
        ),
      ),
    );
  }
}

/// Answers the dialog Claude Code or Codex is showing in Raw VT, while the live screen
/// shows one that [matchClaudeCodePrompt] or [matchCodexPrompt] recognises: Approve and
/// Deny for a yes/no permission prompt, number keys and Enter for a question. What the screen shows decides which;
/// the agent's reported status only gates whether there is a bar at all.
class _PromptBar extends StatefulWidget {
  const _PromptBar({
    super.key,
    required this.controller,
    required this.theme,
    required this.haptics,
  });

  final HostController controller;
  final RawttyThemePreset theme;
  final bool haptics;

  @override
  State<_PromptBar> createState() => _PromptBarState();
}

class _PromptBarState extends State<_PromptBar> {
  // A permission answer is sent once: the controller remembers it until the session
  // stops being blocked. A question can take several keys (one per part, then submit),
  // so its keys only lock until the screen they were sent to changes, or until the wait
  // below runs out.
  int? _questionScreen;
  bool _questionWaiting = false;
  bool _noChange = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  bool get _blockedOnPrompt {
    final term = widget.controller.selectedTerminal;
    return term != null &&
        (term.statusApp == 'claude-code' || term.statusApp == 'codex') &&
        term.statusState == 'blocked' &&
        (term.statusKind == 'permission' || term.statusKind == 'question');
  }

  /// The prompt on the live screen right now and a hash of that screen, or null.
  (ScreenPrompt, int)? _read() {
    final ctrl = widget.controller;
    if (!_blockedOnPrompt || !ctrl.canSendInput || !ctrl.viewIsLive) return null;
    final vm = ctrl.terminalViewModel;
    final rows = [for (var r = 0; r < vm.gridRows.length; r++) vm.extractLine(r)];
    final prompt = ctrl.selectedTerminal?.statusApp == 'codex'
        ? matchCodexPrompt(rows)
        : matchClaudeCodePrompt(rows);
    // Under a permission status only the yes/no form is answered: a permission dialog
    // worded some other way must not get a number key per option.
    if (prompt == null ||
        (!prompt.isYesNo && ctrl.selectedTerminal?.statusKind == 'permission')) {
      return null;
    }
    return (prompt, Object.hashAll(rows));
  }

  void _clearQuestion() {
    _timer?.cancel();
    _questionScreen = null;
    _questionWaiting = false;
    _noChange = false;
  }

  /// Sends [byte], which was chosen for the screen with hash [drawn], only if that is
  /// still the screen now.
  void _press(int drawn, int byte) {
    final ctrl = widget.controller;
    final tid = ctrl.selectedTerminalId;
    final now = _read();
    if (tid == null || now == null || now.$2 != drawn) return;
    final permission = now.$1.isYesNo;
    if (permission
        ? ctrl.permissionAnswered(tid)
        : (_questionWaiting && _questionScreen == drawn)) {
      return;
    }
    if (widget.haptics) unawaited(HapticFeedback.mediumImpact());
    ctrl.sendRawBytes([byte]);
    if (permission) {
      ctrl.markPermissionAnswered(tid);
      return;
    }
    _timer?.cancel();
    // An unchanged screen means the key did not arrive or did nothing: say so and give
    // the keys back.
    _timer = Timer(const Duration(seconds: 4), () {
      if (!mounted) return;
      setState(() {
        _noChange = true;
        _questionWaiting = false;
      });
    });
    setState(() {
      _noChange = false;
      _questionScreen = drawn;
      _questionWaiting = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: Listenable.merge([ctrl, ctrl.terminalViewModel]),
      builder: (context, _) {
        final tid = ctrl.selectedTerminalId;
        if (tid != null && ctrl.permissionAnswered(tid)) {
          _clearQuestion();
          return _bar('Sent. If nothing changes, answer in the terminal.', const []);
        }
        final now = _read();
        if (now == null) {
          _clearQuestion();
          if (_blockedOnPrompt && ctrl.watching) {
            return _bar('Watching', [_button('Take over to answer', ctrl.takeOver, primary: true)]);
          }
          return _blockedOnPrompt && ctrl.canSendInput && ctrl.viewScrolled
              ? _bar('Scrolled back. Answer with the keyboard.', const [])
              : const SizedBox.shrink();
        }
        final (prompt, screen) = now;
        if (prompt.isYesNo) {
          _clearQuestion();
          return _bar('Permission prompt', [
            _button('Deny', () => _press(screen, 0x30 + prompt.denyOption!)),
            _button('Approve', () => _press(screen, 0x31), primary: true),
          ]);
        }
        if (_questionScreen != screen) _clearQuestion();
        return _bar(
          _questionWaiting ? 'Sent' : (_noChange ? 'No change' : 'Answer'),
          [
            for (var n = 1; n <= prompt.optionCount; n++)
              _button('$n', _questionWaiting ? null : () => _press(screen, 0x30 + n)),
            _button(
              '↵',
              _questionWaiting ? null : () => _press(screen, 0x0D),
              primary: true,
            ),
          ],
        );
      },
    );
  }

  Widget _bar(String label, List<Widget> actions) {
    final theme = widget.theme;
    final text = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(color: theme.textMuted, fontSize: 12),
    );
    return Container(
      decoration: BoxDecoration(
        color: theme.surfaceBg,
        border: Border(top: BorderSide(color: theme.borderColor)),
      ),
      padding: const EdgeInsets.fromLTRB(10, 5, 6, 5),
      constraints: const BoxConstraints(minHeight: 46),
      child: Row(
        children: [
          if (actions.isEmpty) Expanded(child: text) else text,
          // Many options scroll sideways; the last ones and Enter stay in view.
          if (actions.isNotEmpty)
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                reverse: true,
                child: Row(children: actions),
              ),
            ),
        ],
      ),
    );
  }

  Widget _button(String text, VoidCallback? onTap, {bool primary = false}) {
    final theme = widget.theme;
    final enabled = onTap != null;
    final bg = primary ? theme.accentColor : theme.surfaceAltBg;
    return Padding(
      padding: const EdgeInsets.only(left: 6),
      child: Opacity(
        opacity: enabled ? 1 : 0.4,
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(6),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(6),
            child: Container(
              constraints: const BoxConstraints(minWidth: 44, minHeight: 36),
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text(
                text,
                style: TextStyle(
                  color: primary ? Colors.white : theme.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _KeyChip extends StatelessWidget {
  const _KeyChip({
    required this.label,
    required this.theme,
    required this.onTap,
    this.tooltip,
    this.active = false,
    this.danger = false,
    this.columnWidth,
    this.icon,
    this.badge,
  });

  final String label;

  /// Shown in place of [label], with [badge] as a red count beside it.
  final IconData? icon;
  final String? badge;
  final RawttyThemePreset theme;
  final VoidCallback onTap;
  final String? tooltip;
  final bool active;
  final bool danger;

  /// Set in the side strip: the chip fills this width at a taller, thumb-sized height.
  final double? columnWidth;

  @override
  Widget build(BuildContext context) {
    final bg = active
        ? const Color(0xFF2563EB)
        : danger
            ? const Color(0xFF7F1D1D)
            : theme.surfaceAltBg;
    final fg = (active || danger) ? Colors.white : theme.textPrimary;
    final column = columnWidth != null;
    final text = Text(
      label,
      maxLines: 1,
      style: TextStyle(
        fontFamily: 'monospace',
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: fg,
      ),
    );
    final content = icon == null
        ? text
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: fg),
              if (badge != null)
                Container(
                  margin: const EdgeInsets.only(left: 2),
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEF4444),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    badge!,
                    style: const TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                ),
            ],
          );
    final chip = Padding(
      padding: column
          ? const EdgeInsets.all(2)
          : const EdgeInsets.symmetric(horizontal: 2.5),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(5),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(5),
            child: column
                ? SizedBox(
                    width: columnWidth! - 4,
                    height: 34,
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 2),
                          child: content,
                        ),
                      ),
                    ),
                  )
                : Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                    child: content,
                  ),
          ),
        ),
      ),
    );
    if (tooltip != null && tooltip!.isNotEmpty) {
      return Tooltip(message: tooltip!, child: chip);
    }
    return chip;
  }
}

/// Floating Herdr-style 3x3 D-pad + center Enter overlay so users can navigate
/// TUI menus and confirm prompts without ever opening the soft keyboard.
class _TerminalNavOverlay extends StatelessWidget {
  const _TerminalNavOverlay({
    required this.theme,
    required this.highlightEnter,
    required this.onSpecialKey,
    required this.onClose,
  });

  final RawttyThemePreset theme;
  final bool highlightEnter;
  final ValueChanged<TerminalSpecialKey> onSpecialKey;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      child: Material(
        color: theme.surfaceBg.withValues(alpha: 0.94),
        elevation: 6,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: theme.borderColor),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _NavPadBtn(
                    label: 'Esc',
                    theme: theme,
                    subtle: true,
                    onTap: () => onSpecialKey(TerminalSpecialKey.escape),
                  ),
                  const SizedBox(width: 4),
                  _NavPadBtn(
                    label: '↑',
                    theme: theme,
                    onTap: () => onSpecialKey(TerminalSpecialKey.up),
                  ),
                  const SizedBox(width: 4),
                  _NavPadBtn(
                    label: '×',
                    tooltip: 'Close nav pad',
                    theme: theme,
                    subtle: true,
                    onTap: onClose,
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _NavPadBtn(
                    label: '←',
                    theme: theme,
                    onTap: () => onSpecialKey(TerminalSpecialKey.left),
                  ),
                  const SizedBox(width: 4),
                  _NavPadBtn(
                    label: '↵',
                    tooltip: 'Enter',
                    theme: theme,
                    primary: true,
                    highlight: highlightEnter,
                    onTap: () => onSpecialKey(TerminalSpecialKey.enter),
                  ),
                  const SizedBox(width: 4),
                  _NavPadBtn(
                    label: '→',
                    theme: theme,
                    onTap: () => onSpecialKey(TerminalSpecialKey.right),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _NavPadBtn(
                    label: 'Tab',
                    theme: theme,
                    subtle: true,
                    onTap: () => onSpecialKey(TerminalSpecialKey.tab),
                  ),
                  const SizedBox(width: 4),
                  _NavPadBtn(
                    label: '↓',
                    theme: theme,
                    onTap: () => onSpecialKey(TerminalSpecialKey.down),
                  ),
                  const SizedBox(width: 4),
                  _NavPadBtn(
                    label: '␣',
                    tooltip: 'Space',
                    theme: theme,
                    subtle: true,
                    onTap: () => onSpecialKey(TerminalSpecialKey.space),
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

class _NavPadBtn extends StatelessWidget {
  const _NavPadBtn({
    required this.label,
    required this.theme,
    required this.onTap,
    this.tooltip,
    this.primary = false,
    this.highlight = false,
    this.subtle = false,
  });

  final String label;
  final RawttyThemePreset theme;
  final VoidCallback onTap;
  final String? tooltip;
  final bool primary;
  final bool highlight;
  final bool subtle;

  @override
  Widget build(BuildContext context) {
    final bg = primary
        ? (highlight ? const Color(0xFFD97706) : const Color(0xFF2563EB))
        : (subtle ? theme.scaffoldBg : theme.surfaceAltBg);
    final fg = primary
        ? Colors.white
        : (subtle ? theme.textMuted : theme.textPrimary);
    final btn = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(9),
          child: SizedBox(
            width: 44,
            height: 40,
            child: Center(
              child: Text(
                label,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: subtle ? 11 : 16,
                  fontWeight: FontWeight.w700,
                  color: fg,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (tooltip != null && tooltip!.isNotEmpty) {
      return Tooltip(message: tooltip!, child: btn);
    }
    return btn;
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
    required this.theme,
    required this.showToggleButton,
    required this.isWideSplit,
    required this.onToggleSidebar,
    required this.onOpenSettings,
    required this.connectionState,
    required this.connectionDetail,
    required this.onRetry,
  });

  final RawttyThemePreset theme;
  final bool showToggleButton;
  final bool isWideSplit;
  final VoidCallback onToggleSidebar;
  final VoidCallback onOpenSettings;
  final String connectionState;
  final String connectionDetail;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: theme.scaffoldBg,
      child: Column(
        children: [
          Container(
            height: 32,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            color: theme.surfaceBg,
            child: Row(
              children: [
                if (showToggleButton) ...[
                  GestureDetector(
                    onTap: onToggleSidebar,
                    child: Icon(
                      isWideSplit ? Icons.view_sidebar_outlined : Icons.menu,
                      size: 18,
                      color: theme.textMuted,
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                Text(
                  'rawtty',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: theme.textPrimary,
                  ),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: onOpenSettings,
                  child: Icon(Icons.tune, size: 16, color: theme.textMuted),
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
                    Icon(Icons.terminal, size: 40, color: theme.borderColor),
                    const SizedBox(height: 10),
                    Text(
                      connectionDetail.isNotEmpty
                          ? connectionDetail
                          : 'Select a session to attach',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, color: theme.textMuted),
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
      ),
    );
  }
}
