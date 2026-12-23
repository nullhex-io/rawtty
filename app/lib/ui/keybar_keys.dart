import 'package:material_ui/material_ui.dart';

import '../core/terminal_input_adapter.dart';

/// One key of the key bar. Saved as its [id]: a name from [KeybarKey.all], `ctrl-<letter>`,
/// `text:<text>` which types the text, or `run:<text>` which types it and presses Enter.
class KeybarKey {
  const KeybarKey(this.id, this.label, this.name, {this.key, this.bytes, this.text, this.icon});

  final String id;
  final String label;

  /// What the key does, for the editor.
  final String name;
  final IconData? icon;

  /// What it sends. With none of these the session pane acts on [id] itself.
  final TerminalSpecialKey? key;
  final List<int>? bytes;
  final String? text;

  bool get runs => id.startsWith('run:');

  static const List<String> defaults = [
    'esc', 'tab', 'ctrl', 'enter', 'pad', 'ctrl-c', 'paste', 'msg', 'img', 'kb', //
  ];

  static const List<KeybarKey> all = [
    KeybarKey('esc', 'Esc', 'Escape', key: TerminalSpecialKey.escape),
    KeybarKey('tab', 'Tab', 'Tab', key: TerminalSpecialKey.tab),
    KeybarKey('shift-tab', '⇧Tab', 'Shift+Tab', bytes: [0x1b, 0x5b, 0x5a]),
    KeybarKey('ctrl', 'Ctrl', 'Ctrl for the next key'),
    KeybarKey('enter', '↵', 'Enter', key: TerminalSpecialKey.enter),
    KeybarKey('pad', '✥', 'Arrows & Enter pad'),
    KeybarKey('up', '↑', 'Up', key: TerminalSpecialKey.up),
    KeybarKey('down', '↓', 'Down', key: TerminalSpecialKey.down),
    KeybarKey('left', '←', 'Left', key: TerminalSpecialKey.left),
    KeybarKey('right', '→', 'Right', key: TerminalSpecialKey.right),
    KeybarKey('home', 'Home', 'Home', key: TerminalSpecialKey.home),
    KeybarKey('end', 'End', 'End', key: TerminalSpecialKey.end),
    KeybarKey('pgup', 'PgUp', 'Page up', key: TerminalSpecialKey.pageUp),
    KeybarKey('pgdn', 'PgDn', 'Page down', key: TerminalSpecialKey.pageDown),
    KeybarKey('ctrl-c', '^C', 'Ctrl+C, interrupt'),
    KeybarKey('paste', 'Paste', 'Paste the clipboard'),
    KeybarKey('msg', '', 'Write a message', icon: Icons.edit_note),
    KeybarKey('img', 'Img', 'Send a photo'),
    KeybarKey('file', 'File', 'Send a file'),
    KeybarKey('kb', 'KB▲', 'Open or close the keyboard'),
  ];

  /// The key saved as [id], or null for one this version does not know.
  static KeybarKey? byId(String id) {
    for (final key in all) {
      if (key.id == id) return key;
    }
    final ctrl = RegExp(r'^ctrl-([a-z])$').firstMatch(id)?.group(1);
    if (ctrl != null) {
      final upper = ctrl.toUpperCase();
      return KeybarKey(id, '^$upper', 'Ctrl+$upper', bytes: [ctrl.codeUnitAt(0) - 0x60]);
    }
    for (final prefix in const ['text:', 'run:']) {
      final text = id.startsWith(prefix) ? id.substring(prefix.length) : '';
      if (text.trim().isEmpty) continue;
      final label = text.characters.length > 10 ? '${text.characters.take(9)}…' : text;
      return KeybarKey(id, label, prefix == 'run:' ? '$text, then Enter' : text, text: text);
    }
    return null;
  }

  /// The keys to show for the saved [ids]: the defaults when nothing was saved.
  static List<KeybarKey> resolve(List<String>? ids) => [
        for (final id in {...ids ?? defaults}) ?byId(id),
      ];
}
