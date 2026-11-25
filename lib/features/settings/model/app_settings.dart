class AppSettings {
  const AppSettings({
    this.vpnIp = '10.7.0.1',
    this.anisetteUrl = 'https://ani.iloader.app',
    this.autoRefreshEnabled = true,
    this.autoRefreshThresholdDays = 2,
    this.notificationsEnabled = true,
    this.reuseMainExtensions = true,
    this.pairingFileName,
    this.pairingUdid,
    this.lastAutoRefreshEpoch,
    this.lastAutoRefreshMessage,
  });

  final String vpnIp;
  final String anisetteUrl;
  final bool autoRefreshEnabled;
  final int autoRefreshThresholdDays;
  final bool notificationsEnabled;
  final bool reuseMainExtensions;
  final String? pairingFileName;
  final String? pairingUdid;
  final int? lastAutoRefreshEpoch;
  final String? lastAutoRefreshMessage;

  bool get hasPairingFile => pairingFileName != null && pairingFileName!.isNotEmpty;

  AppSettings copyWith({
    String? vpnIp,
    String? anisetteUrl,
    bool? autoRefreshEnabled,
    int? autoRefreshThresholdDays,
    bool? notificationsEnabled,
    bool? reuseMainExtensions,
    String? pairingFileName,
    String? pairingUdid,
    int? lastAutoRefreshEpoch,
    String? lastAutoRefreshMessage,
  }) {
    return AppSettings(
      vpnIp: vpnIp ?? this.vpnIp,
      anisetteUrl: anisetteUrl ?? this.anisetteUrl,
      autoRefreshEnabled: autoRefreshEnabled ?? this.autoRefreshEnabled,
      autoRefreshThresholdDays: autoRefreshThresholdDays ?? this.autoRefreshThresholdDays,
      notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
      reuseMainExtensions: reuseMainExtensions ?? this.reuseMainExtensions,
      pairingFileName: pairingFileName ?? this.pairingFileName,
      pairingUdid: pairingUdid ?? this.pairingUdid,
      lastAutoRefreshEpoch: lastAutoRefreshEpoch ?? this.lastAutoRefreshEpoch,
      lastAutoRefreshMessage: lastAutoRefreshMessage ?? this.lastAutoRefreshMessage,
    );
  }
}
