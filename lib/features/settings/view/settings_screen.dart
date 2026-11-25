import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../../core/services/native_bridge_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../apps/controller/apps_controller.dart';
import '../../auth/controller/auth_controller.dart';
import '../../auth/view/account_backup_dialogs.dart';
import '../../auth/view/apple_login_sheet.dart';
import '../controller/settings_controller.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.settingsController,
    required this.authController,
    required this.appsController,
    required this.getDataDir,
    this.nativeBridge,
  });

  final SettingsController settingsController;
  final AuthController authController;
  final AppsController appsController;
  final Future<String> Function() getDataDir;
  final NativeBridge? nativeBridge;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _vpnIpController;
  late final TextEditingController _anisetteController;
  bool _checkingVpn = false;

  static const _anisettePresets = [
    ('iloader (Mặc định)', 'https://ani.iloader.app'),
    ('SideStore Public', 'https://ani.sidestore.io'),
  ];

  @override
  void initState() {
    super.initState();
    _vpnIpController = TextEditingController(
      text: widget.settingsController.settings.vpnIp,
    );
    _anisetteController = TextEditingController(
      text: widget.settingsController.settings.anisetteUrl,
    );
  }

  @override
  void dispose() {
    _vpnIpController.dispose();
    _anisetteController.dispose();
    super.dispose();
  }

  Future<void> _openLogin() async {
    final dataDir = await widget.getDataDir();
    if (!mounted) return;
    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (_) => AppleLoginSheet(
        authController: widget.authController,
        dataDir: dataDir,
        anisetteUrl: widget.settingsController.settings.anisetteUrl,
        settingsController: widget.settingsController,
        nativeBridge: widget.nativeBridge,
      ),
    );
  }

  Future<void> _importPairing() async {
    String? path;
    String? fileName;
    final bridge = widget.nativeBridge;
    if (bridge != null) {
      path = await pickFileFromDevice(bridge);
      fileName = path?.split('/').last;
    } else {
      final res = await FilePicker.platform.pickFiles(type: FileType.any);
      final file = res?.files.single;
      path = file?.path;
      fileName = file?.name;
    }
    if (path == null || !mounted) return;

    try {
      final dir = await widget.getDataDir();
      final summary = await widget.settingsController.importPairingFile(
        dataDir: dir,
        sourcePath: path,
        displayFileName: fileName,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Đã nạp Pairing File${summary.udid != null ? ' (UDID: ${summary.udid})' : ''}',
          ),
        ),
      );
      await widget.appsController.checkDevice();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Import Pairing File thất bại: $e')),
      );
    }
  }

  Future<void> _exportAccount() async {
    final bridge = widget.nativeBridge;
    if (bridge == null) return;
    await showExportAccountDialog(
      context: context,
      authController: widget.authController,
      settingsController: widget.settingsController,
      nativeBridge: bridge,
      getDataDir: widget.getDataDir,
    );
  }

  Future<void> _importAccount() async {
    final bridge = widget.nativeBridge;
    if (bridge == null) return;
    await showImportAccountFlow(
      context: context,
      authController: widget.authController,
      settingsController: widget.settingsController,
      nativeBridge: bridge,
      getDataDir: widget.getDataDir,
    );
  }

  Future<void> _testVpn() async {
    setState(() => _checkingVpn = true);
    await widget.settingsController.setVpnIp(_vpnIpController.text);
    final status = await widget.appsController.checkDevice();
    if (!mounted) return;
    setState(() => _checkingVpn = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          status.connected
              ? 'Kết nối thành công tới ${status.deviceName ?? 'iPhone'}'
              : (status.error ?? 'Không kết nối được Loopback VPN'),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        widget.settingsController,
        widget.authController,
        widget.appsController,
      ]),
      builder: (context, _) {
        final s = widget.settingsController.settings;
        final session = widget.authController.session;
        final installedIdentity = widget.authController.installedIdentity;
        final theme = Theme.of(context);

        return Scaffold(
          appBar: AppBar(
            title: const Text(
              'Cài đặt',
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
          ),
          body: ListView(
            padding: const EdgeInsets.all(AppSpacing.md),
            children: [
              _SectionTitle('Tài khoản Apple ID'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (installedIdentity != null) ...[
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: AppColors.primary.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.verified_user_outlined,
                                size: 18,
                                color: AppColors.primary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Chứng chỉ trên iPhone:\n${installedIdentity.accountLabel}',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (session != null)
                        Row(
                          children: [
                            CircleAvatar(
                              backgroundColor: AppColors.primary.withValues(alpha: 0.14),
                              child: const Icon(Icons.person_rounded, color: AppColors.primary),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    session.displayName,
                                    style: const TextStyle(fontWeight: FontWeight.w700),
                                  ),
                                  Text(
                                    session.formattedIdentity,
                                    style: theme.textTheme.bodySmall,
                                  ),
                                  Text(
                                    'Team: ${session.teamName} (${session.teamId})',
                                    style: theme.textTheme.labelSmall,
                                  ),
                                ],
                              ),
                            ),
                            TextButton(
                              onPressed: () => widget.authController.signOut(),
                              child: const Text(
                                'Đăng xuất',
                                style: TextStyle(color: AppColors.rose),
                              ),
                            ),
                          ],
                        )
                      else
                        Row(
                          children: [
                            const Expanded(
                              child: Text('Chưa đăng nhập Apple ID để ký IPA.'),
                            ),
                            FilledButton(
                              onPressed: _openLogin,
                              child: const Text('Đăng nhập'),
                            ),
                          ],
                        ),
                      if (widget.nativeBridge != null) ...[
                        const Divider(height: 24),
                        Row(
                          children: [
                            if (session != null) ...[
                              Expanded(
                                child: OutlinedButton.icon(
                                  key: const Key('export-account-button'),
                                  onPressed: _exportAccount,
                                  icon: const Icon(Icons.ios_share_rounded, size: 18),
                                  label: const Text('Xuất file TK'),
                                ),
                              ),
                              const SizedBox(width: 10),
                            ],
                            Expanded(
                              child: OutlinedButton.icon(
                                key: const Key('import-account-button'),
                                onPressed: _importAccount,
                                icon: const Icon(Icons.file_open_outlined, size: 18),
                                label: const Text('Nhập file TK'),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              _SectionTitle('Pairing File & Loopback VPN'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          s.hasPairingFile
                              ? Icons.verified_rounded
                              : Icons.key_outlined,
                          color: s.hasPairingFile ? AppColors.emerald : AppColors.amber,
                        ),
                        title: Text(
                          s.hasPairingFile
                              ? 'Pairing File: ${s.pairingFileName}'
                              : 'Chưa nạp Pairing File',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          s.pairingUdid != null
                              ? 'UDID: ${s.pairingUdid}'
                              : 'Tạo từ máy tính bằng idevice_pair hoặc JitterbugPair (.mobiledevicepairing).',
                        ),
                        trailing: OutlinedButton(
                          onPressed: _importPairing,
                          child: const Text('Import'),
                        ),
                      ),
                      const Divider(height: 24),
                      TextField(
                        controller: _vpnIpController,
                        decoration: const InputDecoration(
                          labelText: 'Địa chỉ IP Loopback VPN',
                          hintText: '10.7.0.1',
                        ),
                        onSubmitted: widget.settingsController.setVpnIp,
                      ),
                      const SizedBox(height: 10),
                      OutlinedButton.icon(
                        onPressed: _checkingVpn ? null : _testVpn,
                        icon: _checkingVpn
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.network_check_rounded),
                        label: const Text('Kiểm tra kết nối Loopback VPN'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              _SectionTitle('Anisette v3 & Tuỳ chọn ký'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: _anisetteController,
                        decoration: const InputDecoration(
                          labelText: 'URL Anisette v3 Server',
                          hintText: 'https://ani.iloader.app',
                        ),
                        onSubmitted: widget.settingsController.setAnisetteUrl,
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        children: _anisettePresets
                            .map(
                              (preset) => ActionChip(
                                label: Text(preset.$1),
                                onPressed: () {
                                  _anisetteController.text = preset.$2;
                                  widget.settingsController.setAnisetteUrl(preset.$2);
                                },
                              ),
                            )
                            .toList(),
                      ),
                      const Divider(height: 24),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          'Dùng chung App ID cho Extension',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: const Text(
                          'Tiết kiệm giới hạn 10 App ID/tuần trên tài khoản Apple ID Free.',
                        ),
                        value: s.reuseMainExtensions,
                        onChanged: widget.settingsController.setReuseMainExtensions,
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Card(
                child: ListTile(
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.asset(
                      'assets/icon/app_icon.png',
                      width: 40,
                      height: 40,
                      errorBuilder: (_, _, _) => const Icon(Icons.shield_rounded),
                    ),
                  ),
                  title: const Text(
                    'IPA Auto Sign',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                  subtitle: const Text('com.ndk.ipaautosign · Flutter + Rust Core'),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
