import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ipa_auto_sign/core/bridge/rust_bridge.dart';
import 'package:ipa_auto_sign/core/services/native_bridge_service.dart';
import 'package:ipa_auto_sign/core/services/notification_service.dart';
import 'package:ipa_auto_sign/core/services/secure_session_store.dart';
import 'package:ipa_auto_sign/core/theme/app_theme.dart';
import 'package:ipa_auto_sign/features/apps/controller/apps_controller.dart';
import 'package:ipa_auto_sign/features/apps/model/tracked_app.dart';
import 'package:ipa_auto_sign/features/apps/view/apps_screen.dart';
import 'package:ipa_auto_sign/features/auth/controller/auth_controller.dart';
import 'package:ipa_auto_sign/features/auth/model/auth_state.dart';
import 'package:ipa_auto_sign/features/settings/controller/settings_controller.dart';
import 'package:ipa_auto_sign/features/settings/view/auto_refresh_screen.dart';
import 'package:ipa_auto_sign/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeSessionStore implements SessionStore {
  AppleSession? session;

  @override
  Future<void> clearSession() async => session = null;

  @override
  Future<AppleSession?> loadSession() async => session;

  @override
  Future<void> saveSession(AppleSession s) async => session = s;
}

class FakeNativeBridge implements NativeBridge {
  final _controller = StreamController<NativeLaunchEvent>.broadcast();
  bool? lastScheduledEnabled;
  int? lastEarliestSeconds;
  String? selfBundlePath;
  String? pickedFilePath;
  String? lastExportedPath;

  @override
  Stream<NativeLaunchEvent> get events => _controller.stream;

  @override
  Future<void> initializeAndConsumePending() async {}

  @override
  Future<void> scheduleBackgroundRefresh({
    required bool enabled,
    required int earliestSeconds,
  }) async {
    lastScheduledEnabled = enabled;
    lastEarliestSeconds = earliestSeconds;
  }

  @override
  Future<String?> getSelfBundlePath() async => selfBundlePath;

  @override
  Future<String?> pickFileFromFiles() async => pickedFilePath;

  @override
  Future<bool> exportFileToFiles(String sourcePath) async {
    lastExportedPath = sourcePath;
    return true;
  }

  @override
  void setBackgroundRefreshHandler(Future<bool> Function(String kind)? handler) {}

  @override
  void dispose() {
    _controller.close();
  }
}

class FakeNotifier implements AppNotifier {
  int syncCalls = 0;
  int immediateCalls = 0;
  int requestPermissionCalls = 0;
  bool permissionGranted = true;
  List<ScheduledExpiryReminder> lastScheduledReminders = const [];

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> requestPermissions() async {
    requestPermissionCalls++;
    return permissionGranted;
  }

  @override
  Future<bool> arePermissionsGranted() async => permissionGranted;

  @override
  Future<int> pendingReminderCount() async => lastScheduledReminders.length;

  @override
  Future<void> showImmediate({
    required int id,
    required String title,
    required String body,
  }) async {
    immediateCalls++;
  }

  @override
  Future<void> syncExpiryReminders({
    required List<TrackedApp> apps,
    required bool enabled,
    required int thresholdDays,
    DateTime? now,
  }) async {
    syncCalls++;
    lastScheduledReminders = enabled
        ? buildExpiryReminderSchedule(
            apps: apps,
            thresholdDays: thresholdDays,
            now: now ?? DateTime.now(),
          )
        : const [];
  }
}

class FakeSignerBackend implements SignerBackend {
  FakeSignerBackend({required this.now, List<TrackedApp>? initialApps})
    : apps = List.of(initialApps ?? const []);

  final DateTime now;
  final List<TrackedApp> apps;
  final List<String> refreshedAppIds = [];
  bool failWithAuthExpired = false;

  @override
  Future<void> init() async {}

  @override
  Future<OperationProgress> getProgress() async => const OperationProgress.idle();

  @override
  Future<List<TrackedApp>> listApps(String dataDir) async => List.of(apps);

  @override
  Future<List<TrackedApp>> removeApp(String dataDir, String appId) async {
    apps.removeWhere((a) => a.id == appId);
    return List.of(apps);
  }

  @override
  Future<List<TrackedApp>> setAutoRefresh(
    String dataDir,
    String appId,
    bool enabled,
  ) async {
    final idx = apps.indexWhere((a) => a.id == appId);
    if (idx != -1) {
      final old = apps[idx];
      apps[idx] = TrackedApp(
        id: old.id,
        name: old.name,
        originalBundleId: old.originalBundleId,
        signedBundleId: old.signedBundleId,
        version: old.version,
        ipaPath: old.ipaPath,
        iconPath: old.iconPath,
        signedAtEpoch: old.signedAtEpoch,
        expiresAtEpoch: old.expiresAtEpoch,
        teamId: old.teamId,
        profileUuid: old.profileUuid,
        autoRefreshEnabled: enabled,
      );
    }
    return List.of(apps);
  }

  @override
  Future<IpaMetadata> inspectIpa(String ipaPath) async => const IpaMetadata(
    name: 'External Tool',
    bundleId: 'com.ext.tool',
    version: '3.0.1',
  );

  @override
  Future<PairingSummary> importPairing(String dataDir, String sourcePath) async {
    return const PairingSummary(
      udid: 'UDID-TEST',
      hostId: 'HOST-1',
      wifiMacAddress: '00:11:22:33:44:55',
      path: '/tmp/pairing',
    );
  }

  @override
  Future<DeviceStatus> checkDevice(String dataDir, String vpnIp) async {
    return const DeviceStatus(
      connected: true,
      deviceName: 'iPhone 16 Pro',
      udid: 'UDID-TEST',
      pairingValid: true,
    );
  }

  @override
  Future<List<TrackedApp>> syncExpirations(String dataDir, String vpnIp) async {
    return List.of(apps);
  }

  @override
  Future<void> authStart({
    required String dataDir,
    required String email,
    required String password,
    required String anisetteUrl,
  }) async {}

  @override
  Future<AuthPollResult> authPoll() async =>
      const AuthPollResult(state: 'idle');

  @override
  Future<void> authSubmit2fa({
    required String action,
    String? code,
    int? phoneId,
  }) async {}

  @override
  Future<TrackedApp> installIpa({
    required String dataDir,
    required String ipaPath,
    required String email,
    required String spdBase64,
    String? password,
    required String vpnIp,
    required String anisetteUrl,
    required bool reuseMainExtensions,
  }) async {
    final nowEpoch = now.millisecondsSinceEpoch ~/ 1000;
    final app = TrackedApp(
      id: 'ext-${apps.length + 1}',
      name: 'External Tool',
      originalBundleId: 'com.ext.tool',
      signedBundleId: 'com.ext.tool.TEAM1',
      version: '3.0.1',
      ipaPath: ipaPath,
      signedAtEpoch: nowEpoch,
      expiresAtEpoch: nowEpoch + 7 * 86400,
      teamId: 'TEAM1',
      autoRefreshEnabled: true,
    );
    apps.add(app);
    return app;
  }

  @override
  Future<TrackedApp> refreshApp({
    required String dataDir,
    required String appId,
    required String email,
    required String spdBase64,
    String? password,
    required String vpnIp,
    required String anisetteUrl,
    required bool reuseMainExtensions,
  }) async {
    if (failWithAuthExpired) {
      throw const BackendException('Phiên hết hạn', code: 'AUTH_EXPIRED');
    }
    refreshedAppIds.add(appId);
    final idx = apps.indexWhere((a) => a.id == appId);
    final nowEpoch = now.millisecondsSinceEpoch ~/ 1000;
    final old = apps[idx];
    final renewed = TrackedApp(
      id: old.id,
      name: old.name,
      originalBundleId: old.originalBundleId,
      signedBundleId: old.signedBundleId,
      version: old.version,
      ipaPath: old.ipaPath,
      signedAtEpoch: nowEpoch,
      expiresAtEpoch: nowEpoch + 7 * 86400,
      teamId: old.teamId,
      autoRefreshEnabled: old.autoRefreshEnabled,
      isSelfApp: old.isSelfApp,
    );
    apps[idx] = renewed;
    return renewed;
  }

  @override
  Future<RefreshSummary> refreshAll({
    required String dataDir,
    required String email,
    required String spdBase64,
    String? password,
    required String vpnIp,
    required String anisetteUrl,
    required int thresholdDays,
    required bool forceAll,
    required bool reuseMainExtensions,
  }) async {
    final nowEpoch = now.millisecondsSinceEpoch ~/ 1000;
    final refreshed = <String>[];
    final skipped = <String>[];
    for (var i = 0; i < apps.length; i++) {
      final a = apps[i];
      if (forceAll || (a.autoRefreshEnabled && a.needsRefresh(now, thresholdDays))) {
        apps[i] = TrackedApp(
          id: a.id,
          name: a.name,
          originalBundleId: a.originalBundleId,
          signedBundleId: a.signedBundleId,
          version: a.version,
          ipaPath: a.ipaPath,
          signedAtEpoch: nowEpoch,
          expiresAtEpoch: nowEpoch + 7 * 86400,
          teamId: a.teamId,
          autoRefreshEnabled: a.autoRefreshEnabled,
          isSelfApp: a.isSelfApp,
        );
        refreshed.add(a.id);
      } else {
        skipped.add(a.id);
      }
    }
    return RefreshSummary(
      refreshedIds: refreshed,
      failed: const [],
      skippedIds: skipped,
    );
  }

  SelfAppSyncResult? mockSelfSync;

  @override
  Future<SelfAppSyncResult> syncSelfApp(String dataDir, String bundlePath) async {
    if (mockSelfSync != null) {
      if (mockSelfSync!.selfApp != null &&
          !apps.any((a) => a.id == mockSelfSync!.selfApp!.id)) {
        apps.insert(0, mockSelfSync!.selfApp!);
      }
      return mockSelfSync!;
    }
    return const SelfAppSyncResult();
  }

  @override
  Future<ExportedAccountResult> exportAccount({
    required String dataDir,
    required String email,
    required String firstName,
    required String lastName,
    required String teamId,
    required String teamName,
    String? accountLabel,
    required String spdBase64,
    String? password,
    required String anisetteUrl,
    String? passphrase,
    required bool includePairing,
  }) async {
    return ExportedAccountResult(
      filePath: '$dataDir/exports/ngodoan847_gmail_com_JQ6JM9Z53G.ipasignaccount',
      fileName: 'ngodoan847_gmail_com_JQ6JM9Z53G.ipasignaccount',
      accountLabel: accountLabel ?? '$email ($teamId)',
      encrypted: passphrase != null && passphrase.isNotEmpty,
      includesPairing: includePairing,
    );
  }

  @override
  Future<AccountFilePreview> inspectAccountFile(String filePath) async {
    return AccountFilePreview(
      accountLabel: 'Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)',
      email: 'ngodoan847@gmail.com',
      teamId: 'JQ6JM9Z53G',
      teamName: 'Ngo Doan',
      exportedAtEpoch: now.millisecondsSinceEpoch ~/ 1000,
      encrypted: false,
      includesPairing: true,
    );
  }

  @override
  Future<ImportedAccountResult> importAccount({
    required String dataDir,
    required String filePath,
    String? passphrase,
  }) async {
    return const ImportedAccountResult(
      session: AppleSession(
        email: 'ngodoan847@gmail.com',
        firstName: 'Ngo',
        lastName: 'Doan',
        teamId: 'JQ6JM9Z53G',
        teamName: 'Ngo Doan',
        spdBase64: 'cmVzdG9yZWQ=',
        accountLabel: 'Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)',
      ),
      accountLabel: 'Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)',
      anisetteUrl: 'https://ani.iloader.app',
      restoredPairingJson: {
        'udid': 'UDID-RESTORED',
        'hostId': 'HOST-RESTORED',
        'wifiMacAddress': '00:11:22:33:44:55',
        'path': '/tmp/pairing',
      },
    );
  }
}

void main() {
  final fixedNow = DateTime.utc(2026, 11, 25, 12, 0, 0);
  int epochPlusDays(int days) =>
      fixedNow.add(Duration(days: days)).millisecondsSinceEpoch ~/ 1000;

  Future<
    ({
      AppsController apps,
      AuthController auth,
      SettingsController settings,
      FakeSignerBackend backend,
      FakeNativeBridge nativeBridge,
      FakeNotifier notifier,
    })
  >
  createHarness({List<TrackedApp> initialApps = const []}) async {
    SharedPreferences.setMockInitialValues({
      'settings.pairing_file_name': 'iphone.mobiledevicepairing',
      'settings.pairing_udid': 'UDID-TEST',
    });
    final prefs = await SharedPreferences.getInstance();
    final backend = FakeSignerBackend(now: fixedNow, initialApps: initialApps);
    final sessionStore = FakeSessionStore()
      ..session = const AppleSession(
        email: 'dev@apple.example',
        firstName: 'Dev',
        lastName: 'User',
        teamId: 'TEAM1',
        teamName: 'Personal Team',
        spdBase64: 'c3Bk',
      );
    final nativeBridge = FakeNativeBridge();
    final notifier = FakeNotifier();

    final settings = SettingsController(backend: backend, prefs: prefs);
    await settings.load();

    final auth = AuthController(backend: backend, sessionStore: sessionStore);
    await auth.loadSession();

    final apps = AppsController(
      backend: backend,
      authController: auth,
      settingsController: settings,
      nativeBridge: nativeBridge,
      notifier: notifier,
      getDataDir: () async => '/tmp/ipa_auto_sign_test',
      nowProvider: () => fixedNow,
    );
    await apps.initialize();

    return (
      apps: apps,
      auth: auth,
      settings: settings,
      backend: backend,
      nativeBridge: nativeBridge,
      notifier: notifier,
    );
  }

  test('installs external IPA and runs threshold-based auto refresh', () async {
    final soonApp = TrackedApp(
      id: 'app-soon',
      name: 'SideStore',
      originalBundleId: 'com.SideStore.SideStore',
      signedBundleId: 'com.SideStore.SideStore.TEAM1',
      version: '0.6',
      ipaPath: '/tmp/sidestore.ipa',
      signedAtEpoch: epochPlusDays(-6),
      expiresAtEpoch: epochPlusDays(1),
      teamId: 'TEAM1',
      autoRefreshEnabled: true,
    );

    final h = await createHarness(initialApps: [soonApp]);
    final installed = await h.apps.installIpa('/tmp/external.ipa');
    expect(installed, isNotNull);
    expect(h.apps.apps.length, 2);

    final summary = await h.apps.refreshAll(forceAll: false, isBackground: true);
    expect(summary, isNotNull);
    expect(summary!.refreshedIds, ['app-soon']);
    expect(summary.skippedIds, [installed!.id]);
    expect(h.notifier.immediateCalls, 1);

    h.apps.dispose();
    h.auth.dispose();
    h.settings.dispose();
    h.nativeBridge.dispose();
  });

  test('AUTH_EXPIRED clears persisted Apple session', () async {
    final app = TrackedApp(
      id: 'app-1',
      name: 'Retro',
      originalBundleId: 'com.example.retro',
      signedBundleId: 'com.example.retro.TEAM1',
      version: '1.0',
      ipaPath: '/tmp/retro.ipa',
      signedAtEpoch: epochPlusDays(-5),
      expiresAtEpoch: epochPlusDays(2),
      teamId: 'TEAM1',
      autoRefreshEnabled: true,
    );

    final h = await createHarness(initialApps: [app]);
    h.backend.failWithAuthExpired = true;

    final result = await h.apps.refreshApp('app-1');
    expect(result, isNull);
    expect(h.auth.isSignedIn, isFalse);

    h.apps.dispose();
    h.auth.dispose();
    h.settings.dispose();
    h.nativeBridge.dispose();
  });

  testWidgets('tapping remaining days badge immediately resigns app to 7 ngày', (
    tester,
  ) async {
    final expiringApp = TrackedApp(
      id: 'badge-target',
      name: 'YoutubeMod',
      originalBundleId: 'com.example.yt',
      signedBundleId: 'com.example.yt.TEAM1',
      version: '19.0',
      ipaPath: '/tmp/yt.ipa',
      signedAtEpoch: epochPlusDays(-5),
      expiresAtEpoch: epochPlusDays(2),
      teamId: 'TEAM1',
      autoRefreshEnabled: true,
    );

    final h = await createHarness(initialApps: [expiringApp]);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: AppsScreen(
          appsController: h.apps,
          authController: h.auth,
          settingsController: h.settings,
          getDataDir: () async => '/tmp/ipa_auto_sign_test',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('YoutubeMod'), findsOneWidget);
    expect(find.text('2 ngày'), findsOneWidget);

    await tester.tap(find.byKey(const Key('expiry-badge-badge-target')));
    await tester.pumpAndSettle();

    expect(h.backend.refreshedAppIds, ['badge-target']);
    expect(find.text('7 ngày'), findsOneWidget);

    h.apps.dispose();
    h.auth.dispose();
    h.settings.dispose();
    h.nativeBridge.dispose();
  });

  testWidgets('syncs self IPA Auto Sign card with remaining days and 1-tap refresh', (
    tester,
  ) async {
    final selfApp = TrackedApp(
      id: 'self-ipa-auto-sign',
      name: 'IPA Auto Sign',
      originalBundleId: 'com.ndk.ipa_auto_sign',
      signedBundleId: 'com.ndk.ipa_auto_sign.JQ6JM9Z53G',
      version: '1.0.0',
      ipaPath: '/tmp/self_app.ipa',
      signedAtEpoch: epochPlusDays(-5),
      expiresAtEpoch: epochPlusDays(2),
      teamId: 'JQ6JM9Z53G',
      autoRefreshEnabled: true,
      isSelfApp: true,
    );

    final h = await createHarness();
    h.nativeBridge.selfBundlePath = '/var/containers/Bundle/Application/Runner.app';
    h.backend.mockSelfSync = SelfAppSyncResult(
      selfApp: selfApp,
      installedIdentityJson: {
        'accountLabel': 'Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)',
        'email': 'ngodoan847@gmail.com',
        'teamId': 'JQ6JM9Z53G',
        'teamName': 'Ngo Doan',
        'certificateTag': 'JQ6JM9Z53G',
        'expiresAtEpoch': epochPlusDays(2),
      },
    );

    await h.apps.syncSelfAppOnly();
    expect(h.auth.installedIdentity?.email, 'ngodoan847@gmail.com');

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: AppsScreen(
          appsController: h.apps,
          authController: h.auth,
          settingsController: h.settings,
          getDataDir: () async => '/tmp/ipa_auto_sign_test',
          nativeBridge: h.nativeBridge,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Ứng dụng này'), findsOneWidget);
    expect(find.text('2 ngày'), findsOneWidget);

    await tester.tap(find.byKey(const Key('expiry-badge-self-ipa-auto-sign')));
    await tester.pumpAndSettle();

    expect(h.backend.refreshedAppIds, ['self-ipa-auto-sign']);
    expect(find.text('7 ngày'), findsOneWidget);

    h.apps.dispose();
    h.auth.dispose();
    h.settings.dispose();
    h.nativeBridge.dispose();
  });

  test('exports and imports Apple Development account file without Apple ID re-login', () async {
    final h = await createHarness();
    final exported = await h.auth.exportAccountFile(
      dataDir: '/tmp/ipa_auto_sign_test',
      anisetteUrl: 'https://ani.iloader.app',
      passphrase: 'pass',
      includePairing: true,
    );
    expect(exported.encrypted, isTrue);

    await h.auth.signOut();
    expect(h.auth.isSignedIn, isFalse);

    final preview = await h.auth.inspectAccountFile(exported.filePath);
    expect(preview.email, 'ngodoan847@gmail.com');
    expect(preview.teamId, 'JQ6JM9Z53G');

    final imported = await h.auth.importAccountFile(
      dataDir: '/tmp/ipa_auto_sign_test',
      filePath: exported.filePath,
    );
    expect(h.auth.isSignedIn, isTrue);
    expect(h.auth.session?.email, 'ngodoan847@gmail.com');
    expect(h.auth.session?.teamId, 'JQ6JM9Z53G');
    expect(imported.accountLabel, contains('JQ6JM9Z53G'));

    h.apps.dispose();
    h.auth.dispose();
    h.settings.dispose();
    h.nativeBridge.dispose();
  });

  test('installs presigned Xcode IPA directly without Apple ID session', () async {
    final h = await createHarness();
    await h.auth.signOut();
    expect(h.auth.isSignedIn, isFalse);

    final installed = await h.apps.installIpa('/tmp/K_Gallery.ipa');
    expect(installed, isNotNull);
    expect(h.apps.apps.length, 1);
    expect(h.apps.lastError, isNull);

    h.apps.dispose();
    h.auth.dispose();
    h.settings.dispose();
    h.nativeBridge.dispose();
  });

  testWidgets('requests notification permissions on boot when enabled by default', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final backend = FakeSignerBackend(now: fixedNow);
    final sessionStore = FakeSessionStore();
    final nativeBridge = FakeNativeBridge();
    final notifier = FakeNotifier();

    await tester.pumpWidget(
      IpaAutoSignApp(
        backend: backend,
        sessionStore: sessionStore,
        nativeBridge: nativeBridge,
        notifier: notifier,
        getDataDir: () async => '/tmp/ipa_auto_sign_test',
        nowProvider: () => fixedNow,
      ),
    );
    await tester.pumpAndSettle();

    expect(notifier.requestPermissionCalls, 1);
  });

  testWidgets('AppsScreen displays expiry warning banner and triggers refresh', (
    tester,
  ) async {
    final expiredApp = TrackedApp(
      id: 'exp-app',
      name: 'OldApp',
      originalBundleId: 'com.example.old',
      signedBundleId: 'com.example.old.TEAM1',
      version: '1.0',
      ipaPath: '/tmp/old.ipa',
      signedAtEpoch: epochPlusDays(-8),
      expiresAtEpoch: epochPlusDays(-1),
      teamId: 'TEAM1',
      autoRefreshEnabled: true,
    );

    final h = await createHarness(initialApps: [expiredApp]);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: AppsScreen(
          appsController: h.apps,
          authController: h.auth,
          settingsController: h.settings,
          getDataDir: () async => '/tmp/ipa_auto_sign_test',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('expiry-warning-banner')), findsOneWidget);
    expect(find.textContaining('đã hết hạn chữ ký'), findsOneWidget);

    await tester.tap(find.byKey(const Key('expiry-warning-refresh-button')));
    await tester.pumpAndSettle();

    expect(h.backend.refreshedAppIds, ['exp-app']);
    expect(find.byKey(const Key('expiry-warning-banner')), findsNothing);

    h.apps.dispose();
    h.auth.dispose();
    h.settings.dispose();
    h.nativeBridge.dispose();
  });

  testWidgets('AutoRefreshScreen shows permission warning when denied and status when granted', (
    tester,
  ) async {
    final app = TrackedApp(
      id: 'app-7d',
      name: 'Delta',
      originalBundleId: 'com.example.delta',
      signedBundleId: 'com.example.delta.TEAM1',
      version: '1.0',
      ipaPath: '/tmp/delta.ipa',
      signedAtEpoch: epochPlusDays(0),
      expiresAtEpoch: epochPlusDays(7),
      teamId: 'TEAM1',
      autoRefreshEnabled: true,
    );

    final h = await createHarness(initialApps: [app]);
    h.notifier.permissionGranted = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: AutoRefreshScreen(
          settingsController: h.settings,
          appsController: h.apps,
          notifier: h.notifier,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('notification-permission-warning')), findsOneWidget);
    expect(find.byKey(const Key('notification-status-row')), findsNothing);

    // Simulate user granting permission on tap
    h.notifier.permissionGranted = true;
    await tester.tap(find.byKey(const Key('grant-notification-permission-button')));
    await tester.pumpAndSettle();

    expect(h.notifier.requestPermissionCalls, 1);
    expect(find.byKey(const Key('notification-permission-warning')), findsNothing);
    expect(find.byKey(const Key('notification-status-row')), findsOneWidget);
    expect(find.text('Đã lên lịch 5 thông báo nhắc hạn'), findsOneWidget);

    await tester.tap(find.byKey(const Key('test-notification-button')));
    await tester.pumpAndSettle();
    expect(h.notifier.immediateCalls, 1);

    h.apps.dispose();
    h.auth.dispose();
    h.settings.dispose();
    h.nativeBridge.dispose();
  });
}
