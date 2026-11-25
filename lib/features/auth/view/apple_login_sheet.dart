import 'package:flutter/material.dart';

import '../../../core/services/native_bridge_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../settings/controller/settings_controller.dart';
import '../controller/auth_controller.dart';
import '../model/auth_state.dart';
import 'account_backup_dialogs.dart';

class AppleLoginSheet extends StatefulWidget {
  const AppleLoginSheet({
    super.key,
    required this.authController,
    required this.dataDir,
    required this.anisetteUrl,
    this.settingsController,
    this.nativeBridge,
  });

  final AuthController authController;
  final String dataDir;
  final String anisetteUrl;
  final SettingsController? settingsController;
  final NativeBridge? nativeBridge;

  @override
  State<AppleLoginSheet> createState() => _AppleLoginSheetState();
}

class _AppleLoginSheetState extends State<AppleLoginSheet> {
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _otpController = TextEditingController();
  bool _obscurePassword = true;
  bool _closedOnSuccess = false;

  @override
  void initState() {
    super.initState();
    final detectedEmail = widget.authController.installedIdentity?.email;
    if (detectedEmail != null && detectedEmail.isNotEmpty) {
      _emailController.text = detectedEmail;
    }
    widget.authController.addListener(_onAuthChanged);
  }

  void _onAuthChanged() {
    if (!mounted || _closedOnSuccess) return;
    if (widget.authController.isSignedIn) {
      _closedOnSuccess = true;
      Navigator.of(context).pop(true);
    }
  }

  @override
  void dispose() {
    widget.authController.removeListener(_onAuthChanged);
    _emailController.dispose();
    _passwordController.dispose();
    _otpController.dispose();
    super.dispose();
  }

  Future<void> _submitLogin() async {
    final email = _emailController.text.trim();
    final pass = _passwordController.text;
    if (email.isEmpty || pass.isEmpty) return;

    await widget.authController.startLogin(
      dataDir: widget.dataDir,
      email: email,
      password: pass,
      anisetteUrl: widget.anisetteUrl,
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return AnimatedBuilder(
      animation: widget.authController,
      builder: (context, _) {
        final ctrl = widget.authController;
        final twoFactor = ctrl.twoFactorPrompt;
        final error = ctrl.errorMessage ?? twoFactor?.lastError;

        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.md,
              AppSpacing.lg,
              AppSpacing.lg + bottomInset,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.grey.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(99),
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    twoFactor != null
                        ? 'Xác thực 2 lớp (2FA)'
                        : 'Đăng nhập Apple ID',
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    twoFactor != null
                        ? (twoFactor.sms
                              ? 'Nhập mã OTP 6 số đã gửi qua SMS.'
                              : 'Nhập mã xác thực 6 số trên thiết bị Apple tin cậy.')
                        : 'Dùng để xin chứng chỉ ký 7 ngày và lưu phiên bảo mật trong iOS Keychain.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (error != null && error.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: AppColors.rose.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        error,
                        style: const TextStyle(color: AppColors.rose, fontSize: 13),
                      ),
                    ),
                  ],
                  const SizedBox(height: AppSpacing.md),
                  if (twoFactor != null)
                    _buildTwoFactorForm(ctrl, twoFactor)
                  else
                    _buildCredentialsForm(ctrl),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildCredentialsForm(AuthController ctrl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _emailController,
          keyboardType: TextInputType.emailAddress,
          autocorrect: false,
          enabled: !ctrl.isLoggingIn,
          decoration: const InputDecoration(
            labelText: 'Email Apple ID',
            prefixIcon: Icon(Icons.alternate_email_rounded),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _passwordController,
          obscureText: _obscurePassword,
          enabled: !ctrl.isLoggingIn,
          onSubmitted: (_) => _submitLogin(),
          decoration: InputDecoration(
            labelText: 'Mật khẩu Apple ID',
            prefixIcon: const Icon(Icons.lock_outline_rounded),
            suffixIcon: IconButton(
              onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
              icon: Icon(
                _obscurePassword
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
              ),
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        FilledButton(
          onPressed: ctrl.isLoggingIn ? null : _submitLogin,
          child: ctrl.isLoggingIn
              ? const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.4, color: Colors.white),
                )
              : const Text('Đăng nhập'),
        ),
        if (widget.settingsController != null && widget.nativeBridge != null) ...[
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: ctrl.isLoggingIn
                ? null
                : () async {
                    await showImportAccountFlow(
                      context: context,
                      authController: widget.authController,
                      settingsController: widget.settingsController!,
                      nativeBridge: widget.nativeBridge!,
                      getDataDir: () async => widget.dataDir,
                    );
                  },
            icon: const Icon(Icons.file_open_outlined),
            label: const Text('Nhập file tài khoản (.ipasignaccount)'),
          ),
        ],
      ],
    );
  }

  Widget _buildTwoFactorForm(AuthController ctrl, TwoFactorPrompt prompt) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!prompt.unknown) ...[
          TextField(
            controller: _otpController,
            keyboardType: TextInputType.number,
            maxLength: 6,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w700,
              letterSpacing: 8,
            ),
            decoration: const InputDecoration(
              labelText: 'Mã xác thực 6 số',
              counterText: '',
            ),
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: () {
              final code = _otpController.text.trim();
              if (code.length < 6) return;
              ctrl.submit2faCode(code);
              _otpController.clear();
            },
            child: const Text('Xác nhận mã'),
          ),
        ],
        if (prompt.numbers.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(
            'Hoặc nhận mã qua SMS:',
            style: Theme.of(context).textTheme.labelMedium,
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: prompt.numbers
                .map(
                  (phone) => ActionChip(
                    avatar: const Icon(Icons.sms_outlined, size: 16),
                    label: Text(phone.numberWithDialCode),
                    onPressed: () => ctrl.sendSms2fa(phone.id),
                  ),
                )
                .toList(),
          ),
        ],
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextButton(
                onPressed: () => ctrl.resend2fa(),
                child: const Text('Gửi lại mã'),
              ),
            ),
            Expanded(
              child: TextButton(
                onPressed: () async {
                  await ctrl.abortLogin();
                  if (mounted) Navigator.of(context).pop(false);
                },
                child: const Text('Huỷ'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
