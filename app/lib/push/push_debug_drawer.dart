import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/deep_link_router.dart';
import 'push_service.dart';

/// Minimal Spike B debug drawer for inspecting device X25519 pubkey, sealing push token
/// against `relay-spike`, and copying the `scripts/spike-b-send.sh` command.
class PushDebugDrawer extends StatefulWidget {
  const PushDebugDrawer({super.key, required this.pushService, this.routes = const []});

  final PushService pushService;

  /// Addresses of the saved hosts, for the throwaway watch button test.
  final List<String> routes;

  @override
  State<PushDebugDrawer> createState() => _PushDebugDrawerState();
}

class _PushDebugDrawerState extends State<PushDebugDrawer> {
  late final TextEditingController _relayCtrl;
  late final TextEditingController _tokenCtrl;

  @override
  void initState() {
    super.initState();
    _relayCtrl = TextEditingController(text: widget.pushService.relayUrl);
    _tokenCtrl = TextEditingController(text: widget.pushService.sealToken);
  }

  @override
  void dispose() {
    _relayCtrl.dispose();
    _tokenCtrl.dispose();
    super.dispose();
  }

  void _copy(String label, String value) {
    if (value.isEmpty) return;
    Clipboard.setData(ClipboardData(text: value));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Copied $label'),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Drawer(
      backgroundColor: const Color(0xFF11151C),
      child: SafeArea(
        child: ListenableBuilder(
          listenable: widget.pushService,
          builder: (context, _) {
            final ps = widget.pushService;
            return ListView(
              padding: const EdgeInsets.all(12),
              children: [
                const Text(
                  'Spike B - E2E Push Debug',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFFE6EAF0),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  ps.lastStatus,
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFF9AA7B8),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton(
                        onPressed: ps.requestPermissionAndToken,
                        child: const Text('Enable Push'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: ps.refreshIdentity,
                        child: const Text('Refresh'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                ElevatedButton(
                  onPressed: () async {
                    await kRawttyPushChannel.invokeMethod<void>(
                      'scheduleWatchTest',
                      {'routes': widget.routes},
                    );
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Lock the iPhone now. First test in 30 seconds.'),
                      ),
                    );
                  },
                  child: const Text('Test Watch Buttons'),
                ),
                const SizedBox(height: 10),
                _CopyRow(
                  label: 'Platform / Device ID',
                  value: ps.deviceId.isEmpty
                      ? '(none)'
                      : '${ps.platform} | ${ps.deviceId}',
                  onCopy: () => _copy('device_id', ps.deviceId),
                ),
                _CopyRow(
                  label: 'Device X25519 Pubkey (b64url)',
                  value: ps.publicKeyB64.isEmpty ? '(none)' : ps.publicKeyB64,
                  onCopy: () => _copy('device_pubkey', ps.publicKeyB64),
                ),
                _CopyRow(
                  label: 'Push Token',
                  value: ps.pushToken.isEmpty
                      ? '(waiting for APNs/FCM token)'
                      : '${ps.pushToken.substring(0, ps.pushToken.length.clamp(0, 28))}...',
                  onCopy: () => _copy('push_token', ps.pushToken),
                ),
                const Divider(height: 20, color: Color(0xFF262E3B)),
                TextField(
                  controller: _relayCtrl,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(fontSize: 12, color: Colors.white),
                  decoration: const InputDecoration(
                    labelText: 'Relay URL (https://rawtty-push-spike.<subd>.workers.dev)',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _tokenCtrl,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(fontSize: 12, color: Colors.white),
                  decoration: const InputDecoration(
                    labelText: 'Seal Bearer Token (Worker secret)',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                ElevatedButton(
                  onPressed: ps.busy
                      ? null
                      : () => ps.sealWithRelay(
                            url: _relayCtrl.text,
                            bearerToken: _tokenCtrl.text,
                          ),
                  child: Text(ps.busy ? 'Sealing...' : 'Seal Handle (/v1/seal)'),
                ),
                const SizedBox(height: 10),
                _CopyRow(
                  label: 'Sealed Handle',
                  value: ps.sealedHandle.isEmpty
                      ? '(not sealed yet)'
                      : '${ps.sealedHandle.substring(0, ps.sealedHandle.length.clamp(0, 32))}...',
                  onCopy: () => _copy('handle', ps.sealedHandle),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: ps.sealedHandle.isEmpty
                      ? null
                      : () => _copy(
                            'spike-b-send command',
                            ps.buildSpikeSendCommand(),
                          ),
                  icon: const Icon(Icons.terminal, size: 16),
                  label: const Text('Copy spike-b-send.sh Command'),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _CopyRow extends StatelessWidget {
  const _CopyRow({
    required this.label,
    required this.value,
    required this.onCopy,
  });

  final String label;
  final String value;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    fontSize: 10,
                    color: Color(0xFF7D8B9D),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  value,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color: Color(0xFFE6EAF0),
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: onCopy,
            icon: const Icon(Icons.copy, size: 15, color: Color(0xFF9AA7B8)),
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
          ),
        ],
      ),
    );
  }
}
