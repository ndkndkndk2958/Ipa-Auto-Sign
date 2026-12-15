import 'package:flutter_test/flutter_test.dart';
import 'package:ipa_auto_sign/core/services/notification_service.dart';
import 'package:ipa_auto_sign/features/apps/model/tracked_app.dart';

void main() {
  final fixedNow = DateTime.utc(2026, 12, 15, 12, 0, 0);

  TrackedApp makeApp({
    required String id,
    required String name,
    required Duration remaining,
  }) {
    final exp = fixedNow.add(remaining).millisecondsSinceEpoch ~/ 1000;
    return TrackedApp(
      id: id,
      name: name,
      originalBundleId: 'com.example.$id',
      signedBundleId: 'com.example.$id.TEAM1',
      version: '1.0',
      ipaPath: '/tmp/$id.ipa',
      signedAtEpoch: exp - 7 * 86400,
      expiresAtEpoch: exp,
      teamId: 'TEAM1',
      autoRefreshEnabled: true,
    );
  }

  test('schedules all 5 milestones for 7-day app when thresholdDays = 2', () {
    final app = makeApp(
      id: 'app-7d',
      name: 'Delta',
      remaining: const Duration(days: 7),
    );

    final reminders = buildExpiryReminderSchedule(
      apps: [app],
      thresholdDays: 2,
      now: fixedNow,
    );

    expect(reminders.length, 5);
    expect(reminders.map((r) => r.id).toList(), [1000, 1500, 2000, 2500, 3000]);

    final expiresAt = fixedNow.add(const Duration(days: 7));
    expect(reminders[0].scheduledAt, expiresAt.subtract(const Duration(days: 2)));
    expect(reminders[1].scheduledAt, expiresAt.subtract(const Duration(hours: 24)));
    expect(reminders[2].scheduledAt, expiresAt.subtract(const Duration(hours: 12)));
    expect(reminders[3].scheduledAt, expiresAt.subtract(const Duration(hours: 2)));
    expect(reminders[4].scheduledAt, expiresAt);
  });

  test('does not duplicate 1-day milestone when thresholdDays = 1', () {
    final app = makeApp(
      id: 'app-7d',
      name: 'Delta',
      remaining: const Duration(days: 7),
    );

    final reminders = buildExpiryReminderSchedule(
      apps: [app],
      thresholdDays: 1,
      now: fixedNow,
    );

    expect(reminders.length, 4);
    expect(reminders.map((r) => r.id).toList(), [1000, 2000, 2500, 3000]);
  });

  test('skips past milestones and schedules only future ones when 6h left', () {
    final app = makeApp(
      id: 'app-6h',
      name: 'Retro',
      remaining: const Duration(hours: 6),
    );

    final reminders = buildExpiryReminderSchedule(
      apps: [app],
      thresholdDays: 2,
      now: fixedNow,
    );

    expect(reminders.length, 2);
    expect(reminders.map((r) => r.id).toList(), [2500, 3000]);
  });

  test('schedules 0 reminders when app is already expired', () {
    final app = makeApp(
      id: 'app-exp',
      name: 'OldApp',
      remaining: const Duration(minutes: -10),
    );

    final reminders = buildExpiryReminderSchedule(
      apps: [app],
      thresholdDays: 2,
      now: fixedNow,
    );

    expect(reminders, isEmpty);
  });

  test('sorts by earliest expiry and caps at 10 apps (max 50 reminders)', () {
    final apps = List.generate(
      12,
      (i) => makeApp(
        id: 'app-$i',
        name: 'App $i',
        remaining: Duration(days: 7, hours: 12 - i),
      ),
    );

    final reminders = buildExpiryReminderSchedule(
      apps: apps,
      thresholdDays: 2,
      now: fixedNow,
    );

    // 10 apps * 5 milestones = 50 <= iOS 64 limit
    expect(reminders.length, 50);
    // Earliest-expiring app (app-11 with 7d+1h) must get index 0 (id 1000).
    expect(reminders.first.appId, 'app-11');
    expect(reminders.first.id, 1000);
    // Latest-expiring apps (app-0, app-1) are excluded past the 10-app cap.
    expect(reminders.any((r) => r.appId == 'app-0'), isFalse);
    expect(reminders.any((r) => r.appId == 'app-1'), isFalse);
  });
}
