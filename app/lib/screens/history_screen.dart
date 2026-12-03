import 'package:flutter/material.dart';

import '../models/airgate_models.dart';
import '../services/scan_engine.dart';

class HistoryScreen extends StatefulWidget {
  final ScanEngine engine;

  const HistoryScreen({super.key, required this.engine});

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  int _tabIndex = 0;
  List<LocalScanRecord> _scans = const [];
  List<AnomalyEntry> _anomalies = const [];

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final eventId = widget.engine.profile.eventId;
    final scans = await widget.engine.localDb.listRecentScans(eventId);
    final anomalies = await widget.engine.localDb.listRecentAnomalies(eventId);
    if (!mounted) return;
    setState(() {
      _scans = scans;
      _anomalies = anomalies;
    });
  }

  static String _fmtTime(int ms) {
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: SegmentedButton<int>(
                  segments: [
                    ButtonSegment(
                      value: 0,
                      label: Text('Scans (${_scans.length})'),
                      icon: const Icon(Icons.fact_check_outlined),
                    ),
                    ButtonSegment(
                      value: 1,
                      label: Text('Anomalies (${_anomalies.length})'),
                      icon: const Icon(Icons.shield_outlined),
                    ),
                  ],
                  selected: {_tabIndex},
                  onSelectionChanged: (sel) =>
                      setState(() => _tabIndex = sel.first),
                ),
              ),
              IconButton(
                tooltip: 'Refresh',
                onPressed: _reload,
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
        ),
        Expanded(
          child: _tabIndex == 0 ? _buildScansList() : _buildAnomaliesList(),
        ),
      ],
    );
  }

  Widget _buildScansList() {
    if (_scans.isEmpty) {
      return const Center(
        child: Text(
          'No attendance scans recorded on this device yet.',
          style: TextStyle(color: Colors.white60),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: _scans.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, idx) {
        final s = _scans[idx];
        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: s.outcome.accentColor.withValues(alpha: 0.6),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    s.holderRef.isNotEmpty
                        ? '${s.ticketId} (${s.holderRef})'
                        : s.ticketId,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w800,
                      fontSize: 14,
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: s.outcome.accentColor.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      s.outcome.code,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: s.outcome.accentColor,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                s.explanation,
                style: const TextStyle(fontSize: 12.5, color: Colors.white70),
              ),
              const SizedBox(height: 4),
              Text(
                'Device: ${s.originDeviceId} • Sync: ${s.syncState} • ${_fmtTime(s.scannedAtMs)}',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  color: Colors.white54,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildAnomaliesList() {
    if (_anomalies.isEmpty) {
      return const Center(
        child: Text(
          'Zero anomalies or security alerts recorded.',
          style: TextStyle(color: Colors.white60),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: _anomalies.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, idx) {
        final a = _anomalies[idx];
        final outcome = ScanOutcome.fromCode(a.anomalyType);
        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: outcome.accentColor.withValues(alpha: 0.7),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '${a.anomalyType} • ${a.severity}',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 13,
                      color: outcome.accentColor,
                    ),
                  ),
                  Text(
                    _fmtTime(a.recordedAtMs),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      color: Colors.white54,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                a.explanation,
                style: const TextStyle(fontSize: 12.5, color: Colors.white),
              ),
              const SizedBox(height: 4),
              Text(
                'Ref: ${a.relatedId} • Source: ${a.sourceDeviceId}',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  color: Colors.white54,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
