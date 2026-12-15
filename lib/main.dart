import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'core/bridge/rust_bridge.dart';
import 'core/services/native_bridge_service.dart';
import 'core/services/notification_service.dart';
import 'core/services/secure_session_store.dart';
import 'core/theme/app_theme.dart';
import 'features/apps/controller/apps_controller.dart';
import 'features/apps/view/apps_screen.dart';
import 'features/auth/controller/auth_controller.dart';
import 'features/auth/view/account_backup_dialogs.dart';
import 'features/settings/controller/settings_controller.dart';
import 'features/settings/view/auto_refresh_screen.dart';
import 'features/settings/view/settings_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const IpaAutoSignApp());
}

Future<String> defaultDataDir() async {
  final dir = await getApplicationSupportDirectory();
  final dataDir = Directory('${dir.path}/ipa_auto_sign');
  if (!await dataDir.exists()) {
    await dataDir.create(recursive: true);
  }
  return dataDir.path;
}

class IpaAutoSignApp extends StatefulWidget {
  const IpaAutoSignApp({
    super.key,
    this.backend,
    this.sessionStore,
    this.nativeBridge,
    this.notifier,
    this.getDataDir,
    this.nowProvider,
  });

  final SignerBackend? backend;
  final SessionStore? sessionStore;
  final NativeBridge? nativeBridge;
  final AppNotifier? notifier;
  final Future<String> Function()? getDataDir;
  final DateTime Function()? nowProvider;

  @override
  State<IpaAutoSignApp> createState() => _IpaAutoSignAppState();
}

class _IpaAutoSignAppState extends State<IpaAutoSignApp> {
  late final SignerBackend _backend;
  late final SessionStore _sessionStore;
  late final NativeBridge _nativeBridge;
  late final AppNotifier _notifier;
  late final Future<String> Function() _getDataDir;

  late final SettingsController _settingsController;
  late final AuthController _authController;
  late final AppsController _appsController;

  @override
  void initState() {
    super.initState();
    _backend = widget.backend ?? FfiSignerBackend();
    _sessionStore = widget.sessionStore ?? SecureSessionStore();
    _nativeBridge = widget.nativeBridge ?? NativeBridgeService();
    _notifier = widget.notifier ?? LocalNotificationService();
    _getDataDir = widget.getDataDir ?? defaultDataDir;

    _settingsController = SettingsController(backend: _backend);
    _authController = AuthController(
      backend: _backend,
      sessionStore: _sessionStore,
    );
    _appsController = AppsController(
      backend: _backend,
      authController: _authController,
      settingsController: _settingsController,
      nativeBridge: _nativeBridge,
      notifier: _notifier,
      getDataDir: _getDataDir,
      nowProvider: widget.nowProvider,
    );

    _boot();
  }

  Future<void> _boot() async {
    await _notifier.initialize();
    await _settingsController.load();
    if (_settingsController.settings.notificationsEnabled) {
      await _notifier.requestPermissions();
    }
    await _authController.loadSession();
    await _appsController.initialize();
    _nativeBridge.setBackgroundRefreshHandler((_) async {
      final summary = await _appsController.refreshAll(
        forceAll: false,
        isBackground: true,
      );
      return summary != null && summary.failed.isEmpty;
    });
    await _nativeBridge.initializeAndConsumePending();
  }

  @override
  void dispose() {
    _appsController.dispose();
    _authController.dispose();
    _settingsController.dispose();
    _nativeBridge.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'IPA Auto Sign',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      themeMode: ThemeMode.system,
      home: HomeShell(
        appsController: _appsController,
        authController: _authController,
        settingsController: _settingsController,
        nativeBridge: _nativeBridge,
        notifier: _notifier,
        getDataDir: _getDataDir,
      ),
    );
  }
}

class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    required this.appsController,
    required this.authController,
    required this.settingsController,
    required this.nativeBridge,
    required this.notifier,
    required this.getDataDir,
  });

  final AppsController appsController;
  final AuthController authController;
  final SettingsController settingsController;
  final NativeBridge nativeBridge;
  final AppNotifier notifier;
  final Future<String> Function() getDataDir;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> with WidgetsBindingObserver {
  int _tabIndex = 0;
  StreamSubscription<NativeLaunchEvent>? _eventSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _eventSub = widget.nativeBridge.events.listen(_handleNativeEvent);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.appsController.syncSelfAppOnly();
    }
  }

  Future<void> _handleNativeEvent(NativeLaunchEvent event) async {
    if (!mounted) return;
    switch (event) {
      case UrlActionEvent(:final action, :final bundleId):
        setState(() => _tabIndex = 0);
        if (action == 'refresh-all') {
          await widget.appsController.refreshAll(forceAll: true);
        } else if (action == 'refresh' && bundleId != null) {
          final target = widget.appsController.apps.where(
            (a) =>
                a.originalBundleId == bundleId || a.signedBundleId == bundleId,
          );
          if (target.isNotEmpty) {
            await widget.appsController.refreshApp(target.first.id);
          }
        }
        break;

      case IncomingFileEvent(:final path):
        final lower = path.toLowerCase();
        if (lower.endsWith('.mobiledevicepairing')) {
          final dir = await widget.getDataDir();
          await widget.settingsController.importPairingFile(
            dataDir: dir,
            sourcePath: path,
          );
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Đã import Pairing File thành công.')),
            );
          }
        } else if (lower.endsWith('.ipasignaccount')) {
          await showImportAccountFlow(
            context: context,
            authController: widget.authController,
            settingsController: widget.settingsController,
            nativeBridge: widget.nativeBridge,
            getDataDir: widget.getDataDir,
            presetFilePath: path,
          );
        } else if (lower.endsWith('.ipa')) {
          setState(() => _tabIndex = 0);
          await AppsScreen.inspectAndConfirmInstall(
            context: context,
            ipaPath: path,
            appsController: widget.appsController,
          );
        }
        break;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _eventSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _tabIndex,
        children: [
          AppsScreen(
            appsController: widget.appsController,
            authController: widget.authController,
            settingsController: widget.settingsController,
            getDataDir: widget.getDataDir,
            nativeBridge: widget.nativeBridge,
          ),
          AutoRefreshScreen(
            settingsController: widget.settingsController,
            appsController: widget.appsController,
            notifier: widget.notifier,
          ),
          SettingsScreen(
            settingsController: widget.settingsController,
            authController: widget.authController,
            appsController: widget.appsController,
            getDataDir: widget.getDataDir,
            nativeBridge: widget.nativeBridge,
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (idx) => setState(() => _tabIndex = idx),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.apps_outlined),
            selectedIcon: Icon(Icons.apps_rounded),
            label: 'Ứng dụng',
          ),
          NavigationDestination(
            icon: Icon(Icons.autorenew_outlined),
            selectedIcon: Icon(Icons.autorenew_rounded),
            label: 'Tự động',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings_rounded),
            label: 'Cài đặt',
          ),
        ],
      ),
    );
  }
}
