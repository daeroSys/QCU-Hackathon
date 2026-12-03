import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../models/airgate_models.dart';
import '../services/crypto_service.dart';
import '../services/scan_engine.dart';
import '../widgets/status_widgets.dart';

class SyncScreen extends StatefulWidget {
  final ScanEngine engine;
  final VoidCallback onStateChanged;

  const SyncScreen({
    super.key,
    required this.engine,
    required this.onStateChanged,
  });

  @override
  State<SyncScreen> createState() => _SyncScreenState();
}

class _SyncScreenState extends State<SyncScreen> {
  bool _syncingLan = false;
  int _pendingCount = 0;
  int _conflictCount = 0;
  String? _exportedBatchQr;
  String? _exportedBatchId;
  int _exportedRecordCount = 0;
  BatchImportSummary? _lastImportResult;

  @override
  void initState() {
    super.initState();
    _loadCounts();
  }

  Future<void> _loadCounts() async {
    final c = await widget.engine.localDb
        .getCounters(widget.engine.profile.eventId);
    if (!mounted) return;
    setState(() {
      _pendingCount = c.pendingSync;
      _conflictCount = c.conflictCount;
    });
  }

  Future<void> _syncWithLan() async {
    setState(() => _syncingLan = true);
    final ok = await widget.engine.probeAndSyncWithLan();
    await _loadCounts();
    widget.onStateChanged();
    if (!mounted) return;
    setState(() => _syncingLan = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'LAN synchronized with ${widget.engine.profile.serverUrl}.'
              : 'LAN server unreachable. Use Optical QR Batch Sync offline.',
        ),
      ),
    );
  }

  Future<void> _generateBatchQr() async {
    final batch = await widget.engine.exportOpticalSyncBatch();
    if (!mounted) return;
    if (batch == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No accepted attendance records available to export yet.'),
        ),
      );
      return;
    }
    setState(() {
      _exportedBatchQr = batch.qrPayload;
      _exportedBatchId = batch.batchId;
      _exportedRecordCount = batch.recordCount;
    });
  }

  Future<void> _scanPeerBatchQr() async {
    final raw = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF0F172A),
      builder: (ctx) => const _BatchQrScannerSheet(),
    );
    if (raw == null || raw.isEmpty) return;

    final kind = QrClassifier.classify(raw);
    if (kind == QrPayloadKind.participantTicket ||
        kind == QrPayloadKind.registrationUrl) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            kind == QrPayloadKind.participantTicket
                ? 'That is a Participant Ticket QR. Use the Scanner tab for attendee entry.'
                : 'That is a Participant Registration Link QR, not a Staff Sync Batch.',
          ),
        ),
      );
      return;
    }

    final summary = await widget.engine.importOpticalSyncBatch(raw);
    await _loadCounts();
    widget.onStateChanged();
    if (!mounted) return;
    setState(() => _lastImportResult = summary);
  }

  @override
  Widget build(BuildContext context) {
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
                    'Mode A — Private LAN Sync',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
                  ),
                  ConnectionStatusPill(lanOnline: widget.engine.lanOnline),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                'Pending offline scans: $_pendingCount • Detected sync conflicts: $_conflictCount',
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _syncingLan ? null : _syncWithLan,
                  icon: _syncingLan
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.sync_rounded),
                  label: const Text('Reconcile with Organizer LAN Now'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),

        // Mode C Air-gapped QR section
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
                'Mode C — Air-Gapped Optical QR Sync',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
              ),
              const SizedBox(height: 6),
              const Text(
                'Exchange Ed25519-authenticated scan batches directly phone-to-phone with Wi-Fi, mobile data, and Bluetooth disabled.',
                style: TextStyle(fontSize: 12.5, color: Colors.white70),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: _generateBatchQr,
                      icon: const Icon(Icons.qr_code_2_rounded),
                      label: const Text('Export Batch QR'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _scanPeerBatchQr,
                      icon: const Icon(Icons.qr_code_scanner_rounded),
                      label: const Text('Scan Batch QR'),
                    ),
                  ),
                ],
              ),
              if (_exportedBatchQr != null) ...[
                const SizedBox(height: 16),
                Center(
                  child: Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: QrImageView(
                      data: _exportedBatchQr!,
                      version: QrVersions.auto,
                      size: 230,
                      errorCorrectionLevel: QrErrorCorrectLevel.L,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Center(
                  child: Text(
                    'Batch $_exportedBatchId • $_exportedRecordCount signed record(s)',
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ],
              if (_lastImportResult != null) ...[
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: _lastImportResult!.outcome.backgroundColor,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: _lastImportResult!.outcome.accentColor,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Import Outcome: ${_lastImportResult!.outcome.code}',
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _lastImportResult!.explanation,
                        style: const TextStyle(
                          fontSize: 13,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Imported: ${_lastImportResult!.importedCount} • Deduplicated: ${_lastImportResult!.deduplicatedCount} • Conflicts: ${_lastImportResult!.conflictCount}',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white70,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _BatchQrScannerSheet extends StatefulWidget {
  const _BatchQrScannerSheet();

  @override
  State<_BatchQrScannerSheet> createState() => _BatchQrScannerSheetState();
}

class _BatchQrScannerSheetState extends State<_BatchQrScannerSheet> {
  bool _done = false;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: 430,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Scan Peer Staff Batch QR',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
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
                      if (_done) return;
                      for (final b in capture.barcodes) {
                        final v = b.rawValue;
                        if (v != null && v.isNotEmpty) {
                          _done = true;
                          Navigator.pop(context, v);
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
    );
  }
}
