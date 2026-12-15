import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/services/notification_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../apps/controller/apps_controller.dart';
import '../controller/settings_controller.dart';

class AutoRefreshScreen extends StatefulWidget {
  const AutoRefreshScreen({
    super.key,
    required this.settingsController,
    required this.appsController,
    required this.notifier,
  });

  final SettingsController settingsController;
  final AppsController appsController;
  final AppNotifier notifier;

  static const String shortcutRefreshUrl = 'ipaautosign://refresh-all';

  @override
  State<AutoRefreshScreen> createState() => _AutoRefreshScreenState();
}

class _AutoRefreshScreenState extends State<AutoRefreshScreen>
    with WidgetsBindingObserver {
  bool? _permissionGranted;
  int _pendingCount = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.settingsController.addListener(_onControllersChanged);
    widget.appsController.addListener(_onControllersChanged);
    _refreshNotificationStatus();
  }

  @override
  void dispose() {
    widget.settingsController.removeListener(_onControllersChanged);
    widget.appsController.removeListener(_onControllersChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _handleResumed();
    }
  }

  Future<void> _handleResumed() async {
    final wasGranted = _permissionGranted;
    await _refreshNotificationStatus();
    if (wasGranted == false &&
        _permissionGranted == true &&
        widget.settingsController.settings.notificationsEnabled) {
      await widget.appsController.resyncSchedulesFromSettings();
      await _refreshNotificationStatus();
    }
  }

  void _onControllersChanged() {
    _refreshNotificationStatus();
  }

  Future<void> _refreshNotificationStatus() async {
    final granted = await widget.notifier.arePermissionsGranted();
    final pending = await widget.notifier.pendingReminderCount();
    if (!mounted) return;
    if (granted != _permissionGranted || pending != _pendingCount) {
      setState(() {
        _permissionGranted = granted;
        _pendingCount = pending;
      });
    }
  }

  Future<void> _requestAndResync() async {
    final granted = await widget.notifier.requestPermissions();
    await widget.appsController.resyncSchedulesFromSettings();
    await _refreshNotificationStatus();
    if (!granted && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'iOS đang chặn thông báo. Hãy bật trong Cài đặt iPhone > Thông báo > IPA Auto Sign.',
          ),
        ),
      );
    }
  }

  String _notificationSubtitle(int thresholdDays) {
    final days = thresholdDays.clamp(1, 5);
    if (days > 1) {
      return 'Nhắc trước $days ngày, 1 ngày, 12 giờ, 2 giờ và khi hết hạn, hoặc khi chạy nền lỗi.';
    }
    return 'Nhắc trước 1 ngày, 12 giờ, 2 giờ và khi hết hạn, hoặc khi chạy nền lỗi.';
  }

  String _formatEpoch(int? epoch) {
    if (epoch == null) return 'Chưa chạy tự động lần nào';
    final dt = DateTime.fromMillisecondsSinceEpoch(epoch * 1000).toLocal();
    final dd = dt.day.toString().padLeft(2, '0');
    final mm = dt.month.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    return '$dd/$mm lúc $hh:$min';
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([widget.settingsController, widget.appsController]),
      builder: (context, _) {
        final s = widget.settingsController.settings;
        final theme = Theme.of(context);

        return Scaffold(
          appBar: AppBar(
            title: const Text(
              'Tự động gia hạn',
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
          ),
          body: ListView(
            padding: const EdgeInsets.all(AppSpacing.md),
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          'Tự động gia hạn chữ ký (iOS Background)',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                        subtitle: const Text(
                          'Dùng BGAppRefreshTask / BGProcessingTask gia hạn ngầm khi sắp hết hạn 7 ngày.',
                        ),
                        value: s.autoRefreshEnabled,
                        onChanged: (val) async {
                          await widget.settingsController.setAutoRefreshEnabled(val);
                          await widget.appsController.resyncSchedulesFromSettings();
                          await _refreshNotificationStatus();
                        },
                      ),
                      const Divider(height: 24),
                      Text(
                        'Gia hạn trước khi hết hạn',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      SegmentedButton<int>(
                        segments: const [
                          ButtonSegment(value: 1, label: Text('1 ngày')),
                          ButtonSegment(value: 2, label: Text('2 ngày')),
                          ButtonSegment(value: 3, label: Text('3 ngày')),
                        ],
                        selected: {s.autoRefreshThresholdDays.clamp(1, 3)},
                        onSelectionChanged: (set) async {
                          await widget.settingsController.setThresholdDays(set.first);
                          await widget.appsController.resyncSchedulesFromSettings();
                          await _refreshNotificationStatus();
                        },
                      ),
                      const Divider(height: 24),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          'Thông báo nhắc trước hạn',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(_notificationSubtitle(s.autoRefreshThresholdDays)),
                        value: s.notificationsEnabled,
                        onChanged: (val) async {
                          await widget.settingsController.setNotificationsEnabled(val);
                          if (val) {
                            await _requestAndResync();
                          } else {
                            await widget.appsController.resyncSchedulesFromSettings();
                            await _refreshNotificationStatus();
                          }
                        },
                      ),
                      if (s.notificationsEnabled && _permissionGranted == false) ...[
                        const SizedBox(height: 8),
                        Container(
                          key: const Key('notification-permission-warning'),
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          decoration: BoxDecoration(
                            color: AppColors.amber.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: AppColors.amber.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.notifications_off_outlined,
                                size: 18,
                                color: AppColors.amber,
                              ),
                              const SizedBox(width: 8),
                              const Expanded(
                                child: Text(
                                  'iOS chưa cấp quyền thông báo nên app không thể nhắc trước khi hết hạn.',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              TextButton(
                                key: const Key('grant-notification-permission-button'),
                                onPressed: _requestAndResync,
                                child: const Text('Cấp quyền'),
                              ),
                            ],
                          ),
                        ),
                      ],
                      if (s.notificationsEnabled && _permissionGranted == true) ...[
                        const SizedBox(height: 8),
                        Row(
                          key: const Key('notification-status-row'),
                          children: [
                            const Icon(
                              Icons.notifications_active_outlined,
                              size: 16,
                              color: AppColors.emerald,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Đã lên lịch $_pendingCount thông báo nhắc hạn',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            TextButton(
                              key: const Key('test-notification-button'),
                              onPressed: () async {
                                await widget.notifier.showImmediate(
                                  id: 9099,
                                  title: 'Thông báo IPA Auto Sign hoạt động',
                                  body: 'Bạn sẽ nhận được cảnh báo trước khi chứng chỉ 7 ngày hết hạn.',
                                );
                              },
                              child: const Text('Gửi thử'),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.history_rounded, color: AppColors.primary),
                          const SizedBox(width: 8),
                          Text(
                            'Lần tự gia hạn gần nhất',
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _formatEpoch(s.lastAutoRefreshEpoch),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (s.lastAutoRefreshMessage != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          s.lastAutoRefreshMessage!,
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: widget.appsController.isBusy
                              ? null
                              : () => widget.appsController.refreshAll(forceAll: false),
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: const Text('Chạy kiểm tra & gia hạn app sắp hết hạn'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.bolt_rounded, color: AppColors.amber),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Tự động hoá 100% qua Phím tắt iOS',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'iOS không cho phép app tự bật VPN khi chạy nền. Tạo Automation trong app Phím tắt (Shortcuts) để tự bật StosVPN/LocalDevVPN và gọi URL Scheme bên dưới mỗi ngày:',
                        style: theme.textTheme.bodySmall,
                      ),
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: AppColors.primary.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: [
                            const Expanded(
                              child: SelectableText(
                                AutoRefreshScreen.shortcutRefreshUrl,
                                style: TextStyle(
                                  fontFamily: 'Menlo',
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Sao chép URL Scheme',
                              onPressed: () {
                                Clipboard.setData(
                                  const ClipboardData(
                                    text: AutoRefreshScreen.shortcutRefreshUrl,
                                  ),
                                );
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      'Đã sao chép ${AutoRefreshScreen.shortcutRefreshUrl}',
                                    ),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.copy_rounded, size: 18),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      const _GuideLine(
                        step: '1',
                        text: 'Mở Phím tắt -> Tự động hoá -> Tạo mục mới (ví dụ: 08:00 hàng ngày hoặc Khi cắm sạc).',
                      ),
                      const SizedBox(height: 6),
                      const _GuideLine(
                        step: '2',
                        text: 'Chọn "Chạy ngay lập tức" để không cần xác nhận tay.',
                      ),
                      const SizedBox(height: 6),
                      const _GuideLine(
                        step: '3',
                        text: 'Thêm tác vụ "Connect VPN" (StosVPN / LocalDevVPN).',
                      ),
                      const SizedBox(height: 6),
                      const _GuideLine(
                        step: '4',
                        text: 'Thêm tác vụ "Mở URL" với địa chỉ ipaautosign://refresh-all.',
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _GuideLine extends StatelessWidget {
  const _GuideLine({required this.step, required this.text});

  final String step;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 20,
          height: 20,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppColors.primary.withValues(alpha: 0.14),
            shape: BoxShape.circle,
          ),
          child: Text(
            step,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: AppColors.primary,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(text, style: Theme.of(context).textTheme.bodySmall),
        ),
      ],
    );
  }
}
