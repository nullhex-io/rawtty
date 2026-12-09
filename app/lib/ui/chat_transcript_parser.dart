/// Pure parser that turns raw `herdr-core` terminal history + live VT screen lines into
/// clean, space-efficient conversational blocks for `ChatActivityView`.
///
/// Designed for Claude Code, Antigravity (`agy`), Codex CLI, and generic coding agents:
/// - Strips ONLY trailing TUI input-box chrome (`────`, empty `> `/`❯ `, `? for shortcuts`,
///   anchored model/mode footers) without ever stripping agent prose or user prompts.
/// - Merges scrollback history (`terminal.read`) with live streaming VT lines cleanly
///   (requiring strong multi-line or >= 12-char overlap and ignoring volatile partial tail lines).
/// - Reflows hard-wrapped prose (including Claude Code's 2-space-indented `⏺` continuations)
///   while preserving bullet lists, headings, fenced code blocks, and 4-space indented code.
enum ChatBlockKind { user, agent, tool }

class ChatBlock {
  const ChatBlock({
    required this.id,
    required this.kind,
    required this.text,
    this.summary,
    this.deliveryHint,
  });

  final String id;
  final ChatBlockKind kind;
  final String text;

  /// Optional 1-line collapsed summary for tool calls / thought blocks.
  final String? summary;

  /// Optional optimistic delivery state label for freshly sent user prompts.
  final String? deliveryHint;
}

class ChatTranscriptParser {
  ChatTranscriptParser._();

  static final RegExp _ruleLine = RegExp(r'^[\s─━═\-_┄┅┈┉]{6,}$');
  static final RegExp _emptyPromptLine = RegExp(r'^\s*[>❯›»]\s*$');
  static final RegExp _userPromptStart = RegExp(r'^\s*([>❯›])\s+(.+)$');
  static final RegExp _pickerOptionLine = RegExp(r'^\d+\.\s+');
  static final RegExp _toolStart = RegExp(
    r'^\s*(?:[●⏺▸▹✓✔✗✘]\s+(?:Ran|Read|Edit|Edited|Write|Wrote|Bash|Search|Grep|Glob|Thought|Thinking|Worked|Running|Calling|Fetch|Web|MCP)\b|'
    r'•\s+(?:Ran|Edited|Read|Bash|Search|Explored|Worked)\b|'
    r'▸\s+Thought\b|⎿\s+)',
  );
  // Strictly anchored to CLI TUI footer shapes (never matches ordinary prose mentioning model names!).
  static final RegExp _trailingChromeFooter = RegExp(
    r'^(?:'
    r'\?\s*for shortcuts\b.*|'
    r'.*\?\s*for shortcuts.*|'
    r'.*\besc to interrupt\b.*|'
    r'.*\bctrl\+o to expand\b.*|'
    r'.*\bshift\+tab to cycle\b.*|'
    r'.*\baccept edits on\b.*|'
    r'.*\bbypass permissions\b.*|'
    r'.*\b\d+%\s+context left\b.*|'
    r'⏵⏵.*|'
    r'[╭╰]─.*|'
    r'(?:Gemini|Claude|GPT|Codex|Antigravity)[^.\n]*·\s*(?:low|medium|high|xhigh|max)\s*$'
    r')$',
    caseSensitive: false,
  );
  static final RegExp _bulletOrHeading = RegExp(
    r'^\s*(?:[-*•●◦▪]\s+|\d+[.)]\s+|#{1,6}\s+|```|\|\s)',
  );
  // 4+ leading spaces or explicit code/shell syntax (allows Claude's 2-space prose continuations!).
  static final RegExp _codeLikeLine = RegExp(
    r'^(?:\s{4,}\S|\s*(?:fn |def |class |import |export |const |let |var |pub |struct |enum |if |for |while |return |\$ ))',
  );
  static final RegExp _tableDivider = RegExp(r'^[\s─━═\-_+┼┬┴│|]{3,}$');
  static final RegExp _sentenceEnd = RegExp(r'[.!?]$');
  static final RegExp _whitespaceRun = RegExp(r'\s+');

  static bool _isTableDivider(String line) {
    final t = line.trim();
    if (t.length < 3) return false;
    final hasJunction = t.contains('┼') ||
        (t.contains('+') && (t.contains('─') || t.contains('-'))) ||
        ((t.contains('|') || t.contains('│')) &&
            (t.contains('─') || t.contains('-')));
    return hasJunction && _tableDivider.hasMatch(t);
  }

  static int _pipeCount(String line) {
    var count = 0;
    for (var i = 0; i < line.length; i++) {
      final cu = line.codeUnitAt(i);
      if (cu == 0x7c || cu == 0x2502) count++;
    }
    return count;
  }

  static bool _isTableLine(String line) {
    final t = line.trim();
    if (t.isEmpty) return false;
    if (_isTableDivider(t)) return true;
    final hasPipe = t.contains('|') || t.contains('│');
    return hasPipe &&
        (t.contains(' |') ||
            t.contains('| ') ||
            t.contains(' │') ||
            t.contains('│ ') ||
            t.startsWith('|') ||
            t.endsWith('|') ||
            t.startsWith('│') ||
            t.endsWith('│'));
  }

  static String normalizeWhitespace(String s) =>
      s.trim().replaceAll(_whitespaceRun, ' ');

  /// Merges `backfillText` (from `terminal.read`) with `liveLines` (from `libghostty-vt`)
  /// using robust overlap matching so scrollback + live streaming stay seamless without duplicates.
  static List<String> mergeHistoryAndLive({
    required String backfillText,
    required List<String> liveLines,
  }) {
    final cleanLive = _stripTrailingTuiChrome(liveLines);
    final rawBackfill = backfillText.trim().isEmpty
        ? const <String>[]
        : _stripTrailingTuiChrome(
            backfillText.split('\n').map((l) => l.trimRight()).toList(),
          );

    if (rawBackfill.isEmpty) return cleanLive;
    if (cleanLive.isEmpty) return rawBackfill;

    // Pre-trim once to avoid O(n^2) String.trim() allocations on every VT frame.
    final backTrim = rawBackfill.map((l) => l.trim()).toList(growable: false);
    final liveTrim = cleanLive.map((l) => l.trim()).toList(growable: false);

    bool isStrongMatch(int startBack, int count) {
      var nonBlank = 0;
      var maxLen = 0;
      for (var i = 0; i < count; i++) {
        final s = backTrim[startBack + i];
        if (s.isNotEmpty) {
          nonBlank++;
          if (s.length > maxLen) maxLen = s.length;
        }
      }
      return nonBlank >= 2 || maxLen >= 12;
    }

    // Compare suffix of backfill against prefix of live (also allowing the last live line to be
    // mid-stream mutated by checking both full `liveTrim` and `liveTrim` minus its tail line).
    final maxCheck = backTrim.length < liveTrim.length
        ? backTrim.length
        : liveTrim.length;
    for (var k = maxCheck; k >= 1; k--) {
      final startBack = backTrim.length - k;
      var match = true;
      for (var i = 0; i < k; i++) {
        if (backTrim[startBack + i] != liveTrim[i]) {
          match = false;
          break;
        }
      }
      if (match && isStrongMatch(startBack, k)) {
        return [...rawBackfill, ...cleanLive.sublist(k)];
      }
    }

    // Secondary anchor: look for the first 2 consecutive non-blank lines (or a >=16-char line)
    // of `cleanLive` inside the last 100 lines of `rawBackfill`.
    final firstIdx = liveTrim.indexWhere((s) => s.length >= 12);
    if (firstIdx >= 0) {
      final anchor1 = liveTrim[firstIdx];
      final nextIdx = firstIdx + 1 < liveTrim.length ? firstIdx + 1 : -1;
      final anchor2 = nextIdx >= 0 ? liveTrim[nextIdx] : null;
      final searchStart = backTrim.length > 100 ? backTrim.length - 100 : 0;

      for (var i = backTrim.length - 1; i >= searchStart; i--) {
        if (backTrim[i] != anchor1) continue;
        final secondMatches = anchor2 == null ||
            (i + 1 < backTrim.length && backTrim[i + 1] == anchor2);
        if (secondMatches || anchor1.length >= 24) {
          return [...rawBackfill.sublist(0, i), ...cleanLive.sublist(firstIdx)];
        }
      }
    }

    // If backfill already contains almost identical tail content with just a streaming line edit,
    // prefer `cleanLive` appended ONLY when live has genuinely newer tail lines not in backfill.
    final lastBack = backTrim.lastWhere((s) => s.isNotEmpty, orElse: () => '');
    final lastLive = liveTrim.lastWhere((s) => s.isNotEmpty, orElse: () => '');
    if (lastLive.isNotEmpty && lastLive != lastBack) {
      return [...rawBackfill, '', ...cleanLive];
    }
    return rawBackfill;
  }

  /// Strips the live TUI input box, divider rules, and anchored shortcut footers from the tail ONLY.
  static List<String> _stripTrailingTuiChrome(List<String> lines) {
    final out = List<String>.from(lines);
    var stripped = 0;
    while (out.isNotEmpty && stripped < 14) {
      final last = out.last.trim();
      if (last.isEmpty ||
          _ruleLine.hasMatch(last) ||
          _emptyPromptLine.hasMatch(last) ||
          _trailingChromeFooter.hasMatch(last)) {
        out.removeLast();
        stripped++;
        continue;
      }
      break;
    }
    while (out.isNotEmpty && out.first.trim().isEmpty) {
      out.removeAt(0);
    }
    return out;
  }

  /// Parses merged terminal lines into structured, readable chat blocks.
  /// `terminalCols` guides wrap-reflow so intentionally short lines aren't merged together.
  static List<ChatBlock> parse(List<String> rawLines, {int terminalCols = 60}) {
    final blocks = <ChatBlock>[];
    final agentBuf = <String>[];
    final toolBuf = <String>[];
    var inFence = false;
    var prevWasBoundary = true;
    final toolOccurrences = <String, int>{};

    void flushAgent() {
      if (agentBuf.isEmpty) return;
      final reflowed = _reflowAgentParagraphs(
        agentBuf,
        terminalCols: terminalCols,
      );
      agentBuf.clear();
      if (reflowed.trim().isNotEmpty) {
        blocks.add(
          ChatBlock(
            id: 'agent:${blocks.length}',
            kind: ChatBlockKind.agent,
            text: reflowed,
          ),
        );
      }
    }

    void flushTool() {
      if (toolBuf.isEmpty) return;
      final firstLine = toolBuf.first.trim();
      final body = toolBuf.map((l) => l.trimRight()).join('\n').trim();
      toolBuf.clear();
      if (body.isNotEmpty) {
        final summary = firstLine.length > 78
            ? '${firstLine.substring(0, 77)}…'
            : firstLine;
        final occ = (toolOccurrences[summary] ?? 0) + 1;
        toolOccurrences[summary] = occ;
        blocks.add(
          ChatBlock(
            id: 'tool:$summary#$occ',
            kind: ChatBlockKind.tool,
            summary: summary,
            text: body,
          ),
        );
      }
    }

    for (var i = 0; i < rawLines.length; i++) {
      final line = rawLines[i];
      final trimmed = line.trim();

      if (trimmed.startsWith('```')) {
        flushTool();
        inFence = !inFence;
        agentBuf.add(line.trimRight());
        prevWasBoundary = false;
        continue;
      }

      if (inFence) {
        // Recover cleanly from an orphaned fence if backfill started inside a code block.
        if (trimmed.startsWith('❯ ') ||
            trimmed.startsWith('› ') ||
            trimmed.startsWith('⏺ ')) {
          inFence = false;
        } else {
          agentBuf.add(line.trimRight());
          continue;
        }
      }

      if (_ruleLine.hasMatch(trimmed) || _emptyPromptLine.hasMatch(trimmed)) {
        flushTool();
        prevWasBoundary = true;
        continue;
      }
      if (prevWasBoundary && _trailingChromeFooter.hasMatch(trimmed)) {
        flushTool();
        prevWasBoundary = true;
        continue;
      }

      if (trimmed.isEmpty) {
        flushTool();
        if (agentBuf.isNotEmpty && agentBuf.last.isNotEmpty) {
          agentBuf.add('');
        }
        prevWasBoundary = true;
        continue;
      }

      // Detect User prompt turn (`> ...`, `❯ ...`, `› ...`) at turn boundaries.
      final userMatch = _userPromptStart.firstMatch(line);
      if (userMatch != null && (prevWasBoundary || userMatch.group(1) != '>')) {
        final marker = userMatch.group(1)!;
        final firstText = userMatch.group(2)!.trim();
        // Skip picker option leftovers (`❯ 1. Yes`) and empty/chrome hints.
        final isPickerChoice =
            marker == '❯' && _pickerOptionLine.hasMatch(firstText);
        if (firstText.isNotEmpty &&
            !isPickerChoice &&
            !_trailingChromeFooter.hasMatch(firstText)) {
          flushTool();
          flushAgent();
          final userLines = <String>[firstText];
          while (i + 1 < rawLines.length) {
            final next = rawLines[i + 1];
            final nextTrim = next.trim();
            if (nextTrim.isEmpty ||
                _ruleLine.hasMatch(nextTrim) ||
                _emptyPromptLine.hasMatch(nextTrim) ||
                _userPromptStart.hasMatch(next) ||
                _toolStart.hasMatch(next) ||
                _trailingChromeFooter.hasMatch(nextTrim)) {
              break;
            }
            if (next.startsWith('  ') && !_bulletOrHeading.hasMatch(next)) {
              userLines.add(nextTrim);
              i++;
            } else {
              break;
            }
          }
          blocks.add(
            ChatBlock(
              id: 'user:${blocks.length}',
              kind: ChatBlockKind.user,
              text: userLines.join(' '),
            ),
          );
          prevWasBoundary = true;
          continue;
        }
      }

      // Detect Tool call / Thought summary lines.
      if (_toolStart.hasMatch(line)) {
        flushAgent();
        if (trimmed.startsWith('⎿') && toolBuf.isNotEmpty) {
          toolBuf.add(line);
        } else {
          flushTool();
          toolBuf.add(line);
        }
        prevWasBoundary = false;
        continue;
      }

      if (toolBuf.isNotEmpty &&
          (line.startsWith('  ') || trimmed.startsWith('⎿')) &&
          toolBuf.length < 30) {
        toolBuf.add(line);
        prevWasBoundary = false;
        continue;
      }

      flushTool();
      // Strip leading Claude response bullet `⏺ ` and matching 2-space continuation indent.
      final cleanedAgent = trimmed.startsWith('⏺ ')
          ? trimmed.substring(2)
          : line.trimRight();
      agentBuf.add(cleanedAgent);
      prevWasBoundary = false;
    }

    flushTool();
    flushAgent();

    return blocks;
  }

  /// Reflows hard-wrapped terminal prose lines into clean full-width paragraphs while
  /// preserving blank lines, bullet lists, headings, code fences, and 4-space code blocks.
  static String _reflowAgentParagraphs(
    List<String> lines, {
    required int terminalCols,
  }) {
    final out = <String>[];
    var inFence = false;
    // Lines wrapped by the remote PTY typically fill within ~14 chars of terminalCols (min 34).
    final wrapMinLen = (terminalCols - 16).clamp(32, 68);

    for (var idx = 0; idx < lines.length; idx++) {
      final raw = lines[idx];
      final trimmed = raw.trim();
      if (trimmed.startsWith('```')) {
        inFence = !inFence;
        out.add(raw.trimRight());
        continue;
      }
      if (inFence) {
        out.add(raw.trimRight());
        continue;
      }
      // Preserve contiguous ASCII/Markdown pipe tables as monospace fenced panels so columns stay aligned.
      // Require either a real table divider line OR >=2 pipes per row so shell pipes (`cat a | grep b`) stay prose.
      if (_isTableLine(raw)) {
        var end = idx;
        var hasDivider = _isTableDivider(raw);
        var allMultiPipe = _pipeCount(raw) >= 2;
        while (end + 1 < lines.length && _isTableLine(lines[end + 1])) {
          end++;
          final cand = lines[end];
          if (_isTableDivider(cand)) {
            hasDivider = true;
          } else if (_pipeCount(cand) < 2) {
            allMultiPipe = false;
          }
        }
        if (end > idx && (hasDivider || allMultiPipe)) {
          if (out.isNotEmpty && out.last.isNotEmpty) {
            out.add('');
          }
          out.add('```');
          for (var j = idx; j <= end; j++) {
            out.add(lines[j].trimRight());
          }
          out.add('```');
          out.add('');
          idx = end;
          continue;
        }
      }
      if (trimmed.isEmpty) {
        if (out.isNotEmpty && out.last.isNotEmpty) {
          out.add('');
        }
        continue;
      }

      // Dedent Claude Code's 2-space prose continuation indent (keeping 4+ spaces as code).
      final effectiveLine =
          (raw.startsWith('  ') && !raw.startsWith('    ') && !_bulletOrHeading.hasMatch(raw))
              ? trimmed
              : raw.trimRight();

      if (out.isNotEmpty && out.last.isNotEmpty) {
        final prev = out.last;
        final isNewBlock = _bulletOrHeading.hasMatch(raw) ||
            _codeLikeLine.hasMatch(raw) ||
            trimmed.startsWith('```');
        final prevWordCount = prev.trim().split(_whitespaceRun).length;
        final prevLooksHeading = prev.length <= 36 &&
            prevWordCount <= 5 &&
            !prev.endsWith(',') &&
            !prev.endsWith(';') &&
            !prev.endsWith(':') &&
            !_sentenceEnd.hasMatch(prev) &&
            !_bulletOrHeading.hasMatch(prev);
        final prevLooksCode = _codeLikeLine.hasMatch(prev);

        final isIndentedBulletCont = _bulletOrHeading.hasMatch(prev) &&
            raw.startsWith('  ') &&
            !raw.startsWith('    ') &&
            !_bulletOrHeading.hasMatch(raw);

        // Require actual wrap-length evidence (`prev.length >= wrapMinLen`) so short standalone
        // lines (paths, key: value pairs, short items) never get accidentally glued together.
        if (isIndentedBulletCont ||
            (!isNewBlock &&
                !prevLooksCode &&
                !prevLooksHeading &&
                prev.length >= wrapMinLen)) {
          final joiner = prev.endsWith('-') && !prev.endsWith(' -') ? '' : ' ';
          out[out.length - 1] = '$prev$joiner$trimmed';
          continue;
        }
      }

      out.add(effectiveLine);
    }

    while (out.isNotEmpty && out.first.isEmpty) {
      out.removeAt(0);
    }
    while (out.isNotEmpty && out.last.isEmpty) {
      out.removeLast();
    }
    return out.join('\n');
  }
}
