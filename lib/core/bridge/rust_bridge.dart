import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import '../../features/apps/model/tracked_app.dart';
import '../../features/auth/model/auth_state.dart';

class BackendException implements Exception {
  const BackendException(this.message, {this.code});

  final String message;
  final String? code;

  @override
  String toString() => message;
}

abstract interface class SignerBackend {
  Future<void> init();
  Future<OperationProgress> getProgress();
  Future<List<TrackedApp>> listApps(String dataDir);
  Future<List<TrackedApp>> removeApp(String dataDir, String appId);
  Future<List<TrackedApp>> setAutoRefresh(String dataDir, String appId, bool enabled);
  Future<IpaMetadata> inspectIpa(String ipaPath);
  Future<PairingSummary> importPairing(String dataDir, String sourcePath);
  Future<DeviceStatus> checkDevice(String dataDir, String vpnIp);
  Future<List<TrackedApp>> syncExpirations(String dataDir, String vpnIp);
  Future<void> authStart({
    required String dataDir,
    required String email,
    required String password,
    required String anisetteUrl,
  });
  Future<AuthPollResult> authPoll();
  Future<void> authSubmit2fa({
    required String action,
    String? code,
    int? phoneId,
  });
  Future<TrackedApp> installIpa({
    required String dataDir,
    required String ipaPath,
    required String email,
    required String spdBase64,
    String? password,
    required String vpnIp,
    required String anisetteUrl,
    required bool reuseMainExtensions,
  });
  Future<TrackedApp> refreshApp({
    required String dataDir,
    required String appId,
    required String email,
    required String spdBase64,
    String? password,
    required String vpnIp,
    required String anisetteUrl,
    required bool reuseMainExtensions,
  });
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
  });
  Future<SelfAppSyncResult> syncSelfApp(String dataDir, String bundlePath);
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
  });
  Future<AccountFilePreview> inspectAccountFile(String filePath);
  Future<ImportedAccountResult> importAccount({
    required String dataDir,
    required String filePath,
    String? passphrase,
  });
}

typedef _NoArgNative = Pointer<Utf8> Function();
typedef _NoArgDart = Pointer<Utf8> Function();
typedef _OneArgNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _OneArgDart = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

DynamicLibrary _openSignerLibrary([String? dylibPathOverride]) {
  if (dylibPathOverride != null && dylibPathOverride.isNotEmpty) {
    return DynamicLibrary.open(dylibPathOverride);
  }
  if (Platform.isIOS) {
    return DynamicLibrary.process();
  }
  if (Platform.isMacOS) {
    final candidates = <String>[
      '${Directory.current.path}/rust/ipa_signer_core/target/release/libipa_signer_core.dylib',
      '${Directory.current.path}/rust/ipa_signer_core/target/debug/libipa_signer_core.dylib',
      'libipa_signer_core.dylib',
    ];
    for (final candidate in candidates) {
      if (File(candidate).existsSync()) {
        return DynamicLibrary.open(candidate);
      }
    }
    return DynamicLibrary.open('libipa_signer_core.dylib');
  }
  throw UnsupportedError('IPA Auto Sign chỉ hỗ trợ iOS (và macOS cho test).');
}

String _callNativeSync(
  String symbolName,
  String? arg,
  String? dylibPathOverride,
) {
  final lib = _openSignerLibrary(dylibPathOverride);
  final freeFn = lib.lookupFunction<_FreeNative, _FreeDart>('autosign_free_string');
  Pointer<Utf8> resultPtr = nullptr;

  if (arg == null) {
    final fn = lib.lookupFunction<_NoArgNative, _NoArgDart>(symbolName);
    resultPtr = fn();
  } else {
    final fn = lib.lookupFunction<_OneArgNative, _OneArgDart>(symbolName);
    final cArg = arg.toNativeUtf8();
    try {
      resultPtr = fn(cArg);
    } finally {
      calloc.free(cArg);
    }
  }

  try {
    return resultPtr.toDartString();
  } finally {
    if (resultPtr != nullptr) {
      freeFn(resultPtr);
    }
  }
}

class FfiSignerBackend implements SignerBackend {
  FfiSignerBackend({this.dylibPathOverride});

  final String? dylibPathOverride;

  Future<dynamic> _callAsync(String symbol, [String? arg]) async {
    final override = dylibPathOverride;
    final raw = await Isolate.run(() => _callNativeSync(symbol, arg, override));
    return _unwrapEnvelope(raw);
  }

  dynamic _callSync(String symbol, [String? arg]) {
    final raw = _callNativeSync(symbol, arg, dylibPathOverride);
    return _unwrapEnvelope(raw);
  }

  dynamic _unwrapEnvelope(String raw) {
    final map = Map<String, dynamic>.from(jsonDecode(raw) as Map);
    final ok = (map['ok'] as bool?) ?? false;
    if (!ok) {
      throw BackendException(
        (map['error'] as String?) ?? 'Lỗi không xác định từ Rust core',
        code: map['errorCode'] as String?,
      );
    }
    return map['data'];
  }

  @override
  Future<void> init() async {
    await _callAsync('autosign_init');
  }

  @override
  Future<OperationProgress> getProgress() async {
    final data = _callSync('autosign_get_progress');
    return OperationProgress.fromJson(Map<String, dynamic>.from(data as Map));
  }

  @override
  Future<List<TrackedApp>> listApps(String dataDir) async {
    final data = await _callAsync('autosign_list_apps', dataDir);
    return (data as List)
        .map((e) => TrackedApp.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  @override
  Future<List<TrackedApp>> removeApp(String dataDir, String appId) async {
    final data = await _callAsync(
      'autosign_remove_app',
      jsonEncode({'dataDir': dataDir, 'appId': appId}),
    );
    return (data as List)
        .map((e) => TrackedApp.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  @override
  Future<List<TrackedApp>> setAutoRefresh(
    String dataDir,
    String appId,
    bool enabled,
  ) async {
    final data = await _callAsync(
      'autosign_set_auto_refresh',
      jsonEncode({'dataDir': dataDir, 'appId': appId, 'enabled': enabled}),
    );
    return (data as List)
        .map((e) => TrackedApp.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  @override
  Future<IpaMetadata> inspectIpa(String ipaPath) async {
    final data = await _callAsync('autosign_inspect_ipa', ipaPath);
    return IpaMetadata.fromJson(Map<String, dynamic>.from(data as Map));
  }

  @override
  Future<PairingSummary> importPairing(String dataDir, String sourcePath) async {
    final data = await _callAsync(
      'autosign_import_pairing',
      jsonEncode({'dataDir': dataDir, 'sourcePath': sourcePath}),
    );
    return PairingSummary.fromJson(Map<String, dynamic>.from(data as Map));
  }

  @override
  Future<DeviceStatus> checkDevice(String dataDir, String vpnIp) async {
    final data = await _callAsync(
      'autosign_check_device',
      jsonEncode({'dataDir': dataDir, 'vpnIp': vpnIp}),
    );
    return DeviceStatus.fromJson(Map<String, dynamic>.from(data as Map));
  }

  @override
  Future<List<TrackedApp>> syncExpirations(String dataDir, String vpnIp) async {
    final data = await _callAsync(
      'autosign_sync_expirations',
      jsonEncode({'dataDir': dataDir, 'vpnIp': vpnIp}),
    );
    return (data as List)
        .map((e) => TrackedApp.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  @override
  Future<void> authStart({
    required String dataDir,
    required String email,
    required String password,
    required String anisetteUrl,
  }) async {
    _callSync(
      'autosign_auth_start',
      jsonEncode({
        'dataDir': dataDir,
        'email': email,
        'password': password,
        'anisetteUrl': anisetteUrl,
      }),
    );
  }

  @override
  Future<AuthPollResult> authPoll() async {
    final data = _callSync('autosign_auth_poll');
    return AuthPollResult.fromJson(Map<String, dynamic>.from(data as Map));
  }

  @override
  Future<void> authSubmit2fa({
    required String action,
    String? code,
    int? phoneId,
  }) async {
    _callSync(
      'autosign_auth_submit_2fa',
      jsonEncode({
        'action': action,
        'code': code,
        'phoneId': phoneId,
      }),
    );
  }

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
    final data = await _callAsync(
      'autosign_install_ipa',
      jsonEncode({
        'dataDir': dataDir,
        'ipaPath': ipaPath,
        'email': email,
        'spdBase64': spdBase64,
        if (password != null && password.isNotEmpty) 'password': password,
        'vpnIp': vpnIp,
        'anisetteUrl': anisetteUrl,
        'reuseMainExtensions': reuseMainExtensions,
      }),
    );
    return TrackedApp.fromJson(Map<String, dynamic>.from(data as Map));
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
    final data = await _callAsync(
      'autosign_refresh_app',
      jsonEncode({
        'dataDir': dataDir,
        'appId': appId,
        'email': email,
        'spdBase64': spdBase64,
        if (password != null && password.isNotEmpty) 'password': password,
        'vpnIp': vpnIp,
        'anisetteUrl': anisetteUrl,
        'reuseMainExtensions': reuseMainExtensions,
      }),
    );
    return TrackedApp.fromJson(Map<String, dynamic>.from(data as Map));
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
    final data = await _callAsync(
      'autosign_refresh_all',
      jsonEncode({
        'dataDir': dataDir,
        'email': email,
        'spdBase64': spdBase64,
        if (password != null && password.isNotEmpty) 'password': password,
        'vpnIp': vpnIp,
        'anisetteUrl': anisetteUrl,
        'thresholdDays': thresholdDays,
        'forceAll': forceAll,
        'reuseMainExtensions': reuseMainExtensions,
      }),
    );
    return RefreshSummary.fromJson(Map<String, dynamic>.from(data as Map));
  }

  @override
  Future<SelfAppSyncResult> syncSelfApp(String dataDir, String bundlePath) async {
    final data = await _callAsync(
      'autosign_sync_self_app',
      jsonEncode({'dataDir': dataDir, 'bundlePath': bundlePath}),
    );
    return SelfAppSyncResult.fromJson(Map<String, dynamic>.from(data as Map));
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
    final data = await _callAsync(
      'autosign_export_account',
      jsonEncode({
        'dataDir': dataDir,
        'email': email,
        'firstName': firstName,
        'lastName': lastName,
        'teamId': teamId,
        'teamName': teamName,
        'accountLabel': accountLabel,
        'spdBase64': spdBase64,
        if (password != null && password.isNotEmpty) 'password': password,
        'anisetteUrl': anisetteUrl,
        'passphrase': passphrase,
        'includePairing': includePairing,
      }),
    );
    return ExportedAccountResult.fromJson(Map<String, dynamic>.from(data as Map));
  }

  @override
  Future<AccountFilePreview> inspectAccountFile(String filePath) async {
    final data = await _callAsync('autosign_inspect_account_file', filePath);
    return AccountFilePreview.fromJson(Map<String, dynamic>.from(data as Map));
  }

  @override
  Future<ImportedAccountResult> importAccount({
    required String dataDir,
    required String filePath,
    String? passphrase,
  }) async {
    final data = await _callAsync(
      'autosign_import_account',
      jsonEncode({
        'dataDir': dataDir,
        'filePath': filePath,
        'passphrase': passphrase,
      }),
    );
    return ImportedAccountResult.fromJson(Map<String, dynamic>.from(data as Map));
  }
}
