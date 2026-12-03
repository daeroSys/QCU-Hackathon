import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../models/airgate_models.dart';
import '../services/crypto_service.dart';
import '../services/scan_engine.dart';
import '../widgets/status_widgets.dart';

class ScannerScreen extends StatefulWidget {
  final ScanEngine engine;
  final VoidCallback onStateChanged;
  final VoidCallback onOpenSetup;
  final VoidCallback onOpenSync;

  const ScannerScreen({
    super.key,
    required this.engine,
    required this.onStateChanged,
    required this.onOpenSetup,
    required this.onOpenSync,
  });

  @override
  State<ScannerScreen> createState() => _ScannerScreenState();
}

class _ScannerScreenState extends State<ScannerScreen> {
  final MobileScannerController _cameraController = MobileScannerController(
    detectionSpeed: DetectionSpeed.normal,
    formats: const [BarcodeFormat.qrCode],
  );

  bool _processing = false;
  ScanDecision? _activeDecision;
  int _acceptedCount = 0;
  int _pendingCount = 0;

  @override
  void initState() {
    super.initState();
    _refreshCounters();
  }

  @override
  void dispose() {
    _cameraController.dispose();
    super.dispose();
  }

  Future<void> _refreshCounters() async {
    final c = await widget.engine.localDb
        .getCounters(widget.engine.profile.eventId);
    if (!mounted) return;
    setState(() {
      _acceptedCount = c.acceptedTotal;
      _pendingCount = c.pendingSync;
    });
  }

  Future<void> _handleRawScan(String rawValue) async {
    if (_processing || _activeDecision != null || rawValue.trim().isEmpty) {
      return;
    }
    setState(() => _processing = true);
    try {
      await _cameraController.stop();
    } catch (_) {}

    final trimmed = rawValue.trim();
    final kind = QrClassifier.classify(trimmed);

    // 1. Staff Provisioning QR
    if (kind == QrPayloadKind.staffProvision) {
      final ok = await widget.engine.applyProvisionQr(trimmed);
      await _refreshCounters();
      widget.onStateChanged();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? 'Provisioned event "${widget.engine.profile.eventId}" & organizer key!'
                : 'Invalid provisioning QR.',
          ),
        ),
      );
      setState(() => _processing = false);
      try {
        await _cameraController.start();
      } catch (_) {}
      return;
    }

    // 2. Participant Registration Link QR (never treat as a participant ticket!)
    if (kind == QrPayloadKind.registrationUrl) {
      if (!mounted) return;
      setState(() => _processing = false);
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Registration Link QR Detected'),
          content: Text(
            'This QR contains the participant registration webpage URL:\n\n$trimmed\n\nIt is meant for participants to open in their browser, not an attendee entry ticket.',
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Resume Ticket Scanning'),
            ),
          ],
        ),
      );
      try {
        await _cameraController.start();
      } catch (_) {}
      return;
    }

    // 3. Staff Batch Synchronization QR (route to Sync, never treat as ticket!)
    if (kind == QrPayloadKind.staffSyncBatch) {
      if (!mounted) return;
      setState(() => _processing = false);
      final importNow = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Staff Sync Batch QR Detected'),
          content: const Text(
            'This QR contains an authenticated batch of peer staff attendance records, not a participant ticket. Import this sync batch now?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Import Batch'),
            ),
          ],
        ),
      );
      if (importNow == true) {
        final summary = await widget.engine.importOpticalSyncBatch(trimmed);
        await _refreshCounters();
        widget.onStateChanged();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(summary.explanation)),
          );
        }
      }
      try {
        await _cameraController.start();
      } catch (_) {}
      return;
    }

    // 4. Participant Ticket QR (or unknown invalid QR) -> cryptographic verification path
    final decision = await widget.engine.processTicketScan(trimmed);
    await _refreshCounters();
    widget.onStateChanged();

    if (!mounted) return;
    setState(() {
      _activeDecision = decision;
      _processing = false;
    });
  }

  Future<void> _resumeScanning() async {
    setState(() => _activeDecision = null);
    try {
      await _cameraController.start();
    } catch (_) {}
  }

  Future<void> _showManualTestDialog() async {
    final ctrl = TextEditingController();
    final submitted = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Manual / Test QR Payload'),
        content: TextField(
          controller: ctrl,
          maxLines: 3,
          decoration: const InputDecoration(
            hintText: 'AG1|TKT|1|EVT-QCU-2026|TKT-0001|...',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('Verify Payload'),
          ),
        ],
      ),
    );
    if (submitted != null && submitted.isNotEmpty) {
      await _handleRawScan(submitted);
    }
  }

  @override
  Widget build(BuildContext context) {
    final profile = widget.engine.profile;

    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Event & Status Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: const Color(0xFF1E293B),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFF334155)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        profile.eventName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 15,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${profile.eventId} • ${profile.deviceName}',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white70,
                        ),
                      ),
                    ],
                  ),
                ),
                ConnectionStatusPill(
                  lanOnline: widget.engine.lanOnline,
                  onTap: () async {
                    await widget.engine.probeAndSyncWithLan();
                    await _refreshCounters();
                    widget.onStateChanged();
                    if (mounted) setState(() {});
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),

          if (!profile.hasOrganizerKey)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF78350F),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFF59E0B)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.key_off_rounded, color: Colors.amber),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Provisioning required: scan Organizer Provisioning QR or connect in Setup.',
                      style: TextStyle(fontSize: 12.5),
                    ),
                  ),
                  TextButton(
                    onPressed: widget.onOpenSetup,
                    child: const Text('Setup'),
                  ),
                ],
              ),
            ),

          // Counters bar
          Row(
            children: [
              Expanded(
                child: _CounterTile(
                  label: 'Verified Entries',
                  value: '$_acceptedCount',
                  color: const Color(0xFF10B981),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _CounterTile(
                  label: 'Pending Sync',
                  value: '$_pendingCount',
                  color: const Color(0xFF3B82F6),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Main Camera or Active Scan Result
          Expanded(
            child: _activeDecision != null
                ? Center(
                    child: SingleChildScrollView(
                      child: ScanDecisionCard(
                        decision: _activeDecision!,
                        onContinueScanning: _resumeScanning,
                      ),
                    ),
                  )
                : ClipRRect(
                    borderRadius: BorderRadius.circular(18),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        MobileScanner(
                          controller: _cameraController,
                          onDetect: (capture) {
                            for (final barcode in capture.barcodes) {
                              final raw = barcode.rawValue;
                              if (raw != null && raw.isNotEmpty) {
                                _handleRawScan(raw);
                                break;
                              }
                            }
                          },
                          errorBuilder: (context, error, child) {
                            return Container(
                              color: const Color(0xFF0F172A),
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  const Icon(
                                    Icons.videocam_off_rounded,
                                    size: 48,
                                    color: Colors.white54,
                                  ),
                                  const SizedBox(height: 12),
                                  Text(
                                    'Camera unavailable (${error.errorCode.name}).',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  const Text(
                                    'Grant camera permission on Android or use Manual Payload Entry below.',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: Colors.white70,
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                        // Reticle overlay
                        IgnorePointer(
                          child: Center(
                            child: Container(
                              width: 235,
                              height: 235,
                              decoration: BoxDecoration(
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.85),
                                  width: 2.5,
                                ),
                                borderRadius: BorderRadius.circular(20),
                              ),
                            ),
                          ),
                        ),
                        // Torch & camera flip controls
                        Positioned(
                          top: 12,
                          right: 12,
                          child: Row(
                            children: [
                              IconButton.filledTonal(
                                tooltip: 'Toggle Torch',
                                onPressed: () => _cameraController.toggleTorch(),
                                icon: const Icon(Icons.flashlight_on_rounded),
                              ),
                              const SizedBox(width: 8),
                              IconButton.filledTonal(
                                tooltip: 'Switch Camera',
                                onPressed: () => _cameraController.switchCamera(),
                                icon: const Icon(Icons.cameraswitch_rounded),
                              ),
                            ],
                          ),
                        ),
                        if (_processing)
                          Container(
                            color: Colors.black54,
                            child: const Center(
                              child: CircularProgressIndicator(),
                            ),
                          ),
                      ],
                    ),
                  ),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: _showManualTestDialog,
            icon: const Icon(Icons.keyboard_alt_outlined, size: 18),
            label: const Text('Paste / Test Ticket Payload'),
          ),
        ],
      ),
    );
  }
}

class _CounterTile extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _CounterTile({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF334155)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 12, color: Colors.white70),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w900,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}
