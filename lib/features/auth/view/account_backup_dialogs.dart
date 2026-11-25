import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../../core/bridge/rust_bridge.dart';
import '../../../core/services/native_bridge_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../apps/model/tracked_app.dart';
import '../../settings/controller/settings_controller.dart';
import '../controller/auth_controller.dart';
import '../model/auth_state.dart';

/// Opens the native iPhone Files picker on iOS, falling back to FilePicker elsewhere.
Future<String?> pickFileFromDevice(NativeBridge nativeBridge) async {
  if (Platform.isIOS) {
    return nativeBridge.pickFileFromFiles();
  }
  final result = await FilePicker.platform.pickFiles(type: FileType.any);
  return result?.files.single.path;
}

Future<void> showExportAccountDialog({
  required BuildContext context,
  required AuthController authController,
  required SettingsController settingsController,
  required NativeBridge nativeBridge,
  required Future<String> Function() getDataDir,
}) async {
  final session = authController.session;
  if (session == null) return;

  final passController = TextEditingController();
  var includePairing = settingsController.settings.hasPairingFile;
  var exporting = false;
  String? errorMsg;

  await showDialog<void>(
    context: context,
    builder: (dialogCtx) {
      return StatefulBuilder(
        builder: (ctx, setState) {
          return AlertDialog(
            title: const Text('Xuất file tài khoản'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    authController.installedIdentity?.accountLabel ??
                        session.formattedIdentity,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      color: AppColors.primary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'File .ipasignaccount chứa phiên Apple ID, Anisette và private key ký IPA để đăng nhập lại mà không cần nhập mật khẩu/2FA.',
                    style: Theme.of(ctx).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: passController,
                    obscureText: true,
                    enabled: !exporting,
                    decoration: const InputDecoration(
                      labelText: 'Mật khẩu bảo vệ (tuỳ chọn)',
                      hintText: 'Để trống nếu không mã hoá',
                    ),
                  ),
                  if (settingsController.settings.hasPairingFile) ...[
                    const SizedBox(height: 8),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Kèm Pairing File'),
                      value: includePairing,
                      onChanged: exporting
                          ? null
                          : (v) => setState(() => includePairing = v),
                    ),
                  ],
                  if (errorMsg != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      errorMsg!,
                      style: const TextStyle(color: AppColors.rose, fontSize: 12),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: exporting ? null : () => Navigator.of(dialogCtx).pop(),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: exporting
                    ? null
                    : () async {
                        setState(() {
                          exporting = true;
                          errorMsg = null;
                        });
                        try {
                          final dir = await getDataDir();
                          final exported = await authController.exportAccountFile(
                            dataDir: dir,
                            anisetteUrl: settingsController.settings.anisetteUrl,
                            passphrase: passController.text,
                            includePairing: includePairing,
                          );
                          var savedToFiles = false;
                          if (Platform.isIOS) {
                            savedToFiles = await nativeBridge.exportFileToFiles(
                              exported.filePath,
                            );
                          }
                          if (dialogCtx.mounted) {
                            Navigator.of(dialogCtx).pop();
                          }
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  savedToFiles
                                      ? 'Đã lưu ${exported.fileName} vào Tệp (Files).'
                                      : 'Đã xuất file: ${exported.filePath}',
                                ),
                              ),
                            );
                          }
                        } catch (e) {
                          setState(() {
                            exporting = false;
                            errorMsg = e.toString();
                          });
                        }
                      },
                child: exporting
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('Xuất file'),
              ),
            ],
          );
        },
      );
    },
  );
  passController.dispose();
}

Future<bool> showImportAccountFlow({
  required BuildContext context,
  required AuthController authController,
  required SettingsController settingsController,
  required NativeBridge nativeBridge,
  required Future<String> Function() getDataDir,
  String? presetFilePath,
}) async {
  final filePath = presetFilePath ?? await pickFileFromDevice(nativeBridge);
  if (filePath == null || !context.mounted) return false;

  AccountFilePreview preview;
  try {
    preview = await authController.inspectAccountFile(filePath);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('File tài khoản không hợp lệ: $e')),
      );
    }
    return false;
  }

  if (!context.mounted) return false;

  final passController = TextEditingController();
  var importing = false;
  String? errorMsg;
  var succeeded = false;

  await showDialog<void>(
    context: context,
    builder: (dialogCtx) {
      return StatefulBuilder(
        builder: (ctx, setState) {
          return AlertDialog(
            title: const Text('Nhập tài khoản Apple ID'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: AppColors.primary.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          preview.accountLabel,
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            color: AppColors.primary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Team: ${preview.teamName} (${preview.teamId})',
                          style: Theme.of(ctx).textTheme.bodySmall,
                        ),
                        if (preview.includesPairing)
                          Text(
                            'Bao gồm Pairing File',
                            style: Theme.of(ctx).textTheme.labelSmall,
                          ),
                      ],
                    ),
                  ),
                  if (preview.encrypted) ...[
                    const SizedBox(height: 12),
                    TextField(
                      controller: passController,
                      obscureText: true,
                      enabled: !importing,
                      decoration: const InputDecoration(
                        labelText: 'Mật khẩu mở khoá file',
                      ),
                    ),
                  ],
                  if (errorMsg != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      errorMsg!,
                      style: const TextStyle(color: AppColors.rose, fontSize: 12),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: importing ? null : () => Navigator.of(dialogCtx).pop(),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: importing
                    ? null
                    : () async {
                        setState(() {
                          importing = true;
                          errorMsg = null;
                        });
                        try {
                          final dir = await getDataDir();
                          final imported = await authController.importAccountFile(
                            dataDir: dir,
                            filePath: filePath,
                            passphrase: preview.encrypted ? passController.text : null,
                          );
                          await settingsController.setAnisetteUrl(imported.anisetteUrl);
                          final pairingJson = imported.restoredPairingJson;
                          if (pairingJson != null) {
                            await settingsController.applyImportedPairing(
                              PairingSummary.fromJson(pairingJson),
                            );
                          }
                          succeeded = true;
                          if (dialogCtx.mounted) {
                            Navigator.of(dialogCtx).pop();
                          }
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Đã khôi phục tài khoản ${imported.accountLabel}',
                                ),
                              ),
                            );
                          }
                        } on BackendException catch (e) {
                          setState(() {
                            importing = false;
                            errorMsg = e.message;
                          });
                        } catch (e) {
                          setState(() {
                            importing = false;
                            errorMsg = e.toString();
                          });
                        }
                      },
                child: importing
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('Đăng nhập ngay'),
              ),
            ],
          );
        },
      );
    },
  );
  passController.dispose();
  return succeeded;
}
