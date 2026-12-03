import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../core/app_config.dart';
import '../models/airgate_models.dart';
import 'crypto_service.dart';

class LocalDbService {
  final CryptoService crypto;
  final DatabaseFactory? customFactory;
  final String? customDbPath;

  Database? _db;

  LocalDbService({
    required this.crypto,
    this.customFactory,
    this.customDbPath,
  });

  Future<Database> get database async {
    if (_db != null && _db!.isOpen) {
      return _db!;
    }
    final factory = customFactory ?? databaseFactory;
    final String targetPath;
    if (customDbPath != null) {
      targetPath = customDbPath!;
    } else {
      final dir = await factory.getDatabasesPath();
      await Directory(dir).create(recursive: true);
      targetPath = p.join(dir, 'airgate_staff_v1.db');
    }

    _db = await factory.openDatabase(
      targetPath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await _createSchema(db);
        },
      ),
    );
    return _db!;
  }

  Future<void> _createSchema(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS device_config (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS trusted_devices (
        device_id TEXT PRIMARY KEY,
        device_name TEXT NOT NULL,
        public_key_b64u TEXT NOT NULL
      );
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS known_tickets (
        event_id TEXT NOT NULL,
        ticket_id TEXT NOT NULL,
        holder_ref TEXT NOT NULL,
        winning_record_id TEXT NOT NULL,
        origin_device_id TEXT NOT NULL,
        state TEXT NOT NULL,
        recorded_at_ms INTEGER NOT NULL,
        PRIMARY KEY (event_id, ticket_id)
      );
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_scans (
        record_id TEXT PRIMARY KEY,
        event_id TEXT NOT NULL,
        ticket_id TEXT NOT NULL,
        holder_ref TEXT NOT NULL,
        origin_device_id TEXT NOT NULL,
        scanned_at_ms INTEGER NOT NULL,
        outcome TEXT NOT NULL,
        sync_state TEXT NOT NULL,
        record_sig_b64u TEXT NOT NULL,
        explanation TEXT NOT NULL
      );
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS imported_batches (
        batch_id TEXT PRIMARY KEY,
        export_device_id TEXT NOT NULL,
        imported_at_ms INTEGER NOT NULL,
        record_count INTEGER NOT NULL,
        conflict_count INTEGER NOT NULL
      );
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_anomalies (
        anomaly_id TEXT PRIMARY KEY,
        event_id TEXT NOT NULL,
        anomaly_type TEXT NOT NULL,
        severity TEXT NOT NULL,
        explanation TEXT NOT NULL,
        related_id TEXT NOT NULL,
        source_device_id TEXT NOT NULL,
        recorded_at_ms INTEGER NOT NULL
      );
    ''');
  }

  Future<void> close() async {
    if (_db != null && _db!.isOpen) {
      await _db!.close();
    }
    _db = null;
  }

  static String _randomHex(int length) {
    final rng = Random.secure();
    const chars = '0123456789ABCDEF';
    return List.generate(length, (_) => chars[rng.nextInt(chars.length)]).join();
  }

  Future<DeviceProfile> loadOrCreateProfile() async {
    final db = await database;
    final rows = await db.query('device_config');
    final map = {
      for (final r in rows) r['key'] as String: r['value'] as String,
    };

    String deviceId = map['device_id'] ?? '';
    String deviceName = map['device_name'] ?? '';
    String privSeed = map['device_priv_b64u'] ?? '';
    String pubKey = map['device_pub_b64u'] ?? '';
    String eventId = map['event_id'] ?? AppConfig.defaultEventId;
    String eventName = map['event_name'] ?? AppConfig.defaultEventName;
    if (eventId == 'EVT-QCU-2026') {
      eventId = AppConfig.defaultEventId;
      eventName = AppConfig.defaultEventName;
    }
    String orgPubKey = map['organizer_pub_b64u'] ?? '';
    String serverUrl = map['server_url'] ?? AppConfig.defaultServerUrl;
    String staffToken =
        map['staff_access_token'] ?? AppConfig.defaultStaffAccessToken;

    if (deviceId.isEmpty || privSeed.isEmpty || pubKey.isEmpty) {
      final suffix = _randomHex(4);
      deviceId = 'DEV-$suffix';
      deviceName = 'Gate Phone $suffix';
      final kp = await crypto.generateDeviceKeypair();
      privSeed = kp.privateSeedB64u;
      pubKey = kp.publicKeyB64u;

      final profile = DeviceProfile(
        deviceId: deviceId,
        deviceName: deviceName,
        privateKeySeedB64u: privSeed,
        publicKeyB64u: pubKey,
        eventId: eventId,
        eventName: eventName,
        organizerPublicKeyB64u: orgPubKey,
        serverUrl: serverUrl,
        staffAccessToken: staffToken,
      );
      await saveProfile(profile);
      await upsertTrustedDevice(
        deviceId: deviceId,
        deviceName: deviceName,
        publicKeyB64u: pubKey,
      );
      return profile;
    }

    await upsertTrustedDevice(
      deviceId: deviceId,
      deviceName: deviceName,
      publicKeyB64u: pubKey,
    );

    return DeviceProfile(
      deviceId: deviceId,
      deviceName: deviceName,
      privateKeySeedB64u: privSeed,
      publicKeyB64u: pubKey,
      eventId: eventId,
      eventName: eventName,
      organizerPublicKeyB64u: orgPubKey,
      serverUrl: serverUrl,
      staffAccessToken: staffToken,
    );
  }

  Future<void> saveProfile(DeviceProfile profile) async {
    final db = await database;
    final entries = <String, String>{
      'device_id': profile.deviceId,
      'device_name': profile.deviceName,
      'device_priv_b64u': profile.privateKeySeedB64u,
      'device_pub_b64u': profile.publicKeyB64u,
      'event_id': profile.eventId,
      'event_name': profile.eventName,
      'organizer_pub_b64u': profile.organizerPublicKeyB64u,
      'server_url': profile.serverUrl,
      'staff_access_token': profile.staffAccessToken,
    };

    await db.transaction((txn) async {
      for (final entry in entries.entries) {
        await txn.insert(
          'device_config',
          {'key': entry.key, 'value': entry.value},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await txn.insert(
        'trusted_devices',
        {
          'device_id': profile.deviceId,
          'device_name': profile.deviceName,
          'public_key_b64u': profile.publicKeyB64u,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  }

  Future<void> upsertTrustedDevice({
    required String deviceId,
    required String deviceName,
    required String publicKeyB64u,
  }) async {
    final db = await database;
    await db.insert(
      'trusted_devices',
      {
        'device_id': deviceId,
        'device_name': deviceName,
        'public_key_b64u': publicKeyB64u,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<Map<String, String>> getTrustedDeviceKeys() async {
    final db = await database;
    final rows = await db.query('trusted_devices');
    return {
      for (final r in rows)
        r['device_id'] as String: r['public_key_b64u'] as String,
    };
  }

  Future<Map<String, Object?>?> getKnownTicket(
    String eventId,
    String ticketId,
  ) async {
    final db = await database;
    final rows = await db.query(
      'known_tickets',
      where: 'event_id = ? AND ticket_id = ?',
      whereArgs: [eventId, ticketId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<bool> hasScanRecord(String recordId) async {
    final db = await database;
    final rows = await db.query(
      'local_scans',
      columns: ['record_id'],
      where: 'record_id = ?',
      whereArgs: [recordId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<bool> hasImportedBatch(String batchId) async {
    final db = await database;
    final rows = await db.query(
      'imported_batches',
      columns: ['batch_id'],
      where: 'batch_id = ?',
      whereArgs: [batchId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<void> recordAcceptedTicket({
    required LocalScanRecord record,
    required String ticketState, // 'CONFIRMED' or 'PROVISIONAL'
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.insert(
        'local_scans',
        {
          'record_id': record.recordId,
          'event_id': record.eventId,
          'ticket_id': record.ticketId,
          'holder_ref': record.holderRef,
          'origin_device_id': record.originDeviceId,
          'scanned_at_ms': record.scannedAtMs,
          'outcome': record.outcome.code,
          'sync_state': record.syncState,
          'record_sig_b64u': record.recordSigB64u,
          'explanation': record.explanation,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.insert(
        'known_tickets',
        {
          'event_id': record.eventId,
          'ticket_id': record.ticketId,
          'holder_ref': record.holderRef,
          'winning_record_id': record.recordId,
          'origin_device_id': record.originDeviceId,
          'state': ticketState,
          'recorded_at_ms': record.scannedAtMs,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    });
  }

  Future<void> recordAuditScanAndAnomaly({
    required LocalScanRecord record,
    required AnomalyEntry anomaly,
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.insert(
        'local_scans',
        {
          'record_id': record.recordId,
          'event_id': record.eventId,
          'ticket_id': record.ticketId,
          'holder_ref': record.holderRef,
          'origin_device_id': record.originDeviceId,
          'scanned_at_ms': record.scannedAtMs,
          'outcome': record.outcome.code,
          'sync_state': record.syncState,
          'record_sig_b64u': record.recordSigB64u,
          'explanation': record.explanation,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.insert(
        'local_anomalies',
        {
          'anomaly_id': anomaly.anomalyId,
          'event_id': anomaly.eventId,
          'anomaly_type': anomaly.anomalyType,
          'severity': anomaly.severity,
          'explanation': anomaly.explanation,
          'related_id': anomaly.relatedId,
          'source_device_id': anomaly.sourceDeviceId,
          'recorded_at_ms': anomaly.recordedAtMs,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  }

  Future<void> insertAnomalyOnly(AnomalyEntry anomaly) async {
    final db = await database;
    await db.insert(
      'local_anomalies',
      {
        'anomaly_id': anomaly.anomalyId,
        'event_id': anomaly.eventId,
        'anomaly_type': anomaly.anomalyType,
        'severity': anomaly.severity,
        'explanation': anomaly.explanation,
        'related_id': anomaly.relatedId,
        'source_device_id': anomaly.sourceDeviceId,
        'recorded_at_ms': anomaly.recordedAtMs,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> recordImportedBatch({
    required String batchId,
    required String exportDeviceId,
    required int importedAtMs,
    required int recordCount,
    required int conflictCount,
  }) async {
    final db = await database;
    await db.insert(
      'imported_batches',
      {
        'batch_id': batchId,
        'export_device_id': exportDeviceId,
        'imported_at_ms': importedAtMs,
        'record_count': recordCount,
        'conflict_count': conflictCount,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<LocalScanRecord>> getUnsyncedAcceptedRecords(
    String eventId, {
    int limit = 50,
  }) async {
    final db = await database;
    final rows = await db.query(
      'local_scans',
      where: "event_id = ? AND sync_state = 'PENDING'",
      whereArgs: [eventId],
      orderBy: 'scanned_at_ms ASC',
      limit: limit,
    );
    return rows.map(_mapScanRow).toList();
  }

  Future<List<LocalScanRecord>> getExportableRecords(
    String eventId, {
    int limit = AppConfig.defaultSyncBatchSize,
  }) async {
    final db = await database;
    // Prefer pending offline records first, then confirmed/accepted records for peer propagation
    final pendingRows = await db.query(
      'local_scans',
      where:
          "event_id = ? AND outcome IN ('VALID_PROVISIONAL', 'VALID_CONFIRMED') AND sync_state = 'PENDING'",
      whereArgs: [eventId],
      orderBy: 'scanned_at_ms DESC',
      limit: limit,
    );
    if (pendingRows.isNotEmpty) {
      return pendingRows.map(_mapScanRow).toList();
    }
    final recentRows = await db.query(
      'local_scans',
      where:
          "event_id = ? AND outcome IN ('VALID_PROVISIONAL', 'VALID_CONFIRMED')",
      whereArgs: [eventId],
      orderBy: 'scanned_at_ms DESC',
      limit: limit,
    );
    return recentRows.map(_mapScanRow).toList();
  }

  Future<void> markRecordReconciled({
    required String recordId,
    required ScanOutcome finalOutcome,
    required String syncState,
    String? updatedExplanation,
  }) async {
    final db = await database;
    final values = <String, Object?>{
      'outcome': finalOutcome.code,
      'sync_state': syncState,
    };
    if (updatedExplanation != null) {
      values['explanation'] = updatedExplanation;
    }
    await db.update(
      'local_scans',
      values,
      where: 'record_id = ?',
      whereArgs: [recordId],
    );
  }

  Future<void> applyServerAttendanceSnapshot({
    required String eventId,
    required List<dynamic> confirmedItems,
    required List<dynamic> trustedDevices,
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      for (final d in trustedDevices) {
        if (d is Map) {
          await txn.insert(
            'trusted_devices',
            {
              'device_id': '${d['device_id']}',
              'device_name': '${d['device_name'] ?? d['device_id']}',
              'public_key_b64u': '${d['public_key_b64u']}',
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
      for (final item in confirmedItems) {
        if (item is Map) {
          await txn.insert(
            'known_tickets',
            {
              'event_id': eventId,
              'ticket_id': '${item['ticket_id']}',
              'holder_ref': '${item['holder_ref'] ?? ''}',
              'winning_record_id': '${item['winning_record_id']}',
              'origin_device_id': '${item['origin_device_id']}',
              'state': 'CONFIRMED',
              'recorded_at_ms': (item['confirmed_at_ms'] as num?)?.toInt() ??
                  DateTime.now().millisecondsSinceEpoch,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
    });
  }

  Future<List<LocalScanRecord>> listRecentScans(
    String eventId, {
    int limit = 100,
  }) async {
    final db = await database;
    final rows = await db.query(
      'local_scans',
      where: 'event_id = ?',
      whereArgs: [eventId],
      orderBy: 'scanned_at_ms DESC',
      limit: limit,
    );
    return rows.map(_mapScanRow).toList();
  }

  Future<List<AnomalyEntry>> listRecentAnomalies(
    String eventId, {
    int limit = 100,
  }) async {
    final db = await database;
    final rows = await db.query(
      'local_anomalies',
      where: 'event_id = ?',
      whereArgs: [eventId],
      orderBy: 'recorded_at_ms DESC',
      limit: limit,
    );
    return rows
        .map(
          (r) => AnomalyEntry(
            anomalyId: r['anomaly_id'] as String,
            eventId: r['event_id'] as String,
            anomalyType: r['anomaly_type'] as String,
            severity: r['severity'] as String,
            explanation: r['explanation'] as String,
            relatedId: r['related_id'] as String,
            sourceDeviceId: r['source_device_id'] as String,
            recordedAtMs: r['recorded_at_ms'] as int,
          ),
        )
        .toList();
  }

  Future<({int acceptedTotal, int pendingSync, int conflictCount, int anomalyCount})>
      getCounters(String eventId) async {
    final db = await database;
    final accepted = Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM known_tickets WHERE event_id = ?',
            [eventId],
          ),
        ) ??
        0;
    final pending = Sqflite.firstIntValue(
          await db.rawQuery(
            "SELECT COUNT(*) FROM local_scans WHERE event_id = ? AND sync_state = 'PENDING'",
            [eventId],
          ),
        ) ??
        0;
    final conflicts = Sqflite.firstIntValue(
          await db.rawQuery(
            "SELECT COUNT(*) FROM local_scans WHERE event_id = ? AND outcome = 'SYNC_CONFLICT'",
            [eventId],
          ),
        ) ??
        0;
    final anomalies = Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM local_anomalies WHERE event_id = ?',
            [eventId],
          ),
        ) ??
        0;
    return (
      acceptedTotal: accepted,
      pendingSync: pending,
      conflictCount: conflicts,
      anomalyCount: anomalies,
    );
  }

  LocalScanRecord _mapScanRow(Map<String, Object?> r) {
    return LocalScanRecord(
      recordId: r['record_id'] as String,
      eventId: r['event_id'] as String,
      ticketId: r['ticket_id'] as String,
      holderRef: r['holder_ref'] as String,
      originDeviceId: r['origin_device_id'] as String,
      scannedAtMs: r['scanned_at_ms'] as int,
      outcome: ScanOutcome.fromCode(r['outcome'] as String),
      syncState: r['sync_state'] as String,
      recordSigB64u: r['record_sig_b64u'] as String,
      explanation: r['explanation'] as String,
    );
  }
}
