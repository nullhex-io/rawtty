import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/rust_bridge.dart';
import '../storage/app_state_store.dart';

/// Manual SSH host configuration with mandatory interactive TOFU host-key fingerprint
/// confirmation (never silently trusts an unpinned host key).
class ManualHostSheet extends StatefulWidget {
  const ManualHostSheet({
    super.key,
    required this.store,
    this.existing,
  });

  final AppStateStore store;
  final SavedHost? existing;

  @override
  State<ManualHostSheet> createState() => _ManualHostSheetState();
}

class _ManualHostSheetState extends State<ManualHostSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _routesCtrl;
  late final TextEditingController _userCtrl;
  late final TextEditingController _cmdCtrl;
  final _keyCtrl = TextEditingController();

  bool _probing = false;
  bool _saving = false;
  String? _error;
  String? _generatedPubkey;
  List<ProbedRouteKey> _probedKeys = const [];
  final Set<String> _approvedPins = {};

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _nameCtrl = TextEditingController(text: e?.name ?? 'workstation');
    _routesCtrl = TextEditingController(text: e?.routes.join(', ') ?? '');
    _userCtrl = TextEditingController(text: e?.username ?? '');
    _cmdCtrl = TextEditingController(
      text: e?.remoteCommand ?? '~/.local/bin/herdr-core connect',
    );
    if (e != null) {
      _approvedPins.addAll(e.hostKeyPins);
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _routesCtrl.dispose();
    _userCtrl.dispose();
    _cmdCtrl.dispose();
    _keyCtrl.dispose();
    super.dispose();
  }

  List<String> _parsedRoutes() => _routesCtrl.text
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();

  Future<void> _generateKey() async {
    try {
      final kp = await RawttyBridge.generateSshKeypair(
        'rawtty-${_nameCtrl.text.trim()}',
      );
      if (!mounted) return;
      setState(() {
        _keyCtrl.text = kp.privateKeyPem;
        _generatedPubkey = kp.publicKeyOpenssh;
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = 'Keygen failed: $e');
    }
  }

  Future<void> _probeFingerprints() async {
    final routes = _parsedRoutes();
    if (routes.isEmpty) {
      setState(() => _error = 'Enter at least one LAN or Tailscale route first.');
      return;
    }
    setState(() {
      _probing = true;
      _error = null;
      _probedKeys = const [];
    });
    try {
      final results = await RawttyBridge.probeSshHostKeys(routes);
      if (!mounted) return;
      setState(() {
        _probedKeys = results;
        _probing = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _probing = false;
          _error = 'Host key probe failed: $e';
        });
      }
    }
  }

  Future<void> _saveHost() async {
    final routes = _parsedRoutes();
    final user = _userCtrl.text.trim();
    final name = _nameCtrl.text.trim().isEmpty
        ? (routes.isNotEmpty ? routes.first : 'Host')
        : _nameCtrl.text.trim();
    final keyPem = _keyCtrl.text.trim();

    if (routes.isEmpty || user.isEmpty) {
      setState(() => _error = 'Routes and SSH username are required.');
      return;
    }
    if (_approvedPins.isEmpty) {
      setState(
        () => _error =
            'Tap "Verify Host Key" and confirm at least one SHA256 fingerprint before saving.',
      );
      return;
    }
    final mustProvideKey =
        widget.existing == null || widget.existing!.needsRepair;
    if (mustProvideKey && keyPem.isEmpty) {
      setState(
        () => _error =
            'Generate an Ed25519 key or paste an OpenSSH private key.',
      );
      return;
    }

    setState(() {
      _saving = true;
      _error = null;
    });

    try {
      final id =
          widget.existing?.id ??
          'host-${DateTime.now().millisecondsSinceEpoch}';
      final keyRef = widget.existing?.sshKeyRef.isNotEmpty == true
          ? widget.existing!.sshKeyRef
          : 'ssh_$id';
      final host = SavedHost(
        id: id,
        name: name,
        routes: routes,
        username: user,
        hostKeyPins: _approvedPins.toList(),
        remoteCommand: _cmdCtrl.text.trim().isEmpty
            ? '~/.local/bin/herdr-core connect'
            : _cmdCtrl.text.trim(),
        sshKeyRef: keyRef,
        deviceId: widget.existing?.deviceId ?? '',
        pushEnrolled: widget.existing?.pushEnrolled ?? false,
      );
      await widget.store.upsertHost(
        host,
        sshPrivateKeyPem: keyPem.isNotEmpty ? keyPem : null,
      );
      if (mounted) {
        Navigator.of(context).pop(host);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Save failed: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final vp = MediaQuery.viewPaddingOf(context);
    return Scaffold(
      backgroundColor: const Color(0xFF0C0E12),
      body: Padding(
        padding: EdgeInsets.fromLTRB(
          16 + vp.left,
          12 + vp.top,
          16 + vp.right,
          16 + vp.bottom,
        ),
        child: ListView(
          children: [
            Row(
              children: [
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.arrow_back, color: Color(0xFFE6EAF0)),
                ),
                Text(
                  widget.existing == null ? 'Add Host Manually' : 'Edit Host',
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFE6EAF0),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtrl,
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(color: Color(0xFFE6EAF0), fontSize: 14),
              decoration: const InputDecoration(
                labelText: 'Host Name',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _routesCtrl,
              autocorrect: false,
              enableSuggestions: false,
              smartDashesType: SmartDashesType.disabled,
              smartQuotesType: SmartQuotesType.disabled,
              style: const TextStyle(
                fontFamily: 'monospace',
                color: Color(0xFFE6EAF0),
                fontSize: 13,
              ),
              decoration: const InputDecoration(
                labelText: 'SSH Routes (LAN, Tailscale comma-separated)',
                hintText: '192.168.1.10:22, 100.64.0.10:22',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _userCtrl,
                    autocorrect: false,
                    enableSuggestions: false,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      color: Color(0xFFE6EAF0),
                      fontSize: 13,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'SSH Username',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _cmdCtrl,
                    autocorrect: false,
                    enableSuggestions: false,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      color: Color(0xFFE6EAF0),
                      fontSize: 12,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'Remote Command',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            // Step 1: Mandatory interactive TOFU host key fingerprint verification
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF151922),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: _approvedPins.isEmpty
                      ? const Color(0xFF334155)
                      : const Color(0xFF22C55E),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Pinned SSH Host Key (TOFU)',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFFE6EAF0),
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: _probing ? null : _probeFingerprints,
                        icon: _probing
                            ? const SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.verified_user_outlined, size: 16),
                        label: const Text('Verify Host Key'),
                      ),
                    ],
                  ),
                  if (_probedKeys.isNotEmpty)
                    ..._probedKeys.map((pk) {
                      if (pk.error != null) {
                        return Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            '${pk.route}: ${pk.error}',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFFFCA5A5),
                            ),
                          ),
                        );
                      }
                      final checked = _approvedPins.contains(pk.fingerprintSha256);
                      return CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: checked,
                        onChanged: (v) {
                          setState(() {
                            if (v == true) {
                              _approvedPins.add(pk.fingerprintSha256);
                            } else {
                              _approvedPins.remove(pk.fingerprintSha256);
                            }
                          });
                        },
                        title: Text(
                          '${pk.route} (${pk.keyType})',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFFE6EAF0),
                          ),
                        ),
                        subtitle: Text(
                          pk.fingerprintSha256,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: Color(0xFF7DD3FC),
                          ),
                        ),
                      );
                    }),
                  if (_approvedPins.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: _approvedPins.map((pin) {
                        final shortPin =
                            pin.length > 22 ? '${pin.substring(0, 22)}...' : pin;
                        return InputChip(
                          label: Text(
                            shortPin,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10,
                            ),
                          ),
                          onDeleted: () => setState(() => _approvedPins.remove(pin)),
                          visualDensity: VisualDensity.compact,
                        );
                      }).toList(),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'SSH Private Key (stored in Keychain/Keystore)',
                    style: TextStyle(fontSize: 12, color: Color(0xFF9AA7B8)),
                  ),
                ),
                TextButton.icon(
                  onPressed: _generateKey,
                  icon: const Icon(Icons.key, size: 16),
                  label: const Text('Generate Ed25519'),
                ),
              ],
            ),
            if (_generatedPubkey != null) ...[
              Container(
                padding: const EdgeInsets.all(10),
                margin: const EdgeInsets.only(bottom: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFF0E2A1E),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFF22C55E)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'Add this public key to host ~/.ssh/authorized_keys:',
                            style: TextStyle(
                              fontSize: 11,
                              color: Color(0xFF86EFAC),
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.copy, size: 16),
                          onPressed: () {
                            Clipboard.setData(
                              ClipboardData(text: _generatedPubkey!),
                            );
                          },
                        ),
                      ],
                    ),
                    SelectableText(
                      _generatedPubkey!,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10,
                        color: Color(0xFFE6EAF0),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            TextField(
              controller: _keyCtrl,
              autocorrect: false,
              enableSuggestions: false,
              smartDashesType: SmartDashesType.disabled,
              smartQuotesType: SmartQuotesType.disabled,
              minLines: 2,
              maxLines: 4,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 11,
                color: Color(0xFFE6EAF0),
              ),
              decoration: InputDecoration(
                hintText: (widget.existing == null || widget.existing!.needsRepair)
                    ? '-----BEGIN OPENSSH PRIVATE KEY-----'
                    : '(Leave blank to keep existing stored key)',
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12),
              ),
            ],
            const SizedBox(height: 16),
            SizedBox(
              height: 46,
              child: FilledButton.icon(
                onPressed: _saving ? null : _saveHost,
                icon: const Icon(Icons.save_outlined),
                label: Text(_saving ? 'Saving...' : 'Save Host'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
