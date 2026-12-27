import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../state/host_controller.dart';
import '../storage/app_state_store.dart';
import '../storage/native_vault.dart';
import '../theme/rawtty_theme.dart';

/// Interrupts a session and says so when that did not reach it.
Future<void> interruptOrTell(
  BuildContext context,
  HostController controller,
  String? terminalId,
) async {
  if (terminalId == null) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    if (await controller.interruptTerminal(terminalId) != 'offline') return;
    messenger?.showSnackBar(
      const SnackBar(content: Text('Not interrupted: not connected to the host.')),
    );
  } catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text('Not interrupted: $e')));
  }
}

/// The message field of Chat and Raw VT. It keeps one draft per session, which both share, and
/// attaches a file by uploading it to the session's machine and adding its path to the text.
class MessageComposer extends StatefulWidget {
  const MessageComposer({
    super.key,
    required this.store,
    required this.controller,
    required this.terminalId,
    required this.focusNode,
    required this.onSend,
    this.isWorking = false,
    this.hint = 'Message agent…',
  });

  final AppStateStore store;
  final HostController controller;
  final String? terminalId;
  final FocusNode focusNode;

  /// Sends the text. The field is cleared when this returns true and kept when it does not, or
  /// when it throws a [StateError], whose message is shown.
  final Future<bool> Function(String text) onSend;

  /// Shows a stop button in place of the send button while the field is empty.
  final bool isWorking;
  final String hint;

  @override
  State<MessageComposer> createState() => _MessageComposerState();
}

class _MessageComposerState extends State<MessageComposer> {
  late final TextEditingController _text = TextEditingController(text: _draft);
  late final ContentInsertionConfiguration _contentInsertionConfig;
  bool _picking = false;

  String get _draft {
    final tid = widget.terminalId;
    return tid == null ? '' : widget.controller.draftFor(tid);
  }

  @override
  void initState() {
    super.initState();
    _contentInsertionConfig = ContentInsertionConfiguration(
      allowedMimeTypes: const ['image/png', 'image/jpeg', 'image/webp', 'image/gif'],
      onContentInserted: _onKeyboardInsertedImage,
    );
  }

  @override
  void didUpdateWidget(covariant MessageComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.terminalId == widget.terminalId) return;
    // Every edit is already saved as its session's draft.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _show(_draft);
    });
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _show(String text) {
    if (_text.text == text) return;
    _text.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  /// Shows [text] above the field, not over its send button.
  void _snack(String text, {int seconds = 4}) {
    final view = MediaQuery.of(context);
    final box = context.findRenderObject()! as RenderBox;
    final below = view.size.height - view.viewInsets.bottom - box.localToGlobal(Offset.zero).dy;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        duration: Duration(seconds: seconds),
        behavior: SnackBarBehavior.floating,
        margin: EdgeInsets.fromLTRB(12, 0, 12, below + 6),
        content: Text(text),
      ),
    );
  }

  Future<void> _send() async {
    final text = _text.text;
    final tid = widget.terminalId;
    if (tid == null || text.trim().isEmpty) return;
    try {
      if (!await widget.onSend(text)) return;
    } on StateError catch (e) {
      if (mounted) _snack(e.message);
      return;
    }
    if (widget.controller.draftFor(tid) == text) widget.controller.setDraft(tid, '');
    if (mounted && widget.terminalId == tid && _text.text == text) _text.clear();
  }

  Future<void> _attach(NativeImagePayload file) async {
    final tid = widget.terminalId;
    if (tid == null) return;
    final controller = widget.controller;
    try {
      final path = HostController.formatShellPathForPaste(
        await controller.putFileToActiveTerminal(name: file.name, bytes: file.bytes),
      );
      if (path.isEmpty) return;
      // Into the draft it was picked for, also when another session is in view by now.
      final draft = controller.draftFor(tid);
      final gap = draft.isEmpty || draft.endsWith(' ') || draft.endsWith('\n') ? '' : ' ';
      controller.setDraft(tid, '$draft$gap$path ');
      if (!mounted) return;
      if (widget.terminalId == tid) _show(controller.draftFor(tid));
      _snack('Attached: ${file.name}', seconds: 2);
    } catch (e) {
      if (mounted) _snack('Upload failed: ${attachErrorText(e)}');
    }
  }

  Future<void> _pick(
    Future<NativeImagePayload?> Function() pick, {
    String? whenNone,
  }) async {
    if (_picking || widget.controller.uploadingImage) return;
    _picking = true;
    final tid = widget.controller.selectedTerminalId;
    final host = widget.controller.activeHost?.id;
    try {
      final file = await pick();
      if (!mounted) return;
      if (file != null &&
          (widget.controller.selectedTerminalId != tid || widget.controller.activeHost?.id != host)) {
        throw 'another session was opened';
      }
      if (file != null) {
        await _attach(file);
      } else if (whenNone != null) {
        _snack(whenNone);
      }
    } catch (e) {
      if (mounted) _snack('Could not attach it: ${attachErrorText(e)}');
    } finally {
      _picking = false;
    }
  }

  void _onKeyboardInsertedImage(KeyboardInsertedContent content) {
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
    unawaited(_attach(NativeImagePayload(name: 'paste.$ext', bytes: data)));
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final prefs = widget.store.prefs;
    final vault = widget.store.vault;
    return _ComposerBar(
      theme: RawttyThemePreset.byId(prefs.themeId),
      controller: _text,
      focusNode: widget.focusNode,
      contentInsertionConfig: _contentInsertionConfig,
      autocorrectEnabled: prefs.keyboardAutocorrect != 'off',
      sending: ctrl.sendingPrompt,
      uploadingImage: ctrl.uploadingImage,
      isWorking: widget.isWorking,
      hint: widget.hint,
      onChanged: (text) {
        final tid = widget.terminalId;
        if (tid != null) ctrl.setDraft(tid, text);
      },
      onSend: () => unawaited(_send()),
      onInterrupt: () => unawaited(interruptOrTell(context, ctrl, widget.terminalId)),
      onPasteImage: () => unawaited(
        _pick(vault.getClipboardImage, whenNone: 'No image found on clipboard'),
      ),
      onPickImage: () => unawaited(_pick(vault.pickImage)),
      onPickFile: () => unawaited(_pick(vault.pickFile)),
    );
  }
}

/// What to show the user of an error from the platform or the upload.
String attachErrorText(Object e) => switch (e) {
  PlatformException(:final message?) => message,
  StateError(:final message) => message,
  _ => '$e',
};

/// Ultra-slim single-pill composer maximizing vertical reading space.
/// Keeps `TextField` strictly outside `ValueListenableBuilder` with a cached
/// `ContentInsertionConfiguration` so typing and iOS Spacebar floating-cursor
/// trackpad gestures never lag or reset.
class _ComposerBar extends StatelessWidget {
  const _ComposerBar({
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
    required this.onPickFile,
    required this.hint,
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
  final VoidCallback onPickFile;
  final String hint;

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
                    tooltip: 'Attach an image or file',
                    enabled: !uploadingImage && !sending,
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                    color: theme.surfaceBg,
                    onSelected: (choice) {
                      if (choice == 'clipboard') {
                        onPasteImage();
                      } else if (choice == 'photos') {
                        onPickImage();
                      } else if (choice == 'file') {
                        onPickFile();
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
                      PopupMenuItem(
                        value: 'file',
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.insert_drive_file_outlined, size: 16, color: theme.accentColor),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                'Choose a file',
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
                            Icons.attach_file,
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
                        hintText: hint,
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
