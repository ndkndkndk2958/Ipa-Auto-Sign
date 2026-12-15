import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;

import '../../features/apps/model/tracked_app.dart';

const int kReminderIdMin = 1000;
const int kReminderIdMaxExclusive = 4000;

class ScheduledExpiryReminder {
  const ScheduledExpiryReminder({
    required this.id,
    required this.appId,
    required this.scheduledAt,
    required this.title,
    required this.body,
  });

  final int id;
  final String appId;
  final DateTime scheduledAt;
  final String title;
  final String body;
}

List<ScheduledExpiryReminder> buildExpiryReminderSchedule({
  required List<TrackedApp> apps,
  required int thresholdDays,
  required DateTime now,
}) {
  const thresholdBaseId = 1000;
  const oneDayBaseId = 1500;
  const twelveHourBaseId = 2000;
  const twoHourBaseId = 2500;
  const expiredBaseId = 3000;
  const maxScheduledApps = 10;

  if (apps.isEmpty) return const [];

  final sorted = List<TrackedApp>.of(apps)
    ..sort((a, b) => a.expiresAtEpoch.compareTo(b.expiresAtEpoch));
  final count = sorted.length < maxScheduledApps ? sorted.length : maxScheduledApps;
  final days = thresholdDays.clamp(1, 5);
  final minScheduleAt = now.toUtc().add(const Duration(seconds: 5));

  final reminders = <ScheduledExpiryReminder>[];

  void tryAdd({
    required int id,
    required String appId,
    required DateTime at,
    required String title,
    required String body,
  }) {
    if (at.isAfter(minScheduleAt)) {
      reminders.add(
        ScheduledExpiryReminder(
          id: id,
          appId: appId,
          scheduledAt: at,
          title: title,
          body: body,
        ),
      );
    }
  }

  for (var i = 0; i < count; i++) {
    final app = sorted[i];
    final expiresUtc = DateTime.fromMillisecondsSinceEpoch(
      app.expiresAtEpoch * 1000,
      isUtc: true,
    );

    tryAdd(
      id: thresholdBaseId + i,
      appId: app.id,
      at: expiresUtc.subtract(Duration(days: days)),
      title: '${app.name} sắp hết hạn chữ ký',
      body: 'Còn $days ngày. Mở IPA Auto Sign hoặc bật Loopback VPN để gia hạn 7 ngày.',
    );

    if (days > 1) {
      tryAdd(
        id: oneDayBaseId + i,
        appId: app.id,
        at: expiresUtc.subtract(const Duration(hours: 24)),
        title: '${app.name} chỉ còn 1 ngày',
        body: 'Chứng chỉ 7 ngày sắp hết hạn. Mở IPA Auto Sign để gia hạn sớm.',
      );
    }

    tryAdd(
      id: twelveHourBaseId + i,
      appId: app.id,
      at: expiresUtc.subtract(const Duration(hours: 12)),
      title: 'Khẩn: ${app.name} còn 12 giờ',
      body: 'Chạm để mở IPA Auto Sign và gia hạn ngay trước khi chứng chỉ hết hạn.',
    );

    tryAdd(
      id: twoHourBaseId + i,
      appId: app.id,
      at: expiresUtc.subtract(const Duration(hours: 2)),
      title: 'Sắp hết hạn: ${app.name} còn 2 giờ',
      body: 'Gia hạn ngay trong IPA Auto Sign để tránh ứng dụng bị khóa không mở được.',
    );

    tryAdd(
      id: expiredBaseId + i,
      appId: app.id,
      at: expiresUtc,
      title: '${app.name} đã hết hạn chữ ký',
      body: 'Mở IPA Auto Sign và bật Loopback VPN để ký lại và gia hạn 7 ngày.',
    );
  }

  return reminders;
}

abstract interface class AppNotifier {
  Future<void> initialize();
  Future<bool> requestPermissions();
  Future<bool> arePermissionsGranted();
  Future<int> pendingReminderCount();
  Future<void> syncExpiryReminders({
    required List<TrackedApp> apps,
    required bool enabled,
    required int thresholdDays,
    DateTime? now,
  });
  Future<void> showImmediate({
    required int id,
    required String title,
    required String body,
  });
}

class LocalNotificationService implements AppNotifier {
  final FlutterLocalNotificationsPlugin _plugin = FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  static const _darwinDetails = DarwinNotificationDetails(
    presentAlert: true,
    presentBanner: true,
    presentList: true,
    presentBadge: true,
    presentSound: true,
  );

  static const _notificationDetails = NotificationDetails(
    iOS: _darwinDetails,
    macOS: _darwinDetails,
  );

  @override
  Future<void> initialize() async {
    if (_initialized) return;
    if (!(Platform.isIOS || Platform.isAndroid || Platform.isMacOS)) return;

    tz.initializeTimeZones();
    const darwin = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const settings = InitializationSettings(
      iOS: darwin,
      macOS: darwin,
      android: android,
    );

    await _plugin.initialize(settings);
    _initialized = true;
  }

  @override
  Future<bool> requestPermissions() async {
    await initialize();
    if (!_initialized) return false;
    if (Platform.isIOS) {
      final granted = await _plugin
          .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()
          ?.requestPermissions(alert: true, badge: true, sound: true);
      return granted ?? false;
    }
    if (Platform.isMacOS) {
      final granted = await _plugin
          .resolvePlatformSpecificImplementation<MacOSFlutterLocalNotificationsPlugin>()
          ?.requestPermissions(alert: true, badge: true, sound: true);
      return granted ?? false;
    }
    if (Platform.isAndroid) {
      final granted = await _plugin
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
      return granted ?? true;
    }
    return false;
  }

  @override
  Future<bool> arePermissionsGranted() async {
    await initialize();
    if (!_initialized) return false;
    if (Platform.isIOS) {
      final opts = await _plugin
          .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()
          ?.checkPermissions();
      return (opts?.isEnabled ?? false) || (opts?.isProvisionalEnabled ?? false);
    }
    if (Platform.isMacOS) {
      final opts = await _plugin
          .resolvePlatformSpecificImplementation<MacOSFlutterLocalNotificationsPlugin>()
          ?.checkPermissions();
      return (opts?.isEnabled ?? false) || (opts?.isProvisionalEnabled ?? false);
    }
    if (Platform.isAndroid) {
      final enabled = await _plugin
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.areNotificationsEnabled();
      return enabled ?? true;
    }
    return false;
  }

  @override
  Future<int> pendingReminderCount() async {
    await initialize();
    if (!_initialized) return 0;
    final pending = await _plugin.pendingNotificationRequests();
    return pending
        .where((r) => r.id >= kReminderIdMin && r.id < kReminderIdMaxExclusive)
        .length;
  }

  @override
  Future<void> syncExpiryReminders({
    required List<TrackedApp> apps,
    required bool enabled,
    required int thresholdDays,
    DateTime? now,
  }) async {
    await initialize();
    if (!_initialized) return;

    final pending = await _plugin.pendingNotificationRequests();
    for (final req in pending) {
      if (req.id >= kReminderIdMin && req.id < kReminderIdMaxExclusive) {
        await _plugin.cancel(req.id);
      }
    }

    if (!enabled || apps.isEmpty) return;

    final reminders = buildExpiryReminderSchedule(
      apps: apps,
      thresholdDays: thresholdDays,
      now: now ?? DateTime.now(),
    );

    for (final r in reminders) {
      await _plugin.zonedSchedule(
        r.id,
        r.title,
        r.body,
        tz.TZDateTime.fromMillisecondsSinceEpoch(
          tz.UTC,
          r.scheduledAt.millisecondsSinceEpoch,
        ),
        _notificationDetails,
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
      );
    }
  }

  @override
  Future<void> showImmediate({
    required int id,
    required String title,
    required String body,
  }) async {
    await initialize();
    if (!_initialized) return;
    await _plugin.show(id, title, body, _notificationDetails);
  }
}
