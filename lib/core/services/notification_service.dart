import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;

import '../../features/apps/model/tracked_app.dart';

abstract interface class AppNotifier {
  Future<void> initialize();
  Future<void> requestPermissions();
  Future<void> syncExpiryReminders({
    required List<TrackedApp> apps,
    required bool enabled,
    required int thresholdDays,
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

  static const int _warningNotificationBaseId = 1000;
  static const int _criticalNotificationBaseId = 2000;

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
  Future<void> requestPermissions() async {
    await initialize();
    if (!_initialized) return;
    await _plugin
        .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()
        ?.requestPermissions(alert: true, badge: true, sound: true);
  }

  @override
  Future<void> syncExpiryReminders({
    required List<TrackedApp> apps,
    required bool enabled,
    required int thresholdDays,
  }) async {
    await initialize();
    if (!_initialized) return;

    for (var i = 0; i < 20; i++) {
      await _plugin.cancel(_warningNotificationBaseId + i);
      await _plugin.cancel(_criticalNotificationBaseId + i);
    }

    if (!enabled || apps.isEmpty) return;

    final now = DateTime.now();
    const details = NotificationDetails(
      iOS: DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
      ),
    );

    for (var i = 0; i < apps.length && i < 10; i++) {
      final app = apps[i];
      final warningTime = app.expiresAt.subtract(Duration(days: thresholdDays));
      if (warningTime.isAfter(now)) {
        await _plugin.zonedSchedule(
          _warningNotificationBaseId + i,
          '${app.name} sắp hết hạn chữ ký',
          'Còn $thresholdDays ngày. Mở IPA Auto Sign hoặc bật Loopback VPN để tự gia hạn 7 ngày.',
          tz.TZDateTime.from(warningTime, tz.local),
          details,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
        );
      }

      final criticalTime = app.expiresAt.subtract(const Duration(hours: 12));
      if (criticalTime.isAfter(now)) {
        await _plugin.zonedSchedule(
          _criticalNotificationBaseId + i,
          'Khẩn: ${app.name} còn 12 giờ',
          'Chạm để mở IPA Auto Sign và gia hạn ngay trước khi chứng chỉ hết hạn.',
          tz.TZDateTime.from(criticalTime, tz.local),
          details,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
        );
      }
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
    const details = NotificationDetails(
      iOS: DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
      ),
    );
    await _plugin.show(id, title, body, details);
  }
}
