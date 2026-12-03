import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'core/app_config.dart';
import 'screens/admin_event_screen.dart';
import 'screens/history_screen.dart';
import 'screens/scanner_screen.dart';
import 'screens/setup_settings_screen.dart';
import 'screens/sync_screen.dart';
import 'services/crypto_service.dart';
import 'services/lan_sync_service.dart';
import 'services/local_db_service.dart';
import 'services/scan_engine.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  final crypto = CryptoService();
  final localDb = LocalDbService(crypto: crypto);
  final lanSync = LanSyncService();
  final engine = ScanEngine(
    crypto: crypto,
    localDb: localDb,
    lanSync: lanSync,
  );
  await engine.initialize();
  engine.probeAndSyncWithLan();

  runApp(AirgateApp(engine: engine));
}

class AirgateApp extends StatefulWidget {
  final ScanEngine engine;

  const AirgateApp({super.key, required this.engine});

  @override
  State<AirgateApp> createState() => _AirgateAppState();
}

class _AirgateAppState extends State<AirgateApp> {
  int _selectedIndex = 0;

  void _notifyStateChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final screens = <Widget>[
      ScannerScreen(
        engine: widget.engine,
        onStateChanged: _notifyStateChanged,
        onOpenSetup: () => setState(() => _selectedIndex = 4),
        onOpenSync: () => setState(() => _selectedIndex = 2),
      ),
      AdminEventScreen(
        engine: widget.engine,
        onStateChanged: _notifyStateChanged,
      ),
      SyncScreen(
        engine: widget.engine,
        onStateChanged: _notifyStateChanged,
      ),
      HistoryScreen(engine: widget.engine),
      SetupSettingsScreen(
        engine: widget.engine,
        onStateChanged: _notifyStateChanged,
      ),
    ];

    return MaterialApp(
      title: AppConfig.appName,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorSchemeSeed: const Color(0xFF3B82F6),
        scaffoldBackgroundColor: const Color(0xFF0B1120),
      ),
      home: Scaffold(
        appBar: AppBar(
          backgroundColor: const Color(0xFF0F172A),
          title: Row(
            children: [
              const Icon(Icons.verified_user_rounded, color: Color(0xFF3B82F6)),
              const SizedBox(width: 8),
              Text(
                '${AppConfig.appName} • ${widget.engine.profile.eventName}',
                style: const TextStyle(
                  fontWeight: FontWeight.w900,
                  fontSize: 17,
                  letterSpacing: 0.4,
                ),
              ),
            ],
          ),
        ),
        body: SafeArea(child: screens[_selectedIndex]),
        bottomNavigationBar: NavigationBar(
          selectedIndex: _selectedIndex,
          onDestinationSelected: (idx) => setState(() => _selectedIndex = idx),
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.qr_code_scanner_rounded),
              label: 'Scan',
            ),
            NavigationDestination(
              icon: Icon(Icons.event_available_rounded),
              label: 'CCS Summit',
            ),
            NavigationDestination(
              icon: Icon(Icons.sync_alt_rounded),
              label: 'Sync',
            ),
            NavigationDestination(
              icon: Icon(Icons.history_rounded),
              label: 'History',
            ),
            NavigationDestination(
              icon: Icon(Icons.tune_rounded),
              label: 'Setup',
            ),
          ],
        ),
      ),
    );
  }
}
