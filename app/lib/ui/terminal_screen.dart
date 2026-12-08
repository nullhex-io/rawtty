import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/rust_bridge.dart';
import '../core/terminal_input_adapter.dart';
import '../terminal/terminal_canvas.dart';
import '../terminal/terminal_view_model.dart';

/// Zero-chrome, ultra-dense terminal screen:
/// - 24dp 1-line status strip (name, OSC 7501 status pill, reconnect state, live cols x rows)
/// - Full-bleed Impeller Canvas viewport tracking `MediaQuery.viewInsets.bottom`
/// - 34dp 1-row compact keybar (Esc, Tab, sticky Ctrl, arrows, ^C interrupt, Paste, KB)
class TerminalScreen extends StatefulWidget {
  const TerminalScreen({
    super.key,
    required this.hostConfig,
    required this.terminalId,
    this.terminalLabel,
    this.inputAdapter,
  });

  final HostConfig hostConfig;
  final String terminalId;
  final String? terminalLabel;
  final TerminalInputAdapter? inputAdapter;

  @override
  State<TerminalScreen> createState() => _TerminalScreenState();
}

class _TerminalScreenState extends State<TerminalScreen>
    with WidgetsBindingObserver {
  final TerminalViewModel _viewModel = TerminalViewModel();
  final FocusNode _focusNode = FocusNode();
  late final TerminalInputAdapter _input;
  late final String _sessionId;

  StreamSubscription<TerminalEvent>? _sub;
  double _fontSize = 11.5;
  int _cols = 80;
  int _rows = 24;
  bool _started = false;
  bool _wasBackgrounded = false;
  Timer? _resizeDebounce;

  void _fireAndForget(Future<void> future, {bool surfaceError = true}) {
    unawaited(
      future.catchError((Object err) {
        if (surfaceError && mounted) {
          _viewModel.applyEvent(
            TerminalEvent(kind: 'error', detail: err.toString()),
          );
        }
      }),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sessionId =
        's-${DateTime.now().microsecondsSinceEpoch}-${widget.terminalId}';
    _input = widget.inputAdapter ?? FlutterTextInputAdapter();
    _input.attach(
      onBytes: (bytes) {
        // Belt-and-suspenders safety invariant: never forward keystrokes unless connected.
        if (_started && _viewModel.connectionState == 'connected') {
          _fireAndForget(RawttyBridge.sendInput(_sessionId, bytes));
        }
      },
      onStateChanged: () {
        if (mounted) setState(() {});
      },
      isBracketedPaste: () => _viewModel.bracketedPaste,
      isAppCursorKeys: () => _viewModel.appCursorKeys,
    );
  }

  void _ensureConnected(int cols, int rows) {
    _cols = cols;
    _rows = rows;
    if (!_started) {
      _started = true;
      _sub?.cancel();
      final stream = RawttyBridge.connectTerminal(
        sessionId: _sessionId,
        config: widget.hostConfig,
        terminalId: widget.terminalId,
        cols: cols,
        rows: rows,
      );
      _sub = stream.listen(
        (event) {
          _viewModel.applyEvent(event);
          if (event.kind == 'connection_status' && event.state == 'connected') {
            _fireAndForget(
              RawttyBridge.sendResize(_sessionId, _cols, _rows),
              surfaceError: false,
            );
          } else if (event.kind == 'closed') {
            _started = false;
          }
        },
        onError: (Object err) {
          _started = false;
          _sub?.cancel();
          _sub = null;
          _viewModel.applyEvent(
            TerminalEvent(kind: 'error', detail: err.toString()),
          );
        },
        onDone: () {
          _started = false;
          _sub = null;
        },
      );
      return;
    }

    _resizeDebounce?.cancel();
    _resizeDebounce = Timer(const Duration(milliseconds: 60), () {
      if (_started) {
        _fireAndForget(
          RawttyBridge.sendResize(_sessionId, _cols, _rows),
          surfaceError: false,
        );
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _wasBackgrounded = true;
    } else if (state == AppLifecycleState.resumed) {
      if (_wasBackgrounded) {
        _wasBackgrounded = false;
        // Reattach cleanly on every foreground resume after backgrounding.
        if (_started) {
          _fireAndForget(RawttyBridge.reconnectTerminal(_sessionId));
        } else {
          _ensureConnected(_cols, _rows);
        }
      }
    }
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && text.isNotEmpty) {
      _input.sendPasteText(text);
    }
  }

  void _adjustFontSize(double delta) {
    setState(() {
      _fontSize = (_fontSize + delta).clamp(8.0, 20.0);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _resizeDebounce?.cancel();
    _sub?.cancel();
    _input.detach();
    _focusNode.dispose();
    if (_started) {
      _fireAndForget(
        RawttyBridge.disconnectTerminal(_sessionId),
        surfaceError: false,
      );
    }
    _viewModel.dispose();
    super.dispose();
  }

  Color _statusPillColor(String state) {
    return switch (state) {
      'blocked' => const Color(0xFFD97706),
      'working' => const Color(0xFF2563EB),
      'done' => const Color(0xFF16A34A),
      'error' => const Color(0xFFDC2626),
      _ => const Color(0xFF475569),
    };
  }

  Color _connDotColor(String connState) {
    return switch (connState) {
      'connected' => const Color(0xFF22C55E),
      'reconnecting' || 'connecting' => const Color(0xFFF59E0B),
      _ => const Color(0xFFEF4444),
    };
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0C0E12),
      resizeToAvoidBottomInset: true,
      body: SafeArea(
        bottom: false,
        child: Focus(
          focusNode: _focusNode,
          autofocus: true,
          onKeyEvent: (_, event) => _input.handleHardwareKey(event)
              ? KeyEventResult.handled
              : KeyEventResult.ignored,
          child: Column(
            children: [
              // 1-line compact 24dp status strip
              ListenableBuilder(
                listenable: _viewModel,
                builder: (context, _) {
                  final pStatus = _viewModel.programStatus;
                  final displayName = widget.terminalLabel?.isNotEmpty == true
                      ? '${widget.terminalId} (${widget.terminalLabel})'
                      : widget.terminalId;
                  return Container(
                    height: 24,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    color: const Color(0xFF151922),
                    child: Row(
                      children: [
                        GestureDetector(
                          onTap: () => Navigator.of(context).maybePop(),
                          child: const Padding(
                            padding: EdgeInsets.only(right: 6),
                            child: Icon(
                              Icons.arrow_back,
                              size: 14,
                              color: Color(0xFF9AA7B8),
                            ),
                          ),
                        ),
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: _connDotColor(_viewModel.connectionState),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            _viewModel.title.isNotEmpty
                                ? '$displayName - ${_viewModel.title}'
                                : displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              color: Color(0xFFE6EAF0),
                            ),
                          ),
                        ),
                        if (pStatus != null) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: _statusPillColor(pStatus.state),
                              borderRadius: BorderRadius.circular(3),
                            ),
                            child: Text(
                              pStatus.state.toUpperCase(),
                              style: const TextStyle(
                                fontSize: 9,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (_viewModel.connectionState != 'connected') ...[
                          Text(
                            _viewModel.connectionState,
                            style: const TextStyle(
                              fontSize: 10,
                              color: Color(0xFFF59E0B),
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Text(
                          '${_cols}x$_rows',
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF7DD3FC),
                          ),
                        ),
                        const SizedBox(width: 4),
                        GestureDetector(
                          onTap: () => _adjustFontSize(-1.0),
                          child: const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 3),
                            child: Text(
                              'A-',
                              style: TextStyle(
                                fontSize: 10,
                                color: Color(0xFF9AA7B8),
                              ),
                            ),
                          ),
                        ),
                        GestureDetector(
                          onTap: () => _adjustFontSize(1.0),
                          child: const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 3),
                            child: Text(
                              'A+',
                              style: TextStyle(
                                fontSize: 10,
                                color: Color(0xFF9AA7B8),
                              ),
                            ),
                          ),
                        ),
                        GestureDetector(
                          onTap: () {
                            if (_started) {
                              _fireAndForget(
                                RawttyBridge.reconnectTerminal(_sessionId),
                              );
                            } else {
                              _ensureConnected(_cols, _rows);
                            }
                          },
                          child: const Padding(
                            padding: EdgeInsets.only(left: 4),
                            child: Icon(
                              Icons.refresh,
                              size: 13,
                              color: Color(0xFF9AA7B8),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),

              // Full-bleed terminal canvas
              Expanded(
                child: TerminalCanvasWidget(
                  viewModel: _viewModel,
                  fontSize: _fontSize,
                  onGridSizeChanged: (c, r) {
                    setState(() {
                      _cols = c;
                      _rows = r;
                    });
                    _ensureConnected(c, r);
                  },
                  onTap: () {
                    _focusNode.requestFocus();
                    _input.showKeyboard();
                  },
                  onScrollLines: (delta) {
                    if (_started) {
                      _fireAndForget(
                        RawttyBridge.scrollTerminal(_sessionId, delta),
                      );
                    }
                  },
                ),
              ),

              // 1-row compact 34dp keybar (full-bleed, clears home indicator only when keyboard is closed)
              Container(
                width: double.infinity,
                color: const Color(0xFF151922),
                padding: EdgeInsets.only(
                  bottom: MediaQuery.viewInsetsOf(context).bottom > 0
                      ? 0
                      : MediaQuery.paddingOf(context).bottom,
                ),
                child: Container(
                  height: 34,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 3,
                  ),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _KeyBtn(
                          label: 'Esc',
                          onTap: () =>
                              _input.sendSpecialKey(TerminalSpecialKey.escape),
                        ),
                        _KeyBtn(
                          label: 'Tab',
                          onTap: () =>
                              _input.sendSpecialKey(TerminalSpecialKey.tab),
                        ),
                        _KeyBtn(
                          label: 'Ctrl',
                          active: _input.ctrlActive,
                          onTap: _input.toggleStickyCtrl,
                        ),
                        _KeyBtn(
                          label: '←',
                          onTap: () =>
                              _input.sendSpecialKey(TerminalSpecialKey.left),
                        ),
                        _KeyBtn(
                          label: '↓',
                          onTap: () =>
                              _input.sendSpecialKey(TerminalSpecialKey.down),
                        ),
                        _KeyBtn(
                          label: '↑',
                          onTap: () =>
                              _input.sendSpecialKey(TerminalSpecialKey.up),
                        ),
                        _KeyBtn(
                          label: '→',
                          onTap: () =>
                              _input.sendSpecialKey(TerminalSpecialKey.right),
                        ),
                        _KeyBtn(
                          label: '^C',
                          danger: true,
                          onTap: () {
                            // Send channel-0 terminal.interrupt so heavy PTY bursts never delay stop.
                            if (_started &&
                                _viewModel.connectionState == 'connected') {
                              _fireAndForget(
                                RawttyBridge.sendInterrupt(_sessionId),
                              );
                            }
                          },
                        ),
                        _KeyBtn(label: 'Paste', onTap: _pasteFromClipboard),
                        _KeyBtn(
                          label: _input.isAttached ? 'KB▼' : 'KB▲',
                          onTap: () {
                            if (_input.isAttached) {
                              _input.hideKeyboard();
                            } else {
                              _input.showKeyboard();
                            }
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _KeyBtn extends StatelessWidget {
  const _KeyBtn({
    required this.label,
    required this.onTap,
    this.active = false,
    this.danger = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final bg = active
        ? const Color(0xFF2563EB)
        : danger
        ? const Color(0xFF7F1D1D)
        : const Color(0xFF232936);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(4),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(4),
          child: Container(
            constraints: const BoxConstraints(minWidth: 34),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            alignment: Alignment.center,
            child: Text(
              label,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
