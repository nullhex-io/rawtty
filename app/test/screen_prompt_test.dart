import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rawtty/core/screen_prompt.dart';

// Screens captured from real Claude Code sessions, at desktop width and at 54 columns,
// and from real Codex sessions.
List<String> _screen(String name) =>
    File('test/fixtures/prompts/$name.txt').readAsLinesSync();

void main() {
  test('matchClaudeCodePrompt reads real permission and question dialogs', () {
    const yesNo4 = ScreenPrompt(optionCount: 4, denyOption: 4);
    expect(matchClaudeCodePrompt(_screen('cc-bash')), yesNo4);
    expect(matchClaudeCodePrompt(_screen('cc-bash-narrow')), yesNo4);
    expect(
      matchClaudeCodePrompt(_screen('cc-write')),
      const ScreenPrompt(optionCount: 3, denyOption: 3),
    );
    // Claude Code 2.1.341 writes the footer in lower case.
    expect(
      matchClaudeCodePrompt(_screen('cc-write-v341')),
      const ScreenPrompt(optionCount: 3, denyOption: 3),
    );
    const three = ScreenPrompt(optionCount: 3);
    expect(matchClaudeCodePrompt(_screen('cc-ask')), three);
    expect(matchClaudeCodePrompt(_screen('cc-ask2-narrow')), three);
    expect(
      matchClaudeCodePrompt(_screen('cc-ask-submit')),
      const ScreenPrompt(optionCount: 2),
    );
    // A dialog with no numbered options is left to the keyboard.
    expect(matchClaudeCodePrompt(_screen('startup-imports')), isNull);
  });

  test('matchCodexPrompt reads real command and file-edit approvals only', () {
    const yesNo3 = ScreenPrompt(optionCount: 3, denyOption: 3);
    expect(matchCodexPrompt(_screen('codex-shell')), yesNo3);
    expect(matchCodexPrompt(_screen('codex-edit')), yesNo3);
    expect(matchCodexPrompt(_screen('codex-edit-narrow')), yesNo3);
    // Each agent's dialogs are read only by its own recogniser.
    expect(matchCodexPrompt(_screen('cc-bash')), isNull);
    expect(matchClaudeCodePrompt(_screen('codex-shell')), isNull);
    // A Codex dialog whose first option is not the plain "Yes, proceed" gets no bar.
    final reworded = [
      for (final l in _screen('codex-shell')) l.replaceFirst('Yes, proceed (y)', 'Yes, always (y)'),
    ];
    expect(matchCodexPrompt(reworded), isNull);
    // Only indented wrapped text may follow the last option.
    final narrow = _screen('codex-edit-narrow');
    final extra = [...narrow]..insert(narrow.lastIndexWhere((l) => l.contains('differently')) + 1, '  Other');
    expect(matchCodexPrompt(extra), isNull);
  });

  test('matchClaudeCodePrompt ignores imitation options and a dialog that is not last', () {
    final screen = _screen('cc-bash');
    final command = screen.indexWhere((l) => l.contains('curl -sI'));
    final imitated = [...screen]..insertAll(command + 1, [
        ' Do you want to proceed?',
        ' ❯ 1. Yes',
        '   2. No',
      ]);
    expect(
      matchClaudeCodePrompt(imitated),
      const ScreenPrompt(optionCount: 4, denyOption: 4),
    );
    expect(matchClaudeCodePrompt([...screen, '', r'bash-5.2$ ']), isNull);
    // A permission dialog that is not the exact yes/no form gets nothing, not number keys.
    final worded = [for (final l in screen) l.replaceFirst('4. No', '4. Never')];
    expect(matchClaudeCodePrompt(worded), isNull);
    // A question whose option is "Yes" with a description line gets no number keys either.
    final yesAsk = [for (final l in _screen('cc-ask')) l.replaceFirst('1. Red', '1. Yes')];
    expect(matchClaudeCodePrompt(yesAsk), isNull);
  });
}
