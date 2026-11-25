import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ipa_auto_sign/core/bridge/rust_bridge.dart';

void main() {
  test('FfiSignerBackend talks to compiled macOS Rust dylib (including account export/import)', () async {
    final dylibPath =
        '${Directory.current.path}/rust/ipa_signer_core/target/release/libipa_signer_core.dylib';
    if (!Platform.isMacOS || !File(dylibPath).existsSync()) {
      return;
    }

    final backend = FfiSignerBackend(dylibPathOverride: dylibPath);
    await backend.init();

    final tempDir = Directory.systemTemp.createTempSync('ipa_ffi_smoke_');
    final dstDir = Directory.systemTemp.createTempSync('ipa_ffi_dst_');
    try {
      final apps = await backend.listApps(tempDir.path);
      expect(apps, isEmpty);

      final progress = await backend.getProgress();
      expect(progress.active, isFalse);

      final exported = await backend.exportAccount(
        dataDir: tempDir.path,
        email: 'ngodoan847@gmail.com',
        firstName: 'Ngo',
        lastName: 'Doan',
        teamId: 'JQ6JM9Z53G',
        teamName: 'Ngo Doan',
        accountLabel: 'Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)',
        spdBase64: 'c3BkX2RhdGE=',
        anisetteUrl: 'https://ani.iloader.app',
        passphrase: 'pin123',
        includePairing: false,
      );
      expect(exported.encrypted, isTrue);
      expect(File(exported.filePath).existsSync(), isTrue);

      final preview = await backend.inspectAccountFile(exported.filePath);
      expect(preview.email, 'ngodoan847@gmail.com');
      expect(preview.teamId, 'JQ6JM9Z53G');
      expect(preview.encrypted, isTrue);

      final imported = await backend.importAccount(
        dataDir: dstDir.path,
        filePath: exported.filePath,
        passphrase: 'pin123',
      );
      expect(imported.session.email, 'ngodoan847@gmail.com');
      expect(imported.session.teamId, 'JQ6JM9Z53G');
      expect(imported.session.spdBase64, 'c3BkX2RhdGE=');
    } finally {
      tempDir.deleteSync(recursive: true);
      dstDir.deleteSync(recursive: true);
    }
  });
}
