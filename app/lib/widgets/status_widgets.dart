import 'package:flutter/material.dart';

import '../models/airgate_models.dart';

class ConnectionStatusPill extends StatelessWidget {
  final bool lanOnline;
  final VoidCallback? onTap;

  const ConnectionStatusPill({
    super.key,
    required this.lanOnline,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color =
        lanOnline ? const Color(0xFF10B981) : const Color(0xFF60A5FA);
    final label = lanOnline ? 'LAN ONLINE' : 'OFFLINE MODE';
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: color, width: 1.2),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              lanOnline ? Icons.wifi_rounded : Icons.wifi_off_rounded,
              size: 14,
              color: color,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: color,
                fontWeight: FontWeight.w700,
                fontSize: 11,
                letterSpacing: 0.4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class ScanDecisionCard extends StatelessWidget {
  final ScanDecision decision;
  final VoidCallback onContinueScanning;

  const ScanDecisionCard({
    super.key,
    required this.decision,
    required this.onContinueScanning,
  });

  @override
  Widget build(BuildContext context) {
    final outcome = decision.outcome;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: outcome.backgroundColor,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: outcome.accentColor, width: 2.5),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(outcome.icon, size: 58, color: Colors.white),
          const SizedBox(height: 10),
          Text(
            outcome.title,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 21,
              fontWeight: FontWeight.w900,
              color: Colors.white,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: Colors.black26,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              outcome.code,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: Colors.white70,
              ),
            ),
          ),
          const SizedBox(height: 14),
          if (decision.ticketId != 'UNKNOWN') ...[
            Text(
              decision.holderRef.isNotEmpty
                  ? '${decision.ticketId} • ${decision.holderRef}'
                  : decision.ticketId,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 17,
                fontWeight: FontWeight.w800,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 8),
          ],
          Text(
            decision.explanation,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 14,
              color: Colors.white,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: Colors.black87,
                textStyle: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                ),
              ),
              onPressed: onContinueScanning,
              icon: const Icon(Icons.qr_code_scanner_rounded),
              label: const Text('Return to Scanning'),
            ),
          ),
        ],
      ),
    );
  }
}
