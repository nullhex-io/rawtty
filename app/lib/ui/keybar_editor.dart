import 'package:material_ui/material_ui.dart';

import '../storage/app_state_store.dart';
import '../theme/rawtty_theme.dart';
import 'keybar_keys.dart';

/// Settings page that picks and orders the keys of the terminal's key bar.
class KeybarEditorScreen extends StatelessWidget {
  const KeybarEditorScreen({super.key, required this.store});

  final AppStateStore store;

  void _save(List<String>? ids) => store.updatePrefs(
        (p) => p.copyWith(keybarKeys: ids, clearKeybarKeys: ids == null),
      );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final theme = RawttyThemePreset.byId(store.prefs.themeId);
        final keys = KeybarKey.resolve(store.prefs.keybarKeys);
        final ids = [for (final k in keys) k.id];
        void add(String? id) {
          if (id != null && !ids.contains(id)) _save([...ids, id]);
        }

        final muted = TextStyle(fontSize: 12, color: theme.textMuted);
        return Scaffold(
          backgroundColor: theme.scaffoldBg,
          appBar: AppBar(
            title: const Text('Key bar'),
            actions: [
              TextButton(
                onPressed: store.prefs.keybarKeys == null ? null : () => _save(null),
                child: const Text('Reset'),
              ),
            ],
          ),
          body: SafeArea(
            child: ReorderableListView.builder(
              buildDefaultDragHandles: false,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
              header: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text('Drag to change the order.', style: muted),
              ),
              itemCount: keys.length,
              onReorderItem: (from, to) {
                final moved = [...ids];
                moved.insert(to, moved.removeAt(from));
                _save(moved);
              },
              itemBuilder: (context, i) => _KeyRow(
                key: ValueKey(ids[i]),
                keybarKey: keys[i],
                index: i,
                theme: theme,
                onRemove: () => _save([...ids]..removeAt(i)),
              ),
              footer: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 16),
                  Text('Add a key', style: muted),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      for (final k in KeybarKey.all)
                        if (!ids.contains(k.id))
                          ActionChip(
                            label: k.icon == null ? Text(k.label) : Icon(k.icon, size: 18),
                            tooltip: k.name,
                            onPressed: () => add(k.id),
                          ),
                      ActionChip(
                        label: const Text('Ctrl + letter'),
                        onPressed: () async => add(await _askCtrl(context)),
                      ),
                      ActionChip(
                        label: const Text('Your own text'),
                        onPressed: () async => add(await _askText(context)),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  static Future<String?> _askCtrl(BuildContext context) => showDialog<String>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('Ctrl + letter'),
          contentPadding: const EdgeInsets.all(16),
          children: [
            Wrap(
              alignment: WrapAlignment.center,
              children: [
                for (final letter in 'abcdefghijklmnopqrstuvwxyz'.split(''))
                  TextButton(
                    onPressed: () => Navigator.pop(context, 'ctrl-$letter'),
                    child: Text(letter.toUpperCase()),
                  ),
              ],
            ),
          ],
        ),
      );

  static Future<String?> _askText(BuildContext context) => showDialog<String>(
        context: context,
        builder: (_) => const _TextKeyDialog(),
      );
}

class _KeyRow extends StatelessWidget {
  const _KeyRow({
    super.key,
    required this.keybarKey,
    required this.index,
    required this.theme,
    required this.onRemove,
  });

  final KeybarKey keybarKey;
  final int index;
  final RawttyThemePreset theme;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final icon = keybarKey.icon;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: SizedBox(
        width: 84,
        child: Center(
          child: icon != null
              ? Icon(icon, size: 20, color: theme.textPrimary)
              : Text(
                  keybarKey.label,
                  maxLines: 1,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w600,
                    color: theme.textPrimary,
                  ),
                ),
        ),
      ),
      title: Text(
        keybarKey.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 14, color: theme.textPrimary),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Remove',
            icon: const Icon(Icons.remove_circle_outline, size: 20),
            onPressed: onRemove,
          ),
          ReorderableDragStartListener(
            index: index,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Icon(Icons.drag_handle, color: theme.textMuted),
            ),
          ),
        ],
      ),
    );
  }
}

class _TextKeyDialog extends StatefulWidget {
  const _TextKeyDialog();

  @override
  State<_TextKeyDialog> createState() => _TextKeyDialogState();
}

class _TextKeyDialogState extends State<_TextKeyDialog> {
  final TextEditingController _text = TextEditingController();
  bool _enter = true;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Your own text'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _text,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(hintText: '/compact'),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Press Enter after it'),
            value: _enter,
            onChanged: (v) => setState(() => _enter = v),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(
          onPressed: () {
            final text = _text.text;
            if (text.trim().isEmpty) return;
            Navigator.pop(context, '${_enter ? 'run' : 'text'}:$text');
          },
          child: const Text('Add'),
        ),
      ],
    );
  }
}
