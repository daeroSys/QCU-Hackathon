import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../models/airgate_models.dart';
import '../services/scan_engine.dart';
import '../widgets/status_widgets.dart';

class AdminEventScreen extends StatefulWidget {
  final ScanEngine engine;
  final VoidCallback onStateChanged;

  const AdminEventScreen({
    super.key,
    required this.engine,
    required this.onStateChanged,
  });

  @override
  State<AdminEventScreen> createState() => _AdminEventScreenState();
}

class _AdminEventScreenState extends State<AdminEventScreen> {
  AdminEventOverview? _overview;
  bool _loading = true;
  bool _showRegistrationQr = true;
  String? _staffProvisionQrPayload;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    final data = await widget.engine.loadAdminOverview();
    widget.onStateChanged();
    if (!mounted) return;
    setState(() {
      _overview = data;
      _loading = false;
    });
  }

  Future<void> _toggleRegistration(bool nextOpen) async {
    final result = await widget.engine.toggleEventRegistration(nextOpen);
    if (!mounted) return;
    if (result == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Organizer LAN server unreachable or unauthorized. Check Setup.',
          ),
        ),
      );
      return;
    }
    await _refresh();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          result
              ? 'Participant registration OPENED for CCS Summit.'
              : 'Participant registration CLOSED for CCS Summit.',
        ),
      ),
    );
  }

  Future<void> _copyText(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$label copied to clipboard.')),
    );
  }

  Future<void> _loadStaffProvisionQr() async {
    final payload = await widget.engine.fetchStaffProvisionQrPayload();
    if (!mounted) return;
    if (payload == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Connect to Organizer LAN server first to generate Staff Provisioning QR.',
          ),
        ),
      );
      return;
    }
    setState(() => _staffProvisionQrPayload = payload);
  }

  @override
  Widget build(BuildContext context) {
    final ov = _overview;
    if (_loading && ov == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (ov == null) {
      return const SizedBox.shrink();
    }

    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // Event Hero Card
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF1E293B),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFF334155)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            ov.eventName,
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${ov.organizer} • ${ov.venue}',
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: Colors.white70,
                            ),
                          ),
                        ],
                      ),
                    ),
                    ConnectionStatusPill(
                      lanOnline: widget.engine.lanOnline,
                      onTap: _refresh,
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  ov.description,
                  style: const TextStyle(fontSize: 13, color: Colors.white70),
                ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black26,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        'Event ID: ${ov.eventId}',
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          ov.registrationOpen
                              ? 'Registration OPEN'
                              : 'Registration CLOSED',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                            color: ov.registrationOpen
                                ? const Color(0xFF10B981)
                                : const Color(0xFFEF4444),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Switch(
                          value: ov.registrationOpen,
                          onChanged: _toggleRegistration,
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Live Statistics Grid
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 10,
            crossAxisSpacing: 10,
            childAspectRatio: 2.25,
            children: [
              _StatCard(
                label: 'Registered Online',
                value: ov.fromLiveServer ? '${ov.registeredParticipants}' : '—',
                color: const Color(0xFF60A5FA),
              ),
              _StatCard(
                label: 'Total Issued Tickets',
                value: ov.fromLiveServer ? '${ov.issuedTickets}' : '—',
                color: Colors.white,
              ),
              _StatCard(
                label: ov.fromLiveServer
                    ? 'Confirmed Entries'
                    : 'Local Verified',
                value: '${ov.confirmedAttendees}',
                color: const Color(0xFF10B981),
              ),
              _StatCard(
                label: 'Duplicates / Conflicts',
                value: '${ov.duplicateAttempts + ov.syncConflicts}',
                color: const Color(0xFFF59E0B),
              ),
              _StatCard(
                label: 'Anomalies Flagged',
                value: '${ov.detectedAnomalies}',
                color: const Color(0xFFEF4444),
              ),
              _StatCard(
                label: 'Trusted Staff Phones',
                value: '${ov.registeredDevices}',
                color: const Color(0xFFA78BFA),
              ),
            ],
          ),
          const SizedBox(height: 14),

          // Participant Registration Link & QR Generator
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF1E293B),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFF334155)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Participant Registration Link & QR',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Refresh Stats',
                      onPressed: _refresh,
                      icon: const Icon(Icons.refresh_rounded, size: 20),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                const Text(
                  'Participants scan this Registration QR with their phone camera to open the CCS Summit registration page and receive their signed QR ticket.',
                  style: TextStyle(fontSize: 12.5, color: Colors.white70),
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0F172A),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0xFF334155)),
                  ),
                  child: SelectableText(
                    ov.registrationUrl,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12.5,
                      color: Color(0xFF93C5FD),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () => _copyText(
                          ov.registrationUrl,
                          'Registration URL',
                        ),
                        icon: const Icon(Icons.copy_rounded, size: 18),
                        label: const Text('Copy Link'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: () => _copyText(
                          'Register for ${ov.eventName} (${ov.organizer}): ${ov.registrationUrl}',
                          'Registration invite message',
                        ),
                        icon: const Icon(Icons.share_rounded, size: 18),
                        label: const Text('Copy Invite'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Center(
                  child: TextButton.icon(
                    onPressed: () => setState(
                      () => _showRegistrationQr = !_showRegistrationQr,
                    ),
                    icon: Icon(
                      _showRegistrationQr
                          ? Icons.visibility_off_outlined
                          : Icons.qr_code_2_rounded,
                    ),
                    label: Text(
                      _showRegistrationQr
                          ? 'Hide Registration QR'
                          : 'Generate Registration QR',
                    ),
                  ),
                ),
                if (_showRegistrationQr) ...[
                  Center(
                    child: Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: QrImageView(
                        data: ov.registrationUrl,
                        version: QrVersions.auto,
                        size: 210,
                        errorCorrectionLevel: QrErrorCorrectLevel.M,
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Center(
                    child: Text(
                      'QR Format: REGISTRATION URL (Participant Browser Link)',
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        color: Colors.white60,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Authorized Staff Onboarding Card
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF1E293B),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFF334155)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Authorized Staff Phone Onboarding',
                  style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Display a Staff Provisioning QR so additional gate phones receive the CCS Summit Ed25519 public key, LAN endpoint, and trusted device roster.',
                  style: TextStyle(fontSize: 12.5, color: Colors.white70),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _loadStaffProvisionQr,
                    icon: const Icon(Icons.admin_panel_settings_outlined),
                    label: const Text('Generate Staff Provisioning QR'),
                  ),
                ),
                if (_staffProvisionQrPayload != null) ...[
                  const SizedBox(height: 12),
                  Center(
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: QrImageView(
                        data: _staffProvisionQrPayload!,
                        version: QrVersions.auto,
                        size: 210,
                        errorCorrectionLevel: QrErrorCorrectLevel.L,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _StatCard({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF334155)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11.5, color: Colors.white60),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: 21,
              fontWeight: FontWeight.w900,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}
