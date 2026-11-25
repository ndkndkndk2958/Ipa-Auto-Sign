import 'package:flutter_test/flutter_test.dart';
import 'package:ipa_auto_sign/features/apps/model/tracked_app.dart';

void main() {
  final now = DateTime.utc(2026, 11, 25, 12, 0, 0);
  int epochPlus(Duration d) => now.add(d).millisecondsSinceEpoch ~/ 1000;

  TrackedApp makeApp(Duration remaining) {
    final exp = epochPlus(remaining);
    return TrackedApp(
      id: 'app-1',
      name: 'Delta',
      originalBundleId: 'com.rileytestut.Delta',
      signedBundleId: 'com.rileytestut.Delta.TEAM123',
      version: '1.6',
      ipaPath: '/tmp/delta.ipa',
      signedAtEpoch: exp - 7 * 86400,
      expiresAtEpoch: exp,
      teamId: 'TEAM123',
      autoRefreshEnabled: true,
    );
  }

  test('formats remaining badge countdown and severity across 7-day window', () {
    final sixDays = makeApp(const Duration(days: 5, hours: 12));
    expect(sixDays.remainingDaysCeil(now), 6);
    expect(sixDays.remainingBadgeText(now), '6 ngày');
    expect(sixDays.severity(now), ExpirySeverity.healthy);
    expect(sixDays.needsRefresh(now, 2), isFalse);

    final twoDays = makeApp(const Duration(days: 1, hours: 18));
    expect(twoDays.remainingDaysCeil(now), 2);
    expect(twoDays.remainingBadgeText(now), '2 ngày');
    expect(twoDays.severity(now), ExpirySeverity.warning);
    expect(twoDays.needsRefresh(now, 2), isTrue);

    final fourteenHours = makeApp(const Duration(hours: 14));
    expect(fourteenHours.remainingDaysCeil(now), 1);
    expect(fourteenHours.remainingBadgeText(now), '14 giờ');
    expect(fourteenHours.severity(now), ExpirySeverity.critical);
    expect(fourteenHours.isExpired(now), isFalse);

    final expired = makeApp(const Duration(minutes: -5));
    expect(expired.remainingDaysCeil(now), 0);
    expect(expired.remainingBadgeText(now), 'Hết hạn');
    expect(expired.severity(now), ExpirySeverity.critical);
    expect(expired.isExpired(now), isTrue);
  });
}
