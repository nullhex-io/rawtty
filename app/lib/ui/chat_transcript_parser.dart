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
enum ChatBlockKind { user, agent, tool, table }

class ChatTableData {
  const ChatTableData({
    required this.headers,
    required this.rows,
  });

  final List<String> headers;
  final List<List<String>> rows;
}

class ChatBlock {
  const ChatBlock({
    required this.id,
    required this.kind,
    required this.text,
    this.summary,
    this.deliveryHint,
    this.table,
  });

  final String id;
  final ChatBlockKind kind;
  final String text;

  /// Optional 1-line collapsed summary for tool calls / thought blocks.
  final String? summary;

  /// Optional optimistic delivery state label for freshly sent user prompts.
  final String? deliveryHint;

  /// Structured table payload when [kind] is [ChatBlockKind.table].
  final ChatTableData? table;
}

class ChatTranscriptParser {
  ChatTranscriptParser._();

  static final RegExp _pureRuleChars = RegExp(
    r'^[\s─━═\-_=⎯┄┅┈┉╭╮╰╯┌┐└┘├┤┬┴┼]+$',
  );
  static final RegExp _doubleBarRun = RegExp(r'(?:--|──|━━|══|==|⎯⎯|┄┄|┅┅|┈┈|┉┉)');
  static final RegExp _emptyPromptLine = RegExp(r'^\s*[>❯›»]\s*$');
  // Agents echo a prompt at the left edge; their own quotes and tool output are indented.
  static final RegExp _userPromptStart = RegExp(r'^ ?([>❯›])\s+(.+)$');
  static final RegExp _pickerOptionLine = RegExp(r'^\d+\.\s+');
  static final RegExp _toolStart = RegExp(
    r'^\s*(?:[●⏺▸▹✓✔✗✘]\s+(?:Ran|Read|Edit|Edited|Write|Wrote|Bash|Search|Grep|Glob|Thought|Thinking|Worked|Running|Calling|Fetch|Web|MCP)\b|'
    // Any other Claude Code tool call, e.g. `⏺ Update(path)` or `⏺ Task(...)`.
    r'[●⏺]\s+[A-Z][A-Za-z0-9_]*\(|'
    r'•\s+(?:Ran|Edited|Read|Bash|Search|Explored|Worked)\b|'
    r'▸\s+Thought\b|⎿\s+)',
  );
  // Strictly anchored to CLI TUI footer shapes (never matches ordinary prose mentioning model names!).
  static final RegExp _trailingChromeFooter = RegExp(
    r'^(?:'
    r'\?\s*for shortcuts\b.*|'
    r'.*\?\s*for shortcuts.*|'
    r'(?:.*(?:·|\||\s{2})\s*)?esc to interrupt(?:(?:\s*[·|]|\s{2}).*)?|'
    r'.*\([^)]*\besc to interrupt\b[^)]*\)(?:\s*·.*)?|'
    r'.*\(ctrl\+o to expand\)|'
    r'.*\(shift\+tab to cycle\).*|'
    r'(?:.*(?:·|\||\s{2})\s*)?\d+%\s+context left(?:(?:\s*[·|]|\s{2}).*)?|'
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
  static final RegExp _tableDivider = RegExp(
    r'^[\s─━═\-_=⎯:+┼┬┴├┤│|]+$',
  );
  static final RegExp _tableBoxBorder = RegExp(
    r'^[\s┌┐└┘╭╮╰╯─━═\-⎯┬┴+]+$',
  );
  static final RegExp _sentenceEnd = RegExp(r'[.!?]$');
  static final RegExp _whitespaceRun = RegExp(r'\s+');

  static bool _isHorizontalRule(String line) {
    final t = line.trim();
    if (t.length < 6) return false;
    if (!_pureRuleChars.hasMatch(t)) return false;
    var bars = 0;
    for (var i = 0; i < t.length; i++) {
      final ch = t[i];
      if (ch == '-' ||
          ch == '─' ||
          ch == '━' ||
          ch == '═' ||
          ch == '=' ||
          ch == '⎯' ||
          ch == '_' ||
          ch == '┄' ||
          ch == '┅' ||
          ch == '┈' ||
          ch == '┉') {
        bars++;
        if (bars >= 6) return true;
      }
    }
    return false;
  }

  static bool _isRuleTailFragment(String line) {
    final t = line.trim();
    return t.isNotEmpty && t.length <= 16 && _pureRuleChars.hasMatch(t);
  }

  static bool _isTableBorder(String line) {
    final t = line.trim();
    if (t.length < 3 || !_tableBoxBorder.hasMatch(t)) return false;
    return (t.contains('┌') ||
            t.contains('└') ||
            t.contains('╭') ||
            t.contains('╰') ||
            t.contains('┬') ||
            t.contains('┴')) &&
        _doubleBarRun.hasMatch(t);
  }

  static bool _isTableDivider(String line) {
    final t = line.trim();
    if (t.length < 3 || !_tableDivider.hasMatch(t)) return false;
    // Require a multi-char bar run (`--`, `──`, `══`) so data rows like `| - | - |` stay rows.
    if (!_doubleBarRun.hasMatch(t)) return false;
    return t.contains('┼') ||
        t.contains('+') ||
        t.contains('|') ||
        t.contains('│') ||
        t.contains('├') ||
        t.contains('┤');
  }

  static int _pipeCount(String line) {
    var count = 0;
    for (var i = 0; i < line.length; i++) {
      final cu = line.codeUnitAt(i);
      if ((cu == 0x7c || cu == 0x2502) && (i == 0 || line.codeUnitAt(i - 1) != 0x5c)) {
        count++;
      }
    }
    return count;
  }

  static bool _hasOuterPipes(String line) {
    final t = line.trim();
    return (t.startsWith('|') && t.endsWith('|')) ||
        (t.startsWith('│') && t.endsWith('│'));
  }

  static bool _isTableRowCandidate(String line) {
    final t = line.trim();
    if (t.isEmpty) return false;
    if (_isTableDivider(t) || _isTableBorder(t)) return true;
    return _pipeCount(t) >= 1;
  }

  static List<String> _splitTableCells(
    String line, {
    required bool stripLeadingPipe,
    required bool stripTrailingPipe,
  }) {
    var s = line.trim();
    if (stripLeadingPipe && (s.startsWith('|') || s.startsWith('│'))) {
      s = s.substring(1);
    }
    if (stripTrailingPipe && (s.endsWith('|') || s.endsWith('│'))) {
      s = s.substring(0, s.length - 1);
    }
    final cells = <String>[];
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (ch == r'\' && i + 1 < s.length && (s[i + 1] == '|' || s[i + 1] == '│')) {
        buf.write(s[i + 1]);
        i++;
        continue;
      }
      if (ch == '|' || ch == '│') {
        cells.add(buf.toString().trim());
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
    cells.add(buf.toString().trim());
    return cells;
  }

  static bool _hasUnclosedParen(String s) {
    var depth = 0;
    for (var i = 0; i < s.length; i++) {
      final cu = s.codeUnitAt(i);
      if (cu == 0x28) depth++; // (
      if (cu == 0x29 && depth > 0) depth--; // )
    }
    return depth > 0;
  }

  static String _joinCellText(String existing, String addition) {
    final a = existing.trim();
    final b = addition.trim();
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    if (a.endsWith('-') && !a.endsWith(' -')) return '$a$b';
    return '$a $b';
  }

  /// Parses a contiguous candidate table slice into structured headers + rows,
  /// reassembling multi-line wrapped CLI terminal table headers & cells cleanly.
  static ChatTableData? _tryParseTable(List<String> slice) {
    // Detect table-wide outer borders ONCE so empty leading/trailing cells in borderless CLI
    // tables (`   | (exact | 1 hr |`) never have their column separator stripped as an outer pipe!
    final candidateLines = slice
        .map((l) => l.trim())
        .where((t) =>
            t.isNotEmpty &&
            !_isTableBorder(t) &&
            !_isTableDivider(t) &&
            !_isHorizontalRule(t))
        .toList();
    if (candidateLines.length < 2) return null;

    final firstLine = candidateLines.first;
    final hasLeadingOuterPipe =
        (firstLine.startsWith('|') || firstLine.startsWith('│')) &&
            candidateLines.every((t) => t.startsWith('|') || t.startsWith('│'));
    final hasTrailingOuterPipe =
        (firstLine.endsWith('|') || firstLine.endsWith('│')) &&
            candidateLines.every((t) => t.endsWith('|') || t.endsWith('│'));

    final hasDivider = slice.any(_isTableDivider);
    final rawRows = <({bool isDivider, List<String> cells})>[];

    for (final line in slice) {
      final t = line.trim();
      if (t.isEmpty || _isTableBorder(t)) continue;
      if (_isTableDivider(t)) {
        if (rawRows.isEmpty || !rawRows.last.isDivider) {
          rawRows.add((isDivider: true, cells: const []));
        }
        continue;
      }
      // Skip wrapped rule tails that spilled right after a divider line.
      if (_isHorizontalRule(t) ||
          (rawRows.isNotEmpty && rawRows.last.isDivider && _isRuleTailFragment(t))) {
        continue;
      }
      final cells = _splitTableCells(
        t,
        stripLeadingPipe: hasLeadingOuterPipe,
        stripTrailingPipe: hasTrailingOuterPipe,
      );
      if (cells.length >= 2) {
        rawRows.add((isDivider: false, cells: cells));
      }
    }

    final dataEntries = rawRows.where((r) => !r.isDivider).toList();
    if (dataEntries.length < 2) return null;

    if (!hasDivider) {
      // Without a divider, require explicit outer pipes (`| a | b |` or `│ a │ b │`) on every row
      // so shell pipelines (`$ cat a | grep b`) and status bars (`main | 83% | opus`) stay prose.
      final nonEmpty = slice.where((l) => l.trim().isNotEmpty).toList();
      if (!nonEmpty.every(_hasOuterPipes)) return null;
    }

    // Determine canonical column count (mode of cell counts, >= 2).
    final counts = <int, int>{};
    for (final r in dataEntries) {
      counts[r.cells.length] = (counts[r.cells.length] ?? 0) + 1;
    }
    var colCount = dataEntries.first.cells.length;
    var bestFreq = 0;
    counts.forEach((cols, freq) {
      if (cols >= 2 && freq > bestFreq) {
        bestFreq = freq;
        colCount = cols;
      }
    });
    if (colCount < 2) return null;

    List<String> normalizeRow(List<String> cells) {
      if (cells.length == colCount) return List<String>.from(cells);
      if (cells.length < colCount) {
        return [...cells, ...List<String>.filled(colCount - cells.length, '')];
      }
      // Extra unescaped pipe in last column: fold overflow into final column cleanly.
      return [
        ...cells.sublist(0, colCount - 1),
        cells.sublist(colCount - 1).join(' | '),
      ];
    }

    // Locate header divider (first divider after at least 1 row).
    final firstDivIdx = rawRows.indexWhere((r) => r.isDivider);
    final List<String> headers;
    final List<({bool isDivider, List<String> cells})> bodyEntries;
    var hadWrappedHeader = false;

    if (firstDivIdx > 0) {
      final headerLines = rawRows
          .sublist(0, firstDivIdx)
          .where((r) => !r.isDivider)
          .map((r) => normalizeRow(r.cells))
          .toList();
      hadWrappedHeader = headerLines.length > 1;
      headers = List<String>.filled(colCount, '');
      for (final h in headerLines) {
        for (var c = 0; c < colCount; c++) {
          headers[c] = _joinCellText(headers[c], h[c]);
        }
      }
      bodyEntries = rawRows.sublist(firstDivIdx + 1);
    } else {
      headers = normalizeRow(dataEntries.first.cells);
      bodyEntries = dataEntries.skip(1).toList();
    }

    // Box tables wrap a cell and divide every row; elsewhere a second divider sets off a
    // total or a group, and the rows around it stay rows.
    final hasInternalRowDividers =
        firstLine.startsWith('│') && bodyEntries.any((r) => r.isDivider);
    final mergedRows = <List<String>>[];

    if (hasInternalRowDividers) {
      List<String>? current;
      for (final entry in bodyEntries) {
        if (entry.isDivider) {
          if (current != null && current.any((c) => c.isNotEmpty)) {
            mergedRows.add(current);
          }
          current = null;
          continue;
        }
        final norm = normalizeRow(entry.cells);
        if (current == null) {
          current = norm;
        } else {
          for (var c = 0; c < colCount; c++) {
            current[c] = _joinCellText(current[c], norm[c]);
          }
        }
      }
      if (current != null && current.any((c) => c.isNotEmpty)) {
        mergedRows.add(current);
      }
    } else {
      final normBody = bodyEntries
          .where((r) => !r.isDivider)
          .map((r) => normalizeRow(r.cells))
          .toList();
      final anyBlankCol0 = normBody.any(
        (r) => r[0].isEmpty && r.skip(1).any((c) => c.isNotEmpty),
      );
      // Only reassemble multi-line wrapped CLI cells on borderless terminal tables (no outer pipes),
      // so standard Markdown grouped/ditto tables (`|      | B | 2 |`) keep every row intact!
      final isWrappedCliTable =
          !hasLeadingOuterPipe && (hadWrappedHeader || anyBlankCol0);

      for (final row in normBody) {
        if (!row.any((c) => c.isNotEmpty)) continue;
        if (isWrappedCliTable && mergedRows.isNotEmpty) {
          final prev = mergedRows.last;
          final blankCol0 = row[0].isEmpty;
          final wrappedCol0Continuation = colCount >= 3 &&
              row[1].isEmpty &&
              prev[1].isNotEmpty &&
              (_hasUnclosedParen(prev[0]) ||
                  row[0].startsWith('(') ||
                  row[0].endsWith(')') ||
                  !row.skip(1).any((c) => c.isNotEmpty) ||
                  RegExp(r'^[a-z]').hasMatch(row[0]));
          if (blankCol0 || wrappedCol0Continuation) {
            for (var c = 0; c < colCount; c++) {
              prev[c] = _joinCellText(prev[c], row[c]);
            }
            continue;
          }
        }
        mergedRows.add(row);
      }
    }

    if (mergedRows.isEmpty && !headers.any((h) => h.isNotEmpty)) return null;
    return ChatTableData(headers: headers, rows: mergedRows);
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

    bool isStrongMatch(int startBack, int count, {int oneLine = 12}) {
      var nonBlank = 0;
      var maxLen = 0;
      for (var i = 0; i < count; i++) {
        final s = backTrim[startBack + i];
        if (s.isNotEmpty) {
          nonBlank++;
          if (s.length > maxLen) maxLen = s.length;
        }
      }
      return nonBlank >= 2 || maxLen >= oneLine;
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

    // The same overlap with the backfill's last line since edited in place.
    final last = backTrim.length - 1;
    for (var k = last < liveTrim.length - 1 ? last : liveTrim.length - 1; k >= 0; k--) {
      // Longer now, or another text (a progress counter) after lines that place it by themselves.
      final grown = liveTrim[k].startsWith(backTrim[last]) && isStrongMatch(last - k, k + 1);
      if (!grown && !isStrongMatch(last - k, k, oneLine: 24)) continue;
      var match = true;
      for (var i = 0; i < k; i++) {
        if (backTrim[last - k + i] != liveTrim[i]) {
          match = false;
          break;
        }
      }
      if (match) {
        return [...rawBackfill.sublist(0, last), ...cleanLive.sublist(k)];
      }
    }

    // Secondary anchor: look for the first 2 consecutive non-blank lines (or a >=16-char line)
    // of `cleanLive` inside the last 100 lines of `rawBackfill`.
    // A divider rule repeats through the transcript, so it can never identify a position.
    final firstIdx = liveTrim.indexWhere(
      (s) => s.length >= 12 && !_isHorizontalRule(s),
    );
    if (firstIdx >= 0) {
      final anchor1 = liveTrim[firstIdx];
      final nextIdx = firstIdx + 1 < liveTrim.length ? firstIdx + 1 : -1;
      final anchor2 = nextIdx >= 0 ? liveTrim[nextIdx] : null;
      final searchStart = backTrim.length > 100 ? backTrim.length - 100 : 0;

      // A line can repeat: take the copy the most following lines agree with, the later one
      // on a tie. A run that gets to the backfill's end is a copy the snapshot cut short.
      var best = -1;
      var bestScore = 0;
      for (var i = backTrim.length - 1; i >= searchStart; i--) {
        if (backTrim[i] != anchor1) continue;
        final secondMatches = anchor2 == null ||
            (i + 1 < backTrim.length && backTrim[i + 1] == anchor2);
        if (!secondMatches && anchor1.length < 24) continue;
        var run = 1;
        while (i + run < backTrim.length &&
            firstIdx + run < liveTrim.length &&
            backTrim[i + run] == liveTrim[firstIdx + run]) {
          run++;
        }
        final score = i + run == backTrim.length ? run + backTrim.length : run;
        if (score > bestScore) {
          best = i;
          bestScore = score;
        }
      }
      if (best >= 0) {
        return [...rawBackfill.sublist(0, best), ...cleanLive.sublist(firstIdx)];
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
          _isHorizontalRule(last) ||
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
    var prevWasRule = false;
    final toolOccurrences = <String, int>{};

    void flushAgent() {
      if (agentBuf.isEmpty) return;
      final emitted = _extractAgentAndTableBlocks(
        agentBuf,
        terminalCols: terminalCols,
        baseIndex: blocks.length,
      );
      agentBuf.clear();
      blocks.addAll(emitted);
    }

    void flushTool() {
      if (toolBuf.isEmpty) return;
      final firstLine = toolBuf.first.trim();
      final body = toolBuf.map((l) => l.trimRight()).join('\n').trim();
      toolBuf.clear();
      if (body.isNotEmpty) {
        final summary = firstLine.length > 78
            // Not between the two halves of an emoji.
            ? '${firstLine.substring(0, (firstLine.codeUnitAt(76) & 0xFC00) == 0xD800 ? 76 : 77)}…'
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
        prevWasRule = false;
        continue;
      }

      if (inFence) {
        // Recover cleanly from an orphaned fence if backfill started inside a code block.
        final quotedPrompt = line.startsWith('> ') &&
            i > 0 &&
            (rawLines[i - 1].trim().isEmpty || _isHorizontalRule(rawLines[i - 1]));
        if (trimmed.startsWith('❯ ') ||
            trimmed.startsWith('› ') ||
            trimmed.startsWith('⏺ ') ||
            quotedPrompt) {
          inFence = false;
          // The skipped lines never set it, and a '>' prompt is read only after a boundary.
          if (quotedPrompt) prevWasBoundary = true;
        } else {
          agentBuf.add(line.trimRight());
          continue;
        }
      }

      // Preserve table dividers & box borders when adjacent to table rows so structured table parsing runs.
      final isAdjacentTableRule =
          (_isTableDivider(trimmed) || _isTableBorder(trimmed)) &&
              ((i > 0 && _isTableRowCandidate(rawLines[i - 1])) ||
                  (i + 1 < rawLines.length && _isTableRowCandidate(rawLines[i + 1])));

      if (!isAdjacentTableRule &&
          (_isHorizontalRule(trimmed) ||
              (prevWasRule && _isRuleTailFragment(trimmed)) ||
              _emptyPromptLine.hasMatch(trimmed))) {
        flushTool();
        // Not after a table row: this can be the wrapped tail of a wide table divider.
        if (agentBuf.isNotEmpty &&
            agentBuf.last.isNotEmpty &&
            !_isTableRowCandidate(agentBuf.last)) {
          agentBuf.add('');
        }
        prevWasBoundary = true;
        prevWasRule = !_emptyPromptLine.hasMatch(trimmed);
        continue;
      }
      if (prevWasBoundary && _trailingChromeFooter.hasMatch(trimmed)) {
        flushTool();
        prevWasBoundary = true;
        prevWasRule = false;
        continue;
      }

      if (trimmed.isEmpty) {
        flushTool();
        if (agentBuf.isNotEmpty && agentBuf.last.isNotEmpty) {
          agentBuf.add('');
        }
        prevWasBoundary = true;
        prevWasRule = false;
        continue;
      }

      prevWasRule = false;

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
                _isHorizontalRule(nextTrim) ||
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
          (line.startsWith('  ') || trimmed.startsWith('⎿'))) {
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

  /// Splits an agent turn buffer into alternating reflowed prose/code blocks and structured
  /// native [ChatBlockKind.table] blocks, stripping any stray wrapped dash rules.
  static List<ChatBlock> _extractAgentAndTableBlocks(
    List<String> lines, {
    required int terminalCols,
    required int baseIndex,
  }) {
    final result = <ChatBlock>[];
    final proseBuf = <String>[];
    var inFence = false;

    void flushProse() {
      if (proseBuf.isEmpty) return;
      final reflowed = _reflowAgentParagraphs(
        proseBuf,
        terminalCols: terminalCols,
      );
      proseBuf.clear();
      if (reflowed.trim().isNotEmpty) {
        result.add(
          ChatBlock(
            id: 'agent:${baseIndex + result.length}',
            kind: ChatBlockKind.agent,
            text: reflowed,
          ),
        );
      }
    }

    for (var idx = 0; idx < lines.length; idx++) {
      final raw = lines[idx];
      final trimmed = raw.trim();
      if (trimmed.startsWith('```')) {
        inFence = !inFence;
        proseBuf.add(raw.trimRight());
        continue;
      }
      if (inFence) {
        proseBuf.add(raw.trimRight());
        continue;
      }

      if (_isTableRowCandidate(raw)) {
        var end = idx;
        var prevWasDiv = _isTableDivider(raw);
        while (end + 1 < lines.length) {
          final cand = lines[end + 1];
          if (_isTableRowCandidate(cand)) {
            end++;
            prevWasDiv = _isTableDivider(cand);
          } else if (prevWasDiv &&
              (_isHorizontalRule(cand) || _isRuleTailFragment(cand))) {
            // Absorb wrapped tail of a wide table divider (`──────────` / `------`).
            end++;
            prevWasDiv = true;
          } else {
            break;
          }
        }
        if (end > idx) {
          final parsedTable = _tryParseTable(lines.sublist(idx, end + 1));
          if (parsedTable != null) {
            flushProse();
            final summary = [
              parsedTable.headers.join(' | '),
              ...parsedTable.rows.map((r) => r.join(' | ')),
            ].join('\n');
            result.add(
              ChatBlock(
                id: 'table:${baseIndex + result.length}',
                kind: ChatBlockKind.table,
                text: summary,
                table: parsedTable,
              ),
            );
            idx = end;
            continue;
          }
        }
      }

      // Drop stray horizontal rules inside prose (never render 80-dash walls!).
      if (_isHorizontalRule(trimmed)) {
        if (proseBuf.isNotEmpty && proseBuf.last.isNotEmpty) {
          proseBuf.add('');
        }
        continue;
      }

      proseBuf.add(raw);
    }

    flushProse();
    return result;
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
      if (trimmed.isEmpty) {
        if (out.isNotEmpty && out.last.isNotEmpty) {
          out.add('');
        }
        continue;
      }
      if (_isHorizontalRule(trimmed)) {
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
