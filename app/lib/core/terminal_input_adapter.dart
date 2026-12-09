import 'dart:convert';

import 'package:flutter/services.dart';

/// Swappable terminal input boundary.
///
/// Milestone 0 starts with [FlutterTextInputAdapter] (`TextInputClient`). If real-device
/// IME testing (Gate 3) exposes unacceptable iOS/Gboard defects, a thin native Swift/Kotlin
/// platform-view adapter can implement this interface without touching the Impeller canvas
/// renderer or the Rust core.
abstract class TerminalInputAdapter {
  bool get ctrlActive;
  bool get isAttached;

  void attach({
    required void Function(List<int> bytes) onBytes,
    required VoidCallback onStateChanged,
    required bool Function() isBracketedPaste,
    required bool Function() isAppCursorKeys,
  });

  void showKeyboard();
  void hideKeyboard();
  void setAutocorrect(bool enabled);
  void resetInputState();
  void toggleStickyCtrl();
  void sendRawBytes(List<int> bytes);
  void sendPasteText(String text);
  void sendSpecialKey(TerminalSpecialKey key);
  bool handleHardwareKey(KeyEvent event);
  void detach();
}

enum TerminalSpecialKey {
  escape,
  tab,
  enter,
  space,
  backspace,
  up,
  down,
  left,
  right,
  home,
  end,
  pageUp,
  pageDown,
  deleteKey,
}

/// Flutter `TextInputClient` implementation using a centered zero-width sentinel buffer
/// (`\u200B` × 32, caret at offset 16) so:
/// - Pressing Backspace on an empty buffer reliably produces DEL (`0x7f`)
/// - Android Spacebar trackpad swipes (Gboard/Honor/SwiftKey `setSelection`) emit Left/Right arrows
/// - iOS Spacebar floating-cursor trackpad drags receive a non-zero virtual editable box & caret rect
class FlutterTextInputAdapter
    with TextInputClient
    implements TerminalInputAdapter {
  static const String _sentinel = '\u200B';
  static const int _sentinelHalf = 16;
  static const int _sentinelLen = _sentinelHalf * 2;
  static const String _sentinelBuf =
      '\u200B\u200B\u200B\u200B\u200B\u200B\u200B\u200B'
      '\u200B\u200B\u200B\u200B\u200B\u200B\u200B\u200B'
      '\u200B\u200B\u200B\u200B\u200B\u200B\u200B\u200B'
      '\u200B\u200B\u200B\u200B\u200B\u200B\u200B\u200B';
  static const TextEditingValue _baseValue = TextEditingValue(
    text: _sentinelBuf,
    selection: TextSelection.collapsed(offset: _sentinelHalf),
  );

  TextInputConnection? _connection;
  void Function(List<int> bytes)? _onBytes;
  VoidCallback? _onStateChanged;
  bool Function() _isBracketedPaste = () => false;
  bool Function() _isAppCursorKeys = () => false;

  bool _ctrlActive = false;
  bool _autocorrect = false;
  TextEditingValue _currentValue = _baseValue;
  String _committedWord = '';
  int _lastSelectionOffset = _sentinelHalf;
  bool _floatingCursorActive = false;
  Offset? _floatingCursorLastOffset;
  double _floatingCursorAccumX = 0.0;
  double _floatingCursorAccumY = 0.0;

  @override
  bool get ctrlActive => _ctrlActive;

  @override
  bool get isAttached => _connection != null && _connection!.attached;

  @override
  void attach({
    required void Function(List<int> bytes) onBytes,
    required VoidCallback onStateChanged,
    required bool Function() isBracketedPaste,
    required bool Function() isAppCursorKeys,
  }) {
    _onBytes = onBytes;
    _onStateChanged = onStateChanged;
    _isBracketedPaste = isBracketedPaste;
    _isAppCursorKeys = isAppCursorKeys;
  }

  TextInputConfiguration _buildConfig() => TextInputConfiguration(
        inputType: TextInputType.text,
        obscureText: false,
        autocorrect: _autocorrect,
        enableSuggestions: _autocorrect,
        // Never allow Android keyboards to record terminal passwords or secrets into personal dictionaries.
        enableIMEPersonalizedLearning: false,
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        inputAction: TextInputAction.newline,
        keyboardAppearance: Brightness.dark,
      );

  void _syncEditableGeometry() {
    final conn = _connection;
    if (conn == null || !conn.attached) return;
    // Provide a virtual editable rect & centered caret rect so iOS UIKit always enables
    // Spacebar floating-cursor trackpad drags in all 4 directions without clamping to (0, 0).
    conn.setEditableSizeAndTransform(
      const Size(1000, 1000),
      Matrix4.identity(),
    );
    const caret = Rect.fromLTWH(500, 500, 2, 20);
    conn.setCaretRect(caret);
    conn.setComposingRect(caret);
  }

  @override
  void setAutocorrect(bool enabled) {
    if (_autocorrect == enabled) return;
    _autocorrect = enabled;
    _committedWord = '';
    if (isAttached) {
      _connection!.updateConfig(_buildConfig());
      _syncEditableGeometry();
      _resetSentinel();
    }
  }

  @override
  void resetInputState() {
    _floatingCursorActive = false;
    _resetSentinel();
  }

  @override
  void showKeyboard() {
    if (!isAttached) {
      _connection = TextInput.attach(this, _buildConfig());
      _currentValue = _baseValue;
      _committedWord = '';
      _lastSelectionOffset = _sentinelHalf;
      _connection!.setEditingState(_baseValue);
    }
    _syncEditableGeometry();
    _connection!.show();
    _onStateChanged?.call();
  }

  @override
  void hideKeyboard() {
    _flushComposingIfAny();
    _floatingCursorActive = false;
    _lastSelectionOffset = _sentinelHalf;
    _connection?.close();
    _connection = null;
    _onStateChanged?.call();
  }

  void _flushComposingIfAny() {
    final v = _currentValue;
    if (v.composing.isValid && !v.composing.isCollapsed) {
      final cleaned = v.text.replaceAll(_sentinel, '');
      if (_autocorrect) {
        _emitWordDiff(_committedWord, cleaned);
      } else if (cleaned.isNotEmpty) {
        sendRawBytes(encodeTypedText(cleaned));
      }
      _resetSentinel();
    } else if (_autocorrect && _committedWord.isNotEmpty) {
      _resetSentinel();
    }
  }

  @override
  void toggleStickyCtrl() {
    if (_autocorrect && _committedWord.isNotEmpty) {
      _resetSentinel();
    }
    _ctrlActive = !_ctrlActive;
    _onStateChanged?.call();
  }

  @override
  void sendRawBytes(List<int> bytes) {
    if (bytes.isEmpty) return;
    _onBytes?.call(bytes);
  }

  @override
  void sendPasteText(String text) {
    if (text.isEmpty) return;
    _flushComposingIfAny();
    if (_autocorrect && (_committedWord.isNotEmpty || _currentValue != _baseValue)) {
      _resetSentinel();
    }
    // Strip bracketed-paste markers to prevent paste-escape command injection.
    final sanitized = text
        .replaceAll('\x1b[201~', '')
        .replaceAll('\x1b[200~', '');
    final normalized = sanitized.replaceAll('\r\n', '\r').replaceAll('\n', '\r');
    final body = utf8.encode(normalized);
    if (_isBracketedPaste()) {
      sendRawBytes(<int>[
        ...utf8.encode('\x1b[200~'),
        ...body,
        ...utf8.encode('\x1b[201~'),
      ]);
    } else {
      sendRawBytes(body);
    }
  }

  @override
  void sendSpecialKey(TerminalSpecialKey key) {
    _flushComposingIfAny();
    if (_autocorrect && (_committedWord.isNotEmpty || _currentValue != _baseValue)) {
      _resetSentinel();
    }
    if (_ctrlActive) {
      _ctrlActive = false;
      _onStateChanged?.call();
    }
    final appCursor = _isAppCursorKeys();
    final List<int> bytes = switch (key) {
      TerminalSpecialKey.escape => const [0x1b],
      TerminalSpecialKey.tab => const [0x09],
      TerminalSpecialKey.enter => const [0x0d],
      TerminalSpecialKey.space => const [0x20],
      TerminalSpecialKey.backspace => const [0x7f],
      TerminalSpecialKey.up => utf8.encode(appCursor ? '\x1bOA' : '\x1b[A'),
      TerminalSpecialKey.down => utf8.encode(appCursor ? '\x1bOB' : '\x1b[B'),
      TerminalSpecialKey.right => utf8.encode(appCursor ? '\x1bOC' : '\x1b[C'),
      TerminalSpecialKey.left => utf8.encode(appCursor ? '\x1bOD' : '\x1b[D'),
      TerminalSpecialKey.home => utf8.encode(appCursor ? '\x1bOH' : '\x1b[H'),
      TerminalSpecialKey.end => utf8.encode(appCursor ? '\x1bOF' : '\x1b[F'),
      TerminalSpecialKey.pageUp => utf8.encode('\x1b[5~'),
      TerminalSpecialKey.pageDown => utf8.encode('\x1b[6~'),
      TerminalSpecialKey.deleteKey => utf8.encode('\x1b[3~'),
    };
    sendRawBytes(bytes);
  }

  /// Translates a typed string into terminal bytes, applying sticky Ctrl when armed.
  List<int> encodeTypedText(String text) {
    if (text.isEmpty) return const [];
    if (_ctrlActive) {
      _ctrlActive = false;
      _onStateChanged?.call();
      if (text.length == 1) {
        final ctrlByte = _encodeCtrlChar(text.codeUnitAt(0));
        if (ctrlByte != null) return [ctrlByte];
      }
    }
    return utf8.encode(text.replaceAll('\n', '\r'));
  }

  static int? _encodeCtrlChar(int codeUnit) {
    if (codeUnit >= 0x61 && codeUnit <= 0x7a) {
      return codeUnit - 0x60; // a-z -> 1..26
    }
    if (codeUnit >= 0x41 && codeUnit <= 0x5a) {
      return codeUnit - 0x40; // A-Z -> 1..26
    }
    return switch (codeUnit) {
      0x20 || 0x40 => 0x00, // Ctrl+Space / Ctrl+@
      0x5b => 0x1b, // Ctrl+[
      0x5c => 0x1c, // Ctrl+\
      0x5d => 0x1d, // Ctrl+]
      0x5e => 0x1e, // Ctrl+^
      0x5f => 0x1f, // Ctrl+_
      _ => null,
    };
  }

  @override
  bool handleHardwareKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return false;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      sendSpecialKey(TerminalSpecialKey.enter);
      return true;
    }
    if (key == LogicalKeyboardKey.backspace) {
      sendSpecialKey(TerminalSpecialKey.backspace);
      return true;
    }
    if (key == LogicalKeyboardKey.escape) {
      sendSpecialKey(TerminalSpecialKey.escape);
      return true;
    }
    if (key == LogicalKeyboardKey.tab) {
      sendSpecialKey(TerminalSpecialKey.tab);
      return true;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      sendSpecialKey(TerminalSpecialKey.up);
      return true;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      sendSpecialKey(TerminalSpecialKey.down);
      return true;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      sendSpecialKey(TerminalSpecialKey.left);
      return true;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      sendSpecialKey(TerminalSpecialKey.right);
      return true;
    }
    if (key == LogicalKeyboardKey.home) {
      sendSpecialKey(TerminalSpecialKey.home);
      return true;
    }
    if (key == LogicalKeyboardKey.end) {
      sendSpecialKey(TerminalSpecialKey.end);
      return true;
    }
    if (key == LogicalKeyboardKey.pageUp) {
      sendSpecialKey(TerminalSpecialKey.pageUp);
      return true;
    }
    if (key == LogicalKeyboardKey.pageDown) {
      sendSpecialKey(TerminalSpecialKey.pageDown);
      return true;
    }
    if (key == LogicalKeyboardKey.delete) {
      sendSpecialKey(TerminalSpecialKey.deleteKey);
      return true;
    }

    // Never turn OS/Cmd shortcuts (Cmd+C, Cmd+V, Cmd+Tab) into raw terminal text.
    if (HardwareKeyboard.instance.isMetaPressed) {
      return false;
    }

    final hwCtrl = HardwareKeyboard.instance.isControlPressed;
    final hwAlt = HardwareKeyboard.instance.isAltPressed;
    final ch = event.character;
    if (hwCtrl || _ctrlActive) {
      final label = key.keyLabel;
      final code = (ch != null && ch.length == 1)
          ? ch.codeUnitAt(0)
          : (label.length == 1 ? label.codeUnitAt(0) : null);
      if (code != null) {
        final ctrlByte = _encodeCtrlChar(code);
        if (ctrlByte != null) {
          if (_ctrlActive) {
            _ctrlActive = false;
            _onStateChanged?.call();
          }
          sendRawBytes([ctrlByte]);
          return true;
        }
      }
    }
    if (ch != null && ch.isNotEmpty) {
      if (hwAlt) {
        sendRawBytes(<int>[0x1b, ...utf8.encode(ch)]);
      } else {
        sendRawBytes(utf8.encode(ch));
      }
      return true;
    }
    return false;
  }

  @override
  void detach() {
    _floatingCursorActive = false;
    _lastSelectionOffset = _sentinelHalf;
    _connection?.close();
    _connection = null;
    _onBytes = null;
    _onStateChanged = null;
  }

  // --- TextInputClient callbacks ---

  @override
  TextEditingValue get currentTextEditingValue => _currentValue;

  @override
  AutofillScope? get currentAutofillScope => null;

  /// Diffs `prev` -> `next` by Unicode scalar prefix and emits minimal backspaces + replacement bytes.
  /// Enables instant character echo alongside live iOS/Android autocorrect replacements in Raw VT!
  void _emitWordDiff(String prev, String next) {
    if (prev == next) return;
    final prevRunes = prev.runes.toList(growable: false);
    final nextRunes = next.runes.toList(growable: false);
    var lcp = 0;
    while (lcp < prevRunes.length &&
        lcp < nextRunes.length &&
        prevRunes[lcp] == nextRunes[lcp]) {
      lcp++;
    }
    final backspaces = prevRunes.length - lcp;
    final out = <int>[];
    for (var i = 0; i < backspaces; i++) {
      out.add(0x7f);
    }
    if (lcp < nextRunes.length) {
      final suffix = String.fromCharCodes(nextRunes.sublist(lcp));
      out.addAll(encodeTypedText(suffix));
    }
    if (out.isNotEmpty) {
      sendRawBytes(out);
    }
  }

  void _sendArrowKeyRaw(TerminalSpecialKey key) {
    final appCursor = _isAppCursorKeys();
    final List<int> bytes = switch (key) {
      TerminalSpecialKey.up => utf8.encode(appCursor ? '\x1bOA' : '\x1b[A'),
      TerminalSpecialKey.down => utf8.encode(appCursor ? '\x1bOB' : '\x1b[B'),
      TerminalSpecialKey.right => utf8.encode(appCursor ? '\x1bOC' : '\x1b[C'),
      TerminalSpecialKey.left => utf8.encode(appCursor ? '\x1bOD' : '\x1b[D'),
      _ => const <int>[],
    };
    if (bytes.isNotEmpty) {
      sendRawBytes(bytes);
    }
  }

  void _emitSelectionCursorDelta(int nextOffset, {required bool recenterAtEdge}) {
    final delta = nextOffset - _lastSelectionOffset;
    _lastSelectionOffset = nextOffset;
    if (_floatingCursorActive || delta == 0) return;
    final key = delta < 0 ? TerminalSpecialKey.left : TerminalSpecialKey.right;
    final steps = delta.abs().clamp(1, 32);
    for (var i = 0; i < steps; i++) {
      _sendArrowKeyRaw(key);
    }
    if (recenterAtEdge && (nextOffset <= 2 || nextOffset >= _sentinelLen - 2)) {
      _resetSentinel();
    }
  }

  @override
  void updateEditingValue(TextEditingValue value) {
    _currentValue = value;
    final text = value.text;
    final cleaned = text.replaceAll(_sentinel, '');

    if (!_autocorrect) {
      // Wait until IME composition (e.g., Gboard glide or CJK preedit) finishes committing.
      if (value.composing.isValid && !value.composing.isCollapsed) {
        return;
      }
      if (cleaned.isEmpty) {
        if (text == _sentinelBuf) {
          // Pure selection movement across centered sentinel buffer (Android Spacebar swipe).
          if (value.selection.isValid && value.selection.isCollapsed) {
            _emitSelectionCursorDelta(
              value.selection.baseOffset.clamp(0, _sentinelLen),
              recenterAtEdge: true,
            );
          }
          return;
        }
        if (text.isEmpty || text.length < _sentinelLen) {
          final isForwardDelete = text.isNotEmpty &&
              value.selection.isValid &&
              value.selection.isCollapsed &&
              value.selection.baseOffset >= _lastSelectionOffset;
          final deleted = text.isEmpty
              ? 1
              : (_sentinelLen - text.length).clamp(1, 32);
          for (var i = 0; i < deleted; i++) {
            sendSpecialKey(
              isForwardDelete
                  ? TerminalSpecialKey.deleteKey
                  : TerminalSpecialKey.backspace,
            );
          }
          _resetSentinel();
          return;
        }
        _resetSentinel();
        return;
      }

      if (cleaned.length > 1 && cleaned.contains('\n')) {
        _committedWord = '';
        _currentValue = _baseValue;
        sendPasteText(cleaned);
      } else {
        sendRawBytes(encodeTypedText(cleaned));
      }
      _resetSentinel();
      return;
    }

    // Autocorrect mode: keep the active word buffered (inside centered sentinel) so iOS/Android
    // predictive bar & autocorrect can revise it cleanly, while still echoing every char live.
    if (cleaned.isEmpty) {
      if (text == _sentinelBuf && _committedWord.isEmpty) {
        if (value.selection.isValid && value.selection.isCollapsed) {
          _emitSelectionCursorDelta(
            value.selection.baseOffset.clamp(0, _sentinelLen),
            recenterAtEdge: true,
          );
        }
        return;
      }
      if (_committedWord.isNotEmpty) {
        _emitWordDiff(_committedWord, '');
      } else if (text.isEmpty || text.length < _sentinelLen) {
        final isForwardDelete = text.isNotEmpty &&
            value.selection.isValid &&
            value.selection.isCollapsed &&
            value.selection.baseOffset >= _lastSelectionOffset;
        final deleted = text.isEmpty
            ? 1
            : (_sentinelLen - text.length).clamp(1, 32);
        for (var i = 0; i < deleted; i++) {
          sendSpecialKey(
            isForwardDelete
                ? TerminalSpecialKey.deleteKey
                : TerminalSpecialKey.backspace,
          );
        }
      }
      _resetSentinel();
      return;
    }

    final isComposing = value.composing.isValid && !value.composing.isCollapsed;
    if (!isComposing &&
        cleaned == _committedWord &&
        value.selection.isValid &&
        value.selection.isCollapsed &&
        value.selection.baseOffset != _lastSelectionOffset) {
      _emitSelectionCursorDelta(value.selection.baseOffset, recenterAtEdge: false);
      // Reset both _committedWord and the IME buffer so the next keystroke does not re-emit the old word!
      _resetSentinel();
      return;
    }

    final singleTrailingNewline = _committedWord.isNotEmpty &&
        cleaned.endsWith('\n') &&
        cleaned.indexOf('\n') == cleaned.length - 1;
    if (!singleTrailingNewline && cleaned.length > 1 && cleaned.contains('\n')) {
      if (_committedWord.isNotEmpty) {
        _emitWordDiff(_committedWord, '');
      }
      // Clear local word & composing state BEFORE sendPasteText so _flushComposingIfAny never double-emits.
      _committedWord = '';
      _currentValue = _baseValue;
      sendPasteText(cleaned);
      _resetSentinel();
      return;
    }

    if (_ctrlActive && cleaned.isNotEmpty) {
      final lastChar = String.fromCharCode(cleaned.runes.last);
      sendRawBytes(encodeTypedText(lastChar));
      _resetSentinel();
      return;
    }

    _emitWordDiff(_committedWord, cleaned);
    _committedWord = cleaned;
    if (value.selection.isValid) {
      _lastSelectionOffset = value.selection.baseOffset;
    }

    // Commit & clear word buffer on word boundary (space, newline, tab) or overly long buffer.
    if (!isComposing &&
        (cleaned.isEmpty ||
            cleaned.endsWith(' ') ||
            cleaned.endsWith('\n') ||
            cleaned.endsWith('\t') ||
            cleaned.length >= 48)) {
      _resetSentinel();
    }
  }

  void _resetSentinel() {
    _committedWord = '';
    _currentValue = _baseValue;
    _lastSelectionOffset = _sentinelHalf;
    if (isAttached && !_floatingCursorActive) {
      _connection!.setEditingState(_baseValue);
    }
  }

  @override
  void performAction(TextInputAction action) {
    if (action == TextInputAction.newline || action == TextInputAction.done) {
      sendSpecialKey(TerminalSpecialKey.enter);
      _resetSentinel();
    }
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {
    switch (point.state) {
      case FloatingCursorDragState.Start:
        _floatingCursorActive = true;
        _floatingCursorLastOffset = point.offset;
        _floatingCursorAccumX = 0.0;
        _floatingCursorAccumY = 0.0;
      case FloatingCursorDragState.Update:
        final offset = point.offset;
        if (offset == null) return;
        final prev = _floatingCursorLastOffset;
        _floatingCursorLastOffset = offset;
        if (prev == null) return;
        _floatingCursorAccumX += offset.dx - prev.dx;
        _floatingCursorAccumY += offset.dy - prev.dy;

        const stepX = 12.0;
        const stepY = 20.0;
        while (_floatingCursorAccumX >= stepX) {
          _sendArrowKeyRaw(TerminalSpecialKey.right);
          _floatingCursorAccumX -= stepX;
        }
        while (_floatingCursorAccumX <= -stepX) {
          _sendArrowKeyRaw(TerminalSpecialKey.left);
          _floatingCursorAccumX += stepX;
        }
        while (_floatingCursorAccumY >= stepY) {
          _sendArrowKeyRaw(TerminalSpecialKey.down);
          _floatingCursorAccumY -= stepY;
        }
        while (_floatingCursorAccumY <= -stepY) {
          _sendArrowKeyRaw(TerminalSpecialKey.up);
          _floatingCursorAccumY += stepY;
        }
      case FloatingCursorDragState.End:
        _floatingCursorActive = false;
        _floatingCursorLastOffset = null;
        _floatingCursorAccumX = 0.0;
        _floatingCursorAccumY = 0.0;
    }
  }

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void connectionClosed() {
    _floatingCursorActive = false;
    _committedWord = '';
    _currentValue = _baseValue;
    _lastSelectionOffset = _sentinelHalf;
    _connection = null;
    _onStateChanged?.call();
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  void removeTextPlaceholder() {}

  @override
  void showToolbar() {}

  @override
  void insertContent(KeyboardInsertedContent content) {}

  @override
  void didChangeInputControl(
    TextInputControl? oldControl,
    TextInputControl? newControl,
  ) {}

  @override
  void performSelector(String selectorName) {}
}
