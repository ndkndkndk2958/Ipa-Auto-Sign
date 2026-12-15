import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/bridge/rust_bridge.dart';
import '../../../core/services/native_bridge_service.dart';
import '../../../core/services/notification_service.dart';
import '../../auth/controller/auth_controller.dart';
import '../../auth/model/auth_state.dart';
import '../../settings/controller/settings_controller.dart';
import '../model/tracked_app.dart';

class AppsController extends ChangeNotifier {
  AppsController({
    required SignerBackend backend,
    required AuthController authController,
    required SettingsController settingsController,
    required NativeBridge nativeBridge,
    required AppNotifier notifier,
    required Future<String> Function() getDataDir,
    DateTime Function()? nowProvider,
  }) : _backend = backend,
       _auth = authController,
       _settings = settingsController,
       _nativeBridge = nativeBridge,
       _notifier = notifier,
       _getDataDir = getDataDir,
       _nowProvider = nowProvider ?? DateTime.now;

  final SignerBackend _backend;
  final AuthController _auth;
  final SettingsController _settings;
  final NativeBridge _nativeBridge;
  final AppNotifier _notifier;
  final Future<String> Function() _getDataDir;
  final DateTime Function() _nowProvider;

  List<TrackedApp> _apps = const [];
  List<TrackedApp> get apps => _apps;

  TrackedApp? get selfApp {
    for (final app in _apps) {
      if (app.isSelfApp) return app;
    }
    return null;
  }

  List<TrackedApp> get externalApps =>
      _apps.where((app) => !app.isSelfApp).toList();

  DeviceStatus? _deviceStatus;
  DeviceStatus? get deviceStatus => _deviceStatus;

  OperationProgress _progress = const OperationProgress.idle();
  OperationProgress get progress => _progress;

  bool _isBusy = false;
  bool get isBusy => _isBusy;

  bool _isLoading = false;
  bool get isLoading => _isLoading;

  String? _activeAppId;
  String? get activeAppId => _activeAppId;

  String? _lastError;
  String? get lastError => _lastError;

  String? _lastSuccess;
  String? get lastSuccess => _lastSuccess;

  Timer? _progressTimer;
  Timer? _countdownTicker;
  String? _cachedDataDir;

  DateTime get now => _nowProvider();

  Future<String> _dataDir() async {
    return _cachedDataDir ??= await _getDataDir();
  }

  Future<void> initialize() async {
    _isLoading = true;
    notifyListeners();
    try {
      await _backend.init();
      await _syncSelfAppInternal();
      await loadApps();
      _startCountdownTicker();
      await _syncSchedules();
    } catch (e) {
      _lastError = e.toString();
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> syncSelfAppOnly() async {
    await _syncSelfAppInternal();
    await loadApps();
    await _syncSchedules();
  }

  Future<void> _syncSelfAppInternal() async {
    try {
      final bundlePath = await _nativeBridge.getSelfBundlePath();
      if (bundlePath == null || bundlePath.isEmpty) return;
      final dir = await _dataDir();
      final res = await _backend.syncSelfApp(dir, bundlePath);
      final idJson = res.installedIdentityJson;
      if (idJson != null) {
        _auth.setInstalledIdentity(InstalledDevIdentity.fromJson(idJson));
      }
    } catch (_) {
      // Non-fatal on environments without embedded.mobileprovision (e.g. simulator).
    }
  }

  void _startCountdownTicker() {
    _countdownTicker?.cancel();
    _countdownTicker = Timer.periodic(const Duration(minutes: 1), (_) {
      notifyListeners();
    });
  }

  Future<void> loadApps() async {
    final dir = await _dataDir();
    _apps = await _backend.listApps(dir);
    notifyListeners();
  }

  Future<DeviceStatus> checkDevice() async {
    final dir = await _dataDir();
    final status = await _backend.checkDevice(dir, _settings.settings.vpnIp);
    _deviceStatus = status;
    notifyListeners();
    return status;
  }

  Future<void> syncFromDevice() async {
    if (_isBusy) return;
    _lastError = null;
    notifyListeners();

    final dir = await _dataDir();
    final status = await _backend.checkDevice(dir, _settings.settings.vpnIp);
    _deviceStatus = status;
    if (!status.connected) {
      _lastError = status.error;
      notifyListeners();
      return;
    }

    try {
      _apps = await _backend.syncExpirations(dir, _settings.settings.vpnIp);
      await _syncSchedules();
    } catch (e) {
      _lastError = e.toString();
    }
    notifyListeners();
  }

  Future<IpaMetadata> inspectIpa(String ipaPath) async {
    return _backend.inspectIpa(ipaPath);
  }

  Future<TrackedApp?> installIpa(String ipaPath) async {
    if (_isBusy) return null;
    final session = _auth.session;
    if (!_settings.settings.hasPairingFile) {
      _lastError = 'Chưa có Pairing File. Vui lòng import trong Cài đặt.';
      notifyListeners();
      return null;
    }

    _beginOperation(targetId: null);
    try {
      final dir = await _dataDir();
      final installed = await _backend.installIpa(
        dataDir: dir,
        ipaPath: ipaPath,
        email: session?.email ?? '',
        spdBase64: session?.spdBase64 ?? '',
        password: session?.password,
        vpnIp: _settings.settings.vpnIp,
        anisetteUrl: _settings.settings.anisetteUrl,
        reuseMainExtensions: _settings.settings.reuseMainExtensions,
      );
      await loadApps();
      await _syncSchedules();
      _deviceStatus = DeviceStatus(
        connected: true,
        deviceName: _deviceStatus?.deviceName,
        udid: _deviceStatus?.udid ?? _settings.settings.pairingUdid,
        pairingValid: true,
      );
      final days = installed.remainingDaysCeil(now);
      _lastSuccess = 'Đã cài đặt ${installed.name} (còn $days ngày)';
      return installed;
    } on BackendException catch (e) {
      await _handleBackendFailure(e);
      return null;
    } catch (e) {
      _lastError = e.toString();
      return null;
    } finally {
      _endOperation();
    }
  }

  /// Immediate 1-tap resign triggered by tapping an app's remaining-days badge.
  Future<TrackedApp?> refreshApp(String appId) async {
    if (_isBusy) return null;
    final session = _auth.session;
    if (session == null) {
      _lastError = 'Vui lòng đăng nhập Apple ID để gia hạn chữ ký.';
      notifyListeners();
      return null;
    }

    _beginOperation(targetId: appId);
    try {
      final dir = await _dataDir();
      final updated = await _backend.refreshApp(
        dataDir: dir,
        appId: appId,
        email: session.email,
        spdBase64: session.spdBase64,
        password: session.password,
        vpnIp: _settings.settings.vpnIp,
        anisetteUrl: _settings.settings.anisetteUrl,
        reuseMainExtensions: _settings.settings.reuseMainExtensions,
      );
      await loadApps();
      await _syncSchedules();
      _deviceStatus = DeviceStatus(
        connected: true,
        deviceName: _deviceStatus?.deviceName,
        udid: _deviceStatus?.udid ?? _settings.settings.pairingUdid,
        pairingValid: true,
      );
      final days = updated.remainingDaysCeil(now);
      _lastSuccess = 'Đã gia hạn ${updated.name} thành công (còn $days ngày)';
      return updated;
    } on BackendException catch (e) {
      await _handleBackendFailure(e);
      await loadApps();
      return null;
    } catch (e) {
      _lastError = e.toString();
      await loadApps();
      return null;
    } finally {
      _endOperation();
    }
  }

  Future<RefreshSummary?> refreshAll({
    bool forceAll = true,
    bool isBackground = false,
  }) async {
    if (_isBusy) return null;
    final session = _auth.session;
    if (session == null) {
      const msg = 'Chưa đăng nhập Apple ID nên không thể tự gia hạn.';
      _lastError = msg;
      if (isBackground && _settings.settings.notificationsEnabled) {
        await _notifier.showImmediate(
          id: 9001,
          title: 'IPA Auto Sign cần đăng nhập lại',
          body: msg,
        );
      }
      notifyListeners();
      return null;
    }

    _beginOperation(targetId: null);
    try {
      final dir = await _dataDir();
      final summary = await _backend.refreshAll(
        dataDir: dir,
        email: session.email,
        spdBase64: session.spdBase64,
        password: session.password,
        vpnIp: _settings.settings.vpnIp,
        anisetteUrl: _settings.settings.anisetteUrl,
        thresholdDays: _settings.settings.autoRefreshThresholdDays,
        forceAll: forceAll,
        reuseMainExtensions: _settings.settings.reuseMainExtensions,
      );
      await loadApps();
      await _syncSchedules();

      final statusText = _formatRefreshSummary(summary);
      await _settings.recordAutoRefreshRun(statusText);

      if (summary.failed.isNotEmpty) {
        _lastError = summary.failed.first.error;
      } else if (summary.refreshedIds.isNotEmpty) {
        _lastSuccess = statusText;
      }

      if (isBackground && _settings.settings.notificationsEnabled) {
        if (summary.refreshedIds.isNotEmpty || summary.failed.isNotEmpty) {
          await _notifier.showImmediate(
            id: 9002,
            title: summary.failed.isEmpty
                ? 'Tự động gia hạn hoàn tất'
                : 'Gia hạn nền gặp lỗi',
            body: statusText,
          );
        }
      }
      return summary;
    } on BackendException catch (e) {
      await _handleBackendFailure(e);
      await _settings.recordAutoRefreshRun('Lỗi: ${e.message}');
      if (isBackground && _settings.settings.notificationsEnabled) {
        await _notifier.showImmediate(
          id: 9003,
          title: 'Gia hạn tự động thất bại',
          body: e.message,
        );
      }
      return null;
    } catch (e) {
      _lastError = e.toString();
      await _settings.recordAutoRefreshRun('Lỗi: $e');
      return null;
    } finally {
      _endOperation();
    }
  }

  Future<void> toggleAutoRefresh(String appId, bool enabled) async {
    final dir = await _dataDir();
    _apps = await _backend.setAutoRefresh(dir, appId, enabled);
    await _syncSchedules();
    notifyListeners();
  }

  Future<void> removeApp(String appId) async {
    final dir = await _dataDir();
    _apps = await _backend.removeApp(dir, appId);
    await _syncSchedules();
    notifyListeners();
  }

  Future<void> resyncSchedulesFromSettings() async {
    await _syncSchedules();
  }

  void clearMessages() {
    _lastError = null;
    _lastSuccess = null;
    notifyListeners();
  }

  void _beginOperation({required String? targetId}) {
    _isBusy = true;
    _activeAppId = targetId;
    _lastError = null;
    _lastSuccess = null;
    _progress = OperationProgress(
      active: true,
      operation: targetId == null ? 'install' : 'refresh',
      targetId: targetId,
      stage: 'Đang chuẩn bị...',
      progress: 0.03,
    );
    notifyListeners();

    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(
      const Duration(milliseconds: 140),
      (_) => _pollProgress(),
    );
  }

  Future<void> _pollProgress() async {
    try {
      final p = await _backend.getProgress();
      if (!_isBusy) return;
      if (p.active) {
        _progress = p;
        if (p.targetId != null) {
          _activeAppId = p.targetId;
        }
        notifyListeners();
      }
    } catch (_) {
      // Non-fatal progress polling error.
    }
  }

  void _endOperation() {
    _progressTimer?.cancel();
    _progressTimer = null;
    _isBusy = false;
    _activeAppId = null;
    _progress = const OperationProgress.idle();
    notifyListeners();
  }

  Future<void> _handleBackendFailure(BackendException e) async {
    _lastError = e.message;
    if (e.code == 'AUTH_EXPIRED') {
      await _auth.markSessionExpired(e.message);
    }
  }

  Future<void> _syncSchedules() async {
    final s = _settings.settings;
    final current = now;
    await _notifier.syncExpiryReminders(
      apps: _apps,
      enabled: s.notificationsEnabled,
      thresholdDays: s.autoRefreshThresholdDays,
      now: current,
    );

    if (!s.autoRefreshEnabled || _apps.isEmpty) {
      await _nativeBridge.scheduleBackgroundRefresh(
        enabled: s.autoRefreshEnabled,
        earliestSeconds: 6 * 3600,
      );
      return;
    }

    int earliestSecs = 6 * 3600;
    for (final app in _apps.where((a) => a.autoRefreshEnabled)) {
      final triggerAt = app.expiresAt.subtract(
        Duration(days: s.autoRefreshThresholdDays),
      );
      final diff = triggerAt.difference(current).inSeconds;
      if (diff <= 0) {
        earliestSecs = 900; // Minimum iOS BGTask delay (15 min)
        break;
      }
      if (diff < earliestSecs) {
        earliestSecs = diff.clamp(900, 12 * 3600);
      }
    }

    await _nativeBridge.scheduleBackgroundRefresh(
      enabled: true,
      earliestSeconds: earliestSecs,
    );
  }

  String _formatRefreshSummary(RefreshSummary s) {
    if (s.refreshedIds.isEmpty && s.failed.isEmpty) {
      return 'Tất cả ứng dụng vẫn còn hạn an toàn.';
    }
    if (s.failed.isEmpty) {
      return 'Đã gia hạn ${s.refreshedIds.length} ứng dụng (+7 ngày).';
    }
    return 'Gia hạn ${s.refreshedIds.length} thành công, ${s.failed.length} lỗi: ${s.failed.first.error}';
  }

  @override
  void dispose() {
    _progressTimer?.cancel();
    _countdownTicker?.cancel();
    super.dispose();
  }
}
