import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/bridge/rust_bridge.dart';
import '../../apps/model/tracked_app.dart';
import '../model/app_settings.dart';

class SettingsController extends ChangeNotifier {
  SettingsController({
    required SignerBackend backend,
    SharedPreferences? prefs,
  }) : _backend = backend,
       _prefs = prefs;

  final SignerBackend _backend;
  SharedPreferences? _prefs;

  AppSettings _settings = const AppSettings();
  AppSettings get settings => _settings;

  static const _kVpnIp = 'settings.vpn_ip';
  static const _kAnisetteUrl = 'settings.anisette_url';
  static const _kAutoRefresh = 'settings.auto_refresh_enabled';
  static const _kThresholdDays = 'settings.auto_refresh_threshold_days';
  static const _kNotifications = 'settings.notifications_enabled';
  static const _kReuseMainExt = 'settings.reuse_main_extensions';
  static const _kPairingName = 'settings.pairing_file_name';
  static const _kPairingUdid = 'settings.pairing_udid';
  static const _kLastAutoEpoch = 'settings.last_auto_refresh_epoch';
  static const _kLastAutoMsg = 'settings.last_auto_refresh_msg';

  Future<SharedPreferences> _ensurePrefs() async {
    return _prefs ??= await SharedPreferences.getInstance();
  }

  Future<void> load() async {
    final prefs = await _ensurePrefs();
    _settings = AppSettings(
      vpnIp: prefs.getString(_kVpnIp) ?? '10.7.0.1',
      anisetteUrl: prefs.getString(_kAnisetteUrl) ?? 'https://ani.iloader.app',
      autoRefreshEnabled: prefs.getBool(_kAutoRefresh) ?? true,
      autoRefreshThresholdDays: prefs.getInt(_kThresholdDays) ?? 2,
      notificationsEnabled: prefs.getBool(_kNotifications) ?? true,
      reuseMainExtensions: prefs.getBool(_kReuseMainExt) ?? true,
      pairingFileName: prefs.getString(_kPairingName),
      pairingUdid: prefs.getString(_kPairingUdid),
      lastAutoRefreshEpoch: prefs.getInt(_kLastAutoEpoch),
      lastAutoRefreshMessage: prefs.getString(_kLastAutoMsg),
    );
    notifyListeners();
  }

  Future<PairingSummary> importPairingFile({
    required String dataDir,
    required String sourcePath,
    String? displayFileName,
  }) async {
    final summary = await _backend.importPairing(dataDir, sourcePath);
    final fileName =
        displayFileName ?? sourcePath.split('/').last;
    await applyImportedPairing(summary, displayFileName: fileName);
    return summary;
  }

  Future<void> applyImportedPairing(
    PairingSummary summary, {
    String displayFileName = 'pairing.mobiledevicepairing',
  }) async {
    final prefs = await _ensurePrefs();
    await prefs.setString(_kPairingName, displayFileName);
    if (summary.udid != null && summary.udid!.isNotEmpty) {
      await prefs.setString(_kPairingUdid, summary.udid!);
    }
    _settings = _settings.copyWith(
      pairingFileName: displayFileName,
      pairingUdid: summary.udid ?? _settings.pairingUdid,
    );
    notifyListeners();
  }

  Future<void> setVpnIp(String ip) async {
    final clean = ip.trim().isEmpty ? '10.7.0.1' : ip.trim();
    final prefs = await _ensurePrefs();
    await prefs.setString(_kVpnIp, clean);
    _settings = _settings.copyWith(vpnIp: clean);
    notifyListeners();
  }

  Future<void> setAnisetteUrl(String url) async {
    final clean = url.trim().isEmpty ? 'https://ani.iloader.app' : url.trim();
    final prefs = await _ensurePrefs();
    await prefs.setString(_kAnisetteUrl, clean);
    _settings = _settings.copyWith(anisetteUrl: clean);
    notifyListeners();
  }

  Future<void> setAutoRefreshEnabled(bool enabled) async {
    final prefs = await _ensurePrefs();
    await prefs.setBool(_kAutoRefresh, enabled);
    _settings = _settings.copyWith(autoRefreshEnabled: enabled);
    notifyListeners();
  }

  Future<void> setThresholdDays(int days) async {
    final clamped = days.clamp(1, 5);
    final prefs = await _ensurePrefs();
    await prefs.setInt(_kThresholdDays, clamped);
    _settings = _settings.copyWith(autoRefreshThresholdDays: clamped);
    notifyListeners();
  }

  Future<void> setNotificationsEnabled(bool enabled) async {
    final prefs = await _ensurePrefs();
    await prefs.setBool(_kNotifications, enabled);
    _settings = _settings.copyWith(notificationsEnabled: enabled);
    notifyListeners();
  }

  Future<void> setReuseMainExtensions(bool reuse) async {
    final prefs = await _ensurePrefs();
    await prefs.setBool(_kReuseMainExt, reuse);
    _settings = _settings.copyWith(reuseMainExtensions: reuse);
    notifyListeners();
  }

  Future<void> recordAutoRefreshRun(String message) async {
    final epoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final prefs = await _ensurePrefs();
    await prefs.setInt(_kLastAutoEpoch, epoch);
    await prefs.setString(_kLastAutoMsg, message);
    _settings = _settings.copyWith(
      lastAutoRefreshEpoch: epoch,
      lastAutoRefreshMessage: message,
    );
    notifyListeners();
  }
}
