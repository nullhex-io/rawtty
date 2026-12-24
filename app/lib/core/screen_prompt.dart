/// A numbered dialog that an agent is showing at the bottom of the live terminal screen.
class ScreenPrompt {
  const ScreenPrompt({required this.optionCount, this.denyOption});

  /// Options are numbered `1..optionCount`; pressing a number picks that option.
  final int optionCount;

  /// Set only for a yes/no permission dialog: the number of its plain "No" option.
  /// Option 1 is then its plain "Yes" (allow once, never a "don't ask again" variant).
  final int? denyOption;

  bool get isYesNo => denyOption != null;

  @override
  bool operator ==(Object other) =>
      other is ScreenPrompt &&
      other.optionCount == optionCount &&
      other.denyOption == denyOption;

  @override
  int get hashCode => Object.hash(optionCount, denyOption);
}

// " ❯ 1. Yes" / "   2. No": the number sits in the same column with or without the marker.
final RegExp _claudeOption = RegExp(r'^( *)(❯ |  )(\d+)\. (\S.*)$');
final RegExp _codexOption = RegExp(r'^( *)(› |  )(\d+)\. (\S.*)$');

// Stands in for the blank line above the footer when the dialog is taller than the screen.
final RegExp _claudeClipped = RegExp(r'^ ↑ \d+ more lines?$');

/// Reads the option block that ends the screen: options numbered `1..n` (at most 9, one
/// key each) in one column with exactly one marker, ending on an option line, then a
/// blank line and a footer of at most three lines containing [footerText]. Returns the
/// labels, last option first, and the row of option 1, or null.
///
/// The dialog's body (a command, file contents) is written by the agent and may imitate
/// options, so the block is read upwards from the footer and stops at its own option 1:
/// nothing above that, and nothing indented differently, can add or relabel an option.
(List<String>, int)? _optionBlock(
  List<String> lines,
  RegExp optionLine,
  String footerText, {
  bool wrappedLastOption = false,
}) {
  var end = lines.length - 1;
  while (end >= 0 && lines[end].isEmpty) {
    end--;
  }
  var footerStart = end;
  while (footerStart > 0 && lines[footerStart - 1].isNotEmpty) {
    footerStart--;
  }
  if (end < 0 || end - footerStart > 2) return null;
  final footer = lines.sublist(footerStart, end + 1);
  if (footer.any(optionLine.hasMatch) ||
      // Claude Code has written "Esc to cancel" in both cases, so case is ignored.
      !footer.map((l) => l.trim()).join(' ').toLowerCase().contains(footerText.toLowerCase())) {
    return null;
  }

  var i = footerStart - 1;
  while (i >= 0 && lines[i].isEmpty) {
    i--;
  }
  final labels = <String>[]; // Last option first.
  var column = -1;
  var markers = 0;
  var next = -1; // The number the next option up must carry.
  var tail = ''; // Wrapped continuation lines of the option above them.
  var first = -1;
  // The last line must be an option, so text under it cannot pose as the option block.
  // [wrappedLastOption] lets a last option run on over lines that are not options and are
  // indented past its number, as wrapped text is.
  var wrapIndent = -1;
  while (wrappedLastOption && i >= 0 && lines[i].isNotEmpty && !optionLine.hasMatch(lines[i])) {
    final indent = lines[i].length - lines[i].trimLeft().length;
    if (wrapIndent < 0 || indent < wrapIndent) wrapIndent = indent;
    tail = tail.isEmpty ? lines[i].trim() : '${lines[i].trim()} $tail';
    i--;
  }
  final last = i < 0 ? null : optionLine.firstMatch(lines[i]);
  if (last == null || (wrapIndent >= 0 && wrapIndent <= last.group(1)!.length + 2)) {
    return null;
  }
  for (; i >= 0 && lines[i].isNotEmpty; i--) {
    final m = optionLine.firstMatch(lines[i]);
    final col = m == null ? -1 : m.group(1)!.length + 2;
    if (m == null || (column >= 0 && col != column)) {
      tail = tail.isEmpty ? lines[i].trim() : '${lines[i].trim()} $tail';
      continue;
    }
    final number = int.tryParse(m.group(3)!) ?? 0;
    if (number < 1 || number > 9 || (next >= 0 && number != next)) return null;
    column = col;
    next = number - 1;
    if (m.group(2) != '  ') markers++;
    labels.add(tail.isEmpty ? m.group(4)! : '${m.group(4)!} $tail');
    tail = '';
    if (number == 1) {
      first = i;
      break;
    }
  }
  if (first < 0 || labels.length < 2 || markers != 1) return null;
  return (labels, first);
}

/// Recognises a Claude Code dialog from the screen's rows, top to bottom: the option block
/// of [_optionBlock] with a `❯` marker and a footer naming "Esc to cancel".
///
/// A dialog that asks for permission is returned only in its exact yes/no form. Any other
/// dialog with a "Yes" or "No" option returns null, so its options that grant more than
/// once are never offered as number keys.
ScreenPrompt? matchClaudeCodePrompt(List<String> rows) {
  final lines = [
    for (final r in rows) _claudeClipped.hasMatch(r.trimRight()) ? '' : r.trimRight(),
  ];
  final block = _optionBlock(lines, _claudeOption, 'Esc to cancel');
  if (block == null) return null;
  final (labels, first) = block;
  final count = labels.length;

  final yes = labels.last;
  final no = labels.first;
  final asksPermission = _isPermissionQuestion(lines, first);
  if (asksPermission && yes == 'Yes' && (no == 'No' || no.startsWith('No,'))) {
    return ScreenPrompt(optionCount: count, denyOption: count);
  }
  // "Yes" or "No" as a label's first word, with or without more text or a description.
  if (asksPermission || labels.any(RegExp(r'^(Yes|No)\b').hasMatch)) return null;
  return ScreenPrompt(optionCount: count);
}

/// Recognises a Codex approval dialog: the option block of [_optionBlock] with a `›`
/// marker and the footer "Press enter to confirm or esc to cancel", whose first option is
/// "Yes, proceed (y)" and whose last is a "No, ..." option. Nothing else of Codex's is
/// recognised.
ScreenPrompt? matchCodexPrompt(List<String> rows) {
  final lines = [for (final r in rows) r.trimRight()];
  // Codex's last option is its own fixed wording and wraps on a phone-width screen.
  final block = _optionBlock(
    lines,
    _codexOption,
    'Press enter to confirm or esc to cancel',
    wrappedLastOption: true,
  );
  if (block == null) return null;
  final labels = block.$1;
  if (labels.last != 'Yes, proceed (y)' || !labels.first.startsWith('No, ')) return null;
  return ScreenPrompt(optionCount: labels.length, denyOption: labels.length);
}

/// The line above option 1 asks "Do you want to ...?", on one line or wrapped onto two.
bool _isPermissionQuestion(List<String> lines, int firstOption) {
  if (firstOption < 1) return false;
  final last = lines[firstOption - 1].trim();
  if (!last.endsWith('?')) return false;
  if (last.startsWith('Do you want to ')) return true;
  if (firstOption < 2) return false;
  final above = lines[firstOption - 2].trim();
  // A rule line always separates the agent-written body from the question.
  return above.startsWith('Do you want to ') &&
      !above.contains('╌') &&
      !above.contains('─');
}
