import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/app_config.dart';

class LanSyncService {
  final http.Client _client;
  final Duration timeout;

  LanSyncService({
    http.Client? client,
    this.timeout = AppConfig.lanTimeout,
  }) : _client = client ?? http.Client();

  String _normalizeBase(String serverUrl) =>
      AppConfig.normalizeServerOrigin(serverUrl);

  Map<String, String> _staffHeaders(String staffAccessToken) => {
        'Content-Type': 'application/json',
        'X-Airgate-Token': staffAccessToken,
      };

  Future<Map<String, dynamic>?> checkHealth(String serverUrl) async {
    try {
      final uri = Uri.parse('${_normalizeBase(serverUrl)}/api/v1/health');
      final res = await _client.get(uri).timeout(timeout);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> registerAndProvision({
    required String serverUrl,
    required String staffAccessToken,
    required String deviceId,
    required String deviceName,
    required String publicKeyB64u,
  }) async {
    try {
      final uri =
          Uri.parse('${_normalizeBase(serverUrl)}/api/v1/devices/register');
      final res = await _client
          .post(
            uri,
            headers: _staffHeaders(staffAccessToken),
            body: jsonEncode({
              'device_id': deviceId,
              'device_name': deviceName,
              'public_key_b64u': publicKeyB64u,
            }),
          )
          .timeout(timeout);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> submitLiveScan({
    required String serverUrl,
    required String staffAccessToken,
    required String qrPayload,
    required String deviceId,
    required String recordId,
    required int scannedAtMs,
    required String recordSigB64u,
  }) async {
    try {
      final uri = Uri.parse('${_normalizeBase(serverUrl)}/api/v1/scans/submit');
      final res = await _client
          .post(
            uri,
            headers: _staffHeaders(staffAccessToken),
            body: jsonEncode({
              'qr_payload': qrPayload,
              'device_id': deviceId,
              'record_id': recordId,
              'scanned_at_ms': scannedAtMs,
              'record_sig_b64u': recordSigB64u,
            }),
          )
          .timeout(timeout);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> reconcileOfflineBatch({
    required String serverUrl,
    required String staffAccessToken,
    required Map<String, dynamic> batchPayload,
  }) async {
    try {
      final uri =
          Uri.parse('${_normalizeBase(serverUrl)}/api/v1/sync/reconcile');
      final res = await _client
          .post(
            uri,
            headers: _staffHeaders(staffAccessToken),
            body: jsonEncode(batchPayload),
          )
          .timeout(const Duration(milliseconds: 2500));
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> pullSnapshot({
    required String serverUrl,
    required String staffAccessToken,
  }) async {
    try {
      final uri =
          Uri.parse('${_normalizeBase(serverUrl)}/api/v1/attendance/snapshot');
      final res = await _client
          .get(uri, headers: _staffHeaders(staffAccessToken))
          .timeout(timeout);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> fetchAdminOverview({
    required String serverUrl,
    required String staffAccessToken,
    required String eventId,
  }) async {
    try {
      final encodedId = Uri.encodeComponent(eventId);
      final uri = Uri.parse(
        '${_normalizeBase(serverUrl)}/api/v1/admin/events/$encodedId/overview',
      );
      final res = await _client
          .get(uri, headers: _staffHeaders(staffAccessToken))
          .timeout(timeout);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> setRegistrationOpen({
    required String serverUrl,
    required String staffAccessToken,
    required String eventId,
    required bool registrationOpen,
  }) async {
    try {
      final encodedId = Uri.encodeComponent(eventId);
      final uri = Uri.parse(
        '${_normalizeBase(serverUrl)}/api/v1/admin/events/$encodedId/registration-status',
      );
      final res = await _client
          .post(
            uri,
            headers: _staffHeaders(staffAccessToken),
            body: jsonEncode({'registration_open': registrationOpen}),
          )
          .timeout(timeout);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> fetchProvisionBundle({
    required String serverUrl,
    required String staffAccessToken,
  }) async {
    try {
      final uri = Uri.parse('${_normalizeBase(serverUrl)}/api/v1/provision');
      final res = await _client
          .get(uri, headers: _staffHeaders(staffAccessToken))
          .timeout(timeout);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}
