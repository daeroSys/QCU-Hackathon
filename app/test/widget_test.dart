import 'dart:convert';
import 'dart:io';

import 'package:airgate_app/core/app_config.dart';
import 'package:airgate_app/models/airgate_models.dart';
import 'package:airgate_app/services/crypto_service.dart';
import 'package:airgate_app/services/lan_sync_service.dart';
import 'package:airgate_app/services/local_db_service.dart';
import 'package:airgate_app/services/scan_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  final crypto = CryptoService();

  Map<String, dynamic> loadSharedVectors() {
    final file = File(
      p.normalize(
        p.join(Directory.current.path, '..', 'shared', 'test-vectors', 'ticket_vectors.json'),
      ),
    );
    expect(
      file.existsSync(),
      isTrue,
      reason: 'Expected shared test vectors at ${file.path}',
    );
    return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  }

  test('QrClassifier separates Registration URLs, Participant Tickets, and Staff Sync QRs', () {
    final regUrl = AppConfig.buildRegistrationUrl(
      serverUrl: '192.168.14.60:8000/',
      eventId: 'CCS-SUMMIT',
    );
    expect(regUrl, 'http://192.168.14.60:8000/register/CCS-SUMMIT');
    expect(QrClassifier.classify(regUrl), QrPayloadKind.registrationUrl);

    expect(
      QrClassifier.classify('AG1|TKT|1|CCS-SUMMIT|TKT-0001|REG-0001|1796263200|sig'),
      QrPayloadKind.participantTicket,
    );

    expect(
      QrClassifier.classify('{"p":"AG1","t":"SYN","v":1,"e":"CCS-SUMMIT"}'),
      QrPayloadKind.staffSyncBatch,
    );

    expect(
      QrClassifier.classify('{"p":"AG1","t":"PRV","v":1,"e":"CCS-SUMMIT"}'),
      QrPayloadKind.staffProvision,
    );

    expect(
      QrClassifier.classify('https://example.com/unrelated'),
      QrPayloadKind.unknown,
    );
  });

  test('Dart verifies all Python-generated Ed25519 ticket & sync test vectors', () async {
    final vectors = loadSharedVectors();
    final keys = vectors['keys'] as Map<String, dynamic>;
    final orgPub = keys['organizer_public_key_b64u'] as String;
    final activeEvent = vectors['active_event_id'] as String;

    final ticketVectors = vectors['ticket_vectors'] as List<dynamic>;
    expect(ticketVectors.length, greaterThanOrEqualTo(10));

    for (final rawVec in ticketVectors) {
      final vec = rawVec as Map<String, dynamic>;
      final name = vec['name'] as String;
      final res = await crypto.parseAndVerifyTicket(
        qrPayload: vec['qr_payload'] as String,
        organizerPublicKeyB64u: orgPub,
        expectedEventId: activeEvent,
      );
      expect(res.valid, vec['expected_valid'], reason: 'Vector failed: $name');
      expect(
        res.outcomeCode,
        vec['expected_outcome'],
        reason: 'Unexpected outcome for vector: $name',
      );
    }

    // Verify cross-language sync record & batch signatures generated in Python
    final syncVec = vectors['sync_vector'] as Map<String, dynamic>;
    final staffPub = syncVec['device_public_key_b64u'] as String;

    final recOk = await crypto.verifyUtf8(
      publicKeyB64u: staffPub,
      canonicalText: syncVec['record_canonical'] as String,
      signatureB64u: syncVec['record_sig_b64u'] as String,
    );
    expect(recOk, isTrue);

    final batchOk = await crypto.verifyUtf8(
      publicKeyB64u: staffPub,
      canonicalText: syncVec['batch_canonical'] as String,
      signatureB64u: syncVec['batch_sig_b64u'] as String,
    );
    expect(batchOk, isTrue);
  });

  test('Offline scan persistence, duplicate detection, tampered rejection, and restart survival', () async {
    final vectors = loadSharedVectors();
    final keys = vectors['keys'] as Map<String, dynamic>;
    final orgPub = keys['organizer_public_key_b64u'] as String;
    final activeEvent = vectors['active_event_id'] as String;
    final ticketVectors =
        (vectors['ticket_vectors'] as List).cast<Map<String, dynamic>>();

    final validTicketQr = ticketVectors
        .firstWhere((v) => v['name'] == 'valid_vip_ticket')['qr_payload'] as String;
    final tamperedTicketQr = ticketVectors
        .firstWhere((v) => v['name'] == 'tampered_ticket_id')['qr_payload'] as String;

    final tempDir = await Directory.systemTemp.createTemp('airgate_restart_test_');
    final dbPath = p.join(tempDir.path, 'staff_local.db');

    // Unreachable LAN mock client (simulates Mode B offline operation)
    final offlineClient = MockClient((_) async => http.Response('offline', 503));
    final lanService = LanSyncService(client: offlineClient);

    try {
      // --- Session 1 (Before App Restart) ---
      final db1 = LocalDbService(
        crypto: crypto,
        customFactory: databaseFactoryFfi,
        customDbPath: dbPath,
      );
      final engine1 = ScanEngine(
        crypto: crypto,
        localDb: db1,
        lanSync: lanService,
      );
      final initialProfile = await engine1.initialize();
      await engine1.updateProfile(
        initialProfile.copyWith(
          eventId: activeEvent,
          organizerPublicKeyB64u: orgPub,
        ),
      );

      // 1. First scan of valid ticket -> VALID_PROVISIONAL
      final firstScan = await engine1.processTicketScan(validTicketQr);
      expect(firstScan.outcome, ScanOutcome.validProvisional);
      expect(firstScan.ticketId, 'TKT-0001');

      // 2. Modified/tampered ticket -> INVALID_SIGNATURE
      final badScan = await engine1.processTicketScan(tamperedTicketQr);
      expect(badScan.outcome, ScanOutcome.invalidSignature);

      // 3. Repeated scan of TKT-0001 -> DUPLICATE_LOCAL
      final secondScan = await engine1.processTicketScan(validTicketQr);
      expect(secondScan.outcome, ScanOutcome.duplicateLocal);

      // Close DB completely to simulate full app termination
      await db1.close();

      // --- Session 2 (After App Restart) ---
      final db2 = LocalDbService(
        crypto: crypto,
        customFactory: databaseFactoryFfi,
        customDbPath: dbPath,
      );
      final engine2 = ScanEngine(
        crypto: crypto,
        localDb: db2,
        lanSync: lanService,
      );
      await engine2.initialize();

      final counters = await db2.getCounters(activeEvent);
      expect(counters.acceptedTotal, 1);
      expect(counters.pendingSync, 1);
      expect(counters.anomalyCount, greaterThanOrEqualTo(2));

      // Scanning TKT-0001 after restart MUST still be caught as DUPLICATE_LOCAL
      final postRestartScan = await engine2.processTicketScan(validTicketQr);
      expect(postRestartScan.outcome, ScanOutcome.duplicateLocal);

      await db2.close();
    } finally {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    }
  });

  test('Mode C air-gapped QR batch export, idempotent import, conflict & untrusted rejection', () async {
    final vectors = loadSharedVectors();
    final keys = vectors['keys'] as Map<String, dynamic>;
    final orgPub = keys['organizer_public_key_b64u'] as String;
    final activeEvent = vectors['active_event_id'] as String;
    final ticketVectors =
        (vectors['ticket_vectors'] as List).cast<Map<String, dynamic>>();

    final tkt1 = ticketVectors
        .firstWhere((v) => v['name'] == 'valid_vip_ticket')['qr_payload'] as String;
    final tkt2 = ticketVectors
        .firstWhere((v) => v['name'] == 'valid_ga_ticket')['qr_payload'] as String;

    final tempDir = await Directory.systemTemp.createTemp('airgate_sync_test_');
    final offlineClient = MockClient((_) async => http.Response('offline', 503));
    final lanService = LanSyncService(client: offlineClient);

    try {
      final dbNorth = LocalDbService(
        crypto: crypto,
        customFactory: databaseFactoryFfi,
        customDbPath: p.join(tempDir.path, 'north.db'),
      );
      final dbSouth = LocalDbService(
        crypto: crypto,
        customFactory: databaseFactoryFfi,
        customDbPath: p.join(tempDir.path, 'south.db'),
      );

      final north = ScanEngine(crypto: crypto, localDb: dbNorth, lanSync: lanService);
      final south = ScanEngine(crypto: crypto, localDb: dbSouth, lanSync: lanService);

      final pNorth = await north.initialize();
      final pSouth = await south.initialize();

      await north.updateProfile(
        pNorth.copyWith(
          deviceId: 'DEV-NORTH',
          eventId: activeEvent,
          organizerPublicKeyB64u: orgPub,
        ),
      );
      await south.updateProfile(
        pSouth.copyWith(
          deviceId: 'DEV-SOUTH',
          eventId: activeEvent,
          organizerPublicKeyB64u: orgPub,
        ),
      );

      // Provision mutual trusted device keys (simulating event setup provisioning)
      await dbSouth.upsertTrustedDevice(
        deviceId: 'DEV-NORTH',
        deviceName: 'North Gate',
        publicKeyB64u: north.profile.publicKeyB64u,
      );

      // North scans TKT-0001 and TKT-0002 offline
      expect((await north.processTicketScan(tkt1)).outcome, ScanOutcome.validProvisional);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect((await north.processTicketScan(tkt2)).outcome, ScanOutcome.validProvisional);

      // South independently scans TKT-0002 while air-gapped!
      expect((await south.processTicketScan(tkt2)).outcome, ScanOutcome.validProvisional);

      // North exports QR batch
      final exported = await north.exportOpticalSyncBatch();
      expect(exported, isNotNull);
      expect(exported!.recordCount, 2);

      // South imports North's QR batch -> 1 imported (TKT-0001), 1 conflict (TKT-0002)!
      final import1 = await south.importOpticalSyncBatch(exported.qrPayload);
      expect(import1.accepted, isTrue);
      expect(import1.outcome, ScanOutcome.syncConflict);
      expect(import1.importedCount, 1);
      expect(import1.conflictCount, 1);

      // Scanning exact same batch QR again -> REPLAYED_BATCH (idempotent)
      final import2 = await south.importOpticalSyncBatch(exported.qrPayload);
      expect(import2.accepted, isTrue);
      expect(import2.outcome, ScanOutcome.replayedBatch);
      expect(import2.importedCount, 0);

      // Untrusted rogue device batch must be rejected
      final rogueMap = jsonDecode(exported.qrPayload) as Map<String, dynamic>;
      rogueMap['b'] = 'QRB-ROGUE-999';
      rogueMap['d'] = 'DEV-ROGUE';
      final rogueImport = await south.importOpticalSyncBatch(jsonEncode(rogueMap));
      expect(rogueImport.accepted, isFalse);
      expect(rogueImport.outcome, ScanOutcome.untrustedDevice);

      await dbNorth.close();
      await dbSouth.close();
    } finally {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    }
  });
}
