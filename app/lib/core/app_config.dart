class AppConfig {
  /// Working product name; configurable in one place.
  static const String appName = 'AIRGATE';
  static const String appTagline = 'Offline-First Cryptographic Access Control';

  static const String protocolPrefix = 'AG1';
  static const int schemaVersion = 1;

  /// Short LAN timeout so offline fallback never stalls camera scanning.
  static const Duration lanTimeout = Duration(milliseconds: 1400);

  /// Conservative default QR batch size (5–10 records) for fast optical camera locks.
  static const int defaultSyncBatchSize = 6;

  /// Rapid scan anomaly threshold.
  static const int rapidScanWindowMs = 750;

  /// Predefined canonical mock event for both Flutter and Web clients.
  static const String defaultEventId = 'CCS-SUMMIT';
  static const String defaultEventName = 'CCS Summit';
  static const String defaultEventOrganizer = 'College of Computer Studies';
  static const String defaultEventVenue = 'QCU Main Auditorium';
  static const String defaultEventDescription =
      'College of Computer Studies Annual Innovation & Systems Engineering Summit.';

  /// Configurable initial organizer LAN endpoint (editable at runtime in Setup/Admin).
  static const String defaultServerUrl = 'http://192.168.14.60:8000';

  /// Default prototype staff/admin access key (editable at runtime in Setup).
  static const String defaultStaffAccessToken = 'airgate-ccs-2026';

  static String normalizeServerOrigin(String serverUrl) {
    var trimmed = serverUrl.trim();
    if (trimmed.isEmpty) {
      trimmed = defaultServerUrl;
    }
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      trimmed = 'http://$trimmed';
    }
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  static String buildRegistrationUrl({
    required String serverUrl,
    required String eventId,
  }) {
    final origin = normalizeServerOrigin(serverUrl);
    return '$origin/register/${Uri.encodeComponent(eventId)}';
  }
}
