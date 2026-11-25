import 'dart:convert';
import 'dart:typed_data';

enum ExpirySeverity { healthy, warning, critical }

class TrackedApp {
  const TrackedApp({
    required this.id,
    required this.name,
    required this.originalBundleId,
    required this.signedBundleId,
    required this.version,
    required this.ipaPath,
    this.iconPath,
    required this.signedAtEpoch,
    required this.expiresAtEpoch,
    required this.teamId,
    this.profileUuid,
    required this.autoRefreshEnabled,
    this.isSelfApp = false,
    this.lastError,
  });

  final String id;
  final String name;
  final String originalBundleId;
  final String signedBundleId;
  final String version;
  final String ipaPath;
  final String? iconPath;
  final int signedAtEpoch;
  final int expiresAtEpoch;
  final String teamId;
  final String? profileUuid;
  final bool autoRefreshEnabled;
  final bool isSelfApp;
  final String? lastError;

  factory TrackedApp.fromJson(Map<String, dynamic> json) {
    return TrackedApp(
      id: json['id'] as String,
      name: json['name'] as String,
      originalBundleId: json['originalBundleId'] as String,
      signedBundleId: json['signedBundleId'] as String,
      version: json['version'] as String,
      ipaPath: json['ipaPath'] as String,
      iconPath: json['iconPath'] as String?,
      signedAtEpoch: (json['signedAtEpoch'] as num).toInt(),
      expiresAtEpoch: (json['expiresAtEpoch'] as num).toInt(),
      teamId: json['teamId'] as String,
      profileUuid: json['profileUuid'] as String?,
      autoRefreshEnabled: (json['autoRefreshEnabled'] as bool?) ?? true,
      isSelfApp: (json['isSelfApp'] as bool?) ?? false,
      lastError: json['lastError'] as String?,
    );
  }

  DateTime get signedAt =>
      DateTime.fromMillisecondsSinceEpoch(signedAtEpoch * 1000, isUtc: true).toLocal();

  DateTime get expiresAt =>
      DateTime.fromMillisecondsSinceEpoch(expiresAtEpoch * 1000, isUtc: true).toLocal();

  Duration remainingDuration(DateTime now) {
    final nowEpoch = now.millisecondsSinceEpoch ~/ 1000;
    final diff = expiresAtEpoch - nowEpoch;
    return Duration(seconds: diff > 0 ? diff : 0);
  }

  int remainingDaysCeil(DateTime now) {
    final secs = remainingDuration(now).inSeconds;
    if (secs <= 0) return 0;
    return (secs + 86399) ~/ 86400;
  }

  bool isExpired(DateTime now) => remainingDuration(now).inSeconds <= 0;

  bool needsRefresh(DateTime now, int thresholdDays) {
    return remainingDuration(now).inSeconds <= thresholdDays * 86400;
  }

  ExpirySeverity severity(DateTime now) {
    final secs = remainingDuration(now).inSeconds;
    if (secs < 86400) return ExpirySeverity.critical;
    if (secs <= 3 * 86400) return ExpirySeverity.warning;
    return ExpirySeverity.healthy;
  }

  /// Fraction of the 7-day cycle remaining (`0.0..1.0`).
  double remainingFraction(DateTime now) {
    const sevenDays = 7 * 86400;
    final secs = remainingDuration(now).inSeconds;
    return (secs / sevenDays).clamp(0.0, 1.0);
  }

  String remainingBadgeText(DateTime now) {
    final secs = remainingDuration(now).inSeconds;
    if (secs <= 0) return 'Hết hạn';
    if (secs < 3600) {
      final mins = (secs / 60).ceil().clamp(1, 59);
      return '$mins phút';
    }
    if (secs < 86400) {
      final hours = (secs / 3600).ceil().clamp(1, 23);
      return '$hours giờ';
    }
    final days = remainingDaysCeil(now);
    return '$days ngày';
  }

  String detailedRemainingText(DateTime now) {
    final dur = remainingDuration(now);
    if (dur.inSeconds <= 0) return 'Đã hết hạn · Chạm để gia hạn';
    final days = dur.inDays;
    final hours = dur.inHours.remainder(24);
    if (days > 0) {
      return 'Còn $days ngày $hours giờ · Chạm để gia hạn';
    }
    final mins = dur.inMinutes.remainder(60);
    return 'Còn $hours giờ $mins phút · Chạm để gia hạn';
  }
}

class IpaMetadata {
  const IpaMetadata({
    required this.name,
    required this.bundleId,
    required this.version,
    this.minOsVersion,
    this.iconPngBase64,
    this.fileSizeBytes = 0,
  });

  final String name;
  final String bundleId;
  final String version;
  final String? minOsVersion;
  final String? iconPngBase64;
  final int fileSizeBytes;

  String get formattedSizeMb {
    if (fileSizeBytes <= 0) return '';
    final mb = fileSizeBytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  Uint8List? get iconBytes {
    final b64 = iconPngBase64;
    if (b64 == null || b64.isEmpty) return null;
    try {
      return base64Decode(b64);
    } catch (_) {
      return null;
    }
  }

  factory IpaMetadata.fromJson(Map<String, dynamic> json) {
    return IpaMetadata(
      name: json['name'] as String,
      bundleId: json['bundleId'] as String,
      version: json['version'] as String,
      minOsVersion: json['minOsVersion'] as String?,
      iconPngBase64: json['iconPngBase64'] as String?,
      fileSizeBytes: ((json['fileSizeBytes'] as num?) ?? 0).toInt(),
    );
  }
}

class OperationProgress {
  const OperationProgress({
    required this.active,
    required this.operation,
    this.targetId,
    required this.stage,
    required this.progress,
  });

  const OperationProgress.idle()
    : active = false,
      operation = '',
      targetId = null,
      stage = '',
      progress = 0.0;

  final bool active;
  final String operation;
  final String? targetId;
  final String stage;
  final double progress;

  factory OperationProgress.fromJson(Map<String, dynamic> json) {
    return OperationProgress(
      active: (json['active'] as bool?) ?? false,
      operation: (json['operation'] as String?) ?? '',
      targetId: json['targetId'] as String?,
      stage: (json['stage'] as String?) ?? '',
      progress: ((json['progress'] as num?) ?? 0.0).toDouble().clamp(0.0, 1.0),
    );
  }
}

class DeviceStatus {
  const DeviceStatus({
    required this.connected,
    this.deviceName,
    this.udid,
    required this.pairingValid,
    this.error,
    this.errorCode,
  });

  final bool connected;
  final String? deviceName;
  final String? udid;
  final bool pairingValid;
  final String? error;
  final String? errorCode;

  factory DeviceStatus.fromJson(Map<String, dynamic> json) {
    return DeviceStatus(
      connected: (json['connected'] as bool?) ?? false,
      deviceName: json['deviceName'] as String?,
      udid: json['udid'] as String?,
      pairingValid: (json['pairingValid'] as bool?) ?? false,
      error: json['error'] as String?,
      errorCode: json['errorCode'] as String?,
    );
  }
}

class PairingSummary {
  const PairingSummary({
    this.udid,
    required this.hostId,
    required this.wifiMacAddress,
    required this.path,
  });

  final String? udid;
  final String hostId;
  final String wifiMacAddress;
  final String path;

  factory PairingSummary.fromJson(Map<String, dynamic> json) {
    return PairingSummary(
      udid: json['udid'] as String?,
      hostId: json['hostId'] as String,
      wifiMacAddress: json['wifiMacAddress'] as String,
      path: json['path'] as String,
    );
  }
}

class RefreshFailure {
  const RefreshFailure({
    required this.appId,
    required this.appName,
    required this.error,
    this.errorCode,
  });

  final String appId;
  final String appName;
  final String error;
  final String? errorCode;

  factory RefreshFailure.fromJson(Map<String, dynamic> json) {
    return RefreshFailure(
      appId: json['appId'] as String,
      appName: json['appName'] as String,
      error: json['error'] as String,
      errorCode: json['errorCode'] as String?,
    );
  }
}

class RefreshSummary {
  const RefreshSummary({
    required this.refreshedIds,
    required this.failed,
    required this.skippedIds,
  });

  final List<String> refreshedIds;
  final List<RefreshFailure> failed;
  final List<String> skippedIds;

  factory RefreshSummary.fromJson(Map<String, dynamic> json) {
    return RefreshSummary(
      refreshedIds: List<String>.from(json['refreshedIds'] as List? ?? const []),
      failed: (json['failed'] as List? ?? const [])
          .map((e) => RefreshFailure.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
      skippedIds: List<String>.from(json['skippedIds'] as List? ?? const []),
    );
  }
}

class SelfAppSyncResult {
  const SelfAppSyncResult({
    this.selfApp,
    this.installedIdentityJson,
  });

  final TrackedApp? selfApp;
  final Map<String, dynamic>? installedIdentityJson;

  factory SelfAppSyncResult.fromJson(Map<String, dynamic> json) {
    final selfRaw = json['selfApp'];
    final idRaw = json['installedIdentity'];
    return SelfAppSyncResult(
      selfApp: selfRaw is Map
          ? TrackedApp.fromJson(Map<String, dynamic>.from(selfRaw))
          : null,
      installedIdentityJson: idRaw is Map
          ? Map<String, dynamic>.from(idRaw)
          : null,
    );
  }
}
