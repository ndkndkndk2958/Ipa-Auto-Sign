import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/bridge/rust_bridge.dart';
import '../../../core/services/secure_session_store.dart';
import '../model/auth_state.dart';

class AuthController extends ChangeNotifier {
  AuthController({
    required SignerBackend backend,
    required SessionStore sessionStore,
  }) : _backend = backend,
       _sessionStore = sessionStore;

  final SignerBackend _backend;
  final SessionStore _sessionStore;

  AppleSession? _session;
  AppleSession? get session => _session;
  bool get isSignedIn => _session != null;

  InstalledDevIdentity? _installedIdentity;
  InstalledDevIdentity? get installedIdentity => _installedIdentity;

  bool _isLoggingIn = false;
  bool get isLoggingIn => _isLoggingIn;

  TwoFactorPrompt? _twoFactorPrompt;
  TwoFactorPrompt? get twoFactorPrompt => _twoFactorPrompt;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  Timer? _pollTimer;
  String? _pendingPassword;

  Future<void> loadSession() async {
    _session = await _sessionStore.loadSession();
    notifyListeners();
  }

  Future<void> startLogin({
    required String dataDir,
    required String email,
    required String password,
    required String anisetteUrl,
  }) async {
    _pollTimer?.cancel();
    _pendingPassword = password;
    _isLoggingIn = true;
    _twoFactorPrompt = null;
    _errorMessage = null;
    notifyListeners();

    try {
      await _backend.authStart(
        dataDir: dataDir,
        email: email.trim(),
        password: password,
        anisetteUrl: anisetteUrl,
      );
      _pollTimer = Timer.periodic(
        const Duration(milliseconds: 250),
        (_) => _poll(),
      );
    } catch (e) {
      _pendingPassword = null;
      _isLoggingIn = false;
      _errorMessage = e.toString();
      notifyListeners();
    }
  }

  Future<void> _poll() async {
    try {
      final result = await _backend.authPoll();
      switch (result.state) {
        case 'pending':
          _twoFactorPrompt = null;
          notifyListeners();
          break;
        case 'needs_2fa':
          _twoFactorPrompt = result.twoFactor;
          notifyListeners();
          break;
        case 'authenticated':
          _pollTimer?.cancel();
          _pollTimer = null;
          final rawSess = result.session;
          if (rawSess != null) {
            // Retain password in iOS Keychain (never in logs/plaintext exports) so silent SRP
            // re-auth can recover an expired GsIdmsToken (-22411) without re-prompting 2FA.
            final sess = rawSess.copyWith(password: _pendingPassword);
            await _sessionStore.saveSession(sess);
            _session = sess;
          }
          _pendingPassword = null;
          _twoFactorPrompt = null;
          _isLoggingIn = false;
          _errorMessage = null;
          notifyListeners();
          break;
        case 'failed':
          _pollTimer?.cancel();
          _pollTimer = null;
          _pendingPassword = null;
          _twoFactorPrompt = null;
          _isLoggingIn = false;
          _errorMessage = result.error ?? 'Đăng nhập Apple ID thất bại.';
          notifyListeners();
          break;
      }
    } catch (e) {
      _pollTimer?.cancel();
      _pollTimer = null;
      _pendingPassword = null;
      _isLoggingIn = false;
      _errorMessage = e.toString();
      notifyListeners();
    }
  }

  Future<void> submit2faCode(String code) async {
    _errorMessage = null;
    notifyListeners();
    await _backend.authSubmit2fa(action: 'submit_code', code: code.trim());
  }

  Future<void> sendSms2fa(int phoneId) async {
    _errorMessage = null;
    notifyListeners();
    await _backend.authSubmit2fa(action: 'send_sms', phoneId: phoneId);
  }

  Future<void> sendToDevices2fa() async {
    _errorMessage = null;
    notifyListeners();
    await _backend.authSubmit2fa(action: 'send_to_devices');
  }

  Future<void> resend2fa() async {
    _errorMessage = null;
    notifyListeners();
    await _backend.authSubmit2fa(action: 'resend');
  }

  Future<void> abortLogin() async {
    _pollTimer?.cancel();
    _pollTimer = null;
    try {
      if (_twoFactorPrompt != null) {
        await _backend.authSubmit2fa(action: 'abort');
      }
    } catch (_) {
      // Ignore if auth task already finished.
    }
    _pendingPassword = null;
    _isLoggingIn = false;
    _twoFactorPrompt = null;
    notifyListeners();
  }

  Future<void> signOut() async {
    _pendingPassword = null;
    await _sessionStore.clearSession();
    _session = null;
    _errorMessage = null;
    notifyListeners();
  }

  void setInstalledIdentity(InstalledDevIdentity? identity) {
    _installedIdentity = identity;
    notifyListeners();
  }

  Future<ExportedAccountResult> exportAccountFile({
    required String dataDir,
    required String anisetteUrl,
    String? passphrase,
    bool includePairing = true,
  }) async {
    final current = _session;
    if (current == null) {
      throw const BackendException('Vui lòng đăng nhập Apple ID trước khi xuất file.');
    }
    return _backend.exportAccount(
      dataDir: dataDir,
      email: current.email,
      firstName: current.firstName,
      lastName: current.lastName,
      teamId: current.teamId,
      teamName: current.teamName,
      accountLabel: _installedIdentity?.accountLabel ?? current.accountLabel,
      spdBase64: current.spdBase64,
      password: current.password,
      anisetteUrl: anisetteUrl,
      passphrase: passphrase,
      includePairing: includePairing,
    );
  }

  Future<AccountFilePreview> inspectAccountFile(String filePath) {
    return _backend.inspectAccountFile(filePath);
  }

  Future<ImportedAccountResult> importAccountFile({
    required String dataDir,
    required String filePath,
    String? passphrase,
  }) async {
    final imported = await _backend.importAccount(
      dataDir: dataDir,
      filePath: filePath,
      passphrase: passphrase,
    );
    await _sessionStore.saveSession(imported.session);
    _session = imported.session;
    _errorMessage = null;
    notifyListeners();
    return imported;
  }

  Future<void> markSessionExpired(String message) async {
    await _sessionStore.clearSession();
    _session = null;
    _errorMessage = message;
    notifyListeners();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }
}
