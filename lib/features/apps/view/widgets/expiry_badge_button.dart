import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/theme/app_theme.dart';
import '../../model/tracked_app.dart';

class ExpiryBadgeButton extends StatelessWidget {
  const ExpiryBadgeButton({
    super.key,
    required this.app,
    required this.now,
    required this.isRefreshing,
    required this.isBusyElsewhere,
    required this.progress,
    required this.onTap,
  });

  final TrackedApp app;
  final DateTime now;
  final bool isRefreshing;
  final bool isBusyElsewhere;
  final double progress;
  final VoidCallback onTap;

  Color _accentForSeverity(ExpirySeverity severity) {
    return switch (severity) {
      ExpirySeverity.healthy => AppColors.emerald,
      ExpirySeverity.warning => AppColors.amber,
      ExpirySeverity.critical => AppColors.rose,
    };
  }

  @override
  Widget build(BuildContext context) {
    final severity = app.severity(now);
    final accent = _accentForSeverity(severity);
    final disabled = isRefreshing || isBusyElsewhere;
    final pct = (progress * 100).round().clamp(0, 100);

    return Tooltip(
      message: 'Bấm để gia hạn ngay',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: Key('expiry-badge-${app.id}'),
          borderRadius: BorderRadius.circular(14),
          onTap: disabled
              ? null
              : () {
                  HapticFeedback.mediumImpact();
                  onTap();
                },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            constraints: const BoxConstraints(minWidth: 84, minHeight: 44),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: isRefreshing ? 0.18 : 0.12),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: accent.withValues(alpha: 0.35),
                width: 1.2,
              ),
            ),
            child: isRefreshing
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          value: progress > 0.04 ? progress : null,
                          strokeWidth: 2.2,
                          color: accent,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '$pct%',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: accent,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.refresh_rounded, size: 14, color: accent),
                          const SizedBox(width: 4),
                          Text(
                            app.remainingBadgeText(now),
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: accent,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ),
                      Text(
                        'Gia hạn',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: accent.withValues(alpha: 0.85),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}
