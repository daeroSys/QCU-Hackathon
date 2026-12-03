import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../services/scan_engine.dart';
import '../widgets/status_widgets.dart';

class SetupSettingsScreen extends StatefulWidget {
  final ScanEngine engine;
  final VoidCallback onStateChanged;

  const SetupSettingsScreen({
    super.key,
    required this.engine,
    required this.onStateChanged,
  });

  @override
  State<SetupSettingsScreen> createState() => _SetupSettingsScreenState();
}

class _SetupSettingsScreenState extends State<SetupSettingsScreen> {
  late final TextEditingController _deviceNameCtrl;
  late final TextEditingController _serverUrlCtrl;
  late final TextEditingController _staffTokenCtrl;
  late final TextEditingController _eventIdCtrl;
  late final TextEditingController _eventNameCtrl;
  late final TextEditingController _orgPubKeyCtrl;

  bool _testingConnection = false;
  int _trustedDeviceCount = 1;

  @override
  void initState() {
    super.initState();
    final p = widget.engine.profile;
    _deviceNameCtrl = TextEditingController(text: p.deviceName);
    _serverUrlCtrl = TextEditingController(text: p.serverUrl);
    _staffTokenCtrl = TextEditingController(text: p.staffAccessToken);
    _eventIdCtrl = TextEditingController(text: p.eventId);
    _eventNameCtrl = TextEditingController(text: p.eventName);
    _orgPubKeyCtrl = TextEditingController(text: p.organizerPublicKeyB64u);
    _loadTrustedCount();
  }

  @override
  void dispose() {
    _deviceNameCtrl.dispose();
    _serverUrlCtrl.dispose();
    _staffTokenCtrl.dispose();
    _eventIdCtrl.dispose();
    _eventNameCtrl.dispose();
    _orgPubKeyCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadTrustedCount() async {
    final keys = await widget.engine.localDb.getTrustedDeviceKeys();
    if (!mounted) return;
    setState(() => _trustedDeviceCount = keys.length);
  }

  void _syncControllersFromProfile() {
    final p = widget.engine.profile;
    _deviceNameCtrl.text = p.deviceName;
    _serverUrlCtrl.text = p.serverUrl;
    _staffTokenCtrl.text = p.staffAccessToken;
    _eventIdCtrl.text = p.eventId;
    _eventNameCtrl.text = p.eventName;
    _orgPubKeyCtrl.text = p.organizerPublicKeyB64u;
  }

  Future<void> _saveManualChanges() async {
    final updated = widget.engine.profile.copyWith(
      deviceName: _deviceNameCtrl.text.trim(),
      serverUrl: _serverUrlCtrl.text.trim(),
      staffAccessToken: _staffTokenCtrl.text.trim(),
      eventId: _eventIdCtrl.text.trim(),
      eventName: _eventNameCtrl.text.trim(),
      organizerPublicKeyB64u: _orgPubKeyCtrl.text.trim(),
    );
    await widget.engine.updateProfile(updated);
    widget.onStateChanged();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Device & event settings saved locally.')),
    );
  }

  Future<void> _connectAndProvisionOverLan() async {
    await _saveManualChanges();
    setState(() => _testingConnection = true);
    final ok = await widget.engine.probeAndSyncWithLan();
    await _loadTrustedCount();
    _syncControllersFromProfile();
    widget.onStateChanged();
    if (!mounted) return;
    setState(() => _testingConnection = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'Connected! Provisioned organizer Ed25519 key & registered ${widget.engine.profile.deviceId}.'
              : 'Could not reach ${_serverUrlCtrl.text.trim()}. Verify organizer laptop LAN IP & firewall.',
        ),
      ),
    );
  }

  Future<void> _scanProvisionQr() async {
    final raw = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF0F172A),
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: 420,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Scan Organizer Provisioning QR',
                      style:
                          TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: MobileScanner(
                      onDetect: (capture) {
                        for (final b in capture.barcodes) {
                          if (b.rawValue != null && b.rawValue!.isNotEmpty) {
                            Navigator.pop(ctx, b.rawValue!);
                            break;
                          }
                        }
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (raw == null || raw.isEmpty) return;
    final ok = await widget.engine.applyProvisionQr(raw);
    if (ok) {
      _syncControllersFromProfile();
      // Also attempt LAN registration automatically if reachable
      await widget.engine.probeAndSyncWithLan();
      await _loadTrustedCount();
      _syncControllersFromProfile();
      widget.onStateChanged();
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'Event & Organizer Public Key provisioned!'
              : 'QR code was not an AIRGATE Provisioning QR.',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.engine.profile;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFF334155)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Quick Event Provisioning',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
                  ),
                  ConnectionStatusPill(lanOnline: widget.engine.lanOnline),
                ],
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _scanProvisionQr,
                  icon: const Icon(Icons.qr_code_scanner_rounded),
                  label: const Text('Scan Provisioning QR from Dashboard'),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _serverUrlCtrl,
                decoration: const InputDecoration(
                  labelText: 'Organizer LAN Server URL',
                  hintText: 'http://192.168.14.60:8000',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _staffTokenCtrl,
                decoration: const InputDecoration(
                  labelText: 'Staff / Admin Access Key',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton.tonalIcon(
                  onPressed:
                      _testingConnection ? null : _connectAndProvisionOverLan,
                  icon: _testingConnection
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.lan_rounded),
                  label: const Text('Test LAN & Register Staff Phone'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),

        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFF334155)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Staff Device & Cryptographic Config',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
              ),
              const SizedBox(height: 8),
              SelectableText(
                'Device ID: ${p.deviceId}\nDevice Ed25519 PubKey: ${p.publicKeyB64u}\nTrusted Roster Size: $_trustedDeviceCount device(s)',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  color: Colors.white70,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _deviceNameCtrl,
                decoration: const InputDecoration(
                  labelText: 'Staff Gate / Device Name',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _eventIdCtrl,
                decoration: const InputDecoration(
                  labelText: 'Active Event ID',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _eventNameCtrl,
                decoration: const InputDecoration(
                  labelText: 'Event Name',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _orgPubKeyCtrl,
                decoration: const InputDecoration(
                  labelText: 'Trusted Organizer Public Key (Ed25519 b64u)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _saveManualChanges,
                  icon: const Icon(Icons.save_outlined),
                  label: const Text('Save Local Configuration'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
