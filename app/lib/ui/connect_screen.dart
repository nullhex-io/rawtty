import 'package:material_ui/material_ui.dart';

import '../core/deep_link_router.dart';
import '../core/rust_bridge.dart';
import '../push/push_debug_drawer.dart';
import '../push/push_service.dart';
import 'terminal_screen.dart';

/// Minimal Milestone 0 connect + live `terminal.list` picker + Phase 3.5 DeepLinkRouter attach wire.
class ConnectScreen extends StatefulWidget {
  const ConnectScreen({
    super.key,
    required this.deepLinkRouter,
    required this.pushService,
    this.smokeCheckFn,
    this.listTerminalsFn,
  });

  final DeepLinkRouter deepLinkRouter;
  final PushService pushService;
  final Future<String> Function()? smokeCheckFn;
  final Future<List<RemoteTerminalInfo>> Function(HostConfig)? listTerminalsFn;

  @override
  State<ConnectScreen> createState() => _ConnectScreenState();
}

const String _kDefaultRoutes = String.fromEnvironment(
  'RAWTTY_DEFAULT_ROUTES',
  defaultValue: '',
);
const String _kDefaultUser = String.fromEnvironment(
  'RAWTTY_DEFAULT_USER',
  defaultValue: '',
);

class _ConnectScreenState extends State<ConnectScreen> {
  final _routesCtrl = TextEditingController(text: _kDefaultRoutes);
  final _userCtrl = TextEditingController(text: _kDefaultUser);
  final _keyCtrl = TextEditingController();
  final _hostKeyCtrl = TextEditingController();
  final _directTermCtrl = TextEditingController();

  String _vtSmokeResult = 'running...';
  bool _loadingList = false;
  String? _error;
  List<RemoteTerminalInfo> _terminals = const [];
  String? _pendingDeepLink;
  String? _activeTerminalId;

  @override
  void initState() {
    super.initState();
    widget.deepLinkRouter.addListener(_onDeepLinkUpdate);
    _runVtSmokeCheck();
    final initialTid = widget.deepLinkRouter.pendingTerminalId;
    if (initialTid != null && initialTid.isNotEmpty) {
      _pendingDeepLink = initialTid;
      _directTermCtrl.text = initialTid;
    }
  }

  @override
  void dispose() {
    widget.deepLinkRouter.removeListener(_onDeepLinkUpdate);
    _routesCtrl.dispose();
    _userCtrl.dispose();
    _keyCtrl.dispose();
    _hostKeyCtrl.dispose();
    _directTermCtrl.dispose();
    super.dispose();
  }

  Future<void> _runVtSmokeCheck() async {
    try {
      final fn = widget.smokeCheckFn ?? RawttyBridge.vtSmokeCheck;
      final res = await fn();
      if (mounted) {
        setState(() => _vtSmokeResult = res);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _vtSmokeResult = 'ERR: $e');
      }
    }
  }

  HostConfig _buildHostConfig() {
    final routes = _routesCtrl.text
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final pin = _hostKeyCtrl.text.trim();
    return HostConfig(
      routes: routes,
      username: _userCtrl.text.trim(),
      privateKeyPem: _keyCtrl.text.trim(),
      passphrase: null,
      expectedHostKeySha256: pin.isEmpty ? null : pin,
      remoteCommand: '~/.local/bin/herdr-core connect',
    );
  }

  bool get _hasCredentials =>
      _routesCtrl.text.trim().isNotEmpty &&
      _userCtrl.text.trim().isNotEmpty &&
      _keyCtrl.text.trim().isNotEmpty;

  /// Phase 3.5 integration: routes notification/URL deep-links straight into TerminalScreen.
  void _onDeepLinkUpdate() {
    final tid = widget.deepLinkRouter.pendingTerminalId;
    if (tid == null || tid.isEmpty) return;

    if (_hasCredentials) {
      final consumed = widget.deepLinkRouter.consumeTerminalId();
      if (consumed != null && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _openTerminal(consumed, null, replaceExisting: true);
          }
        });
      }
    } else {
      setState(() {
        _pendingDeepLink = tid;
        _directTermCtrl.text = tid;
      });
    }
  }

  Future<void> _fetchTerminals() async {
    if (!_hasCredentials) {
      setState(() => _error = 'Enter host routes, username, and ed25519 private key.');
      return;
    }
    setState(() {
      _loadingList = true;
      _error = null;
    });
    try {
      final fn = widget.listTerminalsFn ?? RawttyBridge.listRemoteTerminals;
      final list = await fn(_buildHostConfig());
      if (!mounted) return;
      setState(() {
        _terminals = list;
        _loadingList = false;
      });

      // If a deep-linked terminal was waiting for credentials, attach immediately.
      final pending = widget.deepLinkRouter.consumeTerminalId();
      if (pending != null && mounted) {
        setState(() => _pendingDeepLink = null);
        _openTerminal(pending, null);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loadingList = false;
        });
      }
    }
  }

  void _openTerminal(String terminalId, String? label, {bool replaceExisting = false}) {
    if (!_hasCredentials) {
      setState(() => _error = 'Paste your ed25519 private key first to attach to $terminalId.');
      return;
    }
    if (widget.deepLinkRouter.pendingTerminalId == terminalId) {
      widget.deepLinkRouter.consumeTerminalId();
    }
    if (_pendingDeepLink == terminalId) {
      setState(() => _pendingDeepLink = null);
    }
    if (replaceExisting && _activeTerminalId == terminalId) {
      // Already viewing this exact terminal; avoid tearing down a live SSH session.
      return;
    }
    final nav = Navigator.of(context);
    if (replaceExisting) {
      // Avoid stacking duplicate live SSH sessions when deep-linking from a push tap.
      nav.popUntil((route) => route.isFirst);
    }
    _activeTerminalId = terminalId;
    nav
        .push(
          MaterialPageRoute<void>(
            builder: (_) => TerminalScreen(
              hostConfig: _buildHostConfig(),
              terminalId: terminalId,
              terminalLabel: label,
            ),
          ),
        )
        .whenComplete(() {
          if (_activeTerminalId == terminalId) {
            _activeTerminalId = null;
          }
        });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0C0E12),
      appBar: AppBar(
        backgroundColor: const Color(0xFF151922),
        title: const Text(
          'rawtty - M0 Spike',
          style: TextStyle(fontFamily: 'monospace', fontSize: 15),
        ),
        actions: [
          Builder(
            builder: (ctx) => IconButton(
              tooltip: 'Spike B Push Debug',
              icon: const Icon(Icons.notifications_active_outlined),
              onPressed: () => Scaffold.of(ctx).openEndDrawer(),
            ),
          ),
        ],
      ),
      endDrawer: PushDebugDrawer(pushService: widget.pushService),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(12),
        children: [
          // Phase 1 libghostty-vt FFI smoke banner
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: _vtSmokeResult == 'rawtty ok'
                  ? const Color(0xFF122B1D)
                  : const Color(0xFF2B1C12),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: _vtSmokeResult == 'rawtty ok'
                    ? const Color(0xFF22C55E)
                    : const Color(0xFFF59E0B),
              ),
            ),
            child: Row(
              children: [
                const Text(
                  'libghostty-vt FFI: ',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: Color(0xFF9AA7B8),
                  ),
                ),
                Expanded(
                  child: Text(
                    _vtSmokeResult,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
          ),

          if (_pendingDeepLink != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: const Color(0xFF38BDF8)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Deep-link target: $_pendingDeepLink',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      if (!_hasCredentials) {
                        setState(
                          () => _error =
                              'Enter host routes, username, and ed25519 key first to attach to $_pendingDeepLink.',
                        );
                        return;
                      }
                      final tid = widget.deepLinkRouter.consumeTerminalId() ??
                          _pendingDeepLink!;
                      setState(() => _pendingDeepLink = null);
                      _openTerminal(tid, null, replaceExisting: true);
                    },
                    child: const Text('Attach'),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 12),
          TextField(
            controller: _routesCtrl,
            autocorrect: false,
            enableSuggestions: false,
            smartDashesType: SmartDashesType.disabled,
            smartQuotesType: SmartQuotesType.disabled,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            decoration: const InputDecoration(
              labelText: 'SSH Routes (LAN, Tailscale comma-separated)',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _userCtrl,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: const InputDecoration(
                    labelText: 'SSH Username',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _hostKeyCtrl,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: const InputDecoration(
                    labelText: 'Host Key SHA256 (optional)',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _keyCtrl,
            autocorrect: false,
            enableSuggestions: false,
            smartDashesType: SmartDashesType.disabled,
            smartQuotesType: SmartQuotesType.disabled,
            minLines: 2,
            maxLines: 4,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
            decoration: const InputDecoration(
              labelText: 'OpenSSH Private Key PEM (ed25519, in-memory spike)',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  onPressed: _loadingList ? null : _fetchTerminals,
                  icon: const Icon(Icons.list_alt, size: 16),
                  label: Text(
                    _loadingList ? 'Connecting...' : 'List Terminals',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 110,
                child: TextField(
                  controller: _directTermCtrl,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: const InputDecoration(
                    hintText: 't7',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              OutlinedButton(
                onPressed: () {
                  final tid = _directTermCtrl.text.trim();
                  if (tid.isNotEmpty) {
                    _openTerminal(tid, null);
                  }
                },
                child: const Text('Open'),
              ),
            ],
          ),

          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 11,
                color: Color(0xFFF87171),
              ),
            ),
          ],

          const SizedBox(height: 12),
          if (_terminals.isNotEmpty) ...[
            Text(
              'Live Terminals (${_terminals.length})',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: Color(0xFF9AA7B8),
              ),
            ),
            const SizedBox(height: 6),
            for (final t in _terminals)
              Card(
                color: const Color(0xFF151922),
                margin: const EdgeInsets.only(bottom: 6),
                child: ListTile(
                  dense: true,
                  title: Text(
                    '${t.address}${t.name != null ? " (${t.name})" : ""}  [${t.cols}x${t.rows}]',
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: Colors.white,
                    ),
                  ),
                  subtitle: Text(
                    t.title.isNotEmpty ? '${t.title} - ${t.cwd}' : t.cwd,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10,
                      color: Color(0xFF9AA7B8),
                    ),
                  ),
                  trailing: t.statusState != null
                      ? Chip(
                          label: Text(
                            t.statusState!.toUpperCase(),
                            style: const TextStyle(fontSize: 10),
                          ),
                          visualDensity: VisualDensity.compact,
                        )
                      : const Icon(Icons.chevron_right, size: 18),
                  onTap: () => _openTerminal(t.address, t.name),
                ),
              ),
          ],
        ],
        ),
      ),
    );
  }
}
