import 'dart:io';

import 'package:flutter/material.dart';

import '../../../../core/theme/app_theme.dart';
import '../../model/tracked_app.dart';
import 'expiry_badge_button.dart';

class AppCard extends StatelessWidget {
  const AppCard({
    super.key,
    required this.app,
    required this.now,
    required this.isRefreshing,
    required this.isBusyElsewhere,
    required this.progress,
    required this.stage,
    required this.onTapRefreshBadge,
    required this.onToggleAutoRefresh,
    required this.onRemove,
  });

  final TrackedApp app;
  final DateTime now;
  final bool isRefreshing;
  final bool isBusyElsewhere;
  final double progress;
  final String stage;
  final VoidCallback onTapRefreshBadge;
  final ValueChanged<bool> onToggleAutoRefresh;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final subtle = theme.textTheme.bodySmall?.color?.withValues(alpha: 0.65);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _AppIconBox(
                  iconPath: app.iconPath,
                  name: app.name,
                  isSelfApp: app.isSelfApp,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              app.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          if (app.isSelfApp) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: AppColors.primary.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: const Text(
                                'Ứng dụng này',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.primary,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'v${app.version} · ${app.originalBundleId}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(color: subtle),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Icon(
                            app.autoRefreshEnabled
                                ? Icons.autorenew_rounded
                                : Icons.pause_circle_outline_rounded,
                            size: 13,
                            color: app.autoRefreshEnabled ? AppColors.primary : subtle,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              app.detailedRemainingText(now),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: subtle,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                ExpiryBadgeButton(
                  app: app,
                  now: now,
                  isRefreshing: isRefreshing,
                  isBusyElsewhere: isBusyElsewhere,
                  progress: progress,
                  onTap: onTapRefreshBadge,
                ),
                PopupMenuButton<String>(
                  padding: EdgeInsets.zero,
                  icon: Icon(Icons.more_vert_rounded, color: subtle),
                  onSelected: (value) {
                    if (value == 'toggle_auto') {
                      onToggleAutoRefresh(!app.autoRefreshEnabled);
                    } else if (value == 'remove') {
                      onRemove();
                    }
                  },
                  itemBuilder: (context) => [
                    PopupMenuItem(
                      value: 'toggle_auto',
                      child: Row(
                        children: [
                          Icon(
                            app.autoRefreshEnabled
                                ? Icons.notifications_off_outlined
                                : Icons.autorenew_rounded,
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            app.autoRefreshEnabled
                                ? 'Tắt tự gia hạn'
                                : 'Bật tự gia hạn',
                          ),
                        ],
                      ),
                    ),
                    if (!app.isSelfApp)
                      const PopupMenuItem(
                        value: 'remove',
                        child: Row(
                          children: [
                            Icon(Icons.delete_outline_rounded, size: 18, color: AppColors.rose),
                            SizedBox(width: 8),
                            Text(
                              'Xoá khỏi danh sách',
                              style: TextStyle(color: AppColors.rose),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ],
            ),
            if (isRefreshing) ...[
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(99),
                child: LinearProgressIndicator(
                  value: progress > 0.04 ? progress : null,
                  minHeight: 6,
                ),
              ),
              if (stage.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  stage,
                  style: theme.textTheme.labelSmall?.copyWith(color: subtle),
                ),
              ],
            ],
            if (!isRefreshing && app.lastError != null && app.lastError!.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: AppColors.rose.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.error_outline_rounded, size: 16, color: AppColors.rose),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        app.lastError!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, color: AppColors.rose),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _AppIconBox extends StatelessWidget {
  const _AppIconBox({
    required this.iconPath,
    required this.name,
    required this.isSelfApp,
  });

  final String? iconPath;
  final String name;
  final bool isSelfApp;

  @override
  Widget build(BuildContext context) {
    final path = iconPath;
    final hasFile = path != null && path.isNotEmpty && File(path).existsSync();
    final initial = name.trim().isEmpty ? '?' : name.trim()[0].toUpperCase();

    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: hasFile
          ? Image.file(
              File(path),
              width: 52,
              height: 52,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) =>
                  isSelfApp ? _selfFallback(initial) : _fallback(initial),
            )
          : (isSelfApp ? _selfFallback(initial) : _fallback(initial)),
    );
  }

  Widget _selfFallback(String initial) {
    return Image.asset(
      'assets/icon/app_icon.png',
      width: 52,
      height: 52,
      fit: BoxFit.cover,
      errorBuilder: (_, _, _) => _fallback(initial),
    );
  }

  Widget _fallback(String initial) {
    return Container(
      width: 52,
      height: 52,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [AppColors.deepIndigo, AppColors.primary],
        ),
      ),
      alignment: Alignment.center,
      child: Text(
        initial,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 22,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
