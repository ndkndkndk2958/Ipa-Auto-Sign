class AppleSession {
  const AppleSession({
    required this.email,
    required this.firstName,
    required this.lastName,
    required this.teamId,
    required this.teamName,
    required this.spdBase64,
    this.accountLabel,
    this.password,
  });

  final String email;
  final String firstName;
  final String lastName;
  final String teamId;
  final String teamName;
  final String spdBase64;
  final String? accountLabel;
  final String? password;

  String get displayName {
    final full = '$firstName $lastName'.trim();
    return full.isEmpty ? email : full;
  }

  String get formattedIdentity {
    if (accountLabel != null && accountLabel!.trim().isNotEmpty) {
      return accountLabel!;
    }
    return '$email ($teamId)';
  }

  AppleSession copyWith({String? password}) {
    return AppleSession(
      email: email,
      firstName: firstName,
      lastName: lastName,
      teamId: teamId,
      teamName: teamName,
      spdBase64: spdBase64,
      accountLabel: accountLabel,
      password: password ?? this.password,
    );
  }

  Map<String, dynamic> toJson() => {
    'email': email,
    'firstName': firstName,
    'lastName': lastName,
    'teamId': teamId,
    'teamName': teamName,
    'spdBase64': spdBase64,
    if (accountLabel != null) 'accountLabel': accountLabel,
    if (password != null && password!.isNotEmpty) 'password': password,
  };

  factory AppleSession.fromJson(Map<String, dynamic> json) {
    return AppleSession(
      email: json['email'] as String,
      firstName: (json['firstName'] as String?) ?? '',
      lastName: (json['lastName'] as String?) ?? '',
      teamId: json['teamId'] as String,
      teamName: (json['teamName'] as String?) ?? 'Personal Team',
      spdBase64: json['spdBase64'] as String,
      accountLabel: json['accountLabel'] as String?,
      password: json['password'] as String?,
    );
  }
}

class InstalledDevIdentity {
  const InstalledDevIdentity({
    required this.accountLabel,
    this.email,
    required this.teamId,
    required this.teamName,
    this.certificateTag,
    required this.expiresAtEpoch,
  });

  final String accountLabel;
  final String? email;
  final String teamId;
  final String teamName;
  final String? certificateTag;
  final int expiresAtEpoch;

  factory InstalledDevIdentity.fromJson(Map<String, dynamic> json) {
    return InstalledDevIdentity(
      accountLabel: json['accountLabel'] as String,
      email: json['email'] as String?,
      teamId: json['teamId'] as String,
      teamName: (json['teamName'] as String?) ?? 'Personal Team',
      certificateTag: json['certificateTag'] as String?,
      expiresAtEpoch: (json['expiresAtEpoch'] as num).toInt(),
    );
  }
}

class ExportedAccountResult {
  const ExportedAccountResult({
    required this.filePath,
    required this.fileName,
    required this.accountLabel,
    required this.encrypted,
    required this.includesPairing,
  });

  final String filePath;
  final String fileName;
  final String accountLabel;
  final bool encrypted;
  final bool includesPairing;

  factory ExportedAccountResult.fromJson(Map<String, dynamic> json) {
    return ExportedAccountResult(
      filePath: json['filePath'] as String,
      fileName: json['fileName'] as String,
      accountLabel: json['accountLabel'] as String,
      encrypted: (json['encrypted'] as bool?) ?? false,
      includesPairing: (json['includesPairing'] as bool?) ?? false,
    );
  }
}

class AccountFilePreview {
  const AccountFilePreview({
    required this.accountLabel,
    required this.email,
    required this.teamId,
    required this.teamName,
    required this.exportedAtEpoch,
    required this.encrypted,
    required this.includesPairing,
  });

  final String accountLabel;
  final String email;
  final String teamId;
  final String teamName;
  final int exportedAtEpoch;
  final bool encrypted;
  final bool includesPairing;

  factory AccountFilePreview.fromJson(Map<String, dynamic> json) {
    return AccountFilePreview(
      accountLabel: json['accountLabel'] as String,
      email: json['email'] as String,
      teamId: json['teamId'] as String,
      teamName: (json['teamName'] as String?) ?? 'Personal Team',
      exportedAtEpoch: (json['exportedAtEpoch'] as num).toInt(),
      encrypted: (json['encrypted'] as bool?) ?? false,
      includesPairing: (json['includesPairing'] as bool?) ?? false,
    );
  }
}

class ImportedAccountResult {
  const ImportedAccountResult({
    required this.session,
    required this.accountLabel,
    required this.anisetteUrl,
    this.restoredPairingJson,
  });

  final AppleSession session;
  final String accountLabel;
  final String anisetteUrl;
  final Map<String, dynamic>? restoredPairingJson;

  factory ImportedAccountResult.fromJson(Map<String, dynamic> json) {
    final rawSess = Map<String, dynamic>.from(json['session'] as Map);
    final label = (json['accountLabel'] as String?) ?? '';
    final session = AppleSession.fromJson({
      ...rawSess,
      if (label.isNotEmpty) 'accountLabel': label,
    });
    final pairingRaw = json['restoredPairing'];
    return ImportedAccountResult(
      session: session,
      accountLabel: label,
      anisetteUrl: (json['anisetteUrl'] as String?) ?? 'https://ani.iloader.app',
      restoredPairingJson: pairingRaw is Map
          ? Map<String, dynamic>.from(pairingRaw)
          : null,
    );
  }
}

class TrustedPhone {
  const TrustedPhone({
    required this.id,
    required this.numberWithDialCode,
    required this.lastTwoDigits,
    required this.pushMode,
  });

  final int id;
  final String numberWithDialCode;
  final String lastTwoDigits;
  final String pushMode;

  factory TrustedPhone.fromJson(Map<String, dynamic> json) {
    return TrustedPhone(
      id: (json['id'] as num).toInt(),
      numberWithDialCode: json['numberWithDialCode'] as String,
      lastTwoDigits: json['lastTwoDigits'] as String,
      pushMode: json['pushMode'] as String,
    );
  }
}

class TwoFactorPrompt {
  const TwoFactorPrompt({
    required this.unknown,
    required this.sms,
    this.lastError,
    this.selectedNumberId,
    required this.numbers,
  });

  final bool unknown;
  final bool sms;
  final String? lastError;
  final int? selectedNumberId;
  final List<TrustedPhone> numbers;

  factory TwoFactorPrompt.fromJson(Map<String, dynamic> json) {
    return TwoFactorPrompt(
      unknown: (json['unknown'] as bool?) ?? false,
      sms: (json['sms'] as bool?) ?? false,
      lastError: json['lastError'] as String?,
      selectedNumberId: (json['selectedNumberId'] as num?)?.toInt(),
      numbers: (json['numbers'] as List? ?? const [])
          .map((e) => TrustedPhone.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
    );
  }
}

class AuthPollResult {
  const AuthPollResult({
    required this.state,
    this.twoFactor,
    this.session,
    this.error,
  });

  final String state;
  final TwoFactorPrompt? twoFactor;
  final AppleSession? session;
  final String? error;

  factory AuthPollResult.fromJson(Map<String, dynamic> json) {
    final tf = json['twoFactor'];
    final sess = json['session'];
    return AuthPollResult(
      state: json['state'] as String,
      twoFactor: tf is Map ? TwoFactorPrompt.fromJson(Map<String, dynamic>.from(tf)) : null,
      session: sess is Map ? AppleSession.fromJson(Map<String, dynamic>.from(sess)) : null,
      error: json['error'] as String?,
    );
  }
}
