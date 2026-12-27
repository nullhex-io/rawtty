import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math' as math;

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

  /// Where the terminal cursor's cell is on screen (global logical pixels), or null if unknown.
  void setCursorRect(Rect? globalRect);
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

/// Flutter `TextInputClient` implementation using a centered sentinel buffer (ASCII spaces in autocorrect mode)
/// (`\u200B` × 32, caret at offset 16) so:
/// - Pressing Backspace on an empty buffer reliably produces DEL (`0x7f`)
/// - Android Spacebar trackpad swipes (Gboard/Honor/SwiftKey `setSelection`) emit Left/Right arrows
/// - iOS Spacebar floating-cursor trackpad drags get per-character selection rects (see
///   [_syncEditableGeometry])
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

  FlutterTextInputAdapter({bool? isIOS}) : _isIOS = isIOS ?? Platform.isIOS;

  final bool _isIOS;

  // Virtual editable geometry inside every iPhone portrait & landscape viewport so UIKit
  // floating-cursor drags have unclamped headroom in all 4 directions.
  static const double _geoBoxW = 360.0;
  static const double _geoBoxH = 320.0;
  static const double _geoCenterX = 180.0;
  static const double _geoCaretY = 160.0;

  // Raw mode pads with zero-width sentinels. Autocorrect mode pads with real ASCII spaces
  // (iOS UITextChecker does not see word boundaries across zero-width characters):
  // 16 leading everywhere, plus 16 trailing on Android only.
  int get _suffixLen => (_autocorrect && _isIOS) ? 0 : _sentinelHalf;
  int get _baseLen => _sentinelHalf + _suffixLen;
  TextEditingValue get _baseValue => TextEditingValue(
        text: _autocorrect ? ' ' * _baseLen : _sentinelBuf,
        selection: const TextSelection.collapsed(offset: _sentinelHalf),
      );

  TextInputConnection? _connection;
  bool _geoRefreshBit = false;
  void Function(List<int> bytes)? _onBytes;
  VoidCallback? _onStateChanged;
  bool Function() _isBracketedPaste = () => false;
  bool Function() _isAppCursorKeys = () => false;

  bool _ctrlActive = false;
  bool _autocorrect = false;
  // Autocorrect mode: the words typed and committed since the last key that was not text,
  // so a Backspace over them can show the keyboard the word it is going back into.
  String _typedTail = '';
  late TextEditingValue _currentValue = _baseValue;
  String _committedWord = '';
  int _wordStart = _sentinelHalf;
  int _lastSelectionOffset = _sentinelHalf;
  bool _floatingCursorActive = false;

  /// Runs when iOS emptied a buffered word and did not put it back within [_swapHold].
  Timer? _heldClear;
  static const Duration _swapHold = Duration(milliseconds: 50);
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

  void _syncEditableGeometry({bool forceRefresh = false}) {
    final conn = _connection;
    if (conn == null || !conn.attached) return;
    // iOS reads caretRectForPosition / closestPositionToPoint from selection rects (setCaretRect
    // is macOS-only). Without them the caret anchors at (0, 0) and floating-cursor drags clamp there.
    // On raw-mode keystrokes iOS insertText: splits native _selectionRects in place; flipping a
    // 0.01 pt vertical bit on forceRefresh bypasses TextInputConnection's listEquals cache so the
    // native rect array resets cleanly back to text.length instead of growing unboundedly.
    if (forceRefresh) {
      _geoRefreshBit = !_geoRefreshBit;
    }
    final topY = _geoCaretY + (_geoRefreshBit ? 0.01 : 0.0);
    conn.setEditableSizeAndTransform(
      const Size(_geoBoxW, _geoBoxH),
      _editableTransform(),
    );
    final text = _currentValue.text;
    final sel = _currentValue.selection;
    final caretOffset =
        sel.isValid ? sel.baseOffset.clamp(0, text.length) : text.length;
    // iOS draws its autocorrect highlight from these rects, so with autocorrect on a typed
    // character is one terminal cell wide and high and the highlight covers the word exactly.
    // The text before the caret has to fit left of it: the padding gives way first (down to
    // 1 pt a character), and only a word too long for the span is squeezed itself. Raw mode
    // draws no highlight and keeps 8 pt, which holds its 16 trailing sentinels inside the box.
    const maxLeftSpan = _geoCenterX - 8.0;
    final cellW = _autocorrect ? _cell.width : 8.0;
    final pad = math.min(caretOffset, _sentinelHalf);
    final typed = caretOffset - pad;
    final typedSpan = maxLeftSpan - pad;
    final charW = typed * cellW > typedSpan ? typedSpan / typed : cellW;
    final padW = pad == 0
        ? 0.0
        : math.min(cellW, (maxLeftSpan - typed * charW) / pad);
    final startX = _geoCenterX - pad * padW - typed * charW;
    double leftOf(int i) =>
        startX + (i < pad ? i * padW : pad * padW + (i - pad) * charW);
    conn.setSelectionRects(<SelectionRect>[
      for (var i = 0; i < text.length; i++)
        SelectionRect(
          position: i,
          bounds: Rect.fromLTWH(
            leftOf(i),
            topY,
            i < pad ? padW : charW,
            _cell.height,
          ),
        ),
    ]);
    final caret = Rect.fromLTWH(
      leftOf(caretOffset),
      topY,
      2.0,
      _cell.height,
    );
    conn.setCaretRect(caret);
    conn.setComposingRect(caret);
  }

  // iOS draws its autocorrect highlight (and anchors dictation) at the reported rects, offset by
  // this translation. Moving the virtual caret onto the terminal cursor puts the highlight on the
  // word being typed instead of a fixed spot near the top left. With no known cursor (hidden or
  // off screen) the shift is zero, the old fixed spot. The caret stays at the same spot of the
  // view, and the engine reports floating-cursor drags as deltas in the view's own coordinates;
  // whether UIKit also clamps a drag against the screen edges from the new position was not
  // measured.
  Offset _cursorShift = Offset.zero;

  // The terminal cell the canvas last reported; 8 x 20 until it has reported one.
  Size _cell = const Size(8, 20);

  Matrix4 _editableTransform() =>
      Matrix4.translationValues(_cursorShift.dx, _cursorShift.dy, 0);

  @override
  void setCursorRect(Rect? globalRect) {
    if (!_isIOS) return;
    final shift = globalRect == null
        ? Offset.zero
        : Offset(
            (globalRect.left - _geoCenterX).roundToDouble(),
            (globalRect.top - _geoCaretY).roundToDouble(),
          );
    final cell = globalRect?.size ?? _cell;
    if (shift == _cursorShift && cell == _cell) return;
    final cellChanged = cell != _cell;
    _cursorShift = shift;
    _cell = cell;
    // The rects change with the cell size only. During a space-bar drag they stay as iOS has
    // them; the drag's end lays them out again.
    if (cellChanged && !_floatingCursorActive) {
      _syncEditableGeometry();
      return;
    }
    final conn = _connection;
    if (conn != null && conn.attached) {
      conn.setEditableSizeAndTransform(
        const Size(_geoBoxW, _geoBoxH),
        _editableTransform(),
      );
    }
  }

  @override
  void setAutocorrect(bool enabled) {
    if (_autocorrect == enabled) return;
    _typedTail = '';
    _flushComposingIfAny();
    _autocorrect = enabled;
    _committedWord = '';
    _wordStart = _sentinelHalf;
    _currentValue = _baseValue;
    _lastSelectionOffset = _sentinelHalf;
    if (isAttached) {
      if (_isIOS) {
        // iOS ignores autocorrect/enableSuggestions in TextInput.updateConfig. Close the stale
        // connection without calling showKeyboard() so changing Settings never pops the keyboard
        // over SettingsScreen; the next tap on VT attaches a fresh view with the new config.
        _connection!.close();
        _connection = null;
        _onStateChanged?.call();
      } else {
        _connection!.updateConfig(_buildConfig());
        _resetSentinel(refreshGeometry: true);
      }
    }
  }

  @override
  void resetInputState() {
    _heldClear?.cancel();
    _heldClear = null;
    _floatingCursorActive = false;
    _resetSentinel();
  }

  @override
  void showKeyboard() {
    if (!isAttached) {
      _connection = TextInput.attach(this, _buildConfig());
      _currentValue = _baseValue;
      _committedWord = '';
      _wordStart = _sentinelHalf;
      _lastSelectionOffset = _sentinelHalf;
      _connection!.setEditingState(_baseValue);
    }
    _syncEditableGeometry();
    _connection!.show();
    _onStateChanged?.call();
  }

  @override
  void hideKeyboard() {
    _typedTail = '';
    _flushComposingIfAny();
    _floatingCursorActive = false;
    _lastSelectionOffset = _sentinelHalf;
    _connection?.close();
    _connection = null;
    _onStateChanged?.call();
  }

  void _flushComposingIfAny() {
    _settleHeldClear();
    final v = _currentValue;
    if (v.composing.isValid && !v.composing.isCollapsed) {
      if (_autocorrect) {
        _emitWordDiff(_committedWord, _splitAutocorrect(v).body);
      } else {
        final cleaned = v.text.replaceAll(_sentinel, '');
        if (cleaned.isNotEmpty) sendRawBytes(encodeTypedText(cleaned));
      }
      _resetSentinel();
    } else if (_autocorrect && _committedWord.isNotEmpty) {
      _resetSentinel();
    }
  }

  @override
  void toggleStickyCtrl() {
    _settleHeldClear();
    _typedTail = '';
    if (_autocorrect && _committedWord.isNotEmpty) {
      _resetSentinel();
    }
    _ctrlActive = !_ctrlActive;
    _onStateChanged?.call();
  }

  @override
  void sendRawBytes(List<int> bytes) {
    if (bytes.isEmpty) return;
    _settleHeldClear();
    _onBytes?.call(bytes);
  }

  @override
  void sendPasteText(String text) {
    if (text.isEmpty) return;
    _typedTail = '';
    _flushComposingIfAny();
    if (_autocorrect && (_committedWord.isNotEmpty || _currentValue != _baseValue)) {
      _resetSentinel();
    }
    // Strip bracketed-paste markers to prevent paste-escape command injection.
    // Repeated, because taking one out can join the text around it into another.
    final marker = RegExp('\x1b\\[20[01]~');
    var sanitized = text;
    while (marker.hasMatch(sanitized)) {
      sanitized = sanitized.replaceAll(marker, '');
    }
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
    _typedTail = '';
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

  /// Backspace as a key press (Gboard sends it so) in autocorrect mode: deletes one character
  /// and leaves the word the cursor is now in, or at the end of, in the keyboard's buffer.
  /// Clearing the buffer instead made the keyboard take the letters typed next for a word of
  /// their own and correct them ("nothin" + "g" became "nothinto"). Returns false when the
  /// buffer holds no such text, so the caller sends a plain Backspace. [padEaten]: the Backspace
  /// came as a text update that removed one pad space of the empty buffer (iOS sends it so).
  bool _shortenBufferedWord({bool padEaten = false}) {
    final sel = _currentValue.selection;
    if (!_autocorrect || _ctrlActive || !sel.isValid || !sel.isCollapsed) return false;
    var word = _committedWord;
    var tail = _typedTail;
    if (word.isNotEmpty) {
      // Inside the word being typed: only at its end.
      if (sel.baseOffset != _wordStart + word.length ||
          !_currentValue.text.startsWith(word, _wordStart)) {
        return false;
      }
    } else {
      // On an empty buffer: go back into the words typed before it.
      if (tail.isEmpty || (!padEaten && _currentValue != _baseValue)) return false;
      final cut = tail.length < 2 ? 0 : tail.lastIndexOf(' ', tail.length - 2) + 1;
      word = tail.substring(cut);
      tail = tail.substring(0, cut);
    }
    final runes = word.runes.toList(growable: false);
    final shorter = String.fromCharCodes(runes.sublist(0, runes.length - 1));
    sendRawBytes(const [0x7f]);
    if (shorter.isEmpty) {
      _resetSentinel(refreshGeometry: true);
      _typedTail = tail;
      return true;
    }
    final value = TextEditingValue(
      text: '${' ' * _sentinelHalf}$shorter${' ' * _suffixLen}',
      selection: TextSelection.collapsed(offset: _sentinelHalf + shorter.length),
    );
    _typedTail = tail;
    _committedWord = shorter;
    _wordStart = _sentinelHalf;
    _currentValue = value;
    _lastSelectionOffset = value.selection.baseOffset;
    if (isAttached && !_floatingCursorActive) {
      _connection!.setEditingState(value);
      _syncEditableGeometry(forceRefresh: true);
    }
    return true;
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
    // Any other key press changes the line in a way the remembered words do not follow.
    if (key != LogicalKeyboardKey.backspace) _typedTail = '';
    if (key == LogicalKeyboardKey.backspace) {
      _settleHeldClear();
      if (!_shortenBufferedWord()) sendSpecialKey(TerminalSpecialKey.backspace);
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
      if (_ctrlActive) {
        _ctrlActive = false;
        _onStateChanged?.call();
      }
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
    _heldClear?.cancel();
    _heldClear = null;
    _typedTail = '';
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
    _typedTail = '';
    final key = delta < 0 ? TerminalSpecialKey.left : TerminalSpecialKey.right;
    final steps = delta.abs().clamp(1, 32);
    for (var i = 0; i < steps; i++) {
      _sendArrowKeyRaw(key);
    }
    // iOS autocorrect mode has no trailing pad, so only the left edge needs recentering there.
    if (recenterAtEdge &&
        (nextOffset <= 2 || (_suffixLen > 0 && nextOffset >= _baseLen - 2))) {
      _resetSentinel(refreshGeometry: true);
    } else if (_autocorrect && _committedWord.isEmpty) {
      // Keep the word anchor aligned with the moved caret inside the empty space buffer so
      // typing right after a Spacebar swipe emits only the typed text (no phantom DELs/spaces).
      _wordStart = nextOffset.clamp(0, _baseLen);
    }
  }

  /// Emits [count] DEL (or forward-delete) keys without flushing composing state.
  void _emitDeleteKeys(int count, {required bool forward}) {
    _typedTail = '';
    if (_ctrlActive) {
      _ctrlActive = false;
      _onStateChanged?.call();
    }
    for (var i = 0; i < count; i++) {
      sendRawBytes(forward ? utf8.encode('\x1b[3~') : const [0x7f]);
    }
  }

  /// Splits an autocorrect-mode buffer into leading-space count and the typed body.
  ///
  /// The body starts at [_wordStart] (normally 16, or the post-swipe caret inside an empty
  /// buffer). On Android up to `_baseLen - _wordStart` trailing pad spaces are stripped, but only
  /// those at or after the selection end so a typed trailing space survives even when an IME
  /// suggestion swallowed part of the trailing pad.
  ({int leading, String body}) _splitAutocorrect(TextEditingValue v) {
    final text = v.text;
    var leading = 0;
    while (leading < text.length && text.codeUnitAt(leading) == 0x20) {
      leading++;
    }
    final anchor = _wordStart;
    final start = leading < anchor ? leading : anchor;
    var end = text.length;
    final trailingPad = _suffixLen > 0 ? (_baseLen - anchor).clamp(0, _baseLen) : 0;
    if (trailingPad > 0) {
      final sel = v.selection;
      final selEnd = sel.isValid
          ? (sel.baseOffset > sel.extentOffset ? sel.baseOffset : sel.extentOffset)
          : start;
      final floor = selEnd > start ? selEnd.clamp(start, text.length) : start;
      var stripped = 0;
      while (stripped < trailingPad &&
          end > floor &&
          text.codeUnitAt(end - 1) == 0x20) {
        end--;
        stripped++;
      }
    }
    return (leading: leading, body: text.substring(start, end));
  }

  @override
  void updateEditingValue(TextEditingValue value) {
    // During an active iOS floating-cursor drag, updateFloatingCursor owns cursor movement;
    // ignore UIKit selection updates (e.g. 2-finger selection) so buffered words are never re-echoed.
    if (_floatingCursorActive) {
      _currentValue = value;
      return;
    }
    // The keyboard spoke again: what it holds now is diffed against the word as it was.
    _heldClear?.cancel();
    _heldClear = null;
    final resetRan = _handleEditingValue(value);
    if (!resetRan) _syncEditableGeometry();
  }

  /// Returns `true` when [_resetSentinel] already synced state and geometry.
  bool _handleEditingValue(TextEditingValue value) {
    _currentValue = value;
    final text = value.text;
    if (_autocorrect) {
      return _handleAutocorrectValue(value);
    }
    final cleaned = text.replaceAll(_sentinel, '');

    // Wait until IME composition (e.g., Gboard glide or CJK preedit) finishes committing.
    if (value.composing.isValid && !value.composing.isCollapsed) {
      return false;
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
        return false;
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
        _resetSentinel(refreshGeometry: true);
        return true;
      }
      _resetSentinel(refreshGeometry: true);
      return true;
    }

    if (cleaned.length > 1 && cleaned.contains('\n')) {
      _committedWord = '';
      _currentValue = _baseValue;
      sendPasteText(cleaned);
    } else {
      sendRawBytes(encodeTypedText(cleaned));
    }
    _resetSentinel(refreshGeometry: true);
    return true;
  }

  /// Autocorrect mode: keep the active word buffered (after the 16-space prefix) so the iOS/Android
  /// predictive bar & autocorrect can revise it cleanly, while still echoing every char live.
  bool _handleAutocorrectValue(TextEditingValue value) {
    final text = value.text;
    final sp = _splitAutocorrect(value);
    final allSpace = sp.leading == text.length;

    if (allSpace && _committedWord.isEmpty) {
      if (text.length == _baseLen) {
        // Pure selection movement (Android Spacebar swipe / iOS two-finger trackpad).
        if (value.selection.isValid && value.selection.isCollapsed) {
          _emitSelectionCursorDelta(
            value.selection.baseOffset.clamp(0, _baseLen),
            recenterAtEdge: true,
          );
        }
        return false;
      }
      if (text.length > _baseLen) {
        // Literal Space(s) typed on an empty buffer.
        sendRawBytes(encodeTypedText(' ' * (text.length - _baseLen)));
      } else {
        // Backspace / forward-delete on the empty buffer eats pad spaces: one key per pad
        // char (never 16 phantom backspaces when the whole buffer was cleared).
        final isForwardDelete = _suffixLen > 0 &&
            text.isNotEmpty &&
            value.selection.isValid &&
            value.selection.isCollapsed &&
            value.selection.baseOffset >= _lastSelectionOffset;
        final deleted =
            text.isEmpty ? 1 : (_baseLen - text.length).clamp(1, _sentinelHalf);
        // One Backspace over the space of a finished word: show the keyboard that word again,
        // as for a Backspace key press.
        if (deleted == 1 &&
            text.isNotEmpty &&
            !isForwardDelete &&
            _shortenBufferedWord(padEaten: true)) {
          return true;
        }
        _emitDeleteKeys(deleted, forward: isForwardDelete);
      }
      _resetSentinel(refreshGeometry: true);
      return true;
    }
    if (allSpace && text.length < _baseLen) {
      // Undo the echoed word; if a held Backspace also ate pad spaces (non-empty buffer),
      // forward those extra deletes too, while Select-All + Delete (empty text) sends no phantom DELs.
      _emitWordDiff(_committedWord, '');
      if (text.isNotEmpty) {
        final extra = (_baseLen - text.length).clamp(1, _sentinelHalf);
        _emitDeleteKeys(extra, forward: false);
      }
      _resetSentinel(refreshGeometry: true);
      return true;
    }
    if (!allSpace && sp.leading < _wordStart) {
      // Undo the echoed word first. Only emit prefix backspaces when 1-2 pad spaces were eaten
      // (e.g. iOS double-space-to-period turning the last pad space into ". "); a full-buffer
      // replacement (Select-All + Paste/Type or Undo) must never emit 16 phantom backspaces!
      _emitWordDiff(_committedWord, '');
      final eaten = _wordStart - sp.leading;
      if (eaten <= 2) {
        _emitDeleteKeys(eaten, forward: false);
      }
      if (sp.body.length > 1 && sp.body.contains('\n')) {
        _committedWord = '';
        _currentValue = _baseValue;
        sendPasteText(sp.body);
      } else {
        sendRawBytes(encodeTypedText(sp.body));
      }
      _resetSentinel(refreshGeometry: true);
      return true;
    }

    final cleaned = sp.body;
    final isComposing = value.composing.isValid && !value.composing.isCollapsed;
    if (!isComposing &&
        cleaned == _committedWord &&
        value.selection.isValid &&
        value.selection.isCollapsed &&
        value.selection.baseOffset != _lastSelectionOffset) {
      _emitSelectionCursorDelta(value.selection.baseOffset, recenterAtEdge: false);
      // Reset both _committedWord and the IME buffer so the next keystroke does not re-emit the old word!
      _resetSentinel(refreshGeometry: true);
      return true;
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
      _resetSentinel(refreshGeometry: true);
      return true;
    }

    if (_ctrlActive && cleaned.isNotEmpty) {
      sendRawBytes(encodeTypedText(cleaned));
      _resetSentinel(refreshGeometry: true);
      return true;
    }

    final holdsBase = text == _baseValue.text &&
        value.selection.baseOffset == _sentinelHalf &&
        value.selection.extentOffset == _sentinelHalf;
    if (_isIOS && holdsBase && !isComposing && _committedWord.runes.length > 1) {
      // iOS dictation takes the phrase out and puts its final form back a millisecond later.
      // Wait for that before deleting it from the terminal, so an unchanged phrase sends
      // nothing and a revised one only its difference. One character is deleted at once.
      _heldClear = Timer(_swapHold, _settleHeldClear);
      return false;
    }

    _emitWordDiff(_committedWord, cleaned);
    _committedWord = cleaned;
    if (value.selection.isValid) {
      _lastSelectionOffset = value.selection.baseOffset;
    }

    // Commit & clear word buffer on word boundary (space, newline, tab) or overly long buffer.
    // A trailing newline always submits and resets even if an IME kept composing flags set.
    // The length limit is for one long token. A buffer with spaces inside is a phrase the
    // keyboard is still writing: iOS dictation streams the whole sentence this way, and
    // resetting the buffer under it ends dictation.
    if (cleaned.endsWith('\n') ||
        (!isComposing &&
            (cleaned.isEmpty ||
                cleaned.endsWith(' ') ||
                cleaned.endsWith('\t') ||
                (cleaned.length >= 48 && !cleaned.contains(' '))))) {
      // A finished word joins the tail; a deleted word leaves it; anything else ends it.
      if (cleaned.isEmpty) {
        // The keyboard just reported the empty buffer, so it is not sent back. When dictation
        // ends, iOS takes the phrase out and puts its final form back within a millisecond.
        // A state sent in between arrives after the phrase is back and removes it from the
        // keyboard only, so the next Return or dictated word deleted the whole phrase from
        // the terminal.
        _resetSentinel(refreshGeometry: true, keepTail: true, push: !holdsBase);
      } else if (cleaned.endsWith(' ') && !cleaned.contains('\n')) {
        final tail = _typedTail + cleaned;
        _resetSentinel(refreshGeometry: true);
        _typedTail = tail.length > 200 ? tail.substring(tail.length - 200) : tail;
      } else {
        _resetSentinel(refreshGeometry: true);
      }
      return true;
    }
    return false;
  }

  /// Deletes a word whose removal was held back, before anything else is sent or reset.
  void _settleHeldClear() {
    final held = _heldClear;
    if (held == null) return;
    held.cancel();
    _heldClear = null;
    _emitWordDiff(_committedWord, '');
    _resetSentinel(refreshGeometry: true, keepTail: true, push: false);
  }

  void _resetSentinel({
    bool refreshGeometry = false,
    bool keepTail = false,
    bool push = true,
  }) {
    if (!keepTail) _typedTail = '';
    _committedWord = '';
    _wordStart = _sentinelHalf;
    _currentValue = _baseValue;
    _lastSelectionOffset = _sentinelHalf;
    if (isAttached && !_floatingCursorActive) {
      if (push) _connection!.setEditingState(_baseValue);
      _syncEditableGeometry(forceRefresh: refreshGeometry);
    }
  }

  @override
  void performAction(TextInputAction action) {
    // On iOS, TextInputAction.newline (UIReturnKeyDefault) returns YES from
    // shouldChangeTextInRange:, so UIKit immediately follows performAction with
    // insertText:@"\n" -> updateEditingValue. Handling newline here would emit Enter
    // twice and wipe _committedWord before the trailing "\n" update arrives, causing
    // the last buffered word to be re-pasted into the next prompt.
    if (action == TextInputAction.newline && _isIOS) {
      return;
    }
    if (action == TextInputAction.newline || action == TextInputAction.done) {
      sendSpecialKey(TerminalSpecialKey.enter);
      _resetSentinel(refreshGeometry: true);
    }
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {
    _settleHeldClear();
    switch (point.state) {
      case FloatingCursorDragState.Start:
        _floatingCursorActive = true;
        _floatingCursorLastOffset = point.offset ?? Offset.zero;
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
        // Re-center buffer + selection rects at (180, 160) for the next drag.
        _resetSentinel(refreshGeometry: true);
    }
  }

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void connectionClosed() {
    _settleHeldClear();
    _typedTail = '';
    _floatingCursorActive = false;
    _committedWord = '';
    _wordStart = _sentinelHalf;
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
