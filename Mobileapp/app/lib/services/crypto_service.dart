import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../core/app_config.dart';
import '../models/airgate_models.dart';

class QrClassifier {
  /// Separates Registration URL QRs, Participant Ticket QRs, Staff Sync Batch QRs,
  /// and Staff Provisioning QRs so none can be mistaken for another.
  static QrPayloadKind classify(String rawPayload) {
    final trimmed = rawPayload.trim();
    if (trimmed.isEmpty) return QrPayloadKind.unknown;

    if (trimmed.startsWith('${AppConfig.protocolPrefix}|TKT|')) {
      return QrPayloadKind.participantTicket;
    }

    if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map && decoded['p'] == AppConfig.protocolPrefix) {
          final kind = decoded['t'];
          if (kind == 'SYN') return QrPayloadKind.staffSyncBatch;
          if (kind == 'PRV') return QrPayloadKind.staffProvision;
        }
      } catch (_) {
        // Fall through to unknown
      }
    }

    final uri = Uri.tryParse(trimmed);
    if (uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty) {
      final pathSegments = uri.pathSegments;
      if (pathSegments.contains('register')) {
        return QrPayloadKind.registrationUrl;
      }
    }

    return QrPayloadKind.unknown;
  }
}

class CryptoService {
  static final Ed25519 _ed25519 = Ed25519();
  static final RegExp _safeIdRe = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
  static final RegExp _safeHolderRe = RegExp(r'^[A-Za-z0-9_ .-]{1,48}$');
  static final RegExp _b64uCharsRe = RegExp(r'^[A-Za-z0-9_-]+$');

  /// URL-safe Base64 without '=' padding (matches Python `b64u_encode`).
  static String b64uEncode(List<int> bytes) {
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  /// Strict URL-safe Base64 decode rejecting non-canonical encodings.
  static Uint8List b64uDecode(String input) {
    if (input.isEmpty || !_b64uCharsRe.hasMatch(input)) {
      throw const FormatException('Invalid base64url characters');
    }
    final padLen = (4 - (input.length % 4)) % 4;
    if (padLen == 3) {
      throw const FormatException('Invalid base64url length');
    }
    final padded = input + ('=' * padLen);
    final decoded = base64Url.decode(padded);
    if (b64uEncode(decoded) != input) {
      throw const FormatException('Non-canonical base64url padding bits');
    }
    return Uint8List.fromList(decoded);
  }

  /// Generate a fresh Ed25519 signing identity for this staff device.
  Future<({String privateSeedB64u, String publicKeyB64u})>
      generateDeviceKeypair() async {
    final kp = await _ed25519.newKeyPair();
    final privBytes = await kp.extractPrivateKeyBytes();
    final pub = await kp.extractPublicKey();
    return (
      privateSeedB64u: b64uEncode(privBytes),
      publicKeyB64u: b64uEncode(pub.bytes),
    );
  }

  Future<String> publicKeyFromSeed(String privateSeedB64u) async {
    final seed = b64uDecode(privateSeedB64u);
    final kp = await _ed25519.newKeyPairFromSeed(seed);
    final pub = await kp.extractPublicKey();
    return b64uEncode(pub.bytes);
  }

  static bool _validateTicketFields(
    String eventId,
    String ticketId,
    String holderRef,
    int issuedAt,
  ) {
    if (!_safeIdRe.hasMatch(eventId)) return false;
    if (!_safeIdRe.hasMatch(ticketId)) return false;
    if (!_safeHolderRe.hasMatch(holderRef)) return false;
    if (issuedAt <= 0) return false;
    return true;
  }

  static String canonicalTicketString({
    required String eventId,
    required String ticketId,
    required String holderRef,
    required int issuedAt,
    int version = AppConfig.schemaVersion,
  }) {
    return '${AppConfig.protocolPrefix}|TKT|$version|$eventId|$ticketId|$holderRef|$issuedAt';
  }

  static String canonicalRecordString({
    required String recordId,
    required String eventId,
    required String ticketId,
    required String originDeviceId,
    required int scannedAtMs,
    required String status,
    int version = AppConfig.schemaVersion,
  }) {
    return '${AppConfig.protocolPrefix}|REC|$version|$recordId|$eventId|$ticketId|$originDeviceId|$scannedAtMs|$status';
  }

  static String canonicalSyncBatchString({
    required String eventId,
    required String batchId,
    required String exportDeviceId,
    required int exportedAtMs,
    required List<Map<String, dynamic>> records,
    int version = AppConfig.schemaVersion,
  }) {
    final encodedRecords = records
        .map((r) =>
            '${r['id']}:${r['tk']}:${r['od']}:${r['ts']}:${r['st']}:${r['sg']}')
        .join(',');
    return '${AppConfig.protocolPrefix}|SYN|$version|$eventId|$batchId|$exportDeviceId|$exportedAtMs|$encodedRecords';
  }

  Future<String> signUtf8(String privateSeedB64u, String canonicalText) async {
    final seed = b64uDecode(privateSeedB64u);
    final kp = await _ed25519.newKeyPairFromSeed(seed);
    final sig = await _ed25519.sign(utf8.encode(canonicalText), keyPair: kp);
    return b64uEncode(sig.bytes);
  }

  Future<bool> verifyUtf8({
    required String publicKeyB64u,
    required String canonicalText,
    required String signatureB64u,
  }) async {
    try {
      final pubBytes = b64uDecode(publicKeyB64u);
      final sigBytes = b64uDecode(signatureB64u);
      if (pubBytes.length != 32 || sigBytes.length != 64) {
        return false;
      }
      final publicKey =
          SimplePublicKey(pubBytes, type: KeyPairType.ed25519);
      final signature = Signature(sigBytes, publicKey: publicKey);
      return await _ed25519.verify(
        utf8.encode(canonicalText),
        signature: signature,
      );
    } catch (_) {
      return false;
    }
  }

  /// Offline tamper-evident Ed25519 ticket verification matching Python `parse_and_verify_ticket`.
  Future<TicketCryptoCheck> parseAndVerifyTicket({
    required String qrPayload,
    required String organizerPublicKeyB64u,
    String? expectedEventId,
  }) async {
    if (qrPayload.isEmpty ||
        qrPayload.contains('\n') ||
        qrPayload.contains('\r')) {
      return const TicketCryptoCheck(
        valid: false,
        outcomeCode: 'INVALID_FORMAT',
        reason: 'Empty or multiline QR code content.',
      );
    }

    final parts = qrPayload.split('|');
    if (parts.length != 8) {
      return TicketCryptoCheck(
        valid: false,
        outcomeCode: 'INVALID_FORMAT',
        reason:
            'Not a valid AIRGATE ticket QR (expected 8 fields, found ${parts.length}).',
      );
    }

    final prefix = parts[0];
    final kind = parts[1];
    final verStr = parts[2];
    final eventId = parts[3];
    final ticketId = parts[4];
    final holderRef = parts[5];
    final issuedStr = parts[6];
    final sigB64u = parts[7];

    if (prefix != AppConfig.protocolPrefix || kind != 'TKT') {
      return const TicketCryptoCheck(
        valid: false,
        outcomeCode: 'INVALID_FORMAT',
        reason: 'Unrecognized QR protocol prefix or payload type.',
      );
    }

    if (verStr != '${AppConfig.schemaVersion}') {
      return TicketCryptoCheck(
        valid: false,
        outcomeCode: 'INVALID_FORMAT',
        reason: 'Unsupported ticket schema version ($verStr).',
      );
    }

    final issuedAt = int.tryParse(issuedStr);
    if (issuedAt == null ||
        '$issuedAt' != issuedStr ||
        !_validateTicketFields(eventId, ticketId, holderRef, issuedAt)) {
      return const TicketCryptoCheck(
        valid: false,
        outcomeCode: 'INVALID_FORMAT',
        reason: 'Malformed ticket fields in QR payload.',
      );
    }

    Uint8List sigBytes;
    try {
      sigBytes = b64uDecode(sigB64u);
      if (sigBytes.length != 64) {
        return const TicketCryptoCheck(
          valid: false,
          outcomeCode: 'INVALID_FORMAT',
          reason: 'Malformed Ed25519 signature length.',
        );
      }
    } catch (_) {
      return const TicketCryptoCheck(
        valid: false,
        outcomeCode: 'INVALID_FORMAT',
        reason: 'Corrupted signature encoding.',
      );
    }

    if (organizerPublicKeyB64u.isEmpty) {
      return const TicketCryptoCheck(
        valid: false,
        outcomeCode: 'INVALID_SIGNATURE',
        reason:
            'Device has not been provisioned with the Organizer Public Key yet.',
      );
    }

    final canonical =
        '$prefix|$kind|$verStr|$eventId|$ticketId|$holderRef|$issuedStr';
    final parsed = ParsedTicket(
      version: AppConfig.schemaVersion,
      eventId: eventId,
      ticketId: ticketId,
      holderRef: holderRef,
      issuedAt: issuedAt,
      signatureB64u: sigB64u,
      canonicalPayload: canonical,
    );

    final sigOk = await verifyUtf8(
      publicKeyB64u: organizerPublicKeyB64u,
      canonicalText: canonical,
      signatureB64u: sigB64u,
    );

    if (!sigOk) {
      return TicketCryptoCheck(
        valid: false,
        outcomeCode: 'INVALID_SIGNATURE',
        reason:
            'Tamper-evident Ed25519 signature check failed. Ticket data or signature was altered or forged.',
        ticket: parsed,
      );
    }

    if (expectedEventId != null &&
        expectedEventId.isNotEmpty &&
        eventId != expectedEventId) {
      return TicketCryptoCheck(
        valid: false,
        outcomeCode: 'WRONG_EVENT',
        reason:
            'Ticket belongs to event "$eventId", not active event "$expectedEventId".',
        ticket: parsed,
      );
    }

    return TicketCryptoCheck(
      valid: true,
      outcomeCode: 'CRYPTO_VALID',
      reason: 'Authentic Ed25519 organizer signature verified offline.',
      ticket: parsed,
    );
  }
}
