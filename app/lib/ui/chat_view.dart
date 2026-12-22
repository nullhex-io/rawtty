import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/rust_bridge.dart';
import '../state/host_controller.dart';
import '../storage/app_state_store.dart';
import '../storage/native_vault.dart';
import '../terminal/terminal_view_model.dart';
import '../theme/rawtty_theme.dart';
import 'chat_transcript_parser.dart';

/// Pluggable data-source contract for Chat View (Option 3C):
/// Combines universal `herdr-core` `terminal.read` history + live `libghostty-vt` primary screen.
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

/// High-space conversational Chat View alongside Raw VT:
/// - Full-bleed edge-to-edge layout (more readable text per screen than Raw VT's fixed grid!)
/// - Automatically loads scrollback history (`terminal.read`) and merges seamlessly with live
///   streaming VT output while stripping trailing TUI prompt/shortcut chrome.
/// - Reflows hard-wrapped agent paragraphs into clean proportional prose with inline code/bold,
///   fenced monospace code panels, right-aligned user bubbles, and collapsible tool summaries.
/// - Preserves strict safety invariant: disables free-text composer whenever `status == 'blocked'`
///   or `altScreen == true`, surfacing raw prompt lines + explicit safe keys instead.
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
  final FocusNode _composerFocusNode = FocusNode();
  final FocusNode _selectionFocusNode = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final ValueNotifier<int> _feedContentVersion = ValueNotifier<int>(0);
  late final ContentInsertionConfiguration _contentInsertionConfig;

  String? _boundTerminalId;
  String? _lastBackfilledTid;
  int _lastBackfilledTurn = -1;
  bool _backfillInFlight = false;
  DateTime? _lastWorkingBackfillAt;
  bool _pickingImage = false;
  bool _pinnedToBottom = true;
  bool _lastAltScreen = false;
  int _lastSeenContentVersion = 0;
  DateTime? _lastFeedPushAt;
  Timer? _feedCoalesceTimer;
  int _lastContentSignature = 0;
  double _lastViewportHeight = 0;
  final Set<String> _expandedTools = <String>{};

  // Memoized parse result keyed on exact content identity so cursor-only ticks never re-parse.
  (String?, String, int, int)? _memoKey;
  List<String> _memoLiveLines = const [];
  List<ChatBlock> _memoBlocks = const [];

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScroll);
    final vm = widget.controller.terminalViewModel;
    _lastAltScreen = vm.altScreen;
    _lastSeenContentVersion = vm.contentVersion;
    _feedContentVersion.value = vm.contentVersion;
    vm.addListener(_onTerminalVmChanged);
    _contentInsertionConfig = ContentInsertionConfiguration(
      allowedMimeTypes: const [
        'image/png',
        'image/jpeg',
        'image/webp',
        'image/gif',
      ],
      onContentInserted: _handleKeyboardInsertedContent,
    );
  }

  @override
  void didUpdateWidget(covariant ChatActivityView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.terminalViewModel.removeListener(_onTerminalVmChanged);
      final vm = widget.controller.terminalViewModel;
      _lastAltScreen = vm.altScreen;
      _lastSeenContentVersion = vm.contentVersion;
      _feedContentVersion.value = vm.contentVersion;
      vm.addListener(_onTerminalVmChanged);
    }
  }

  void _onTerminalVmChanged() {
    final vm = widget.controller.terminalViewModel;
    final alt = vm.altScreen;
    final altChanged = alt != _lastAltScreen;
    if (altChanged) {
      _lastAltScreen = alt;
      _feedCoalesceTimer?.cancel();
      _feedCoalesceTimer = null;
      _lastSeenContentVersion = vm.contentVersion;
      _lastFeedPushAt = DateTime.now();
      _feedContentVersion.value = vm.contentVersion;
      if (mounted) setState(() {});
      return;
    }
    final cv = vm.contentVersion;
    if (cv == _lastSeenContentVersion) {
      // Cursor-only blink (no dirty grid rows) -> skip Chat feed rebuild completely.
      return;
    }
    _lastSeenContentVersion = cv;
    final now = DateTime.now();
    const minInterval = Duration(milliseconds: 80);
    if (_lastFeedPushAt == null || now.difference(_lastFeedPushAt!) >= minInterval) {
      _feedCoalesceTimer?.cancel();
      _feedCoalesceTimer = null;
      _lastFeedPushAt = now;
      _feedContentVersion.value = cv;
    } else if (_feedCoalesceTimer == null) {
      final remaining = minInterval - now.difference(_lastFeedPushAt!);
      _feedCoalesceTimer = Timer(remaining, () {
        _feedCoalesceTimer = null;
        if (!mounted) return;
        _lastFeedPushAt = DateTime.now();
        _feedContentVersion.value = widget.controller.terminalViewModel.contentVersion;
      });
    }
  }

  void _handleKeyboardInsertedContent(KeyboardInsertedContent content) {
    unawaited(_onKeyboardInsertedImage(content));
  }

  @override
  void dispose() {
    _feedCoalesceTimer?.cancel();
    widget.controller.terminalViewModel.removeListener(_onTerminalVmChanged);
    _feedContentVersion.dispose();
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    _selectionFocusNode.dispose();
    _composerFocusNode.dispose();
    _composerCtrl.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    // Both Chat and alt-screen lists are reverse: true, so 0.0 is always the bottom (latest).
    final nearBottom = pos.pixels <= 84.0;
    if (nearBottom != _pinnedToBottom) {
      setState(() => _pinnedToBottom = nearBottom);
    }
  }

  /// The blocks the feed shows now, for finding a block again after new output arrived.
  List<ChatBlock> _shownBlocks = const [];

  /// Scrolls the feed until the block with [blockId] sits at the top. The list builds its
  /// rows lazily, so it first moves a screen at a time until that row exists; it stops at
  /// either end of the feed.
  Future<void> _jumpToBlock(String blockId) async {
    while (mounted && _scrollCtrl.hasClients) {
      final at = _shownBlocks.indexWhere((b) => b.id == blockId);
      if (at < 0) return;
      // Reversed list: index 0 is the latest block.
      final listIndex = _shownBlocks.length - 1 - at;
      final pos = _scrollCtrl.position;
      RenderSliverList? found;
      void visit(RenderObject o) {
        if (found != null) return;
        if (o is RenderSliverList) {
          found = o;
        } else {
          o.visitChildren(visit);
        }
      }

      final scrollable = pos.context.storageContext;
      if (!scrollable.mounted) return;
      scrollable.findRenderObject()?.visitChildren(visit);
      final list = found;
      final first = list?.firstChild;
      final last = list?.lastChild;
      if (list == null || first == null || last == null) return;
      final hi = list.indexOf(last);
      if (listIndex >= list.indexOf(first) && listIndex <= hi) {
        RenderBox? row = first;
        while (row != null && list.indexOf(row) != listIndex) {
          row = list.childAfter(row);
        }
        if (row == null) return;
        final target = RenderAbstractViewport.of(row)
            .getOffsetToReveal(row, 1.0)
            .offset
            .clamp(pos.minScrollExtent, pos.maxScrollExtent);
        await _scrollCtrl.animateTo(
          target,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
        return;
      }
      // A higher index is older and further up.
      final step = pos.viewportDimension * 0.9;
      final next = (listIndex > hi ? pos.pixels + step : pos.pixels - step)
          .clamp(pos.minScrollExtent, pos.maxScrollExtent);
      if (next == pos.pixels) return;
      _scrollCtrl.jumpTo(next);
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  /// Lists the user's prompts, newest first; a tap scrolls the feed to that prompt.
  void _showPromptList(List<ChatBlock> blocks, RawttyThemePreset theme) {
    final prompts = <int>[
      for (var i = blocks.length - 1; i >= 0; i--)
        if (blocks[i].kind == ChatBlockKind.user) i,
    ];
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: theme.surfaceBg,
      builder: (ctx) => SafeArea(
        child: ListView.separated(
          shrinkWrap: true,
          padding: const EdgeInsets.symmetric(vertical: 6),
          itemCount: prompts.length,
          separatorBuilder: (_, _) => Divider(height: 1, color: theme.borderColor),
          itemBuilder: (_, n) {
            final index = prompts[n];
            return ListTile(
              dense: true,
              title: Text(
                blocks[index].text.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: theme.textPrimary),
              ),
              onTap: () {
                Navigator.of(ctx).pop();
                unawaited(_jumpToBlock(blocks[index].id));
              },
            );
          },
        ),
      ),
    );
  }

  void _scrollToBottom({bool animated = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      if (_scrollCtrl.position.pixels <= 1.0) return;
      if (animated) {
        _scrollCtrl.animateTo(
          0.0,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      } else {
        _scrollCtrl.jumpTo(0.0);
      }
    });
  }

  void _scheduleTerminalSync(
    String? tid,
    HostTerminalInfo? term,
    bool isLive,
    bool isWorking,
  ) {
    if (!isLive) {
      // Force fresh backfill upon reconnect even if turn number did not change.
      _lastBackfilledTid = null;
      _lastBackfilledTurn = -1;
    }

    if (tid != _boundTerminalId) {
      final prevTid = _boundTerminalId;
      final prevDraft = _composerCtrl.text;
      _boundTerminalId = tid;
      _expandedTools.clear();
      _pinnedToBottom = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (prevTid != null) {
          widget.controller.setDraft(prevTid, prevDraft);
        }
        if (_boundTerminalId == tid) {
          final nextDraft = tid != null ? widget.controller.draftFor(tid) : '';
          if (_composerCtrl.text != nextDraft) {
            _composerCtrl.text = nextDraft;
            _composerCtrl.selection = TextSelection.collapsed(
              offset: nextDraft.length,
            );
          }
        }
      });
    }

    if (tid == null || !isLive || _backfillInFlight) return;
    final turn = (term?.turn ?? BigInt.zero).toInt();
    final needsTurnRefresh =
        _lastBackfilledTid != tid || _lastBackfilledTurn != turn;
    final now = DateTime.now();
    final needsWorkingRefresh = isWorking &&
        (_lastWorkingBackfillAt == null ||
            now.difference(_lastWorkingBackfillAt!) >= const Duration(seconds: 5));

    if (needsTurnRefresh || needsWorkingRefresh) {
      _backfillInFlight = true;
      if (isWorking) _lastWorkingBackfillAt = now;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        try {
          if (!mounted || widget.controller.selectedTerminalId != tid) return;
          final ok = await widget.controller.refreshBackfill(tid, lines: 300);
          if (ok && mounted && widget.controller.selectedTerminalId == tid) {
            _lastBackfilledTid = tid;
            _lastBackfilledTurn = turn;
          }
        } finally {
          _backfillInFlight = false;
        }
      });
    }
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

  String _deliveryLabel(PromptDeliveryState s) {
    switch (s) {
      case PromptDeliveryState.sending:
        return 'Sending…';
      case PromptDeliveryState.waitingForDraft:
        return 'Waiting for desktop draft…';
      case PromptDeliveryState.delivered:
        return 'Delivered';
      case PromptDeliveryState.unknown:
        return 'Check Raw VT';
      case PromptDeliveryState.failed:
        return 'Send failed';
    }
  }

  void _insertUploadedPathIntoComposer(String remotePath) {
    final token = HostController.formatShellPathForPaste(remotePath);
    if (token.isEmpty) return;
    final current = _composerCtrl.text;
    final needsSpace =
        current.isNotEmpty && !current.endsWith(' ') && !current.endsWith('\n');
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
            content: Text(
              'Uploaded ${img.name} for $targetTid (switched session; not inserted)',
            ),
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

  Future<void> _openExternalUrl(String url) async {
    if (widget.store.prefs.hapticsEnabled) {
      unawaited(HapticFeedback.selectionClick());
    }
    final opened = await widget.store.vault.openExternalUrl(url);
    if (!opened && mounted) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text('Could not open link: $url'),
          ),
        );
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
    return LayoutBuilder(
      builder: (context, constraints) {
        final h = constraints.maxHeight;
        if (_lastViewportHeight > 0 && h < _lastViewportHeight - 40.0) {
          // Soft keyboard shrank the viewport (even inside Scaffold(resizeToAvoidBottomInset: true),
          // which consumes MediaQuery.viewInsets.bottom) -> auto-scroll back to bottom!
          _pinnedToBottom = true;
          _scrollToBottom();
        }
        _lastViewportHeight = h;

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
        final vm = ctrl.terminalViewModel;
        final term = ctrl.selectedTerminal;
        final tid = ctrl.selectedTerminalId;
        final isLive = ctrl.connectionState == 'connected' &&
            ctrl.terminalEndedReason == null &&
            (term == null || term.state == 'live');
        final blockedOrAlt = _isBlockedOrPicker(term, vm);
        final isWorking = isLive && term?.statusState == 'working';
        final isError = term?.statusState == 'error';
        final showSlimStatus = !isLive || isWorking || blockedOrAlt || isError;

        _scheduleTerminalSync(tid, term, isLive, isWorking);

        // Clean proportional body size (slightly larger & easier to scan than fixed monospace grid).
        final bodyFontSize = (prefs.fontSize + 1.8).clamp(11.5, 19.0);
        final codeFontSize = (prefs.fontSize + 0.3).clamp(10.0, 17.5);

        return Column(
          children: [
            // Zero wasted top space when idle/done! Slim 22dp banner ONLY when working/blocked/error/offline.
            if (showSlimStatus && term != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: blockedOrAlt
                      ? const Color(0xFF2B200B)
                      : theme.surfaceBg,
                  border: Border(
                    bottom: BorderSide(
                      color: blockedOrAlt
                          ? const Color(0xFFF59E0B)
                          : theme.borderColor,
                      width: 0.6,
                    ),
                  ),
                ),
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
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            (term.statusMsg ?? '').trim().isNotEmpty
                                ? term.statusMsg!.trim()
                                : (term.statusTitle ?? '').trim().isNotEmpty
                                    ? term.statusTitle!.trim()
                                    : (blockedOrAlt
                                        ? 'Action required'
                                        : 'Working…'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: blockedOrAlt
                                  ? const Color(0xFFFDE68A)
                                  : theme.textPrimary,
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
                        else if (isWorking)
                          GestureDetector(
                            onTap: () => unawaited(ctrl.interruptActiveTerminal()),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFF7F1D1D),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: const Text(
                                'Stop',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    if (term.statusProgress != null &&
                        term.statusProgress! >= 0 &&
                        term.statusProgress! <= 100) ...[
                      const SizedBox(height: 4),
                      LinearProgressIndicator(
                        value: term.statusProgress! / 100.0,
                        minHeight: 2,
                        backgroundColor: theme.surfaceAltBg,
                      ),
                    ],
                  ],
                ),
              ),

            // Full-bleed edge-to-edge conversational feed isolated on coalesced `contentVersion`
            // so cursor-only ticks never rebuild Chat and 120Hz bursts never stall typing!
            Expanded(
              child: ValueListenableBuilder<int>(
                valueListenable: _feedContentVersion,
                builder: (context, contentVer, _) {
                  final dataSource = HerdrActivityDataSource(ctrl);
                  final backfill = tid != null ? ctrl.backfillTextFor(tid) : '';
                  final cols = term?.cols ?? ctrl.cols;

                  final memoKey = (tid, backfill, contentVer, cols);
                  if (memoKey != _memoKey) {
                    _memoKey = memoKey;
                    _memoLiveLines = dataSource.screenLines(vm, '');
                    final merged = ChatTranscriptParser.mergeHistoryAndLive(
                      backfillText: backfill,
                      liveLines: _memoLiveLines,
                    );
                    _memoBlocks =
                        ChatTranscriptParser.parse(merged, terminalCols: cols);
                  }
                  final liveLines = _memoLiveLines;

                  final blocks = List<ChatBlock>.from(_memoBlocks);

                  final activities = tid != null
                      ? dataSource.entriesFor(tid)
                      : const <ActivityEntry>[];
                  ActivityEntry? latestPending;
                  for (var i = activities.length - 1; i >= 0; i--) {
                    final a = activities[i];
                    if (a.kind == 'user_prompt') {
                      if (a.deliveryState == PromptDeliveryState.sending ||
                          a.deliveryState == PromptDeliveryState.waitingForDraft) {
                        latestPending = a;
                      }
                      break;
                    }
                  }
                  if (latestPending != null) {
                    final normPending =
                        ChatTranscriptParser.normalizeWhitespace(latestPending.text);
                    final tailStart = blocks.length > 6 ? blocks.length - 6 : 0;
                    var alreadyEchoed = false;
                    for (var i = blocks.length - 1; i >= tailStart; i--) {
                      if (blocks[i].kind == ChatBlockKind.user &&
                          ChatTranscriptParser.normalizeWhitespace(blocks[i].text) ==
                              normPending) {
                        alreadyEchoed = true;
                        break;
                      }
                    }
                    if (!alreadyEchoed) {
                      blocks.add(
                        ChatBlock(
                          id: 'pending:${latestPending.id}',
                          kind: ChatBlockKind.user,
                          text: latestPending.text,
                          deliveryHint: _deliveryLabel(latestPending.deliveryState!),
                        ),
                      );
                    }
                  }

                  _shownBlocks = blocks;
                  final sig = Object.hash(
                    tid,
                    blocks.length,
                    blocks.isNotEmpty ? blocks.last.text.length : 0,
                    liveLines.length,
                    liveLines.isNotEmpty ? liveLines.last.length : 0,
                    blockedOrAlt,
                  );
                  if (sig != _lastContentSignature) {
                    _lastContentSignature = sig;
                    if (_pinnedToBottom) {
                      _scrollToBottom();
                    }
                  }

                  return TerminalBackdropLayer(
                    theme: theme,
                    backdropId: prefs.backdropId,
                    backgroundDim: prefs.backgroundDim,
                    customImagePath: bgPath,
                    hasCustomImage: widget.store.hasCustomBackground,
                    child: Stack(
                      children: [
                        Opacity(
                          opacity: isLive ? 1.0 : 0.78,
                          child: blockedOrAlt
                              // Interactive TUI pickers / permission prompts: preserve 1:1 columns cleanly.
                              ? SelectionArea(
                                  focusNode: _selectionFocusNode,
                                  child: ListView(
                                    key: ValueKey('alt-list-$tid'),
                                    reverse: true,
                                    controller: _scrollCtrl,
                                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 12),
                                    children: [
                                      SingleChildScrollView(
                                        scrollDirection: Axis.horizontal,
                                        child: _RichInlineText(
                                          text: liveLines.isEmpty
                                              ? '(waiting for interactive prompt...)'
                                              : liveLines.join('\n'),
                                          theme: theme,
                                          fontFamily: fontFamily,
                                          bodyFontSize: codeFontSize,
                                          codeFontSize: codeFontSize,
                                          lineHeight: prefs.lineHeight,
                                          parseMarkdown: false,
                                          baseStyle: TextStyle(
                                            fontFamily: fontFamily,
                                            fontSize: codeFontSize,
                                            height: prefs.lineHeight,
                                            color: theme.terminalFg,
                                          ),
                                          onOpenUrl: (url) =>
                                              unawaited(_openExternalUrl(url)),
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              : RefreshIndicator(
                                  onRefresh: () async {
                                    if (tid != null) {
                                      await ctrl.refreshBackfill(tid, lines: 300);
                                    }
                                  },
                                  child: SelectionArea(
                                    focusNode: _selectionFocusNode,
                                    child: blocks.isEmpty
                                        ? ListView(
                                            physics:
                                                const AlwaysScrollableScrollPhysics(),
                                            padding: const EdgeInsets.all(24),
                                            children: [
                                              const SizedBox(height: 36),
                                              Center(
                                                child: Text(
                                                  isLive
                                                      ? 'Waiting for agent output…'
                                                      : 'No transcript captured yet',
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    color: theme.textMuted,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          )
                                        : ListView.builder(
                                            key: ValueKey('chat-list-$tid'),
                                            reverse: true,
                                            controller: _scrollCtrl,
                                            physics:
                                                const AlwaysScrollableScrollPhysics(),
                                            padding: const EdgeInsets.fromLTRB(
                                              10,
                                              6,
                                              10,
                                              14,
                                            ),
                                            itemCount: blocks.length,
                                            itemBuilder: (context, idx) {
                                              final block = blocks[blocks.length - 1 - idx];
                                              switch (block.kind) {
                                                case ChatBlockKind.user:
                                                  return _UserChatBubble(
                                                    text: block.text,
                                                    deliveryHint: block.deliveryHint,
                                                    theme: theme,
                                                    fontFamily: fontFamily,
                                                    fontSize: bodyFontSize,
                                                    onOpenUrl: (url) => unawaited(
                                                      _openExternalUrl(url),
                                                    ),
                                                  );
                                                case ChatBlockKind.tool:
                                                  final expanded =
                                                      _expandedTools.contains(block.id);
                                                  return _ToolChipRow(
                                                    summary:
                                                        block.summary ?? block.text,
                                                    fullText: block.text,
                                                    expanded: expanded,
                                                    theme: theme,
                                                    fontFamily: fontFamily,
                                                    codeFontSize: codeFontSize - 0.5,
                                                    onOpenUrl: (url) => unawaited(
                                                      _openExternalUrl(url),
                                                    ),
                                                    onToggle: () => setState(() {
                                                      if (expanded) {
                                                        _expandedTools.remove(block.id);
                                                      } else {
                                                        _expandedTools.add(block.id);
                                                      }
                                                    }),
                                                  );
                                                case ChatBlockKind.table:
                                                  return _ChatTableBlock(
                                                    table: block.table!,
                                                    theme: theme,
                                                    fontFamily: fontFamily,
                                                    bodyFontSize: bodyFontSize,
                                                    codeFontSize: codeFontSize,
                                                    hapticsEnabled: prefs.hapticsEnabled,
                                                    onOpenUrl: (url) => unawaited(
                                                      _openExternalUrl(url),
                                                    ),
                                                  );
                                                case ChatBlockKind.agent:
                                                  return _AgentMessageBlock(
                                                    text: block.text,
                                                    theme: theme,
                                                    fontFamily: fontFamily,
                                                    bodyFontSize: bodyFontSize,
                                                    codeFontSize: codeFontSize,
                                                    lineHeight: (prefs.lineHeight + 0.15)
                                                        .clamp(1.2, 1.55),
                                                    hapticsEnabled: prefs.hapticsEnabled,
                                                    onOpenUrl: (url) => unawaited(
                                                      _openExternalUrl(url),
                                                    ),
                                                  );
                                              }
                                            },
                                          ),
                                  ),
                                ),
                        ),
                        // With a prompt in the feed: a list of them to jump to.
                        if (!blockedOrAlt && blocks.any((b) => b.kind == ChatBlockKind.user))
                          Positioned(
                            right: 12,
                            top: 8,
                            child: Tooltip(
                              message: 'Jump to a prompt',
                              child: GestureDetector(
                                onTap: () => _showPromptList(blocks, theme),
                                child: Container(
                                  padding: const EdgeInsets.all(6),
                                  decoration: BoxDecoration(
                                    color: theme.surfaceBg.withValues(alpha: 0.92),
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(color: theme.borderColor),
                                  ),
                                  child: Icon(
                                    Icons.format_list_bulleted,
                                    size: 15,
                                    color: theme.textMuted,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        // Floating jump-to-latest pill when user scrolled up to read history.
                        if (!_pinnedToBottom && (blocks.isNotEmpty || blockedOrAlt))
                          Positioned(
                            right: 12,
                            bottom: 10,
                            child: GestureDetector(
                              onTap: () {
                                setState(() => _pinnedToBottom = true);
                                _scrollToBottom(animated: true);
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: theme.surfaceBg.withValues(alpha: 0.92),
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(color: theme.accentColor),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.arrow_downward,
                                      size: 13,
                                      color: theme.accentColor,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      'Latest',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: theme.textPrimary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),

            // Bottom Composer OR Safe Blocked/Alt-Screen Control Bar
            if (!isLive)
              _OfflineChatBar(
                reason: ctrl.terminalEndedReason ?? ctrl.connectionDetail,
                onRetry: ctrl.retryConnection,
                onBackToSessions: widget.onBackToSessions,
              )
            else if (blockedOrAlt)
              _SafePromptControlBar(
                isAltScreen: vm.altScreen,
                onTakeOver: ctrl.watching ? ctrl.takeOver : null,
                onSendBytes: ctrl.sendRawBytes,
                onScrollLines: ctrl.scrollTerminal,
                onInterrupt: () => unawaited(ctrl.interruptActiveTerminal()),
                onOpenVt: widget.onSwitchToVt,
              )
            else
              _SlimComposerBar(
                theme: theme,
                controller: _composerCtrl,
                focusNode: _composerFocusNode,
                contentInsertionConfig: _contentInsertionConfig,
                autocorrectEnabled: prefs.keyboardAutocorrect != 'off',
                sending: ctrl.sendingPrompt,
                uploadingImage: ctrl.uploadingImage,
                isWorking: isWorking,
                onChanged: (v) {
                  if (tid != null) ctrl.setDraft(tid, v);
                },
                onSend: () async {
                  final text = _composerCtrl.text;
                  if (text.trim().isEmpty) return;
                  setState(() => _pinnedToBottom = true);
                  final accepted = await ctrl.sendChatPrompt(text);
                  if (accepted && mounted && _composerCtrl.text == text) {
                    _composerCtrl.clear();
                  }
                  _scrollToBottom(animated: true);
                },
                onInterrupt: () => unawaited(ctrl.interruptActiveTerminal()),
                onPasteImage: () => unawaited(_pasteClipboardImage()),
                onPickImage: () => unawaited(_pickPhotoImage()),
              ),
          ],
        );
      },
    );
      },
    );
  }
}

class _UserChatBubble extends StatelessWidget {
  const _UserChatBubble({
    required this.text,
    required this.theme,
    required this.fontFamily,
    required this.fontSize,
    required this.onOpenUrl,
    this.deliveryHint,
  });

  final String text;
  final RawttyThemePreset theme;
  final String fontFamily;
  final double fontSize;
  final void Function(String url) onOpenUrl;
  final String? deliveryHint;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.84,
        ),
        margin: const EdgeInsets.only(top: 6, bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
        decoration: BoxDecoration(
          color: theme.accentColor.withValues(alpha: theme.isLight ? 0.16 : 0.20),
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(13),
            topRight: Radius.circular(13),
            bottomLeft: Radius.circular(13),
            bottomRight: Radius.circular(4),
          ),
          border: Border.all(
            color: theme.accentColor.withValues(alpha: 0.42),
            width: 0.8,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            _RichInlineText(
              text: text,
              theme: theme,
              fontFamily: fontFamily,
              bodyFontSize: fontSize,
              codeFontSize: fontSize - 0.5,
              lineHeight: 1.32,
              parseMarkdown: false,
              baseStyle: TextStyle(
                fontSize: fontSize,
                height: 1.32,
                color: theme.textPrimary,
              ),
              onOpenUrl: onOpenUrl,
            ),
            if (deliveryHint != null) ...[
              const SizedBox(height: 2),
              Text(
                deliveryHint!,
                style: TextStyle(
                  fontSize: 9.5,
                  color: theme.textMuted,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ToolChipRow extends StatelessWidget {
  const _ToolChipRow({
    required this.summary,
    required this.fullText,
    required this.expanded,
    required this.theme,
    required this.fontFamily,
    required this.codeFontSize,
    required this.onOpenUrl,
    required this.onToggle,
  });

  final String summary;
  final String fullText;
  final bool expanded;
  final RawttyThemePreset theme;
  final String fontFamily;
  final double codeFontSize;
  final void Function(String url) onOpenUrl;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final isMultiLine = fullText.contains('\n') || fullText.length > 78;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 2.5),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: theme.surfaceBg.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: theme.borderColor.withValues(alpha: 0.7)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: isMultiLine ? onToggle : null,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    expanded ? fullText.split('\n').first.trim() : summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: fontFamily,
                      fontSize: codeFontSize.clamp(9.5, 13.0),
                      color: theme.textMuted,
                    ),
                  ),
                ),
                if (isMultiLine)
                  Icon(
                    expanded ? Icons.expand_less : Icons.expand_more,
                    size: 14,
                    color: theme.textMuted,
                  ),
              ],
            ),
          ),
          if (expanded) ...[
            const SizedBox(height: 4),
            _RichInlineText(
              text: fullText,
              theme: theme,
              fontFamily: fontFamily,
              bodyFontSize: codeFontSize.clamp(9.5, 13.5),
              codeFontSize: codeFontSize.clamp(9.5, 13.5),
              lineHeight: 1.28,
              parseMarkdown: false,
              baseStyle: TextStyle(
                fontFamily: fontFamily,
                fontSize: codeFontSize.clamp(9.5, 13.5),
                height: 1.28,
                color: theme.terminalFg.withValues(alpha: 0.88),
              ),
              onOpenUrl: onOpenUrl,
            ),
          ],
        ],
      ),
    );
  }
}

enum _InlinePartKind { plain, heading, code, bold, link, boldLink }

class _InlinePart {
  const _InlinePart(this.kind, this.text, {this.url});

  final _InlinePartKind kind;
  final String text;
  final String? url;
}

/// Leak-free rich text widget rendering headings, inline `` `code` ``, `**bold**`,
/// Markdown `[label](https://...)` links, and bare `http(s)://` URLs while keeping
/// native Flutter `SelectionArea` drag selection intact across links.
class _RichInlineText extends StatefulWidget {
  const _RichInlineText({
    required this.text,
    required this.theme,
    required this.fontFamily,
    required this.bodyFontSize,
    required this.codeFontSize,
    required this.lineHeight,
    required this.onOpenUrl,
    this.parseMarkdown = true,
    this.parseHeadings = false,
    this.baseStyle,
  });

  final String text;
  final RawttyThemePreset theme;
  final String fontFamily;
  final double bodyFontSize;
  final double codeFontSize;
  final double lineHeight;
  final void Function(String url) onOpenUrl;
  final bool parseMarkdown;
  final bool parseHeadings;
  final TextStyle? baseStyle;

  static final RegExp _headingPattern = RegExp(r'^#{1,4}\s+(.+)$');
  static final RegExp _mdLinkOnly = RegExp(
    r'^\[([^\]\n]+)\]\((https?://(?:[^\s()<>]+|\([^\s()<>]*\))+)\)$',
    caseSensitive: false,
  );
  static final RegExp _markdownInlinePattern = RegExp(
    r'(`[^`\n]+`|\[([^\]\n]+)\]\((https?://(?:[^\s()<>]+|\([^\s()<>]*\))+)\)|\*\*[^*\n]+\*\*|https?://[^\s<>"`{}\\\^\u2500-\u259F]+)',
    caseSensitive: false,
  );

  static final Map<(String, bool, bool), List<_InlinePart>> _parseCache = {};

  static List<_InlinePart> _parseCached(
    String raw, {
    required bool parseMarkdown,
    required bool parseHeadings,
  }) {
    final key = (raw, parseMarkdown, parseHeadings);
    final cached = _parseCache.remove(key);
    if (cached != null) {
      _parseCache[key] = cached;
      return cached;
    }
    if (_parseCache.length >= 128) {
      _parseCache.remove(_parseCache.keys.first);
    }
    final parsed = _parse(
      raw,
      parseMarkdown: parseMarkdown,
      parseHeadings: parseHeadings,
    );
    _parseCache[key] = parsed;
    return parsed;
  }

  static List<_InlinePart> _parse(
    String raw, {
    required bool parseMarkdown,
    required bool parseHeadings,
  }) {
    final parts = <_InlinePart>[];
    if (!parseMarkdown) {
      final urls = RawttyUrlDetector.detectAll(raw);
      if (urls.isEmpty) {
        return [_InlinePart(_InlinePartKind.plain, raw)];
      }
      var cursor = 0;
      for (final u in urls) {
        if (u.start > cursor) {
          parts.add(_InlinePart(_InlinePartKind.plain, raw.substring(cursor, u.start)));
        }
        parts.add(_InlinePart(_InlinePartKind.link, u.url, url: u.url));
        cursor = u.end;
      }
      if (cursor < raw.length) {
        parts.add(_InlinePart(_InlinePartKind.plain, raw.substring(cursor)));
      }
      return parts;
    }

    final lines = raw.split('\n');
    for (var i = 0; i < lines.length; i++) {
      if (i > 0) parts.add(const _InlinePart(_InlinePartKind.plain, '\n'));
      final line = lines[i];
      if (parseHeadings) {
        final headingMatch = _headingPattern.firstMatch(line.trimLeft());
        if (headingMatch != null) {
          final hText = headingMatch.group(1)!;
          final hUrls = RawttyUrlDetector.detectAll(hText);
          if (hUrls.isEmpty) {
            parts.add(_InlinePart(_InlinePartKind.heading, hText));
          } else {
            var hc = 0;
            for (final u in hUrls) {
              if (u.start > hc) {
                parts.add(_InlinePart(_InlinePartKind.heading, hText.substring(hc, u.start)));
              }
              parts.add(_InlinePart(_InlinePartKind.boldLink, u.url, url: u.url));
              hc = u.end;
            }
            if (hc < hText.length) {
              parts.add(_InlinePart(_InlinePartKind.heading, hText.substring(hc)));
            }
          }
          continue;
        }
      }

      var cursor = 0;
      for (final m in _markdownInlinePattern.allMatches(line)) {
        if (m.start > cursor) {
          parts.add(_InlinePart(_InlinePartKind.plain, line.substring(cursor, m.start)));
        }
        final tok = m.group(0)!;
        final mdLabel = m.group(2);
        final mdUrl = m.group(3);
        if (mdLabel != null && mdUrl != null) {
          final safe = MethodChannelNativeVault.parseSafeHttpUrl(mdUrl);
          if (safe != null) {
            parts.add(_InlinePart(_InlinePartKind.link, mdLabel, url: safe.toString()));
          } else {
            parts.add(_InlinePart(_InlinePartKind.plain, tok));
          }
        } else if (tok.startsWith('`') && tok.endsWith('`') && tok.length >= 2) {
          parts.add(_InlinePart(_InlinePartKind.code, tok.substring(1, tok.length - 1)));
        } else if (tok.startsWith('**') && tok.endsWith('**') && tok.length >= 4) {
          final inner = tok.substring(2, tok.length - 2);
          final innerMd = _mdLinkOnly.firstMatch(inner);
          if (innerMd != null) {
            final safe = MethodChannelNativeVault.parseSafeHttpUrl(innerMd.group(2)!);
            if (safe != null) {
              parts.add(_InlinePart(_InlinePartKind.boldLink, innerMd.group(1)!, url: safe.toString()));
            } else {
              parts.add(_InlinePart(_InlinePartKind.bold, inner));
            }
          } else {
            final innerUrls = RawttyUrlDetector.detectAll(inner);
            if (innerUrls.isEmpty) {
              parts.add(_InlinePart(_InlinePartKind.bold, inner));
            } else {
              var bc = 0;
              for (final u in innerUrls) {
                if (u.start > bc) {
                  parts.add(_InlinePart(_InlinePartKind.bold, inner.substring(bc, u.start)));
                }
                parts.add(_InlinePart(_InlinePartKind.boldLink, u.url, url: u.url));
                bc = u.end;
              }
              if (bc < inner.length) {
                parts.add(_InlinePart(_InlinePartKind.bold, inner.substring(bc)));
              }
            }
          }
        } else {
          final trimmed = RawttyUrlDetector.trimTrailingPunctuation(tok);
          final safe = MethodChannelNativeVault.parseSafeHttpUrl(trimmed);
          if (safe != null) {
            parts.add(_InlinePart(_InlinePartKind.link, trimmed, url: trimmed));
            if (trimmed.length < tok.length) {
              parts.add(_InlinePart(_InlinePartKind.plain, tok.substring(trimmed.length)));
            }
          } else {
            parts.add(_InlinePart(_InlinePartKind.plain, tok));
          }
        }
        cursor = m.end;
      }
      if (cursor < line.length) {
        parts.add(_InlinePart(_InlinePartKind.plain, line.substring(cursor)));
      }
    }
    return parts;
  }

  @override
  State<_RichInlineText> createState() => _RichInlineTextState();
}

class _RichInlineTextState extends State<_RichInlineText> {
  final List<TapGestureRecognizer> _recognizers = [];
  late TextSpan _span;

  @override
  void initState() {
    super.initState();
    _span = _buildSpan();
  }

  @override
  void didUpdateWidget(covariant _RichInlineText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.theme.id != widget.theme.id ||
        oldWidget.fontFamily != widget.fontFamily ||
        oldWidget.bodyFontSize != widget.bodyFontSize ||
        oldWidget.codeFontSize != widget.codeFontSize ||
        oldWidget.lineHeight != widget.lineHeight ||
        oldWidget.parseMarkdown != widget.parseMarkdown ||
        oldWidget.parseHeadings != widget.parseHeadings ||
        oldWidget.baseStyle != widget.baseStyle) {
      _span = _buildSpan();
    }
  }

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  TextSpan _buildSpan() {
    _disposeRecognizers();
    final parts = _RichInlineText._parseCached(
      widget.text,
      parseMarkdown: widget.parseMarkdown,
      parseHeadings: widget.parseHeadings,
    );
    final children = <InlineSpan>[];
    final theme = widget.theme;
    for (final p in parts) {
      switch (p.kind) {
        case _InlinePartKind.plain:
          children.add(TextSpan(text: p.text));
        case _InlinePartKind.heading:
          children.add(
            TextSpan(
              text: p.text,
              style: TextStyle(
                fontWeight: FontWeight.w700,
                fontSize: widget.bodyFontSize + 0.8,
                color: theme.accentColor,
              ),
            ),
          );
        case _InlinePartKind.code:
          children.add(
            TextSpan(
              text: p.text,
              style: TextStyle(
                fontFamily: widget.fontFamily,
                fontSize: widget.codeFontSize,
                color: theme.accentColor,
                backgroundColor: theme.surfaceAltBg.withValues(alpha: 0.7),
              ),
            ),
          );
        case _InlinePartKind.bold:
          children.add(
            TextSpan(
              text: p.text,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          );
        case _InlinePartKind.link:
        case _InlinePartKind.boldLink:
          final url = p.url!;
          final rec = TapGestureRecognizer()
            ..onTap = () {
              widget.onOpenUrl(url);
            };
          _recognizers.add(rec);
          children.add(
            TextSpan(
              text: p.text,
              recognizer: rec,
              style: TextStyle(
                color: theme.accentColor,
                fontWeight: p.kind == _InlinePartKind.boldLink
                    ? FontWeight.w700
                    : null,
                decoration: TextDecoration.underline,
                decorationColor: theme.accentColor.withValues(alpha: 0.75),
              ),
            ),
          );
      }
    }
    return TextSpan(
      children: children,
      style: widget.baseStyle ??
          TextStyle(
            fontSize: widget.bodyFontSize,
            height: widget.lineHeight,
            color: theme.terminalFg,
          ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Text.rich(_span);
  }
}

/// Full-width edge-to-edge agent message renderer supporting fenced monospace code blocks,
/// bold headings, inline `` `code` `` chips, `**bold**` text, and clickable hyperlinks.
class _AgentMessageBlock extends StatelessWidget {
  const _AgentMessageBlock({
    required this.text,
    required this.theme,
    required this.fontFamily,
    required this.bodyFontSize,
    required this.codeFontSize,
    required this.lineHeight,
    required this.hapticsEnabled,
    required this.onOpenUrl,
  });

  final String text;
  final RawttyThemePreset theme;
  final String fontFamily;
  final double bodyFontSize;
  final double codeFontSize;
  final double lineHeight;
  final bool hapticsEnabled;
  final void Function(String url) onOpenUrl;

  @override
  Widget build(BuildContext context) {
    final segments = _splitCodeFences(text);

    return Padding(
      padding: const EdgeInsets.only(top: 3, bottom: 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final seg in segments)
            if (seg.isCode)
              Container(
                margin: const EdgeInsets.symmetric(vertical: 4),
                decoration: BoxDecoration(
                  color: theme.surfaceBg.withValues(alpha: 0.90),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: theme.borderColor),
                ),
                child: Stack(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 8, 34, 8),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Text(
                          seg.text,
                          style: TextStyle(
                            fontFamily: fontFamily,
                            fontSize: codeFontSize,
                            height: 1.3,
                            color: theme.terminalFg,
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 2,
                      right: 2,
                      child: SelectionContainer.disabled(
                        child: IconButton(
                          tooltip: 'Copy code',
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          icon: Icon(
                            Icons.copy_rounded,
                            size: 14,
                            color: theme.textMuted,
                          ),
                          onPressed: () => _copyChatSnippet(
                            context,
                            seg.text,
                            'Copied code',
                            hapticsEnabled: hapticsEnabled,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else
              _RichInlineText(
                text: seg.text,
                theme: theme,
                fontFamily: fontFamily,
                bodyFontSize: bodyFontSize,
                codeFontSize: codeFontSize,
                lineHeight: lineHeight,
                parseMarkdown: true,
                parseHeadings: true,
                onOpenUrl: onOpenUrl,
              ),
        ],
      ),
    );
  }

  static List<({bool isCode, String text})> _splitCodeFences(String raw) {
    final out = <({bool isCode, String text})>[];
    final lines = raw.split('\n');
    final buf = <String>[];
    var inCode = false;

    void flush() {
      if (buf.isEmpty) return;
      final joined = buf.join('\n').trimRight();
      buf.clear();
      if (joined.isNotEmpty) {
        out.add((isCode: inCode, text: joined));
      }
    }

    for (final line in lines) {
      if (line.trim().startsWith('```')) {
        flush();
        inCode = !inCode;
      } else {
        buf.add(line);
      }
    }
    flush();
    return out;
  }
}

/// Native scrollable rounded Flutter table card for Markdown and multi-line CLI pipe tables.
/// Keeps columns crisp and readable with bounded cell widths so Notes wrap cleanly instead of mangling.
class _ChatTableBlock extends StatelessWidget {
  const _ChatTableBlock({
    required this.table,
    required this.theme,
    required this.fontFamily,
    required this.bodyFontSize,
    required this.codeFontSize,
    required this.hapticsEnabled,
    required this.onOpenUrl,
  });

  final ChatTableData table;
  final RawttyThemePreset theme;
  final String fontFamily;
  final double bodyFontSize;
  final double codeFontSize;
  final bool hapticsEnabled;
  final void Function(String url) onOpenUrl;

  Widget _buildCellText(String raw, {bool isHeader = false}) {
    final cellBodySize = (bodyFontSize - 1.0).clamp(10.5, 15.0);
    final cellCodeSize = (codeFontSize - 0.5).clamp(9.5, 14.0);
    return _RichInlineText(
      text: raw,
      theme: theme,
      fontFamily: fontFamily,
      bodyFontSize: cellBodySize,
      codeFontSize: cellCodeSize,
      lineHeight: 1.32,
      parseMarkdown: true,
      parseHeadings: false,
      baseStyle: TextStyle(
        fontSize: cellBodySize,
        height: 1.32,
        fontWeight: isHeader ? FontWeight.w700 : FontWeight.w400,
        color: isHeader ? theme.textPrimary : theme.terminalFg,
      ),
      onOpenUrl: onOpenUrl,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colCount = table.headers.length;
    if (colCount == 0) return const SizedBox.shrink();

    // Size each column proportionally to its longest content, bounded cleanly so short numeric
    // columns stay compact while wide prose columns wrap comfortably inside 248dp.
    final colWidths = <int, TableColumnWidth>{
      for (var c = 0; c < colCount; c++) c: const IntrinsicColumnWidth(),
    };
    final maxColWidths = List<double>.generate(colCount, (c) {
      var maxChars = table.headers[c].length;
      for (final row in table.rows) {
        if (c < row.length && row[c].length > maxChars) {
          maxChars = row[c].length;
        }
      }
      if (maxChars <= 14) return 128.0;
      if (maxChars <= 26) return 176.0;
      return 248.0;
    });

    final borderCol = theme.borderColor.withValues(alpha: 0.72);
    final innerBorderCol = theme.borderColor.withValues(alpha: 0.42);

    final hasHeader = table.headers.any((h) => h.isNotEmpty);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: theme.surfaceBg.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderCol),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Table(
              defaultVerticalAlignment: TableCellVerticalAlignment.top,
              columnWidths: colWidths,
              border: TableBorder(
                horizontalInside: BorderSide(color: innerBorderCol, width: 0.6),
                verticalInside: BorderSide(color: innerBorderCol, width: 0.5),
              ),
              children: [
                if (hasHeader)
                  TableRow(
                    decoration: BoxDecoration(
                      color: theme.surfaceAltBg.withValues(alpha: 0.9),
                    ),
                    children: [
                      for (var c = 0; c < colCount; c++)
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            minWidth: 56,
                            maxWidth: maxColWidths[c],
                          ),
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              10,
                              7,
                              c == colCount - 1 ? 32 : 10,
                              7,
                            ),
                            child: _buildCellText(
                              table.headers[c],
                              isHeader: true,
                            ),
                          ),
                        ),
                    ],
                  ),
                for (var r = 0; r < table.rows.length; r++)
                  TableRow(
                    decoration: BoxDecoration(
                      color: r.isOdd
                          ? theme.surfaceAltBg.withValues(alpha: 0.28)
                          : Colors.transparent,
                    ),
                    children: [
                      for (var c = 0; c < colCount; c++)
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            minWidth: 56,
                            maxWidth: maxColWidths[c],
                          ),
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              10,
                              7,
                              (!hasHeader && r == 0 && c == colCount - 1) ? 32 : 10,
                              7,
                            ),
                            child: _buildCellText(
                              c < table.rows[r].length ? table.rows[r][c] : '',
                            ),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
          Positioned(
            top: 2,
            right: 2,
            child: SelectionContainer.disabled(
              child: IconButton(
                tooltip: 'Copy table',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                icon: Icon(
                  Icons.copy_rounded,
                  size: 14,
                  color: theme.textMuted,
                ),
                onPressed: () {
                  String escCell(String s) => s.replaceAll('|', r'\|');
                  final lines = <String>[
                    if (hasHeader) ...[
                      '| ${table.headers.map(escCell).join(' | ')} |',
                      '| ${List.filled(colCount, '---').join(' | ')} |',
                    ],
                    for (final r in table.rows)
                      '| ${List.generate(colCount, (c) => escCell(c < r.length ? r[c] : '')).join(' | ')} |',
                  ];
                  _copyChatSnippet(
                    context,
                    lines.join('\n'),
                    'Copied table',
                    hapticsEnabled: hapticsEnabled,
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

void _copyChatSnippet(
  BuildContext context,
  String text,
  String label, {
  bool hapticsEnabled = true,
}) {
  if (text.isEmpty) return;
  unawaited(Clipboard.setData(ClipboardData(text: text)));
  if (hapticsEnabled) {
    unawaited(HapticFeedback.lightImpact());
  }
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        duration: const Duration(milliseconds: 1400),
        content: Text(label),
      ),
    );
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
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _SafePromptControlBar extends StatelessWidget {
  const _SafePromptControlBar({
    required this.isAltScreen,
    required this.onTakeOver,
    required this.onSendBytes,
    required this.onScrollLines,
    required this.onInterrupt,
    required this.onOpenVt,
  });

  final bool isAltScreen;

  /// Set while the session is only watched: its keys would not be typed.
  final VoidCallback? onTakeOver;
  final void Function(List<int> bytes) onSendBytes;
  final void Function(int deltaLines) onScrollLines;
  final VoidCallback onInterrupt;
  final VoidCallback onOpenVt;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    final kbOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Container(
      padding: EdgeInsets.fromLTRB(8, 6, 8, kbOpen ? 6 : (6 + bottomInset)),
      color: const Color(0xFF1A1610),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.shield_outlined, size: 14, color: Color(0xFFFBBF24)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  isAltScreen
                      ? 'Full-screen TUI active - use keys or Raw VT.'
                      : 'AGENT PROMPT - ACTION REQUIRED',
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFFDE68A),
                  ),
                ),
              ),
              TextButton(
                onPressed: onOpenVt,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('Open Raw VT', style: TextStyle(fontSize: 11)),
              ),
            ],
          ),
          const SizedBox(height: 5),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                if (onTakeOver != null)
                  _RawKeyBtn('Take over to answer', onTakeOver!)
                else ...[
                  _RawKeyBtn('↑', () => onSendBytes(const [0x1b, 0x5b, 0x41])),
                  _RawKeyBtn('↓', () => onSendBytes(const [0x1b, 0x5b, 0x42])),
                ],
                if (isAltScreen && onTakeOver == null) ...[
                  _RawKeyBtn('PgUp', () => onScrollLines(-6)),
                  _RawKeyBtn('PgDn', () => onScrollLines(6)),
                ],
                if (onTakeOver == null) ...[
                  _RawKeyBtn('Enter', () => onSendBytes(const [0x0d])),
                  _RawKeyBtn('Esc', () => onSendBytes(const [0x1b])),
                  _RawKeyBtn('Tab', () => onSendBytes(const [0x09])),
                  _RawKeyBtn('y', () => onSendBytes(utf8.encode('y'))),
                  _RawKeyBtn('n', () => onSendBytes(utf8.encode('n'))),
                ],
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
      padding: const EdgeInsets.only(right: 5),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Text(
              label,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 11.5,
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

/// Ultra-slim single-pill composer maximizing vertical reading space.
/// Keeps `TextField` strictly outside `ValueListenableBuilder` with a cached
/// `ContentInsertionConfiguration` so typing and iOS Spacebar floating-cursor
/// trackpad gestures never lag or reset.
class _SlimComposerBar extends StatelessWidget {
  const _SlimComposerBar({
    required this.theme,
    required this.controller,
    required this.focusNode,
    required this.contentInsertionConfig,
    required this.autocorrectEnabled,
    required this.sending,
    required this.uploadingImage,
    required this.isWorking,
    required this.onChanged,
    required this.onSend,
    required this.onInterrupt,
    required this.onPasteImage,
    required this.onPickImage,
  });

  final RawttyThemePreset theme;
  final TextEditingController controller;
  final FocusNode focusNode;
  final ContentInsertionConfiguration contentInsertionConfig;
  final bool autocorrectEnabled;
  final bool sending;
  final bool uploadingImage;
  final bool isWorking;
  final ValueChanged<String> onChanged;
  final VoidCallback onSend;
  final VoidCallback onInterrupt;
  final VoidCallback onPasteImage;
  final VoidCallback onPickImage;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    final kbOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Container(
      padding: EdgeInsets.fromLTRB(8, 5, 8, kbOpen ? 5 : (5 + bottomInset)),
      decoration: BoxDecoration(
        color: theme.surfaceBg,
        border: Border(top: BorderSide(color: theme.borderColor, width: 0.6)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: theme.scaffoldBg,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: theme.borderColor),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  PopupMenuButton<String>(
                    tooltip: 'Paste or pick image',
                    enabled: !uploadingImage && !sending,
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                    color: theme.surfaceBg,
                    onSelected: (choice) {
                      if (choice == 'clipboard') {
                        onPasteImage();
                      } else if (choice == 'photos') {
                        onPickImage();
                      }
                    },
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'clipboard',
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.content_paste, size: 16, color: theme.accentColor),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                'Paste clipboard image',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 13, color: theme.textPrimary),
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
                            Icon(Icons.photo_library_outlined, size: 16, color: theme.accentColor),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                'Choose from Photos',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 13, color: theme.textPrimary),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    icon: uploadingImage
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            Icons.add_photo_alternate_outlined,
                            size: 18,
                            color: theme.textMuted,
                          ),
                  ),
                  Expanded(
                    child: TextField(
                      controller: controller,
                      focusNode: focusNode,
                      enabled: !sending,
                      minLines: 1,
                      maxLines: 5,
                      autocorrect: autocorrectEnabled,
                      enableSuggestions: autocorrectEnabled,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      onChanged: onChanged,
                      // Android Gboard rich-image insertion only; on iOS, native paste + Photos picker
                      // handle images without interfering with UIKit floating-cursor spacebar drag.
                      contentInsertionConfiguration:
                          Platform.isAndroid ? contentInsertionConfig : null,
                      style: TextStyle(fontSize: 13.5, color: theme.textPrimary),
                      decoration: InputDecoration(
                        hintText: 'Message agent…',
                        hintStyle: TextStyle(color: theme.textMuted, fontSize: 13),
                        isDense: true,
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        contentPadding: const EdgeInsets.fromLTRB(2, 8, 8, 8),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller,
            builder: (context, val, _) {
              final hasText = val.text.trim().isNotEmpty;
              if (isWorking && !hasText) {
                return Material(
                  color: const Color(0xFF7F1D1D),
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: onInterrupt,
                    child: const SizedBox(
                      width: 34,
                      height: 34,
                      child: Icon(Icons.stop, size: 17, color: Colors.white),
                    ),
                  ),
                );
              }
              return Material(
                color: (sending || !hasText)
                    ? theme.surfaceAltBg
                    : theme.accentColor,
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: (sending || !hasText) ? null : onSend,
                  child: SizedBox(
                    width: 34,
                    height: 34,
                    child: sending
                        ? const Padding(
                            padding: EdgeInsets.all(9),
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            Icons.arrow_upward,
                            size: 17,
                            color: hasText
                                ? (theme.isLight ? Colors.white : const Color(0xFF0C0E12))
                                : theme.textMuted,
                          ),
                  ),
                ),
              );
            },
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
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    return Container(
      padding: EdgeInsets.fromLTRB(10, 8, 10, 8 + bottomInset),
      color: const Color(0xFF1B1517),
      child: Row(
        children: [
          const Icon(Icons.link_off, size: 15, color: Color(0xFFFCA5A5)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              reason.isEmpty ? 'Session disconnected' : reason,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11.5, color: Color(0xFFFCA5A5)),
            ),
          ),
          TextButton(onPressed: onBackToSessions, child: const Text('Sessions')),
          FilledButton.tonal(onPressed: onRetry, child: const Text('Retry')),
        ],
      ),
    );
  }
}
