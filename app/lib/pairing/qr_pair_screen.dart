import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/rust_bridge.dart';
import '../push/push_service.dart';
import '../storage/app_state_store.dart';
import 'qr_pairing_payload.dart';

/// Zero-typing 1B QR pairing flow:
/// 1. Scan `rawtty pair` QR (native AVFoundation / Play Services Code Scanner) or paste code.
/// 2. Generate permanent Ed25519 SSH key on-device + compute 6-digit SAS (`NNN-NNN`).
/// 3. Enroll over SSH port 22 while displaying SAS for host TTY `y/N` confirmation.
/// 4. Persist private key in Keychain/Keystore and host profile in `hosts.json`.
class QrPairScreen extends StatefulWidget {
  const QrPairScreen({
    super.key,
    required this.store,
    required this.pushService,
  });

  final AppStateStore store;
  final PushService pushService;

  @override
  State<QrPairScreen> createState() => _QrPairScreenState();
}

class _QrPairScreenState extends State<QrPairScreen> {
  final _pasteCtrl = TextEditingController();
  final _deviceNameCtrl = TextEditingController(
    text: Platform.isIOS ? 'iPhone' : 'Android',
  );

  bool _busy = false;
  String? _error;
  String? _sasCode;
  String? _statusText;
  QrPairingPayload? _activePayload;

  @override
  void dispose() {
    _pasteCtrl.dispose();
    _deviceNameCtrl.dispose();
    super.dispose();
  }

  Future<void> _scanWithCamera() async {
    setState(() {
      _error = null;
    });
    try {
      final raw = await widget.store.vault.scanQrCode();
      if (raw == null || raw.trim().isEmpty) return;
      await _beginPairing(raw);
    } catch (e) {
      if (mounted) {
        setState(() => _error = 'Scanner unavailable ($e). Paste pairing code below.');
      }
    }
  }

  Future<void> _beginPairing(String rawQr) async {
    QrPairingPayload payload;
    try {
      payload = QrPairingPayload.parse(rawQr);
    } catch (e) {
      setState(() => _error = 'Invalid QR code: $e');
      return;
    }
    if (payload.isExpired) {
      setState(() => _error = 'This pairing QR has expired. Run `rawtty pair` again.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _activePayload = payload;
      _statusText = 'Generating on-device Ed25519 SSH key...';
      _sasCode = null;
    });

    try {
      final devName = _deviceNameCtrl.text.trim().isEmpty
          ? (Platform.isIOS ? 'iPhone' : 'Android')
          : _deviceNameCtrl.text.trim();
      final keypair = await RawttyBridge.generateSshKeypair(
        'rawtty-$devName',
      );
      final sas = await RawttyBridge.computePairingSas(
        pairSecretB64: payload.pairSecretB64,
        nonce: payload.nonce,
        sshPubkey: keypair.publicKeyOpenssh,
      );

      if (!mounted) return;
      setState(() {
        _sasCode = sas;
        _statusText = 'Confirm code on ${payload.hostName} terminal (y/N)...';
      });

      final enrollBody = jsonEncode({
        'device_name': devName,
        'platform': Platform.isIOS ? 'ios' : 'android',
        'ssh_pubkey': keypair.publicKeyOpenssh,
        if (widget.pushService.publicKeyB64.isNotEmpty)
          'push_pubkey_b64': widget.pushService.publicKeyB64,
        if (widget.pushService.pushToken.isNotEmpty)
          'push_token': widget.pushService.pushToken,
        if (widget.pushService.deviceId.isNotEmpty)
          'push_device_id': widget.pushService.deviceId,
      });

      final replyRaw = await RawttyBridge.enrollViaQrSsh(
        routes: payload.routes,
        username: payload.username,
        bootstrapKeyPem: payload.bootstrapKeyPem,
        expectedHostKeySha256: payload.hostKeyPins.join(','),
        nonce: payload.nonce,
        enrollJson: enrollBody,
      );

      final reply = jsonDecode(replyRaw) as Map<String, dynamic>;
      if (reply['ok'] != true) {
        throw Exception(reply['error'] ?? 'Pairing rejected on host');
      }

      final deviceId = (reply['device_id'] as String?) ?? '';
      final hostId = (reply['host_id'] as String?) ??
          'host-${DateTime.now().millisecondsSinceEpoch}';
      final pushEnrolled = (reply['push_enrolled'] as bool?) ?? false;
      final sshKeyRef = 'ssh_$hostId';

      final saved = SavedHost(
        id: hostId,
        name: payload.hostName,
        routes: payload.routes,
        username: payload.username,
        hostKeyPins: payload.hostKeyPins,
        remoteCommand: 'connect',
        sshKeyRef: sshKeyRef,
        deviceId: deviceId,
        pushEnrolled: pushEnrolled,
      );

      await widget.store.upsertHost(
        saved,
        sshPrivateKeyPem: keypair.privateKeyPem,
      );

      if (mounted) {
        Navigator.of(context).pop(saved);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _sasCode = null;
          _statusText = null;
          _error = 'Pairing failed: $e';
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
                  onPressed: _busy ? null : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.arrow_back, color: Color(0xFFE6EAF0)),
                ),
                const SizedBox(width: 4),
                const Text(
                  'Pair Host via QR',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFE6EAF0),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF151922),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF263042)),
              ),
              child: const Text(
                'Run `rawtty pair` on your machine, then scan the QR code below. '
                'Your Ed25519 SSH key is generated on this device and stored in hardware Keychain/Keystore.',
                style: TextStyle(fontSize: 13, color: Color(0xFF9AA7B8), height: 1.4),
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _deviceNameCtrl,
              enabled: !_busy,
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(color: Color(0xFFE6EAF0), fontSize: 14),
              decoration: const InputDecoration(
                labelText: 'This Device Name',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 14),
            if (_sasCode != null) ...[
              Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: const Color(0xFF102A43),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: const Color(0xFF38BDF8), width: 1.5),
                ),
                child: Column(
                  children: [
                    const Text(
                      'VERIFY CODE ON HOST',
                      style: TextStyle(
                        fontSize: 11,
                        letterSpacing: 1.4,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF7DD3FC),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _sasCode!,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 34,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 4,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _statusText ?? '',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 12, color: Color(0xFFBAE6FD)),
                    ),
                    if (_activePayload != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        '${_activePayload!.username}@${_activePayload!.hostName} (${_activePayload!.routes.join(", ")})',
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                          color: Color(0xFF94A3B8),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),
            ],
            if (_error != null) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFF3B1219),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFEF4444)),
                ),
                child: Text(
                  _error!,
                  style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12),
                ),
              ),
              const SizedBox(height: 14),
            ],
            SizedBox(
              height: 48,
              child: FilledButton.icon(
                onPressed: _busy ? null : _scanWithCamera,
                icon: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.qr_code_scanner),
                label: Text(_busy ? 'Pairing...' : 'Scan Pairing QR'),
              ),
            ),
            const SizedBox(height: 20),
            const Text(
              'Or paste `rawtty://pair?d=...` payload:',
              style: TextStyle(fontSize: 12, color: Color(0xFF9AA7B8)),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _pasteCtrl,
              enabled: !_busy,
              autocorrect: false,
              enableSuggestions: false,
              smartDashesType: SmartDashesType.disabled,
              smartQuotesType: SmartQuotesType.disabled,
              maxLines: 3,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: Color(0xFFE6EAF0),
              ),
              decoration: const InputDecoration(
                hintText: 'rawtty://pair?d=...',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _busy ? null : () => _beginPairing(_pasteCtrl.text),
              icon: const Icon(Icons.link),
              label: const Text('Pair from Pasted Code'),
            ),
          ],
        ),
      ),
    );
  }
}
