import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show SelectedContent;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/rust_bridge.dart';
import '../state/host_controller.dart';
import '../storage/native_vault.dart';
import '../theme/rawtty_theme.dart';

/// Shows the file at [path] on the host. A relative path starts from the selected session's
/// folder.
Future<void> showFileViewer(
  BuildContext context,
  RawttyThemePreset theme,
  HostController controller,
  String path,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    // A drag moves a zoomed image or a selection handle, so the sheet has a close button.
    enableDrag: false,
    backgroundColor: Colors.transparent,
    builder: (ctx) => FractionallySizedBox(
      heightFactor: 0.92,
      child: _FileViewer(theme: theme, controller: controller, path: path),
    ),
  );
}

/// The type of an image this app shows, by its first bytes, or null.
String? imageMimeOf(Uint8List bytes) {
  bool at(int offset, List<int> magic) =>
      bytes.length >= offset + magic.length &&
      listEquals(bytes.sublist(offset, offset + magic.length), magic);
  if (at(0, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return 'image/png';
  if (at(0, const [0xFF, 0xD8, 0xFF])) return 'image/jpeg';
  if (at(0, ascii.encode('GIF87a')) || at(0, ascii.encode('GIF89a'))) return 'image/gif';
  if (at(0, ascii.encode('RIFF')) && at(8, ascii.encode('WEBP'))) return 'image/webp';
  return null;
}

/// Control characters, line separators and characters that change the text's direction.
final _unsafeInName = RegExp(
  '[\u0000-\u001F\u007F-\u009F\u061C\u200E\u200F\u2028-\u202E\u2066-\u2069]',
);

/// A name for a shared copy of the file at [path].
String shareFileName(String path) {
  final name = path.split('/').last.replaceAll(_unsafeInName, '').replaceAll(r'\', '');
  return name.isEmpty || name == '.' || name == '..' ? 'file' : name;
}

/// Text cut into pieces small enough to lay out one at a time. A piece that ends its line
/// keeps the line break.
class FileText {
  const FileText(this.pieces, this.markStart, this.markEnd);

  final List<String> pieces;

  /// The pieces of the wanted line; both are the number of pieces when there is none.
  final int markStart;
  final int markEnd;

  static const _maxPiece = 1000;

  /// Null when [bytes] are not text: valid UTF-8 without a NUL.
  static FileText? of(Uint8List bytes, int? line) {
    if (bytes.contains(0)) return null;
    final String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      return null;
    }
    final pieces = <String>[];
    int? markStart;
    int? markEnd;
    var number = 1;
    for (var start = 0; start < text.length; number++) {
      final newline = text.indexOf('\n', start);
      final next = newline < 0 ? text.length : newline + 1;
      if (number == line) markStart = pieces.length;
      while (start < next) {
        var end = start + _maxPiece < next ? start + _maxPiece : next;
        // Not between the two halves of a character.
        if (end < next && (text.codeUnitAt(end) & 0xFC00) == 0xDC00) end--;
        pieces.add(text.substring(start, end));
        start = end;
      }
      if (number == line) markEnd = pieces.length;
    }
    return FileText(pieces, markStart ?? pieces.length, markEnd ?? pieces.length);
  }
}

/// More pixels than this are not decoded: a small file can hold a picture that takes all of
/// the phone's memory.
const _maxImagePixels = 64000000;

class _FileViewer extends StatefulWidget {
  const _FileViewer({required this.theme, required this.controller, required this.path});

  final RawttyThemePreset theme;
  final HostController controller;
  final String path;

  @override
  State<_FileViewer> createState() => _FileViewerState();
}

class _FileViewerState extends State<_FileViewer> {
  HostFile? _file;
  FileText? _text;
  bool _showImage = false;
  Object? _error;
  bool _shareFailed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final controller = widget.controller;
      final file = await controller.readFile(controller.selectedTerminal, widget.path);
      final image = imageMimeOf(file.data) != null;
      final text = image ? null : await _textOf(file.data, file.line);
      final showImage = image && await _canDecode(file.data);
      if (!mounted) return;
      setState(() {
        _file = file;
        _text = text;
        _showImage = showImage;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  static Future<FileText?> _textOf(Uint8List bytes, int? line) =>
      Isolate.run(() => FileText.of(bytes, line));

  static Future<bool> _canDecode(Uint8List bytes) async {
    try {
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      final image = await ui.ImageDescriptor.encoded(buffer);
      final fits = image.width * image.height <= _maxImagePixels;
      image.dispose();
      buffer.dispose();
      return fits;
    } catch (_) {
      return false;
    }
  }

  Future<void> _share(HostFile file) async {
    var failed = false;
    try {
      await kRawttyVaultChannel.invokeMethod<void>('shareFile', {
        'name': shareFileName(file.path),
        'mime': _text != null
            ? 'text/plain'
            : imageMimeOf(file.data) ?? 'application/octet-stream',
        'bytes': file.data,
      });
    } on PlatformException {
      failed = true;
    } on MissingPluginException {
      failed = true;
    }
    if (mounted) setState(() => _shareFailed = failed);
  }

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final muted = TextStyle(fontSize: 12.5, color: theme.textMuted);
    final file = _file;
    return Container(
      decoration: BoxDecoration(
        color: theme.surfaceBg,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        border: Border(top: BorderSide(color: theme.borderColor)),
      ),
      padding: EdgeInsets.fromLTRB(14, 4, 6, MediaQuery.viewPaddingOf(context).bottom),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  // A long path starts scrolled to its end, where the file's name is.
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    reverse: true,
                    child: Text(
                      (file?.path ?? widget.path).replaceAll(_unsafeInName, '\uFFFD'),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                ),
              ),
              if (file != null)
                IconButton(
                  tooltip: 'Share file',
                  icon: Icon(Icons.ios_share, size: 18, color: theme.textMuted),
                  onPressed: () => _share(file),
                ),
              IconButton(
                tooltip: 'Close file',
                icon: Icon(Icons.close, size: 18, color: theme.textMuted),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          if (_shareFailed) Text('Could not share the file.', style: muted),
          Expanded(
            child: _error != null
                ? Text('$_error', style: muted)
                : file == null
                ? Text('Reading…', style: muted)
                : _content(file, muted),
          ),
        ],
      ),
    );
  }

  Widget _content(HostFile file, TextStyle muted) {
    final text = _text;
    if (file.data.isEmpty) return Text('The file is empty.', style: muted);
    if (text != null) return _FileTextView(theme: widget.theme, text: text);
    final summary = Text(
      '${shareFileName(file.path)}\n${_size(file.data.length)}',
      style: muted,
    );
    if (!_showImage) return summary;
    return InteractiveViewer(
      maxScale: 10,
      child: Center(
        child: Image(
          image: ResizeImage(
            MemoryImage(file.data),
            width: 4096,
            height: 4096,
            policy: ResizeImagePolicy.fit,
          ),
          errorBuilder: (_, _, _) => summary,
        ),
      ),
    );
  }

  static String _size(int bytes) => bytes < 1000
      ? '$bytes bytes'
      : bytes < 1000000
      ? '${(bytes / 1000).toStringAsFixed(1)} kB'
      : '${(bytes / 1000000).toStringAsFixed(1)} MB';
}

class _FileTextView extends StatelessWidget {
  const _FileTextView({required this.theme, required this.text});

  final RawttyThemePreset theme;
  final FileText text;

  static const _centerKey = ValueKey('file-text-start');

  @override
  Widget build(BuildContext context) {
    final count = text.pieces.length;
    final marked = text.markStart < count;
    // Rows wrap, so how far down a line is cannot be known without laying out all before it.
    // Instead the list starts at this row, a little above the wanted one, and grows both ways.
    final first = marked && text.markStart > 5 ? text.markStart - 5 : 0;
    return SelectionArea(
      child: _SelectionScope(
        create: _FileSelection.new,
        child: Scrollbar(
          child: CustomScrollView(
            center: _centerKey,
            slivers: [
              SliverList.builder(
                itemCount: first,
                itemBuilder: (_, i) => _piece(first - 1 - i),
              ),
              SliverList.builder(
                key: _centerKey,
                itemCount: count - first,
                itemBuilder: (_, i) => _piece(first + i),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _piece(int index) {
    final piece = text.pieces[index];
    final shown = piece.endsWith('\n') ? piece.substring(0, piece.length - 1) : piece;
    return Container(
      color: index >= text.markStart && index < text.markEnd
          ? theme.accentColor.withValues(alpha: 0.25)
          : null,
      padding: const EdgeInsets.only(right: 8),
      child: _SelectionScope(
        create: () => _PieceSelection(piece),
        child: Text(
          // An empty line has to have something in it to be selected with the others.
          shown.isEmpty ? ' ' : shown,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 11.5,
            height: 1.3,
            color: theme.textPrimary,
          ),
        ),
      ),
    );
  }
}

/// Copying joins what is selected in each piece with nothing in between, so a piece selected
/// to its end adds its line break.
class _PieceSelection extends StaticSelectionContainerDelegate {
  _PieceSelection(this.piece);

  final String piece;

  @override
  SelectedContent? getSelectedContent() {
    final content = super.getSelectedContent();
    final range = getSelection();
    if (content == null || range == null || !piece.endsWith('\n')) return content;
    if (piece == '\n') return const SelectedContent(plainText: '\n');
    final toEnd = math.max(range.startOffset, range.endOffset) == contentLength;
    return toEnd ? SelectedContent(plainText: '${content.plainText}\n') : content;
  }
}

/// Leaves out the line break after the last selected line, so that a copied word is only that.
class _FileSelection extends StaticSelectionContainerDelegate {
  @override
  SelectedContent? getSelectedContent() {
    final content = super.getSelectedContent();
    if (content == null || !content.plainText.endsWith('\n')) return content;
    return SelectedContent(
      plainText: content.plainText.substring(0, content.plainText.length - 1),
    );
  }
}

/// Owns the selection delegate of [child].
class _SelectionScope extends StatefulWidget {
  const _SelectionScope({required this.create, required this.child});

  final StaticSelectionContainerDelegate Function() create;
  final Widget child;

  @override
  State<_SelectionScope> createState() => _SelectionScopeState();
}

class _SelectionScopeState extends State<_SelectionScope> {
  late final StaticSelectionContainerDelegate _delegate = widget.create();

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      SelectionContainer(delegate: _delegate, child: widget.child);
}
