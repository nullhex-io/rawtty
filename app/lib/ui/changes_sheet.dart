import 'package:material_ui/material_ui.dart';

import '../core/rust_bridge.dart';
import '../state/host_controller.dart';
import '../theme/rawtty_theme.dart';

/// Shows the uncommitted work in [term]'s folder on the host: the changed files, then the
/// diff against the last commit.
Future<void> showChangesSheet(
  BuildContext context,
  RawttyThemePreset theme,
  HostController controller,
  HostTerminalInfo term,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => FractionallySizedBox(
      heightFactor: 0.92,
      child: _ChangesSheet(theme: theme, controller: controller, term: term),
    ),
  );
}

class _ChangesSheet extends StatefulWidget {
  const _ChangesSheet({required this.theme, required this.controller, required this.term});

  final RawttyThemePreset theme;
  final HostController controller;
  final HostTerminalInfo term;

  @override
  State<_ChangesSheet> createState() => _ChangesSheetState();
}

/// A diff's two file lines, as opposed to an added `++x` or a removed `-- x`.
final _fileHeader = RegExp(r'^(--- (a/|"a/|/dev/null)|\+\+\+ (b/|"b/|/dev/null))');

class _ChangesSheetState extends State<_ChangesSheet> {
  late Future<HostGitChanges> _changes = widget.controller.gitChanges(widget.term);

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final muted = TextStyle(fontSize: 12.5, color: theme.textMuted);
    return Container(
      decoration: BoxDecoration(
        color: theme.surfaceBg,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        border: Border(top: BorderSide(color: theme.borderColor)),
      ),
      padding: EdgeInsets.fromLTRB(14, 8, 6, MediaQuery.viewPaddingOf(context).bottom),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Changes · ${widget.term.cwd}',
                  maxLines: 1,
                  // The end of the path says which folder it is.
                  textDirection: TextDirection.rtl,
                  textAlign: TextAlign.left,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: theme.textPrimary,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Reload changes',
                icon: Icon(Icons.refresh, size: 18, color: theme.textMuted),
                onPressed: () => setState(() {
                  _changes = widget.controller.gitChanges(widget.term);
                }),
              ),
            ],
          ),
          Expanded(
            child: FutureBuilder<HostGitChanges>(
              future: _changes,
              builder: (ctx, snap) {
                if (snap.connectionState != ConnectionState.done) {
                  return Text('Reading…', style: muted);
                }
                final changes = snap.data;
                if (changes == null) {
                  return Text('${snap.error}', style: muted);
                }
                if (changes.status.trim().isEmpty && changes.diff.trim().isEmpty) {
                  return Text('No uncommitted changes.', style: muted);
                }
                // Changed files first (it also names the untracked ones, which the diff
                // leaves out), a gap, then the diff.
                final files = changes.status.trimRight().split('\n');
                final lines = [
                  ...files,
                  '',
                  ...changes.diff.trimRight().split('\n'),
                  if (changes.truncated) '… there is more than is shown here',
                ];
                return ListView.builder(
                  padding: const EdgeInsets.only(right: 8, bottom: 12),
                  itemCount: lines.length,
                  itemBuilder: (_, i) {
                    final line = lines[i];
                    final inDiff = i > files.length;
                    return Text(
                      line,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        height: 1.3,
                        fontWeight: inDiff && line.startsWith('diff --git')
                            ? FontWeight.w700
                            : FontWeight.w400,
                        color: !inDiff
                            ? theme.textPrimary
                            : line.startsWith('@@')
                            ? theme.accentColor
                            : _fileHeader.hasMatch(line)
                            ? theme.textMuted
                            : line.startsWith('+')
                            ? const Color(0xFF4ADE80)
                            : line.startsWith('-')
                            ? const Color(0xFFF87171)
                            : theme.textMuted,
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
