import 'package:flutter/material.dart';

enum OutcomeVisualTone { green, blue, amber, red }

/// Distinct QR format categories so the scanner never confuses registration URLs
/// or staff sync batches with participant entry tickets.
enum QrPayloadKind {
  participantTicket,
  registrationUrl,
  staffSyncBatch,
  staffProvision,
  unknown,
}

enum ScanOutcome {
  validConfirmed('VALID_CONFIRMED'),
  validProvisional('VALID_PROVISIONAL'),
  invalidSignature('INVALID_SIGNATURE'),
  invalidFormat('INVALID_FORMAT'),
  wrongEvent('WRONG_EVENT'),
  duplicateLocal('DUPLICATE_LOCAL'),
  duplicateGlobal('DUPLICATE_GLOBAL'),
  syncConflict('SYNC_CONFLICT'),
  invalidSyncSignature('INVALID_SYNC_SIGNATURE'),
  untrustedDevice('UNTRUSTED_DEVICE'),
  replayedBatch('REPLAYED_BATCH');

  final String code;
  const ScanOutcome(this.code);

  static ScanOutcome fromCode(String raw) {
    for (final item in ScanOutcome.values) {
      if (item.code == raw) return item;
    }
    return ScanOutcome.invalidFormat;
  }

  OutcomeVisualTone get tone {
    switch (this) {
      case ScanOutcome.validConfirmed:
        return OutcomeVisualTone.green;
      case ScanOutcome.validProvisional:
        return OutcomeVisualTone.blue;
      case ScanOutcome.duplicateLocal:
      case ScanOutcome.duplicateGlobal:
      case ScanOutcome.syncConflict:
      case ScanOutcome.replayedBatch:
        return OutcomeVisualTone.amber;
      case ScanOutcome.invalidSignature:
      case ScanOutcome.invalidFormat:
      case ScanOutcome.wrongEvent:
      case ScanOutcome.invalidSyncSignature:
      case ScanOutcome.untrustedDevice:
        return OutcomeVisualTone.red;
    }
  }

  Color get backgroundColor {
    switch (tone) {
      case OutcomeVisualTone.green:
        return const Color(0xFF065F46);
      case OutcomeVisualTone.blue:
        return const Color(0xFF1E3A8A);
      case OutcomeVisualTone.amber:
        return const Color(0xFF78350F);
      case OutcomeVisualTone.red:
        return const Color(0xFF7F1D1D);
    }
  }

  Color get accentColor {
    switch (tone) {
      case OutcomeVisualTone.green:
        return const Color(0xFF10B981);
      case OutcomeVisualTone.blue:
        return const Color(0xFF3B82F6);
      case OutcomeVisualTone.amber:
        return const Color(0xFFF59E0B);
      case OutcomeVisualTone.red:
        return const Color(0xFFEF4444);
    }
  }

  IconData get icon {
    switch (tone) {
      case OutcomeVisualTone.green:
        return Icons.verified_rounded;
      case OutcomeVisualTone.blue:
        return Icons.offline_pin_rounded;
      case OutcomeVisualTone.amber:
        return Icons.warning_amber_rounded;
      case OutcomeVisualTone.red:
        return Icons.gpp_bad_rounded;
    }
  }

  String get title {
    switch (this) {
      case ScanOutcome.validConfirmed:
        return 'CONFIRMED ENTRY';
      case ScanOutcome.validProvisional:
        return 'ACCEPTED OFFLINE (PROVISIONAL)';
      case ScanOutcome.duplicateLocal:
        return 'DUPLICATE TICKET (LOCAL)';
      case ScanOutcome.duplicateGlobal:
        return 'DUPLICATE TICKET (CENTRAL)';
      case ScanOutcome.syncConflict:
        return 'OFFLINE SYNC CONFLICT';
      case ScanOutcome.replayedBatch:
        return 'BATCH ALREADY IMPORTED';
      case ScanOutcome.invalidSignature:
        return 'INVALID OR TAMPERED TICKET';
      case ScanOutcome.invalidFormat:
        return 'UNRECOGNIZED QR FORMAT';
      case ScanOutcome.wrongEvent:
        return 'WRONG EVENT TICKET';
      case ScanOutcome.invalidSyncSignature:
        return 'INVALID SYNC SIGNATURE';
      case ScanOutcome.untrustedDevice:
        return 'UNTRUSTED STAFF DEVICE';
    }
  }

  String get severity {
    switch (this) {
      case ScanOutcome.validConfirmed:
        return 'NONE';
      case ScanOutcome.validProvisional:
        return 'INFO';
      case ScanOutcome.invalidFormat:
      case ScanOutcome.replayedBatch:
        return 'LOW';
      case ScanOutcome.wrongEvent:
      case ScanOutcome.duplicateLocal:
      case ScanOutcome.duplicateGlobal:
        return 'MEDIUM';
      case ScanOutcome.syncConflict:
      case ScanOutcome.untrustedDevice:
        return 'HIGH';
      case ScanOutcome.invalidSignature:
      case ScanOutcome.invalidSyncSignature:
        return 'CRITICAL';
    }
  }
}

class ParsedTicket {
  final int version;
  final String eventId;
  final String ticketId;
  final String holderRef;
  final int issuedAt;
  final String signatureB64u;
  final String canonicalPayload;

  const ParsedTicket({
    required this.version,
    required this.eventId,
    required this.ticketId,
    required this.holderRef,
    required this.issuedAt,
    required this.signatureB64u,
    required this.canonicalPayload,
  });
}

class TicketCryptoCheck {
  final bool valid;
  final String outcomeCode;
  final String reason;
  final ParsedTicket? ticket;

  const TicketCryptoCheck({
    required this.valid,
    required this.outcomeCode,
    required this.reason,
    this.ticket,
  });
}

class DeviceProfile {
  final String deviceId;
  final String deviceName;
  final String privateKeySeedB64u;
  final String publicKeyB64u;
  final String eventId;
  final String eventName;
  final String organizerPublicKeyB64u;
  final String serverUrl;
  final String staffAccessToken;

  const DeviceProfile({
    required this.deviceId,
    required this.deviceName,
    required this.privateKeySeedB64u,
    required this.publicKeyB64u,
    required this.eventId,
    required this.eventName,
    required this.organizerPublicKeyB64u,
    required this.serverUrl,
    required this.staffAccessToken,
  });

  bool get hasOrganizerKey => organizerPublicKeyB64u.length >= 42;

  DeviceProfile copyWith({
    String? deviceId,
    String? deviceName,
    String? privateKeySeedB64u,
    String? publicKeyB64u,
    String? eventId,
    String? eventName,
    String? organizerPublicKeyB64u,
    String? serverUrl,
    String? staffAccessToken,
  }) {
    return DeviceProfile(
      deviceId: deviceId ?? this.deviceId,
      deviceName: deviceName ?? this.deviceName,
      privateKeySeedB64u: privateKeySeedB64u ?? this.privateKeySeedB64u,
      publicKeyB64u: publicKeyB64u ?? this.publicKeyB64u,
      eventId: eventId ?? this.eventId,
      eventName: eventName ?? this.eventName,
      organizerPublicKeyB64u:
          organizerPublicKeyB64u ?? this.organizerPublicKeyB64u,
      serverUrl: serverUrl ?? this.serverUrl,
      staffAccessToken: staffAccessToken ?? this.staffAccessToken,
    );
  }
}

class LocalScanRecord {
  final String recordId;
  final String eventId;
  final String ticketId;
  final String holderRef;
  final String originDeviceId;
  final int scannedAtMs;
  final ScanOutcome outcome;
  final String syncState;
  final String recordSigB64u;
  final String explanation;

  const LocalScanRecord({
    required this.recordId,
    required this.eventId,
    required this.ticketId,
    required this.holderRef,
    required this.originDeviceId,
    required this.scannedAtMs,
    required this.outcome,
    required this.syncState,
    required this.recordSigB64u,
    required this.explanation,
  });

  Map<String, dynamic> toSyncJson() => {
        'id': recordId,
        'tk': ticketId,
        'od': originDeviceId,
        'ts': scannedAtMs,
        // Must equal the status covered by the origin device's record signature,
        // which is always signed at scan time as VALID_PROVISIONAL.
        'st': 'VALID_PROVISIONAL',
        'sg': recordSigB64u,
        'hr': holderRef,
      };
}

class AnomalyEntry {
  final String anomalyId;
  final String eventId;
  final String anomalyType;
  final String severity;
  final String explanation;
  final String relatedId;
  final String sourceDeviceId;
  final int recordedAtMs;

  const AnomalyEntry({
    required this.anomalyId,
    required this.eventId,
    required this.anomalyType,
    required this.severity,
    required this.explanation,
    required this.relatedId,
    required this.sourceDeviceId,
    required this.recordedAtMs,
  });
}

class ScanDecision {
  final ScanOutcome outcome;
  final String ticketId;
  final String holderRef;
  final String explanation;
  final String recordId;
  final bool usedLan;
  final int timestampMs;

  const ScanDecision({
    required this.outcome,
    required this.ticketId,
    required this.holderRef,
    required this.explanation,
    required this.recordId,
    required this.usedLan,
    required this.timestampMs,
  });
}

class BatchImportSummary {
  final bool accepted;
  final ScanOutcome outcome;
  final String batchId;
  final String exportDeviceId;
  final int importedCount;
  final int deduplicatedCount;
  final int conflictCount;
  final String explanation;

  const BatchImportSummary({
    required this.accepted,
    required this.outcome,
    required this.batchId,
    required this.exportDeviceId,
    required this.importedCount,
    required this.deduplicatedCount,
    required this.conflictCount,
    required this.explanation,
  });
}

class AdminEventOverview {
  final String eventId;
  final String eventName;
  final String organizer;
  final String venue;
  final String description;
  final bool registrationOpen;
  final String registrationUrl;
  final int registeredParticipants;
  final int issuedTickets;
  final int confirmedAttendees;
  final int reconciledOfflineRecords;
  final int duplicateAttempts;
  final int syncConflicts;
  final int detectedAnomalies;
  final int registeredDevices;
  final bool fromLiveServer;

  const AdminEventOverview({
    required this.eventId,
    required this.eventName,
    required this.organizer,
    required this.venue,
    required this.description,
    required this.registrationOpen,
    required this.registrationUrl,
    required this.registeredParticipants,
    required this.issuedTickets,
    required this.confirmedAttendees,
    required this.reconciledOfflineRecords,
    required this.duplicateAttempts,
    required this.syncConflicts,
    required this.detectedAnomalies,
    required this.registeredDevices,
    required this.fromLiveServer,
  });
}
