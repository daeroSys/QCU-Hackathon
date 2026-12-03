import 'dart:convert';
import 'dart:math';

import '../core/app_config.dart';
import '../models/airgate_models.dart';
import 'crypto_service.dart';
import 'lan_sync_service.dart';
import 'local_db_service.dart';

class ScanEngine {
  final CryptoService crypto;
  final LocalDbService localDb;
  final LanSyncService lanSync;

  DeviceProfile? _profile;
  bool lanOnline = false;
  int _lastScanTimestampMs = 0;

  ScanEngine({
    required this.crypto,
    required this.localDb,
    required this.lanSync,
  });

  DeviceProfile get profile {
    if (_profile == null) {
      throw StateError('ScanEngine.initialize() must be awaited before use.');
    }
    return _profile!;
  }

  Future<DeviceProfile> initialize() async {
    _profile = await localDb.loadOrCreateProfile();
    return _profile!;
  }

  Future<void> updateProfile(DeviceProfile updated) async {
    _profile = updated;
    await localDb.saveProfile(updated);
  }

  static String _generateId(String prefix) {
    final rng = Random.secure();
    const chars = '0123456789ABCDEF';
    final hex = List.generate(10, (_) => chars[rng.nextInt(16)]).join();
    return '$prefix-$hex';
  }

  /// Probe LAN health and optionally register/provision with organizer server.
  Future<bool> probeAndSyncWithLan() async {
    final current = profile;
    final health = await lanSync.checkHealth(current.serverUrl);
    if (health == null) {
      lanOnline = false;
      return false;
    }
    lanOnline = true;

    final reg = await lanSync.registerAndProvision(
      serverUrl: current.serverUrl,
      staffAccessToken: current.staffAccessToken,
      deviceId: current.deviceId,
      deviceName: current.deviceName,
      publicKeyB64u: current.publicKeyB64u,
    );

    if (reg == null) {
      // Server was reachable on /health, but staff token or registration failed
      return false;
    }

    final updated = current.copyWith(
      eventId: (reg['event_id'] as String?) ?? current.eventId,
      eventName: (reg['event_name'] as String?) ?? current.eventName,
      organizerPublicKeyB64u:
          (reg['organizer_public_key_b64u'] as String?) ??
              current.organizerPublicKeyB64u,
    );
    await updateProfile(updated);
    await localDb.applyServerAttendanceSnapshot(
      eventId: updated.eventId,
      confirmedItems: (reg['confirmed_attendance'] as List?) ?? const [],
      trustedDevices: (reg['trusted_devices'] as List?) ?? const [],
    );
    await pushPendingOfflineScans();
    return true;
  }

  /// Provision from an offline/optical Provisioning QR (`{"p":"AG1","t":"PRV",...}`).
  Future<bool> applyProvisionQr(String rawJson) async {
    try {
      final map = jsonDecode(rawJson) as Map<String, dynamic>;
      if (map['p'] != AppConfig.protocolPrefix ||
          map['t'] != 'PRV' ||
          map['v'] != AppConfig.schemaVersion) {
        return false;
      }
      final current = profile;
      final updated = current.copyWith(
        eventId: '${map['e']}',
        eventName: '${map['n'] ?? current.eventName}',
        organizerPublicKeyB64u: '${map['pk']}',
        serverUrl: '${map['u'] ?? current.serverUrl}',
        staffAccessToken: (map['k'] as String?)?.isNotEmpty == true
            ? '${map['k']}'
            : current.staffAccessToken,
      );
      await updateProfile(updated);

      final td = map['td'];
      if (td is Map) {
        for (final entry in td.entries) {
          await localDb.upsertTrustedDevice(
            deviceId: '${entry.key}',
            deviceName: '${entry.key}',
            publicKeyB64u: '${entry.value}',
          );
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Core Mode A + Mode B ticket verification, duplicate check, and persistence.
  Future<ScanDecision> processTicketScan(
    String qrPayload, {
    bool allowLanAttempt = true,
  }) async {
    final current = profile;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final recordId = _generateId('REC-${current.deviceId}');

    // Optional rapid-scanning deterministic audit check
    if (_lastScanTimestampMs > 0 &&
        (nowMs - _lastScanTimestampMs).abs() < AppConfig.rapidScanWindowMs) {
      await localDb.insertAnomalyOnly(
        AnomalyEntry(
          anomalyId: _generateId('ANM'),
          eventId: current.eventId,
          anomalyType: 'RAPID_SCAN',
          severity: 'LOW',
          explanation:
              'Unusually rapid consecutive scan (<${AppConfig.rapidScanWindowMs}ms apart) on ${current.deviceId}.',
          relatedId: recordId,
          sourceDeviceId: current.deviceId,
          recordedAtMs: nowMs,
        ),
      );
    }
    _lastScanTimestampMs = nowMs;

    // Step 1: Offline Ed25519 signature, schema, and event check
    final check = await crypto.parseAndVerifyTicket(
      qrPayload: qrPayload,
      organizerPublicKeyB64u: current.organizerPublicKeyB64u,
      expectedEventId: current.eventId,
    );

    if (!check.valid) {
      final outcome = ScanOutcome.fromCode(check.outcomeCode);
      final ticketRef = check.ticket?.ticketId ?? 'UNKNOWN';
      final holderRef = check.ticket?.holderRef ?? '';

      final record = LocalScanRecord(
        recordId: recordId,
        eventId: current.eventId,
        ticketId: ticketRef,
        holderRef: holderRef,
        originDeviceId: current.deviceId,
        scannedAtMs: nowMs,
        outcome: outcome,
        syncState: 'LOCAL_ONLY',
        recordSigB64u: '',
        explanation: check.reason,
      );
      final anomaly = AnomalyEntry(
        anomalyId: _generateId('ANM'),
        eventId: current.eventId,
        anomalyType: outcome.code,
        severity: outcome.severity,
        explanation: check.reason,
        relatedId: ticketRef,
        sourceDeviceId: current.deviceId,
        recordedAtMs: nowMs,
      );
      await localDb.recordAuditScanAndAnomaly(record: record, anomaly: anomaly);

      return ScanDecision(
        outcome: outcome,
        ticketId: ticketRef,
        holderRef: holderRef,
        explanation: check.reason,
        recordId: recordId,
        usedLan: false,
        timestampMs: nowMs,
      );
    }

    final parsed = check.ticket!;

    // Step 2: Local SQLite duplicate detection (instant offline protection)
    final existingLocal = await localDb.getKnownTicket(
      current.eventId,
      parsed.ticketId,
    );
    if (existingLocal != null) {
      final prevDevice = '${existingLocal['origin_device_id']}';
      final prevState = '${existingLocal['state']}';
      final explanation =
          'Ticket ${parsed.ticketId} was already accepted ($prevState) via device $prevDevice.';

      final record = LocalScanRecord(
        recordId: recordId,
        eventId: current.eventId,
        ticketId: parsed.ticketId,
        holderRef: parsed.holderRef,
        originDeviceId: current.deviceId,
        scannedAtMs: nowMs,
        outcome: ScanOutcome.duplicateLocal,
        syncState: 'LOCAL_ONLY',
        recordSigB64u: '',
        explanation: explanation,
      );
      final anomaly = AnomalyEntry(
        anomalyId: _generateId('ANM'),
        eventId: current.eventId,
        anomalyType: ScanOutcome.duplicateLocal.code,
        severity: ScanOutcome.duplicateLocal.severity,
        explanation: explanation,
        relatedId: parsed.ticketId,
        sourceDeviceId: current.deviceId,
        recordedAtMs: nowMs,
      );
      await localDb.recordAuditScanAndAnomaly(record: record, anomaly: anomaly);

      return ScanDecision(
        outcome: ScanOutcome.duplicateLocal,
        ticketId: parsed.ticketId,
        holderRef: parsed.holderRef,
        explanation: explanation,
        recordId: recordId,
        usedLan: false,
        timestampMs: nowMs,
      );
    }

    // Sign originating provisional record with this staff device's Ed25519 private key
    final recCanonical = CryptoService.canonicalRecordString(
      recordId: recordId,
      eventId: current.eventId,
      ticketId: parsed.ticketId,
      originDeviceId: current.deviceId,
      scannedAtMs: nowMs,
      status: 'VALID_PROVISIONAL',
    );
    final recSig = await crypto.signUtf8(
      current.privateKeySeedB64u,
      recCanonical,
    );

    // Step 3: Mode A (LAN atomic check-and-insert) with short timeout
    if (allowLanAttempt && current.serverUrl.trim().isNotEmpty) {
      final serverResp = await lanSync.submitLiveScan(
        serverUrl: current.serverUrl,
        staffAccessToken: current.staffAccessToken,
        qrPayload: qrPayload,
        deviceId: current.deviceId,
        recordId: recordId,
        scannedAtMs: nowMs,
        recordSigB64u: recSig,
      );

      if (serverResp != null) {
        lanOnline = true;
        final serverOutcome =
            ScanOutcome.fromCode('${serverResp['outcome']}');
        final explanation = '${serverResp['explanation'] ?? ''}';

        if (serverOutcome == ScanOutcome.validConfirmed) {
          final confirmedRec = LocalScanRecord(
            recordId: recordId,
            eventId: current.eventId,
            ticketId: parsed.ticketId,
            holderRef: parsed.holderRef,
            originDeviceId: current.deviceId,
            scannedAtMs: nowMs,
            outcome: ScanOutcome.validConfirmed,
            syncState: 'SYNCED',
            recordSigB64u: recSig,
            explanation: explanation,
          );
          await localDb.recordAcceptedTicket(
            record: confirmedRec,
            ticketState: 'CONFIRMED',
          );
          return ScanDecision(
            outcome: ScanOutcome.validConfirmed,
            ticketId: parsed.ticketId,
            holderRef: parsed.holderRef,
            explanation: explanation,
            recordId: recordId,
            usedLan: true,
            timestampMs: nowMs,
          );
        }

        if (serverOutcome == ScanOutcome.duplicateGlobal) {
          final firstDev = '${serverResp['first_device_id'] ?? 'LAN'}';
          // Cache locally so subsequent offline scans also know this ticket was used
          await localDb.applyServerAttendanceSnapshot(
            eventId: current.eventId,
            confirmedItems: [
              {
                'ticket_id': parsed.ticketId,
                'holder_ref': parsed.holderRef,
                'winning_record_id': 'CENTRAL-${parsed.ticketId}',
                'origin_device_id': firstDev,
                'confirmed_at_ms': nowMs,
              }
            ],
            trustedDevices: const [],
          );
          final dupRec = LocalScanRecord(
            recordId: recordId,
            eventId: current.eventId,
            ticketId: parsed.ticketId,
            holderRef: parsed.holderRef,
            originDeviceId: current.deviceId,
            scannedAtMs: nowMs,
            outcome: ScanOutcome.duplicateGlobal,
            syncState: 'SYNCED',
            recordSigB64u: recSig,
            explanation: explanation,
          );
          final anomaly = AnomalyEntry(
            anomalyId: _generateId('ANM'),
            eventId: current.eventId,
            anomalyType: ScanOutcome.duplicateGlobal.code,
            severity: ScanOutcome.duplicateGlobal.severity,
            explanation: explanation,
            relatedId: parsed.ticketId,
            sourceDeviceId: current.deviceId,
            recordedAtMs: nowMs,
          );
          await localDb.recordAuditScanAndAnomaly(
            record: dupRec,
            anomaly: anomaly,
          );
          return ScanDecision(
            outcome: ScanOutcome.duplicateGlobal,
            ticketId: parsed.ticketId,
            holderRef: parsed.holderRef,
            explanation: explanation,
            recordId: recordId,
            usedLan: true,
            timestampMs: nowMs,
          );
        }
      } else {
        lanOnline = false;
      }
    }

    // Step 4: Mode B (Offline automatic provisional acceptance + sync queue)
    final offlineExplanation =
        'Verified Ed25519 signature offline. Provisionally accepted on ${current.deviceId}; queued for sync.';
    final provisionalRec = LocalScanRecord(
      recordId: recordId,
      eventId: current.eventId,
      ticketId: parsed.ticketId,
      holderRef: parsed.holderRef,
      originDeviceId: current.deviceId,
      scannedAtMs: nowMs,
      outcome: ScanOutcome.validProvisional,
      syncState: 'PENDING',
      recordSigB64u: recSig,
      explanation: offlineExplanation,
    );
    await localDb.recordAcceptedTicket(
      record: provisionalRec,
      ticketState: 'PROVISIONAL',
    );

    return ScanDecision(
      outcome: ScanOutcome.validProvisional,
      ticketId: parsed.ticketId,
      holderRef: parsed.holderRef,
      explanation: offlineExplanation,
      recordId: recordId,
      usedLan: false,
      timestampMs: nowMs,
    );
  }

  /// Reconcile queued provisional records with the central LAN server.
  Future<int> pushPendingOfflineScans() async {
    final current = profile;
    final pending = await localDb.getUnsyncedAcceptedRecords(current.eventId);
    if (pending.isEmpty) {
      final snap = await lanSync.pullSnapshot(
        serverUrl: current.serverUrl,
        staffAccessToken: current.staffAccessToken,
      );
      if (snap != null) {
        lanOnline = true;
        await localDb.applyServerAttendanceSnapshot(
          eventId: current.eventId,
          confirmedItems: (snap['confirmed_attendance'] as List?) ?? const [],
          trustedDevices: (snap['trusted_devices'] as List?) ?? const [],
        );
      }
      return 0;
    }

    final batchId = _generateId('BAT-${current.deviceId}');
    final exportedAtMs = DateTime.now().millisecondsSinceEpoch;
    final recordMaps = pending.map((r) => r.toSyncJson()).toList();
    final canonicalBatch = CryptoService.canonicalSyncBatchString(
      eventId: current.eventId,
      batchId: batchId,
      exportDeviceId: current.deviceId,
      exportedAtMs: exportedAtMs,
      records: recordMaps,
    );
    final batchSig = await crypto.signUtf8(
      current.privateKeySeedB64u,
      canonicalBatch,
    );

    final resp = await lanSync.reconcileOfflineBatch(
      serverUrl: current.serverUrl,
      staffAccessToken: current.staffAccessToken,
      batchPayload: {
        'event_id': current.eventId,
        'batch_id': batchId,
        'export_device_id': current.deviceId,
        'exported_at_ms': exportedAtMs,
        'records': recordMaps,
        'batch_sig_b64u': batchSig,
      },
    );

    if (resp == null || resp['accepted'] != true) {
      return 0;
    }

    lanOnline = true;
    final results = (resp['results'] as List?) ?? const [];
    int reconciled = 0;
    for (final item in results) {
      if (item is Map) {
        final recId = '${item['record_id']}';
        final outcomeCode = '${item['outcome']}';
        if (outcomeCode == 'SYNC_CONFLICT') {
          final winDev = '${item['winning_device_id'] ?? 'another device'}';
          final explanation =
              'Conflict detected during LAN reconciliation: already confirmed by $winDev.';
          await localDb.markRecordReconciled(
            recordId: recId,
            finalOutcome: ScanOutcome.syncConflict,
            syncState: 'CONFLICT',
            updatedExplanation: explanation,
          );
          await localDb.insertAnomalyOnly(
            AnomalyEntry(
              anomalyId: _generateId('ANM'),
              eventId: current.eventId,
              anomalyType: ScanOutcome.syncConflict.code,
              severity: ScanOutcome.syncConflict.severity,
              explanation: explanation,
              relatedId: '${item['ticket_id']}',
              sourceDeviceId: current.deviceId,
              recordedAtMs: DateTime.now().millisecondsSinceEpoch,
            ),
          );
        } else {
          await localDb.markRecordReconciled(
            recordId: recId,
            finalOutcome: ScanOutcome.validConfirmed,
            syncState: 'SYNCED',
            updatedExplanation: 'Confirmed & reconciled with central LAN server.',
          );
        }
        reconciled++;
      }
    }

    await localDb.applyServerAttendanceSnapshot(
      eventId: current.eventId,
      confirmedItems: (resp['confirmed_attendance'] as List?) ?? const [],
      trustedDevices: (resp['trusted_devices'] as List?) ?? const [],
    );
    return reconciled;
  }

  /// Mode C Export: Generate a compact signed QR batch string of 5-10 local records.
  Future<({String qrPayload, String batchId, int recordCount})?>
      exportOpticalSyncBatch({
    int maxRecords = AppConfig.defaultSyncBatchSize,
  }) async {
    final current = profile;
    final records = await localDb.getExportableRecords(
      current.eventId,
      limit: maxRecords,
    );
    if (records.isEmpty) return null;

    final batchId = _generateId('QRB-${current.deviceId}');
    final exportedAtMs = DateTime.now().millisecondsSinceEpoch;
    final recordMaps = records.map((r) => r.toSyncJson()).toList();
    final canonicalBatch = CryptoService.canonicalSyncBatchString(
      eventId: current.eventId,
      batchId: batchId,
      exportDeviceId: current.deviceId,
      exportedAtMs: exportedAtMs,
      records: recordMaps,
    );
    final batchSig = await crypto.signUtf8(
      current.privateKeySeedB64u,
      canonicalBatch,
    );

    final envelope = {
      'p': AppConfig.protocolPrefix,
      't': 'SYN',
      'v': AppConfig.schemaVersion,
      'e': current.eventId,
      'b': batchId,
      'd': current.deviceId,
      'ts': exportedAtMs,
      'r': recordMaps,
      'sig': batchSig,
    };
    return (
      qrPayload: jsonEncode(envelope),
      batchId: batchId,
      recordCount: recordMaps.length,
    );
  }

  /// Mode C Import: Authenticate, deduplicate, detect conflicts, and persist an optical QR batch.
  Future<BatchImportSummary> importOpticalSyncBatch(String rawPayload) async {
    final current = profile;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    Map<String, dynamic> map;
    try {
      map = jsonDecode(rawPayload) as Map<String, dynamic>;
    } catch (_) {
      return const BatchImportSummary(
        accepted: false,
        outcome: ScanOutcome.invalidFormat,
        batchId: 'UNKNOWN',
        exportDeviceId: 'UNKNOWN',
        importedCount: 0,
        deduplicatedCount: 0,
        conflictCount: 0,
        explanation: 'QR payload is not a valid JSON sync batch.',
      );
    }

    if (map['p'] != AppConfig.protocolPrefix ||
        map['t'] != 'SYN' ||
        map['v'] != AppConfig.schemaVersion) {
      return const BatchImportSummary(
        accepted: false,
        outcome: ScanOutcome.invalidFormat,
        batchId: 'UNKNOWN',
        exportDeviceId: 'UNKNOWN',
        importedCount: 0,
        deduplicatedCount: 0,
        conflictCount: 0,
        explanation: 'Unsupported sync batch protocol or schema version.',
      );
    }

    final eventId = '${map['e'] ?? ''}';
    final batchId = '${map['b'] ?? ''}';
    final exportDeviceId = '${map['d'] ?? ''}';
    final exportedAtMs = (map['ts'] as num?)?.toInt() ?? 0;
    final batchSig = '${map['sig'] ?? ''}';
    final rawList = map['r'];

    if (eventId.isEmpty ||
        batchId.isEmpty ||
        exportDeviceId.isEmpty ||
        exportedAtMs <= 0 ||
        rawList is! List) {
      return BatchImportSummary(
        accepted: false,
        outcome: ScanOutcome.invalidFormat,
        batchId: batchId,
        exportDeviceId: exportDeviceId,
        importedCount: 0,
        deduplicatedCount: 0,
        conflictCount: 0,
        explanation: 'Malformed fields inside synchronization batch envelope.',
      );
    }

    if (eventId != current.eventId) {
      await localDb.insertAnomalyOnly(
        AnomalyEntry(
          anomalyId: _generateId('ANM'),
          eventId: current.eventId,
          anomalyType: ScanOutcome.wrongEvent.code,
          severity: ScanOutcome.wrongEvent.severity,
          explanation:
              'Rejected sync batch $batchId for event $eventId (expected ${current.eventId}).',
          relatedId: batchId,
          sourceDeviceId: exportDeviceId,
          recordedAtMs: nowMs,
        ),
      );
      return BatchImportSummary(
        accepted: false,
        outcome: ScanOutcome.wrongEvent,
        batchId: batchId,
        exportDeviceId: exportDeviceId,
        importedCount: 0,
        deduplicatedCount: 0,
        conflictCount: 0,
        explanation: 'Sync batch belongs to event "$eventId".',
      );
    }

    // Idempotent batch replay check
    if (await localDb.hasImportedBatch(batchId)) {
      await localDb.insertAnomalyOnly(
        AnomalyEntry(
          anomalyId: _generateId('ANM'),
          eventId: current.eventId,
          anomalyType: ScanOutcome.replayedBatch.code,
          severity: ScanOutcome.replayedBatch.severity,
          explanation:
              'Batch $batchId from $exportDeviceId was already imported; skipped idempotently.',
          relatedId: batchId,
          sourceDeviceId: exportDeviceId,
          recordedAtMs: nowMs,
        ),
      );
      return BatchImportSummary(
        accepted: true,
        outcome: ScanOutcome.replayedBatch,
        batchId: batchId,
        exportDeviceId: exportDeviceId,
        importedCount: 0,
        deduplicatedCount: rawList.length,
        conflictCount: 0,
        explanation:
            'Batch $batchId was already imported earlier. Zero duplicate records created.',
      );
    }

    // Verify exporting device against pre-provisioned trusted device keys ONLY
    final trustedKeys = await localDb.getTrustedDeviceKeys();
    final exporterPubKey = trustedKeys[exportDeviceId];
    if (exporterPubKey == null || exporterPubKey.isEmpty) {
      final explanation =
          'Exporting device "$exportDeviceId" is not in the provisioned trusted device roster.';
      await localDb.insertAnomalyOnly(
        AnomalyEntry(
          anomalyId: _generateId('ANM'),
          eventId: current.eventId,
          anomalyType: ScanOutcome.untrustedDevice.code,
          severity: ScanOutcome.untrustedDevice.severity,
          explanation: explanation,
          relatedId: batchId,
          sourceDeviceId: exportDeviceId,
          recordedAtMs: nowMs,
        ),
      );
      return BatchImportSummary(
        accepted: false,
        outcome: ScanOutcome.untrustedDevice,
        batchId: batchId,
        exportDeviceId: exportDeviceId,
        importedCount: 0,
        deduplicatedCount: 0,
        conflictCount: 0,
        explanation: explanation,
      );
    }

    final recordMaps = rawList
        .whereType<Map>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList();

    final canonicalBatch = CryptoService.canonicalSyncBatchString(
      eventId: eventId,
      batchId: batchId,
      exportDeviceId: exportDeviceId,
      exportedAtMs: exportedAtMs,
      records: recordMaps,
    );

    final batchSigOk = await crypto.verifyUtf8(
      publicKeyB64u: exporterPubKey,
      canonicalText: canonicalBatch,
      signatureB64u: batchSig,
    );
    if (!batchSigOk) {
      const explanation =
          'Batch Ed25519 signature verification failed; batch rejected.';
      await localDb.insertAnomalyOnly(
        AnomalyEntry(
          anomalyId: _generateId('ANM'),
          eventId: current.eventId,
          anomalyType: ScanOutcome.invalidSyncSignature.code,
          severity: ScanOutcome.invalidSyncSignature.severity,
          explanation: explanation,
          relatedId: batchId,
          sourceDeviceId: exportDeviceId,
          recordedAtMs: nowMs,
        ),
      );
      return BatchImportSummary(
        accepted: false,
        outcome: ScanOutcome.invalidSyncSignature,
        batchId: batchId,
        exportDeviceId: exportDeviceId,
        importedCount: 0,
        deduplicatedCount: 0,
        conflictCount: 0,
        explanation: explanation,
      );
    }

    int importedCount = 0;
    int deduplicatedCount = 0;
    int conflictCount = 0;

    for (final rec in recordMaps) {
      final recId = '${rec['id'] ?? ''}';
      final ticketId = '${rec['tk'] ?? ''}';
      final originDev = '${rec['od'] ?? ''}';
      final scannedMs = (rec['ts'] as num?)?.toInt() ?? 0;
      final recStatus = '${rec['st'] ?? ''}';
      final recSig = '${rec['sg'] ?? ''}';
      final holderRef = '${rec['hr'] ?? ''}';

      if (recId.isEmpty || ticketId.isEmpty || originDev.isEmpty) {
        continue;
      }

      if (await localDb.hasScanRecord(recId)) {
        deduplicatedCount++;
        continue;
      }

      // Verify originating device signature so forwarded records remain authentic
      final originPub = trustedKeys[originDev];
      if (originPub == null) {
        await localDb.insertAnomalyOnly(
          AnomalyEntry(
            anomalyId: _generateId('ANM'),
            eventId: current.eventId,
            anomalyType: ScanOutcome.untrustedDevice.code,
            severity: ScanOutcome.untrustedDevice.severity,
            explanation:
                'Skipped record $recId: originating device "$originDev" is untrusted.',
            relatedId: recId,
            sourceDeviceId: originDev,
            recordedAtMs: nowMs,
          ),
        );
        continue;
      }

      final recCanonical = CryptoService.canonicalRecordString(
        recordId: recId,
        eventId: eventId,
        ticketId: ticketId,
        originDeviceId: originDev,
        scannedAtMs: scannedMs,
        status: recStatus,
      );
      final recSigOk = await crypto.verifyUtf8(
        publicKeyB64u: originPub,
        canonicalText: recCanonical,
        signatureB64u: recSig,
      );
      if (!recSigOk) {
        await localDb.insertAnomalyOnly(
          AnomalyEntry(
            anomalyId: _generateId('ANM'),
            eventId: current.eventId,
            anomalyType: ScanOutcome.invalidSyncSignature.code,
            severity: ScanOutcome.invalidSyncSignature.severity,
            explanation:
                'Originating signature invalid for record $recId ($ticketId).',
            relatedId: recId,
            sourceDeviceId: originDev,
            recordedAtMs: nowMs,
          ),
        );
        continue;
      }

      final existingTicket = await localDb.getKnownTicket(eventId, ticketId);
      if (existingTicket != null &&
          existingTicket['winning_record_id'] != recId) {
        conflictCount++;
        final prevDev = '${existingTicket['origin_device_id']}';
        final explanation =
            'Air-gapped sync conflict on $ticketId: scanned on both $prevDev and $originDev while disconnected.';
        final conflictRecord = LocalScanRecord(
          recordId: recId,
          eventId: eventId,
          ticketId: ticketId,
          holderRef: holderRef,
          originDeviceId: originDev,
          scannedAtMs: scannedMs,
          outcome: ScanOutcome.syncConflict,
          syncState: 'PENDING',
          recordSigB64u: recSig,
          explanation: explanation,
        );
        final anomaly = AnomalyEntry(
          anomalyId: _generateId('ANM'),
          eventId: eventId,
          anomalyType: ScanOutcome.syncConflict.code,
          severity: ScanOutcome.syncConflict.severity,
          explanation: explanation,
          relatedId: ticketId,
          sourceDeviceId: originDev,
          recordedAtMs: nowMs,
        );
        await localDb.recordAuditScanAndAnomaly(
          record: conflictRecord,
          anomaly: anomaly,
        );
      } else {
        importedCount++;
        final importedRecord = LocalScanRecord(
          recordId: recId,
          eventId: eventId,
          ticketId: ticketId,
          holderRef: holderRef,
          originDeviceId: originDev,
          scannedAtMs: scannedMs,
          outcome: recStatus == 'VALID_CONFIRMED'
              ? ScanOutcome.validConfirmed
              : ScanOutcome.validProvisional,
          // Preserve originating signature & PENDING state so forwarding to LAN or peers works
          syncState: 'PENDING',
          recordSigB64u: recSig,
          explanation:
              'Imported via optical QR batch $batchId (origin: $originDev).',
        );
        await localDb.recordAcceptedTicket(
          record: importedRecord,
          ticketState:
              recStatus == 'VALID_CONFIRMED' ? 'CONFIRMED' : 'PROVISIONAL',
        );
      }
    }

    await localDb.recordImportedBatch(
      batchId: batchId,
      exportDeviceId: exportDeviceId,
      importedAtMs: nowMs,
      recordCount: recordMaps.length,
      conflictCount: conflictCount,
    );

    final finalOutcome = conflictCount > 0
        ? ScanOutcome.syncConflict
        : ScanOutcome.validProvisional;

    return BatchImportSummary(
      accepted: true,
      outcome: finalOutcome,
      batchId: batchId,
      exportDeviceId: exportDeviceId,
      importedCount: importedCount,
      deduplicatedCount: deduplicatedCount,
      conflictCount: conflictCount,
      explanation: conflictCount > 0
          ? 'Imported $importedCount new record(s) with $conflictCount duplicate conflict(s) flagged.'
          : 'Imported $importedCount verified record(s) from $exportDeviceId ($deduplicatedCount already known).',
    );
  }

  /// Load Admin overview for CCS Summit from LAN server or fall back to local counters.
  Future<AdminEventOverview> loadAdminOverview() async {
    final current = profile;
    final fallbackUrl = AppConfig.buildRegistrationUrl(
      serverUrl: current.serverUrl,
      eventId: current.eventId,
    );

    final remote = await lanSync.fetchAdminOverview(
      serverUrl: current.serverUrl,
      staffAccessToken: current.staffAccessToken,
      eventId: current.eventId,
    );

    if (remote != null) {
      lanOnline = true;
      final evInfo = (remote['event_info'] as Map?) ?? const {};
      final metrics = (remote['metrics'] as Map?) ?? const {};
      final orgPub = '${remote['organizer_public_key_b64u'] ?? ''}';
      if (orgPub.length >= 42 && orgPub != current.organizerPublicKeyB64u) {
        await updateProfile(current.copyWith(organizerPublicKeyB64u: orgPub));
      }
      // Always build the participant registration URL from the configured LAN URL
      // unless server returned a non-loopback LAN URL
      final serverRegUrl = '${remote['registration_url'] ?? ''}';
      final effectiveRegUrl = (serverRegUrl.isNotEmpty &&
              !serverRegUrl.contains('127.0.0.1') &&
              !serverRegUrl.contains('localhost'))
          ? serverRegUrl
          : fallbackUrl;

      return AdminEventOverview(
        eventId: '${evInfo['event_id'] ?? current.eventId}',
        eventName: '${evInfo['name'] ?? current.eventName}',
        organizer:
            '${evInfo['organizer'] ?? AppConfig.defaultEventOrganizer}',
        venue: '${evInfo['venue'] ?? AppConfig.defaultEventVenue}',
        description:
            '${evInfo['description'] ?? AppConfig.defaultEventDescription}',
        registrationOpen: evInfo['registration_open'] != false,
        registrationUrl: effectiveRegUrl,
        registeredParticipants:
            (metrics['registered_participants'] as num?)?.toInt() ?? 0,
        issuedTickets: (metrics['issued_tickets'] as num?)?.toInt() ?? 0,
        confirmedAttendees:
            (metrics['confirmed_attendees'] as num?)?.toInt() ?? 0,
        reconciledOfflineRecords:
            (metrics['reconciled_offline_records'] as num?)?.toInt() ?? 0,
        duplicateAttempts:
            (metrics['duplicate_attempts'] as num?)?.toInt() ?? 0,
        syncConflicts: (metrics['sync_conflicts'] as num?)?.toInt() ?? 0,
        detectedAnomalies:
            (metrics['detected_anomalies'] as num?)?.toInt() ?? 0,
        registeredDevices:
            (metrics['registered_devices'] as num?)?.toInt() ?? 0,
        fromLiveServer: true,
      );
    }

    lanOnline = false;
    final local = await localDb.getCounters(current.eventId);
    final trusted = await localDb.getTrustedDeviceKeys();
    return AdminEventOverview(
      eventId: current.eventId,
      eventName: current.eventName,
      organizer: AppConfig.defaultEventOrganizer,
      venue: AppConfig.defaultEventVenue,
      description: AppConfig.defaultEventDescription,
      registrationOpen: true,
      registrationUrl: fallbackUrl,
      registeredParticipants: 0,
      issuedTickets: 0,
      confirmedAttendees: local.acceptedTotal,
      reconciledOfflineRecords: 0,
      duplicateAttempts: 0,
      syncConflicts: local.conflictCount,
      detectedAnomalies: local.anomalyCount,
      registeredDevices: trusted.length,
      fromLiveServer: false,
    );
  }

  Future<bool?> toggleEventRegistration(bool open) async {
    final current = profile;
    final resp = await lanSync.setRegistrationOpen(
      serverUrl: current.serverUrl,
      staffAccessToken: current.staffAccessToken,
      eventId: current.eventId,
      registrationOpen: open,
    );
    if (resp == null) {
      lanOnline = false;
      return null;
    }
    lanOnline = true;
    return resp['registration_open'] == true;
  }

  Future<String?> fetchStaffProvisionQrPayload() async {
    final current = profile;
    final resp = await lanSync.fetchProvisionBundle(
      serverUrl: current.serverUrl,
      staffAccessToken: current.staffAccessToken,
    );
    if (resp == null) return null;
    return resp['provision_qr_payload'] as String?;
  }
}
