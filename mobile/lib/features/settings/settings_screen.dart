import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/pinned_client.dart';
import '../../core/resolver.dart';
import '../../data/app_services.dart';
import '../../data/secure_store.dart';
import '../../services/foreground_service.dart';

class SettingsScreen extends StatefulWidget {
  final SecureStore? secureStore;

  const SettingsScreen({super.key, this.secureStore});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final SecureStore _secureStore;
  final TextEditingController _customHostController = TextEditingController();
  bool _foregroundServiceEnabled = false;
  PermissionStatus _notificationStatus = PermissionStatus.denied;
  String? _pairedPcName;
  String? _pairedPcHost;
  List<String> _alternateHosts = const [];
  int? _pairedPcPort;
  bool _isPaired = false;
  bool _isTestingRoute = false;

  @override
  void initState() {
    super.initState();
    _secureStore = widget.secureStore ?? AppServices.secureStore;
    _checkPermissions();
    _loadPairedPc();
  }

  @override
  void dispose() {
    _customHostController.dispose();
    super.dispose();
  }

  Future<void> _loadPairedPc() async {
    final paired = await _secureStore.isPaired();
    final name = await _secureStore.getPcName();
    final host = await _secureStore.getPcHost();
    final port = await _secureStore.getPcPort();
    final customHost = await _secureStore.getCustomHost();
    final altHosts = await _secureStore.getAlternateHosts();
    final fgsRunning = await ForegroundServiceController.isRunning();

    if (mounted) {
      _customHostController.text = customHost ?? '';
      setState(() {
        _isPaired = paired;
        _pairedPcName = name;
        _pairedPcHost = host;
        _pairedPcPort = port;
        _alternateHosts = altHosts;
        _foregroundServiceEnabled = fgsRunning;
      });
    }
  }

  Future<void> _saveCustomHostAndReconnect() async {
    setState(() => _isTestingRoute = true);
    try {
      final host = _customHostController.text.trim();
      await _secureStore.setCustomHost(host.isEmpty ? null : host);
      PinnedClient.clearCache();

      final targetId = await _secureStore.getPcDeviceId();
      final fp = await _secureStore.getPcFingerprint();
      if (targetId != null && fp != null && fp != 'dev') {
        final hit = await PcResolver.resolvePc(
          targetDeviceId: targetId,
          fingerprint: fp,
          secureStore: _secureStore,
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                hit != null
                    ? 'Connected via ${hit.host}:${hit.port}!'
                    : 'Saved. PC not currently reachable on saved routes.',
              ),
              backgroundColor: hit != null ? Colors.green : Colors.orange,
            ),
          );
        }
      }
      await _loadPairedPc();
    } finally {
      if (mounted) setState(() => _isTestingRoute = false);
    }
  }

  void _checkPermissions() async {
    final status = await Permission.notification.status;
    if (mounted) {
      setState(() {
        _notificationStatus = status;
      });
    }
  }

  Future<void> _confirmUnpair() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Unpair PC?'),
        content: Text(
          'Are you sure you want to disconnect from ${_pairedPcName ?? "your PC"}? You will need to scan the QR code again to reconnect.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Unpair'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      PinnedClient.clearCache();
      await _secureStore.clearPairedPc();
      await ForegroundServiceController.stopService();
      await _loadPairedPc();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Unpaired successfully')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final pcSubtitle = _isPaired
        ? '${_pairedPcName ?? "PC"} (${_pairedPcHost ?? "unknown"}:${_pairedPcPort ?? 47821})'
        : 'No PC currently paired';

    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
      ),
      body: ListView(
        children: [
          ListTile(
            title: const Text('Paired PC'),
            subtitle: Text(pcSubtitle),
            leading: Icon(
              Icons.computer,
              color: _isPaired ? Colors.green : Colors.grey,
            ),
          ),
          if (_isPaired) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: _customHostController,
                    decoration: const InputDecoration(
                      labelText: 'Custom Host / VPN / MagicDNS (Optional)',
                      hintText: 'e.g. my-pc.tailnet.ts.net or 100.64.x.x',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (_alternateHosts.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        'Known routes: ${_alternateHosts.join(', ')}',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  FilledButton.tonalIcon(
                    onPressed: _isTestingRoute ? null : _saveCustomHostAndReconnect,
                    icon: _isTestingRoute
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.network_check),
                    label: const Text('Save & Test Connection'),
                  ),
                ],
              ),
            ),
            ListTile(
              title: const Text('Unpair PC', style: TextStyle(color: Colors.red)),
              leading: const Icon(Icons.link_off, color: Colors.red),
              onTap: _confirmUnpair,
            ),
          ],
          const Divider(),
          SwitchListTile(
            title: const Text('Run Background Service'),
            subtitle: const Text(
              'Required to receive clipboard & files from PC when the app is in the background',
            ),
            value: _foregroundServiceEnabled,
            onChanged: (val) async {
              setState(() => _foregroundServiceEnabled = val);
              if (val) {
                await ForegroundServiceController.startService(
                  pcName: _pairedPcName ?? 'ClipSync PC',
                );
              } else {
                await ForegroundServiceController.stopService();
              }
            },
          ),
          ListTile(
            title: const Text('Notifications Permission'),
            subtitle: Text(_notificationStatus.isGranted ? 'Granted' : 'Not Granted'),
            leading: const Icon(Icons.notifications),
            trailing: _notificationStatus.isGranted
                ? const Icon(Icons.check, color: Colors.green)
                : TextButton(
                    onPressed: () async {
                      final s = await Permission.notification.request();
                      if (mounted) {
                        setState(() => _notificationStatus = s);
                      }
                    },
                    child: const Text('Enable'),
                  ),
          ),
          const Divider(),
          const ListTile(
            title: Text('About ClipSync'),
            subtitle: Text('Version 0.1.0 • Private Local Wi-Fi Sync'),
            leading: Icon(Icons.info_outline),
          ),
        ],
      ),
    );
  }
}
