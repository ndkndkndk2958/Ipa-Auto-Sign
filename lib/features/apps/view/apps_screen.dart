import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../../core/services/native_bridge_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../auth/controller/auth_controller.dart';
import '../../auth/view/account_backup_dialogs.dart';
import '../../auth/view/apple_login_sheet.dart';
import '../../settings/controller/settings_controller.dart';
import '../controller/apps_controller.dart';
import '../model/tracked_app.dart';
import 'widgets/app_card.dart';
import 'widgets/ipa_confirm_sheet.dart';

class AppsScreen extends StatelessWidget {
  const AppsScreen({
    super.key,
    required this.appsController,
    required this.authController,
    required this.settingsController,
    required this.getDataDir,
    this.nativeBridge,
    this.onPickAndInstallOverride,
  });

  final AppsController appsController;
  final AuthController authController;
  final SettingsController settingsController;
  final Future<String> Function() getDataDir;
  final NativeBridge? nativeBridge;
  final Future<void> Function(BuildContext context)? onPickAndInstallOverride;

  Future<void> _pickAndInstall(BuildContext context) async {
    if (onPickAndInstallOverride != null) {
      await onPickAndInstallOverride!(context);
      return;
    }

    String? path;
    final bridge = nativeBridge;
    if (bridge != null) {
      path = await pickFileFromDevice(bridge);
    } else {
      final result = await FilePicker.platform.pickFiles(type: FileType.any);
      path = result?.files.single.path;
    }
    if (path == null || !context.mounted) return;

    if (!path.toLowerCase().endsWith('.ipa')) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Vui lòng chọn file có đuôi .ipa')),
      );
      return;
    }

    await inspectAndConfirmInstall(
      context: context,
      ipaPath: path,
      appsController: appsController,
    );
  }

  static Future<void> inspectAndConfirmInstall({
    required BuildContext context,
    required String ipaPath,
    required AppsController appsController,
  }) async {
    IpaMetadata metadata;
    try {
      metadata = await appsController.inspectIpa(ipaPath);
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Không đọc được file IPA: $e')),
      );
      return;
    }

    if (!context.mounted) return;
    final fileName = ipaPath.split('/').last;
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (_) => IpaConfirmSheet(metadata: metadata, fileName: fileName),
    );

    if (confirmed == true) {
      await appsController.installIpa(ipaPath);
    }
  }

  Future<void> _openLoginSheet(BuildContext context) async {
    final dataDir = await getDataDir();
    if (!context.mounted) return;
    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (_) => AppleLoginSheet(
        authController: authController,
        dataDir: dataDir,
        anisetteUrl: settingsController.settings.anisetteUrl,
        settingsController: settingsController,
        nativeBridge: nativeBridge,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        appsController,
        authController,
        settingsController,
      ]),
      builder: (context, _) {
        final apps = appsController.apps;
        final now = appsController.now;
        final isBusy = appsController.isBusy;
        final device = appsController.deviceStatus;
        final session = authController.session;
        final settings = settingsController.settings;

        return Scaffold(
          appBar: AppBar(
            title: const Text(
              'IPA Auto Sign',
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
            actions: [
              IconButton(
                tooltip: 'Đồng bộ từ iPhone',
                onPressed: isBusy ? null : () => appsController.syncFromDevice(),
                icon: const Icon(Icons.sync_rounded),
              ),
            ],
          ),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
                child: _StatusStrip(
                  deviceStatus: device,
                  hasPairing: settings.hasPairingFile,
                  appleEmail: session?.email,
                  appCount: apps.length,
                  onTapVpn: () => appsController.checkDevice(),
                  onTapAppleId: () => _openLoginSheet(context),
                ),
              ),
              if (!isBusy)
                Builder(
                  builder: (_) {
                    final expiredApps =
                        apps.where((a) => a.isExpired(now)).toList();
                    final soonApps = apps
                        .where(
                          (a) =>
                              !a.isExpired(now) &&
                              a.needsRefresh(now, settings.autoRefreshThresholdDays),
                        )
                        .toList();
                    if (expiredApps.isEmpty && soonApps.isEmpty) {
                      return const SizedBox.shrink();
                    }
                    final affected = [...expiredApps, ...soonApps];
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.md,
                        AppSpacing.sm,
                        AppSpacing.md,
                        0,
                      ),
                      child: _ExpiryWarningBanner(
                        expiredApps: expiredApps,
                        soonApps: soonApps,
                        now: now,
                        onRefresh: () {
                          if (affected.length == 1) {
                            appsController.refreshApp(affected.first.id);
                          } else if (affected.any((a) => a.autoRefreshEnabled)) {
                            appsController.refreshAll(forceAll: false);
                          } else {
                            appsController.refreshAll(forceAll: true);
                          }
                        },
                      ),
                    );
                  },
                ),
              if (appsController.lastError != null || appsController.lastSuccess != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.md,
                    AppSpacing.sm,
                    AppSpacing.md,
                    0,
                  ),
                  child: _FeedbackBanner(
                    message: appsController.lastError ?? appsController.lastSuccess!,
                    isError: appsController.lastError != null,
                    onDismiss: appsController.clearMessages,
                  ),
                ),
              if (isBusy && appsController.activeAppId == null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.md,
                    AppSpacing.sm,
                    AppSpacing.md,
                    0,
                  ),
                  child: _ActiveInstallBanner(progress: appsController.progress),
                ),
              const SizedBox(height: AppSpacing.sm),
              Expanded(
                child: appsController.isLoading
                    ? const Center(child: CircularProgressIndicator())
                    : RefreshIndicator(
                        onRefresh: () => appsController.syncFromDevice(),
                        child: apps.isEmpty
                            ? _EmptyState(
                                isSignedIn: session != null,
                                hasPairing: settings.hasPairingFile,
                                isVpnReady: device?.connected == true,
                                onTapSignIn: () => _openLoginSheet(context),
                                onTapInstall: isBusy ? null : () => _pickAndInstall(context),
                              )
                            : ListView(
                                physics: const AlwaysScrollableScrollPhysics(),
                                padding: const EdgeInsets.fromLTRB(
                                  AppSpacing.md,
                                  AppSpacing.sm,
                                  AppSpacing.md,
                                  AppSpacing.lg,
                                ),
                                children: [
                                  for (final app in apps) ...[
                                    Builder(
                                      builder: (_) {
                                        final isThisAppRefreshing =
                                            isBusy && appsController.activeAppId == app.id;
                                        return AppCard(
                                          app: app,
                                          now: now,
                                          isRefreshing: isThisAppRefreshing,
                                          isBusyElsewhere: isBusy && !isThisAppRefreshing,
                                          progress: isThisAppRefreshing
                                              ? appsController.progress.progress
                                              : 0.0,
                                          stage: isThisAppRefreshing
                                              ? appsController.progress.stage
                                              : '',
                                          onTapRefreshBadge: () =>
                                              appsController.refreshApp(app.id),
                                          onToggleAutoRefresh: (enabled) =>
                                              appsController.toggleAutoRefresh(app.id, enabled),
                                          onRemove: () => appsController.removeApp(app.id),
                                        );
                                      },
                                    ),
                                    const SizedBox(height: 12),
                                  ],
                                  if (appsController.externalApps.isEmpty) ...[
                                    const SizedBox(height: 8),
                                    _SetupGuideCard(
                                      isSignedIn: session != null,
                                      hasPairing: settings.hasPairingFile,
                                      isVpnReady: device?.connected == true,
                                      onTapSignIn: () => _openLoginSheet(context),
                                      onTapInstall:
                                          isBusy ? null : () => _pickAndInstall(context),
                                    ),
                                  ],
                                ],
                              ),
                      ),
              ),
            ],
          ),
          bottomNavigationBar: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                AppSpacing.sm,
                AppSpacing.md,
                AppSpacing.sm,
              ),
              child: Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: FilledButton.icon(
                      key: const Key('install-ipa-button'),
                      onPressed: isBusy ? null : () => _pickAndInstall(context),
                      icon: const Icon(Icons.add_circle_outline_rounded),
                      label: const Text('Cài IPA ngoài'),
                    ),
                  ),
                  if (apps.isNotEmpty) ...[
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: OutlinedButton.icon(
                        key: const Key('refresh-all-button'),
                        onPressed: isBusy
                            ? null
                            : () => appsController.refreshAll(forceAll: true),
                        icon: const Icon(Icons.autorenew_rounded),
                        label: const Text('Gia hạn tất cả'),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _StatusStrip extends StatelessWidget {
  const _StatusStrip({
    required this.deviceStatus,
    required this.hasPairing,
    required this.appleEmail,
    required this.appCount,
    required this.onTapVpn,
    required this.onTapAppleId,
  });

  final DeviceStatus? deviceStatus;
  final bool hasPairing;
  final String? appleEmail;
  final int appCount;
  final VoidCallback onTapVpn;
  final VoidCallback onTapAppleId;

  @override
  Widget build(BuildContext context) {
    final vpnOk = deviceStatus?.connected == true;
    final vpnColor = vpnOk ? AppColors.emerald : AppColors.amber;
    final vpnLabel = vpnOk
        ? (deviceStatus?.deviceName ?? 'VPN Đã kết nối')
        : (hasPairing ? 'Kiểm tra VPN' : 'Thiếu Pairing');

    final idOk = appleEmail != null;
    final idColor = idOk ? AppColors.primary : AppColors.amber;

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          _StatusPill(
            icon: vpnOk ? Icons.vpn_lock_rounded : Icons.wifi_tethering_error_rounded,
            label: vpnLabel,
            color: vpnColor,
            onTap: onTapVpn,
          ),
          const SizedBox(width: 8),
          _StatusPill(
            icon: Icons.person_outline_rounded,
            label: appleEmail ?? 'Đăng nhập Apple ID',
            color: idColor,
            onTap: onTapAppleId,
          ),
          const SizedBox(width: 8),
          _StatusPill(
            icon: Icons.apps_rounded,
            label: '$appCount/3 app Free',
            color: appCount >= 3 ? AppColors.amber : AppColors.emerald,
          ),
        ],
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({
    required this.icon,
    required this.label,
    required this.color,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: color.withValues(alpha: 0.11),
      borderRadius: BorderRadius.circular(99),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(99),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: color),
              const SizedBox(width: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 160),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FeedbackBanner extends StatelessWidget {
  const _FeedbackBanner({
    required this.message,
    required this.isError,
    required this.onDismiss,
  });

  final String message;
  final bool isError;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final color = isError ? AppColors.rose : AppColors.emerald;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Row(
        children: [
          Icon(
            isError ? Icons.error_outline_rounded : Icons.check_circle_outline_rounded,
            color: color,
            size: 18,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(fontSize: 13, color: color, fontWeight: FontWeight.w500),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: onDismiss,
            icon: Icon(Icons.close_rounded, size: 16, color: color),
          ),
        ],
      ),
    );
  }
}

class _ExpiryWarningBanner extends StatelessWidget {
  const _ExpiryWarningBanner({
    required this.expiredApps,
    required this.soonApps,
    required this.now,
    required this.onRefresh,
  });

  final List<TrackedApp> expiredApps;
  final List<TrackedApp> soonApps;
  final DateTime now;
  final VoidCallback onRefresh;

  String _formatNames(List<TrackedApp> list) {
    if (list.length <= 2) {
      return list.map((a) => a.name).join(', ');
    }
    final firstTwo = list.take(2).map((a) => a.name).join(', ');
    return '$firstTwo và ${list.length - 2} app khác';
  }

  @override
  Widget build(BuildContext context) {
    final hasExpired = expiredApps.isNotEmpty;
    final color = hasExpired ? AppColors.rose : AppColors.amber;

    late final String message;
    if (hasExpired) {
      message = '${_formatNames(expiredApps)} đã hết hạn chữ ký — gia hạn lại ngay.';
    } else {
      final soonest = soonApps.reduce(
        (a, b) =>
            a.remainingDuration(now) <= b.remainingDuration(now) ? a : b,
      );
      message =
          '${_formatNames(soonApps)} sắp hết hạn (còn ${soonest.remainingBadgeText(now)}).';
    }

    return Container(
      key: const Key('expiry-warning-banner'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(
            hasExpired ? Icons.warning_amber_rounded : Icons.schedule_rounded,
            color: color,
            size: 18,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12.5,
                color: color,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            key: const Key('expiry-warning-refresh-button'),
            onPressed: onRefresh,
            style: TextButton.styleFrom(
              foregroundColor: color,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            ),
            child: const Text(
              'Gia hạn',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }
}

class _ActiveInstallBanner extends StatelessWidget {
  const _ActiveInstallBanner({required this.progress});

  final OperationProgress progress;

  @override
  Widget build(BuildContext context) {
    final pct = (progress.progress * 100).round().clamp(0, 100);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2.2),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    progress.stage,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                  ),
                ),
                Text(
                  '$pct%',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: LinearProgressIndicator(
                value: progress.progress > 0.04 ? progress.progress : null,
                minHeight: 6,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.isSignedIn,
    required this.hasPairing,
    required this.isVpnReady,
    required this.onTapSignIn,
    required this.onTapInstall,
  });

  final bool isSignedIn;
  final bool hasPairing;
  final bool isVpnReady;
  final VoidCallback onTapSignIn;
  final VoidCallback? onTapInstall;

  @override
  Widget build(BuildContext context) {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.all(AppSpacing.lg),
      children: [
        const SizedBox(height: 16),
        Center(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(22),
            child: Image.asset(
              'assets/icon/app_icon.png',
              width: 76,
              height: 76,
              errorBuilder: (_, _, _) => const Icon(Icons.shield_rounded, size: 64),
            ),
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'Cài IPA & Tự gia hạn 7 ngày',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Hoạt động trực tiếp trên iPhone như SideStore bằng Flutter + Rust.',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: AppSpacing.lg),
        _SetupGuideCard(
          isSignedIn: isSignedIn,
          hasPairing: hasPairing,
          isVpnReady: isVpnReady,
          onTapSignIn: onTapSignIn,
          onTapInstall: onTapInstall,
        ),
      ],
    );
  }
}

class _SetupGuideCard extends StatelessWidget {
  const _SetupGuideCard({
    required this.isSignedIn,
    required this.hasPairing,
    required this.isVpnReady,
    required this.onTapSignIn,
    required this.onTapInstall,
  });

  final bool isSignedIn;
  final bool hasPairing;
  final bool isVpnReady;
  final VoidCallback onTapSignIn;
  final VoidCallback? onTapInstall;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          children: [
            _StepTile(
              done: isSignedIn,
              title: '1. Đăng nhập Apple ID (hoặc nhập file tài khoản)',
              subtitle: 'Tạo chứng chỉ dev 7 ngày miễn phí',
              onTap: isSignedIn ? null : onTapSignIn,
            ),
            const Divider(height: 20),
            _StepTile(
              done: hasPairing,
              title: '2. Import Pairing File + Bật StosVPN',
              subtitle: 'Mở tab Cài đặt để nạp .mobiledevicepairing',
            ),
            const Divider(height: 20),
            _StepTile(
              done: false,
              title: '3. Chọn file .ipa từ Tệp (Files) để cài đặt',
              subtitle: isVpnReady
                  ? 'VPN đã sẵn sàng, bấm Cài IPA ngoài bên dưới'
                  : 'Tự động ký, cài qua AFC và theo dõi hạn 7 ngày',
              onTap: onTapInstall,
            ),
          ],
        ),
      ),
    );
  }
}

class _StepTile extends StatelessWidget {
  const _StepTile({
    required this.done,
    required this.title,
    required this.subtitle,
    this.onTap,
  });

  final bool done;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Row(
        children: [
          Icon(
            done ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
            color: done ? AppColors.emerald : AppColors.primary,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
          if (onTap != null) const Icon(Icons.chevron_right_rounded),
        ],
      ),
    );
  }
}
