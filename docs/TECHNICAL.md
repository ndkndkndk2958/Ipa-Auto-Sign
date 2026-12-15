# Tài liệu Kỹ thuật — IPA Auto Sign

Tài liệu này mô tả kiến trúc hệ thống, thiết kế module, giao thức FFI/MethodChannel, các luồng nghiệp vụ, mô hình lưu trữ & bảo mật, quy trình build/test và xử lý sự cố của dự án **IPA Auto Sign**.

---

## 1. Tổng quan kiến trúc (System Architecture)

**IPA Auto Sign** hoạt động theo kiến trúc 3 tầng chạy hoàn toàn trên iPhone (on-device sideloading), không phụ thuộc máy tính sau bước tạo Pairing File ban đầu:

1. **Flutter Presentation & MVC Layer (`lib/`)**: UI Material 3 (Light/Dark), quản lý trạng thái bằng `ChangeNotifier` Controllers và tiêm phụ thuộc trực tiếp qua constructor để kiểm thử độc lập.
2. **Platform & FFI Bridge (`lib/core/`, `ios/Runner/`, `ios/IpaSignerCore/`)**:
   - `FfiSignerBackend` (`dart:ffi` + `DynamicLibrary.process()`) gọi trực tiếp các hàm C ABI trong static library Rust.
   - `NativeBridgeService` (`MethodChannel: com.ndk.ipa_auto_sign/native`) kết nối với `AppDelegate.swift` cho `BGTaskScheduler`, `UIDocumentPickerViewController`, `Bundle.main.bundlePath`, URL Scheme và mở file từ app Tệp/AirDrop.
3. **Rust Core Engine (`rust/ipa_signer_core/`)**: Xử lý toàn bộ logic mạng/mật mã/hệ thống trên Tokio multi-thread runtime (`isideload` + `idevice` + `rustls`), giao tiếp với Apple GrandSlam/Developer API qua Anisette v3 và giao tiếp với các daemon nội bộ trên iPhone (`lockdownd`, `misagent`, `AFC`, `InstallationProxy`) thông qua Loopback VPN (`10.7.0.1:62078`).

```mermaid
flowchart TD
    UI["Flutter UI & Views (lib/features/*/view)"] --> CTRL["MVC Controllers (Apps / Auth / Settings)"]
    CTRL -->|"MethodChannel: com.ndk.ipa_auto_sign/native"| SWIFT["AppDelegate.swift (BGTask, UIDocumentPicker, URL/File)"]
    CTRL -->|"dart:ffi (Isolate.run / sync)"| FFI["FfiSignerBackend (lib/core/bridge/rust_bridge.dart)"]
    CTRL --> SEC["SecureSessionStore (iOS Keychain)"]
    CTRL --> NOTIF["LocalNotificationService"]
    CTRL --> PREFS["SharedPreferences"]

    SWIFT -->|"IpaSignerForceLink.exportedSymbols()"| XC["IpaSignerCore.xcframework (libipa_signer_core.a)"]
    FFI -->|"DynamicLibrary.process()"| XC

    XC --> TOKIO["Rust Core (Tokio 4-thread RT + rustls/ring)"]
    TOKIO -->|"HTTPS (GSA + Developer API)"| APPLE["Apple Servers + Anisette v3"]
    TOKIO -->|"TCP 10.7.0.1:62078 (Loopback VPN + PairingFile)"| DAEMONS["iOS Daemons (lockdownd, misagent, AFC, InstallationProxy)"]
    TOKIO --> FS["App Support Storage (tracked_apps.json, ipas/, icons/, isideload_store/, exports/)"]
```

---

## 2. Cấu trúc mã nguồn & Thiết kế Module

### 2.1. Tầng Flutter (Practical MVC)

Ứng dụng áp dụng MVC thực dụng với ranh giới tách biệt theo 3 feature chính và các core service:

#### `lib/main.dart` (Composition Root & Lifecycle Router)
- **`IpaAutoSignApp`**: Nhận các dependency tuỳ chọn qua constructor (`SignerBackend?`, `SessionStore?`, `NativeBridge?`, `AppNotifier?`, `getDataDir?`, `nowProvider?`) giúp widget/integration test inject fake mà không cần DI container.
- **`_boot()`**: Khởi tạo tuần tự `LocalNotificationService` → `SettingsController.load()` → `AuthController.loadSession()` → `AppsController.initialize()` → đăng ký callback `onBackgroundRefreshTriggered` → gọi `NativeBridgeService.initializeAndConsumePending()`.
- **`HomeShell`**:
  - Quản lý `IndexedStack` 3 tab: **Ứng dụng** (`AppsScreen`), **Tự động** (`AutoRefreshScreen`), **Cài đặt** (`SettingsScreen`).
  - Lắng nghe `WidgetsBindingObserver.didChangeAppLifecycleState`: mỗi lần app quay lại foreground (`AppLifecycleState.resumed`), gọi `appsController.syncSelfAppOnly()` để cập nhật hạn chứng chỉ của chính app nếu vừa được gia hạn từ bên ngoài (ví dụ Xcode hoặc Shortcuts).
  - Lắng nghe `NativeLaunchEvent` stream để định tuyến `UrlActionEvent` (`refresh-all`, `refresh?bundleId=...`) và `IncomingFileEvent` (`.mobiledevicepairing`, `.ipasignaccount`, `.ipa`).

#### `lib/core/`
| File | Thành phần chính | Trách nhiệm |
|---|---|---|
| `bridge/rust_bridge.dart` | `SignerBackend`, `FfiSignerBackend`, `BackendException` | Interface backend, đóng gói/giải gói JSON envelope qua FFI, tự động giải phóng con trỏ chuỗi Rust. |
| `services/native_bridge_service.dart` | `NativeBridge`, `NativeBridgeService`, `NativeLaunchEvent` | Wrapper cho `MethodChannel('com.ndk.ipa_auto_sign/native')`, stream sự kiện cold/warm launch từ iOS. |
| `services/secure_session_store.dart` | `SessionStore`, `SecureSessionStore` | Lưu `AppleSession` JSON trong iOS Keychain dưới key `com.ndk.ipa_auto_sign.apple_session` với `KeychainAccessibility.first_unlock` (cần thiết để `BGTask` đọc được khi thiết bị đã mở khoá ít nhất 1 lần sau boot). |
| `services/notification_service.dart` | `AppNotifier`, `LocalNotificationService` | Quản lý lịch nhắc hết hạn theo ngưỡng + cảnh báo khẩn trước 12 giờ + thông báo kết quả chạy nền. |
| `theme/app_theme.dart` | `AppColors`, `AppSpacing`, `AppTheme` | Định nghĩa bảng màu (`primary`, `primaryCyan`, `emerald`, `amber`, `rose`) và Material 3 Light/Dark theme. |

#### `lib/features/apps/`
- **Model (`tracked_app.dart`)**:
  - `TrackedApp`: Tính toán `remainingDuration`, `remainingDaysCeil`, `isExpired`, `needsRefresh(now, thresholdDays)`, `remainingFraction` (trên chu kỳ 7 ngày = `7 * 86400s`), `severity`:
    - `critical`: `< 86400s` (dưới 24 giờ hoặc đã hết hạn) → màu đỏ `AppColors.rose`.
    - `warning`: `<= 3 * 86400s` (còn 1–3 ngày) → màu vàng `AppColors.amber`.
    - `healthy`: `> 3 * 86400s` → màu xanh `AppColors.emerald`.
  - `IpaMetadata`, `OperationProgress`, `DeviceStatus`, `PairingSummary`, `RefreshFailure`, `RefreshSummary`, `SelfAppSyncResult`.
- **Controller (`apps_controller.dart`)**:
  - `AppsController`: Điều phối vòng đời thao tác (`_beginOperation` / `_endOperation`), polling tiến độ FFI mỗi `140ms` (`_progressTimer`), cập nhật đếm ngược UI mỗi `1 phút` (`_countdownTicker`), đồng bộ lại lịch thông báo và `BGTaskScheduler` (`_syncSchedules()`), xử lý `AUTH_EXPIRED` để tự động xoá session đã hết hạn.
- **View (`view/`)**: `AppsScreen`, `AppCard`, `ExpiryBadgeButton`, `IpaConfirmSheet`.

#### `lib/features/auth/`
- **Model (`auth_state.dart`)**: `AppleSession`, `InstalledDevIdentity`, `ExportedAccountResult`, `AccountFilePreview`, `ImportedAccountResult`, `TrustedPhone`, `TwoFactorPrompt`, `AuthPollResult`.
- **Controller (`auth_controller.dart`)**: Polling trạng thái đăng nhập mỗi `250ms` (`authPoll()`), gửi action 2FA (`submit_code`, `send_sms`, `send_to_devices`, `resend`, `abort`), lưu session vào `SessionStore`, điều phối export/import `.ipasignaccount`.
- **View (`view/`)**: `AppleLoginSheet` (form email/password + form OTP 6 số + chip SMS), `account_backup_dialogs.dart` (`showExportAccountDialog`, `showImportAccountFlow`, `pickFileFromDevice`).

#### `lib/features/settings/`
- **Model (`app_settings.dart`)**: Giá trị mặc định `vpnIp = '10.7.0.1'`, `anisetteUrl = 'https://ani.iloader.app'`, `autoRefreshEnabled = true`, `autoRefreshThresholdDays = 2`, `notificationsEnabled = true`, `reuseMainExtensions = true`.
- **Controller (`settings_controller.dart`)**: Lưu trữ cấu hình qua `SharedPreferences` (xem mục 5.2).
- **View (`view/`)**: `SettingsScreen` (tài khoản, Pairing File, Loopback VPN IP + test connection, Anisette v3 presets, `reuseMainExtensions`), `AutoRefreshScreen` (cấu hình BGTask, chọn ngưỡng 1–3 ngày, lịch sử chạy nền, hướng dẫn iOS Shortcuts).

---

### 2.2. Tầng Rust Core (`rust/ipa_signer_core/src/`)

Crate `ipa_signer_core` (Rust edition `2024`, `crate-type = ["staticlib", "cdylib", "rlib"]`):

| Module | Vai trò & Thiết kế cốt lõi |
|---|---|
| `lib.rs` | Export 8 module công khai: `account_backup`, `auth`, `device`, `ffi`, `ipa`, `models`, `signer`, `storage`. |
| `models.rs` | Các DTO `#[serde(rename_all = "camelCase")]`, `FfiEnvelope<T>`, `CoreError { code: Option<&'static str>, message: String }`, `ProvisioningProfileInfo` (kèm `developer_cert_sha256`), hằng số `DEFAULT_VPN_IP = "10.7.0.1"`, `DEFAULT_ANISETTE_URL = "https://ani.iloader.app"`, `SEVEN_DAYS_SECS = 604_800`, `SELF_APP_ID = "self-ipa-auto-sign"`. |
| `ffi.rs` | Lớp ranh giới C ABI: bọc mọi call trong `ffi_guard` (`std::panic::catch_unwind`), parse JSON đầu vào, serialize `FfiEnvelope<T>` thành `CString::into_raw()`, điều hướng `autosign_refresh_app` qua `refresh_tracked_app()`, cung cấp `autosign_free_string`. |
| `auth.rs` | Khởi tạo Tokio multi-thread runtime (`OnceLock<Runtime>`, `worker_threads(4)`), cài đặt `rustls::crypto::ring::default_provider()`, quản lý `AuthManager` (`Mutex<AuthInternalState>` + `tokio::sync::mpsc::unbounded_channel` cho 2FA callback), trích xuất SPD dưới dạng binary plist Base64, khôi phục `DeveloperSession` từ SPD. |
| `device.rs` | Validate & import `.mobiledevicepairing` bằng `idevice::pairing_file::PairingFile`, dựng `TcpProvider` tới `vpn_ip:62078`, kiểm tra `LockdownClient` (timeout `6s`), duy trì `HeartbeatSession` (`com.apple.mobile.heartbeat` Marco/Polo) và đồng bộ provisioning profiles qua `MisagentClient::copy_all()` (timeout `10s`, giữ `is_self_app` đứng đầu). |
| `ipa.rs` | Đọc `Info.plist` & icon trực tiếp từ `ZipArchive` mà không giải nén; giải mã CMS `.mobileprovision` và trích xuất X.509 DER `DeveloperCertificates[0]` Subject CN (`OID 2.5.4.3`) cùng danh sách SHA-256 `developer_cert_sha256`; chuyển đổi ảnh icon `CgBI` PNG độc quyền của Apple sang PNG RGBA chuẩn; đóng gói live `.app` bundle thành `.ipa` sạch (`package_app_bundle_to_ipa`). |
| `signer.rs` | Quản lý `OperationProgress` toàn cục; gia hạn tại chỗ qua `MisagentClient` (`refresh_tracked_app()` / `try_renew_profile_via_misagent()` + `profiles_share_signing_cert()`); chỉ fallback ký lại & cài qua `install_signed_bundle` (giữ `HeartbeatSession` + stream 256 KB lên `PublicStaging/` + `preferred_bundle_id`) khi đổi team hoặc cert cũ bị thu hồi; dọn thư mục tạm bằng RAII `TempBundleCleanup`; thực thi `sync_self_app` & `refresh_all_expiring`. |
| `account_backup.rs` | Xuất, xem trước và nhập file `.ipasignaccount` (format `ipa_auto_sign_account_v1`) kèm tuỳ chọn mã hoá AES-256-GCM + PBKDF2-HMAC-SHA256 (`100_000` vòng). |
| `storage.rs` | Quản lý `StorageLayout`, tự khôi phục đường dẫn container UUID cũ (`resolve_ipa_path`, `resolve_icon_path`) khi `load_apps()` và đọc/ghi atomic `tracked_apps.json` (`write` ra `tracked_apps.json.tmp` rồi `rename`). |

---

### 2.3. Tầng iOS Native (`ios/`)

- **`ios/Runner/AppDelegate.swift`**:
  - Gọi `_ = IpaSignerForceLink.exportedSymbols()` ngay đầu `application(_:didFinishLaunchingWithOptions:)` để giữ symbol FFI trong binary Release.
  - Đăng ký `BGAppRefreshTask` (`com.ndk.ipa_auto_sign.refresh`) và `BGProcessingTask` (`com.ndk.ipa_auto_sign.processing`).
  - Xử lý `UIDocumentPickerViewController` (mở copy vào `<tmp>/Picked/` hoặc export file qua Share/Files).
  - Hàng đợi `pendingEvents` + cờ `flutterReady`: mọi file hoặc URL scheme nhận được khi app cold-start sẽ được giữ lại cho tới khi Dart gọi `consumePendingLaunchEvents`.
- **`ios/IpaSignerCore/`**: Local CocoaPod đóng gói `IpaSignerCore.xcframework` (chứa `ios-arm64` và `ios-arm64-simulator`), liên kết với `c++`, `resolv`, `Security.framework`, `SystemConfiguration.framework`.

---

## 3. Đặc tả Giao tiếp FFI & MethodChannel

### 3.1. Cơ chế chống Dead-Stripping trên Xcode Release
Trên iOS, `dart:ffi` tra cứu symbol tại runtime bằng `DynamicLibrary.process()` (`dlsym(RTLD_DEFAULT, ...)`). Khi Xcode build cấu hình `Release` (`DEAD_CODE_STRIPPING = YES`), linker sẽ loại bỏ mọi hàm C trong static library `libipa_signer_core.a` nếu không có tham chiếu tĩnh từ mã nguồn app.

Giải pháp trong dự án:
1. Header `ios/IpaSignerCore/Classes/ipa_signer_core.h` khai báo toàn bộ 20 hàm `autosign_*`.
2. `IpaSignerForceLink.m` tạo mảng con trỏ hàm tĩnh chứa địa chỉ của cả 20 hàm `autosign_*` và trả về qua `+[IpaSignerForceLink exportedSymbols]`.
3. `AppDelegate.swift` gọi `_ = IpaSignerForceLink.exportedSymbols()` tại startup, buộc linker giữ nguyên toàn bộ symbol table của Rust Core trong `IpaSignerCore.framework` (được CocoaPods `use_frameworks!` đóng gói và liên kết động từ `Runner`).

### 3.2. Chiến lược Threading & Quản lý bộ nhớ
- **Memory safety**: Mọi hàm Rust trả về `*mut c_char` cấp phát bằng `CString::into_raw()`. Phía Dart (`_callNativeSync` trong `lib/core/bridge/rust_bridge.dart`) đọc chuỗi bằng `toDartString()` rồi **luôn giải phóng** trong khối `finally` bằng `autosign_free_string(resultPtr)`.
- **Isolate offloading**: Các hàm có I/O đĩa, giải nén/nén ZIP, mạng Apple GSA hoặc giao tiếp TCP Loopback VPN chạy qua `Isolate.run(...)` (`_callAsync`) để không chặn UI thread của Flutter.
- **Sync calls**: `autosign_get_progress`, `autosign_auth_start`, `autosign_auth_poll`, `autosign_auth_submit_2fa` gọi đồng bộ (`_callSync`) vì chỉ đọc/ghi `Mutex` hoặc gửi tín hiệu `mpsc` trong bộ nhớ (độ trễ sub-millisecond). Riêng `autosign_auth_start` spawn task bất đồng bộ lên global `TOKIO_RT` rồi trả về ngay.

### 3.3. Danh sách 20 hàm C FFI (`autosign_*`)

Mọi hàm đều trả về JSON theo cấu trúc `FfiEnvelope<T>`:
```json
{
  "ok": true,
  "data": { ... },
  "error": null,
  "errorCode": null
}
```

| Hàm C FFI | Tham số đầu vào | Chế độ gọi từ Dart | Giá trị `data` trả về |
|---|---|---|---|
| `autosign_init` | `void` | Async (`Isolate.run`) | `"ready"` (cài `rustls` Ring provider & khởi động `TOKIO_RT`) |
| `autosign_free_string` | `char *ptr` | Sync (`finally`) | `void` (thu hồi `CString`) |
| `autosign_get_progress` | `void` | Sync | `OperationProgress` |
| `autosign_list_apps` | `const char *data_dir` | Async | `Vec<TrackedApp>` |
| `autosign_remove_app` | JSON `{ dataDir, appId }` | Async | `Vec<TrackedApp>` sau khi xoá app + file `.ipa`/icon |
| `autosign_set_auto_refresh` | JSON `{ dataDir, appId, enabled }` | Async | `Vec<TrackedApp>` |
| `autosign_inspect_ipa` | `const char *ipa_path` | Async | `IpaMetadata` |
| `autosign_import_pairing` | JSON `{ dataDir, sourcePath }` | Async | `PairingSummary` |
| `autosign_check_device` | JSON `{ dataDir, vpnIp }` | Async | `DeviceStatus` |
| `autosign_sync_expirations` | JSON `{ dataDir, vpnIp }` | Async | `Vec<TrackedApp>` đã cập nhật từ `misagent` |
| `autosign_auth_start` | JSON `{ dataDir, email, password, anisetteUrl }` | Sync (spawns async task) | `true` |
| `autosign_auth_poll` | `void` | Sync | `AuthPollResponse` (`idle`/`pending`/`needs_2fa`/`authenticated`/`failed`) |
| `autosign_auth_submit_2fa` | JSON `{ action, code?, phoneId? }` | Sync | `true` |
| `autosign_install_ipa` | JSON `{ dataDir, ipaPath, email, spdBase64, vpnIp, anisetteUrl, reuseMainExtensions }` | Async | `TrackedApp` |
| `autosign_refresh_app` | JSON `{ dataDir, appId, email, spdBase64, vpnIp, anisetteUrl, reuseMainExtensions }` | Async | `TrackedApp` |
| `autosign_refresh_all` | JSON `{ dataDir, email, spdBase64, vpnIp, anisetteUrl, thresholdDays, forceAll, reuseMainExtensions }` | Async | `RefreshSummary` |
| `autosign_sync_self_app` | JSON `{ dataDir, bundlePath }` | Async | `SelfAppSyncResult` |
| `autosign_export_account` | JSON `{ dataDir, email, firstName, lastName, teamId, teamName, accountLabel?, spdBase64, anisetteUrl, passphrase?, includePairing }` | Async | `ExportedAccountResult` |
| `autosign_inspect_account_file` | `const char *file_path` | Async | `AccountFilePreview` |
| `autosign_import_account` | JSON `{ dataDir, filePath, passphrase? }` | Async | `ImportedAccountResult` |

### 3.4. Bảng mã lỗi chuẩn hoá (`errorCode`)

| Mã lỗi (`errorCode`) | Nguồn phát sinh | Ý nghĩa & Hành động của tầng Dart |
|---|---|---|
| `PAIRING_MISSING` | `device.rs` | Chưa có file `pairing.mobiledevicepairing` trong `data_dir`. |
| `INVALID_PAIRING_FILE` | `device.rs` | File pairing không hợp lệ hoặc hỏng cấu trúc plist. |
| `VPN_UNREACHABLE` | `device.rs`, `signer.rs` | Không kết nối được `lockdownd` / `misagent` tại `vpn_ip:62078` hoặc pairing bị từ chối. |
| `VPN_TIMEOUT` | `device.rs`, `signer.rs` | Hết thời gian kết nối Loopback VPN (`6s` check / `8s` install / `10s` sync). |
| `AUTH_EXPIRED` | `auth.rs` | SPD hỏng, giải mã thất bại hoặc phiên Apple GrandSlam hết hạn. `AppsController` tự xoá session Keychain & yêu cầu đăng nhập lại. |
| `IPA_MISSING` | `ffi.rs`, `signer.rs` | File `.ipa` lưu trữ trong `ipas/` không còn tồn tại khi gia hạn. |
| `PASSPHRASE_REQUIRED` | `account_backup.rs` | File `.ipasignaccount` có `encrypted: true` nhưng chưa truyền mật khẩu. |
| `INVALID_PASSPHRASE` | `account_backup.rs` | Sai mật khẩu mở khoá hoặc ciphertext AES-256-GCM không hợp lệ. |
| `INVALID_ACCOUNT_FILE` | `account_backup.rs` | Sai format (`!= ipa_auto_sign_account_v1`), lỗi base64, thiếu `salt`/`nonce`/`spd` hoặc pairing nhúng lỗi. |
| `RUST_PANIC` | `ffi.rs` | Panic bên trong Rust bị chặn tại biên FFI bởi `catch_unwind`. |
| `SERIALIZE_ERROR` / `NUL_ERROR` | `ffi.rs` | Lỗi nội bộ khi serialize JSON hoặc chuỗi chứa ký tự NUL. |

### 3.5. Đặc tả `MethodChannel`, URL Schemes & UTIs

**Channel**: `com.ndk.ipa_auto_sign/native`

| Hướng gọi | Tên method | Tham số / Giá trị trả về |
|---|---|---|
| Dart → Swift | `scheduleBackgroundRefresh` | `{ enabled: bool, earliestSeconds: int }` → `true` |
| Dart → Swift | `consumePendingLaunchEvents` | `void` → `List<Map>` (đồng thời đánh dấu `flutterReady = true`) |
| Dart → Swift | `getSelfBundleInfo` | `void` → `{ bundlePath, bundleId, displayName }` |
| Dart → Swift | `pickFileFromFiles` | `void` → `String?` (đã copy vào `<tmp>/Picked/`) |
| Dart → Swift | `exportFileToFiles` | `{ sourcePath: String }` → `bool` |
| Swift → Dart | `onNativeEvent` | `{ type: "file", path }` hoặc `{ type: "url", action, bundleId? }` |
| Swift → Dart | `onBackgroundRefreshTriggered` | `{ kind: "refresh" \| "processing" }` → `bool` (`success`) |

**URL Schemes (`Info.plist`)**: `ipaautosign://` và `autosign://`
- `ipaautosign://refresh-all` → chuyển về tab Ứng dụng và chạy `refreshAll(forceAll: true)`.
- `ipaautosign://refresh?bundleId=<id>` → tìm app khớp `originalBundleId` hoặc `signedBundleId` và chạy `refreshApp(id)`.

**Document Types & Imported UTIs (`Info.plist`)**:
- `com.apple.itunes.ipa` (`.ipa`)
- `com.ndk.ipa_auto_sign.pairingfile` (`.mobiledevicepairing`)
- `com.ndk.ipa_auto_sign.account` (`.ipasignaccount`)
- Các file mở từ bên ngoài được Swift copy qua `startAccessingSecurityScopedResource()` vào `<tmp>/Incoming/<epoch>_<filename>`.

---

## 4. Chi tiết các Luồng nghiệp vụ cốt lõi (Core Workflows)

### 4.1. Luồng đăng nhập Apple ID + 2FA

Vì quá trình xác thực GrandSlam (GSA) yêu cầu callback bất đồng bộ cho bước nhập mã 2FA hoặc chọn số điện thoại SMS trong khi cuộc gọi FFI chỉ nhận/trả dữ liệu JSON, Rust dùng kiến trúc **Channel-backed State Machine** trên `TOKIO_RT`:

```mermaid
sequenceDiagram
    participant UI as AppleLoginSheet / AuthController
    participant FFI as Rust FFI (auth.rs)
    participant RT as Tokio Task (AppleAccount)
    participant Apple as Apple GSA & Anisette v3

    UI->>FFI: autosign_auth_start(email, password, anisetteUrl)
    FFI->>RT: Đặt AuthPhase::Pending, tạo mpsc channel, spawn task
    FFI-->>UI: ok: true (trả về ngay)

    loop Mỗi 250ms
        UI->>FFI: autosign_auth_poll()
        FFI-->>UI: state: "pending"
    end

    RT->>Apple: GSA Login qua RemoteV3AnisetteProvider
    Apple-->>RT: Yêu cầu 2FA (TwoFactorCallbackParams)
    RT->>RT: Đặt AuthPhase::Needs2FA(prompt), await rx.recv()

    UI->>FFI: autosign_auth_poll()
    FFI-->>UI: state: "needs_2fa", twoFactor: prompt
    UI->>FFI: autosign_auth_submit_2fa(action, code/phoneId)
    FFI->>RT: tx.send(TwoFactorCallbackResponse)
    RT->>Apple: Hoàn tất 2FA, lấy SPD & DeveloperSession & Team
    RT->>RT: Mã hoá SPD (binary plist -> Base64), đặt AuthPhase::Authenticated

    UI->>FFI: autosign_auth_poll()
    FFI-->>UI: state: "authenticated", session: AuthSessionDto
    UI->>UI: Lưu AppleSession vào iOS Keychain
```

### 4.2. Luồng Ký & Cài đặt / Gia hạn IPA

```mermaid
sequenceDiagram
    participant App as AppsController
    participant Rust as Rust Core (signer.rs / device.rs / ipa.rs)
    participant iPhone as iPhone Daemons (10.7.0.1:62078)
    participant Apple as Apple Developer API

    App->>Rust: autosign_install_ipa / autosign_refresh_app
    activate Rust
    Rust->>iPhone: IdeviceInfo::from_device(TcpProvider, timeout 8s)
    iPhone-->>Rust: name, udid
    Rust->>Apple: restore_developer_session(email, spd_base64, anisette)
    Rust->>Apple: ensure_device_registered(team, name, udid)
    Rust->>Rust: inspect_ipa() -> đọc original_bundle_id TRƯỚC khi ký
    Rust->>Rust: Sao chép IPA vào ipas/{app_id}.ipa & tách icon (normalize CgBI -> RGBA PNG)
    Rust->>Apple: sign_ipa_bundle() (retrieve_cert_identity Any/Ios, resolve_target_bundle_id, Provisioning Profile 7 ngày, sign::sign)
    Rust->>Rust: Đọc embedded.mobileprovision & Info.plist đã ký -> signed_bundle_id, expires_at_epoch
    Rust->>iPhone: start_heartbeat() -> Marco/Polo handshake (com.apple.mobile.heartbeat)
    Rust->>iPhone: install_signed_bundle() (AFC 256KB stream -> PublicStaging + InstallationProxy commit)
    Note over App,Rust: Song song: AppsController poll autosign_get_progress() mỗi 140ms
    Rust->>Rust: StorageLayout::upsert_app() -> ghi tracked_apps.json (atomic rename)
    Rust-->>App: TrackedApp
    deactivate Rust
    App->>App: loadApps() + _syncSchedules() (LocalNotification + BGTaskScheduler)
```

Chi tiết xử lý đặc biệt trong `ipa.rs`, `device.rs` và `signer.rs`:
- **Heartbeat over Loopback VPN (`HeartbeatSession`)**: Trên TCP (`10.7.0.1`), `lockdownd` của iOS tự động ngắt ngay các socket dịch vụ thứ cấp (`com.apple.afc`, `com.apple.mobile.installation_proxy`, `com.apple.misagent`) nếu không có một phiên `com.apple.mobile.heartbeat` đang kết nối và trả lời `Marco` → `Polo`. Do đó `start_heartbeat()` luôn hoàn tất lượt `Marco`/`Polo` đầu tiên trước khi mở kết nối dịch vụ thứ cấp, và giữ task chạy nền theo mô hình RAII (`Drop` huỷ loop khi xong).
- **Streaming AFC 256 KB (`install_signed_bundle`)**: Thay cho `isideload::sideload::install::install_app` (vốn đọc nguyên file vào RAM và dùng chunk 1 MB không kèm heartbeat), `upload_bundle_via_afc()` đảm bảo tạo `PublicStaging`, dọn thư mục staging cũ, và stream từng file bằng buffer cố định `256 KB` để tránh vượt giới hạn bộ nhớ Jetsam của `NEPacketTunnelProvider` (`StosVPN`/`LocalDevVPN`) với IPA lớn.
- **Giải mã icon Apple `CgBI`**: File IPA build từ Xcode thường nén icon dưới định dạng `CgBI` (chunk `CgBI` đứng ngay sau PNG header, dữ liệu `IDAT` là raw DEFLATE không có zlib header, kênh màu BGRA premultiplied alpha). Hàm `convert_cgbi_to_png` giải nén raw DEFLATE, chạy nghịch đảo 5 bộ lọc scanline PNG (`None`, `Sub`, `Up`, `Average`, `Paeth`), khử premultiplied alpha và đảo `BGRA -> RGBA`, sau đó đóng gói lại thành PNG chuẩn với `ZlibEncoder` và `CRC32` để Flutter `Image.file` / `Image.memory` render bình thường.
- **Tiết kiệm App ID (`ReuseMain`) & App Group có điều kiện**: Khi `reuseMainExtensions == true` (mặc định), `sign_ipa_bundle()` dùng `ExtensionsBehavior::ReuseMain` để tránh đăng ký thêm App ID mới cho các app extension, bảo vệ hạn mức 10 App ID/tuần của Apple ID Free. Ngoài ra chỉ tạo/gán `group.<bundle_id>` khi bundle có extension hoặc là `SpecialApp`, tránh thay đổi entitlements thừa cho app đơn.
- **Thu hồi chứng chỉ 3 tầng tránh `Developer error 7252` (`retrieve_cert_identity`)**: Khi đạt giới hạn chứng chỉ (`7460`), `isideload` mặc định gọi `revoke_development_cert(..., None)` đánh vào endpoint `QH65B2/ios/revokeDevelopmentCert.action` nên thất bại `7252` với chứng chỉ universal `"Apple Development"` do Xcode tạo. `signer.rs` dùng `MaxCertsBehavior::Error` để tự xử lý `7460`: gộp danh sách cert từ cả `DeveloperDeviceType::Any` và `DeveloperDeviceType::Ios`, xếp ưu tiên 3 tầng (`IPA Auto Sign` cũ → `"iOS Development"` / `"iPhone Developer"` → `"Apple Development"` universal của Xcode), và gọi `DeveloperDeviceType::Any` (`revokeDevelopmentCert.action` không có `/ios/`) trước rồi mới fallback `DeveloperDeviceType::Ios`.
- **Cài đè trực tiếp IPA đã ký sẵn từ Xcode (`inspect_presigned_ipa_for_device`)**: Trước khi gọi Apple Developer API ở thao tác `install`, `install_or_refresh_inner()` kiểm tra xem `.ipa` đã có `_CodeSignature/CodeResources` và `embedded.mobileprovision` còn hạn (> 5 ngày, hoặc > 5 phút nếu chưa đăng nhập Apple ID) khớp với `UDID` thiết bị hiện tại chưa. Nếu khớp, app giải nén bundle và cài đè trực tiếp qua `install_signed_bundle()` bằng đúng profile Xcode (không cần đăng nhập Apple ID, không xoay cert Xcode); đến kỳ gia hạn (`refresh`), app mới chạy `sign_ipa_bundle()`.
- **Phục hồi phiên Apple ID âm thầm (`restore_developer_session` + `latest_spd`)**: Do `GsIdmsToken` trong `SPD` bị Apple GrandSlam hết hạn sau khoảng 1 giờ (`Auth error -22411`), `auth.rs` tự động lưu bản `SPD` mới nhất vào `isideload_store/<hash>/latest_spd` và khi gặp `-22411` sẽ dùng mật khẩu trong iOS Keychain (hoặc từ file `.ipasignaccount` có mã hoá AES-256-GCM) cùng `anisette_state` đã tin cậy để SRP re-login âm thầm xin `SPD` mới không cần hỏi lại 2FA. Các lỗi mạng / Anisette trả mã `NETWORK_ERROR` riêng để không xoá phiên đăng nhập đang lưu trong Keychain.
- **Gia hạn tại chỗ không cần cài lại IPA & không restart chính app (`refresh_tracked_app` + `try_renew_profile_via_misagent`)**:
  - Khi gia hạn từng app (`autosign_refresh_app`) hoặc hàng loạt (`refresh_all_expiring`), `signer.rs` ưu tiên tải Provisioning Profile 7 ngày mới trực tiếp từ Apple Developer cho `signed_bundle_id` (và các App Extension đi kèm nếu có) mà **không** gọi `retrieve_cert_identity()` hay `InstallationProxyClient`.
  - Trước khi ghi profile qua `MisagentClient::install()` (kèm `HeartbeatSession` + 1 lần reconnect retry), hàm `profiles_share_signing_cert()` đối chiếu SHA-256 trong `DeveloperCertificates` của profile đang cài trên iPhone với profile mới vừa tải; đồng thời dọn các profile cũ trùng `application-identifier`.
  - Nhờ bỏ qua `InstallationProxyClient`: chính app `IPA Auto Sign` không bị `installd` `SIGKILL`/khởi động lại khi tự gia hạn, và các app khác được gia hạn ở bất kỳ mốc nào (kể cả `< 3 ngày`) mà không cần tồn tại file `.ipa`.
  - Chỉ fallback sang `install_or_refresh_ipa()` (có truyền `preferred_bundle_id = Some(app.signed_bundle_id)` để luôn cài đè đúng Bundle ID đang có) khi app đổi Apple Team hoặc chứng chỉ ký cũ đã bị thu hồi/không còn khớp SHA-256.
  - Ngoài ra, `StorageLayout::load_apps()` tự chữa lành đường dẫn `ipa_path` và `icon_path` dựa trên `ipas/<app_id>.ipa` và `icons/<app_id>.png` của container hiện tại (`resolve_ipa_path`, `resolve_icon_path`), tránh lỗi `IPA_MISSING` khi iOS đổi Data Container UUID sau mỗi lần cài đè.

### 4.3. Cơ chế Self-App Sync & Self-Resigning (`self-ipa-auto-sign`)

Khi ứng dụng khởi chạy (`AppsController.initialize`) hoặc quay lại foreground (`didChangeAppLifecycleState(resumed)`):
1. `NativeBridgeService.getSelfBundlePath()` lấy `Bundle.main.bundlePath` của chính `Runner.app` đang chạy.
2. `sync_self_app()` trong `signer.rs` đọc `Info.plist` và `embedded.mobileprovision` từ live bundle:
   - Trích xuất Subject CN (`OID 2.5.4.3`) từ chứng chỉ đầu tiên trong `DeveloperCertificates`, phân tách email và certificate tag để tạo `InstalledDevIdentity` (hiển thị ngay trong Cài đặt và tự động điền sẵn email vào form đăng nhập Apple ID).
   - Xoá suffix `.{team_id}` khỏi `CFBundleIdentifier` hiện tại để khôi phục `original_bundle_id`.
   - Nếu `existing_self` trong `tracked_apps.json` có cùng `signed_bundle_id` và `team_id` nhưng `expires_at_epoch` lớn hơn `profile.expires_at_epoch` trong `Runner.app/embedded.mobileprovision` tĩnh (do vừa gia hạn nhanh qua `misagent` mà không cài đè bundle), `sync_self_app()` bảo toàn `signed_at_epoch`, `expires_at_epoch` và `profile_uuid` mới hơn đó.
   - Gọi `package_app_bundle_to_ipa()` đóng gói `Runner.app` hiện tại vào `ipas/self-ipa-auto-sign.ipa`, tự động bỏ qua `_CodeSignature`, `SC_Info`, `embedded.mobileprovision` và symlink; bỏ qua bước nén lại nếu file IPA đích đã tồn tại, lớn hơn `1024` bytes và có `modified >= Info.plist.modified`.
   - Lưu mục `self-ipa-auto-sign` (`isSelfApp = true`) lên đầu danh sách theo dõi (không cho phép người dùng xoá khỏi danh sách).
3. **Thứ tự an toàn khi tự gia hạn chính mình**:
   - Mặc định `refresh_tracked_app()` gia hạn `self-ipa-auto-sign` tại chỗ qua `misagent` nên tiến trình đang chạy không bị ngắt.
   - Trong trường hợp hiếm hoi phải fallback về `install_or_refresh_inner`: bản ghi `TrackedApp` mới được ghi xuống `tracked_apps.json` **trước** khi gọi `install_signed_bundle` (và rollback về `existing` nếu lỗi trước khi `installd` terminate); đồng thời `refresh_all_expiring` luôn sắp xếp `due_apps.sort_by_key(|a| a.is_self_app)` để các app ngoài chạy trước.

### 4.4. Luồng Tự động gia hạn nền & Lập lịch

1. **Tính toán thời điểm chạy nền (`AppsController._syncSchedules`)**:
   - Nếu `autoRefreshEnabled == false` hoặc không có app nào bật `autoRefreshEnabled`: huỷ task nền (`BGTaskScheduler.shared.cancelAllTaskRequests()`).
   - Ngược lại, với mỗi app có `autoRefreshEnabled == true`, tính `triggerAt = expiresAt - thresholdDays`.
   - Nếu có app đã chạm/quá ngưỡng (`diff <= 0`), đặt `earliestSeconds = 900` (mức tối thiểu 15 phút mà iOS `BGTaskScheduler` cho phép). Nếu chưa tới ngưỡng, chọn giá trị sớm nhất kẹp trong `[900, 12 * 3600]` giây (mặc định tối đa `6 * 3600`s).
2. **Thực thi `BGTask` (`AppDelegate.swift`)**:
   - Đăng ký cả `BGAppRefreshTaskRequest` (`com.ndk.ipa_auto_sign.refresh`) và `BGProcessingTaskRequest` (`com.ndk.ipa_auto_sign.processing`, bật `requiresNetworkConnectivity = true`).
   - Khi iOS đánh thức task, Swift lên lịch lại chu kỳ kế tiếp (`6 * 3600`s), gọi `onBackgroundRefreshTriggered` sang Dart để chạy `appsController.refreshAll(forceAll: false, isBackground: true)`, và gắn `expirationHandler` để gọi `task.setTaskCompleted(success: false)` nếu hết quota thời gian nền.
3. **Local Notifications & Cảnh báo trong app (`LocalNotificationService`, `AutoRefreshScreen`, `AppsScreen`)**:
   - Khi khởi động (`_boot()` trong `main.dart`), nếu `notificationsEnabled == true`, app chủ động gọi `requestPermissions()` để iOS hiển thị hộp thoại xin quyền ngay lần đầu.
   - Hàm thuần `buildExpiryReminderSchedule()` sắp xếp theo hạn gần nhất (giới hạn tối đa 10 app / 50 lịch để dưới trần 64 pending notifications của iOS) và lập tối đa 5 mốc cho mỗi app trong dải ID `1000..3999` dùng `tz.UTC` + buffer `+5s`:
     - `1000 + i`: trước `thresholdDays` (1–5 ngày)
     - `1500 + i`: trước `1 ngày` (chỉ thêm khi `thresholdDays > 1`)
     - `2000 + i`: trước `12 giờ`
     - `2500 + i`: trước `2 giờ`
     - `3000 + i`: đúng thời điểm hết hạn
   - `syncExpiryReminders()` chỉ `cancel` các lịch pending nằm trong `[1000, 4000)` từ `pendingNotificationRequests()` để không xoá mất thông báo đã giao trong Notification Center, và dùng `presentBanner: true` + `presentList: true` cho iOS 14+.
   - `AutoRefreshScreen` kiểm tra quyền thực tế qua `arePermissionsGranted()`, hiển thị banner yêu cầu cấp quyền (tự refresh khi app resume từ Cài đặt iOS) hoặc số lượng lịch pending (`pendingReminderCount()`) kèm nút **Gửi thử** (`showImmediate` ID `9099`).
   - `AppsScreen` hiển thị `_ExpiryWarningBanner` ngay dưới thanh trạng thái khi có app sắp chạm ngưỡng hoặc đã hết hạn kèm nút **Gia hạn** nhanh.
   - Thông báo tức thì khi chạy nền: ID `9001` (chưa đăng nhập), `9002` (hoàn tất hoặc lỗi một phần), `9003` (`BackendException`).
4. **iOS Shortcuts Automation**: Vì iOS không cho phép app tự bật VPN trong background, người dùng cấu hình Automation trong Shortcuts: *Connect VPN (StosVPN/LocalDevVPN)* → *Open URL `ipaautosign://refresh-all`*.

---

## 5. Lưu trữ dữ liệu & Bảo mật (Storage & Security Model)

### 5.1. Cấu trúc thư mục Runtime trên iOS

Thư mục gốc dữ liệu (`dataDir`) nằm tại `<Application Support>/ipa_auto_sign/` (tạo bởi `defaultDataDir()` trong `lib/main.dart`):

```text
<ApplicationSupport>/ipa_auto_sign/
├── tracked_apps.json              # Registry các app đang theo dõi (atomic write qua .tmp + rename)
├── pairing.mobiledevicepairing    # Pairing File của thiết bị iOS
├── ipas/
│   ├── self-ipa-auto-sign.ipa     # Bản đóng gói sạch của chính app IPA Auto Sign
│   └── <app_uuid>.ipa             # Bản IPA gốc lưu trữ để tự động gia hạn lại
├── icons/
│   └── <app_uuid>.png             # Icon PNG chuẩn hoá đã tách từ IPA
├── isideload_store/
│   ├── <ani_state_key>            # Trạng thái Anisette v3 cục bộ
│   └── <sha256(email)>/key        # Private key RSA/PKCS#8 dùng ký IPA của tài khoản
└── exports/
    └── <email>_<team_id>.ipasignaccount   # File sao lưu tài khoản đã xuất

<NSTemporaryDirectory>/
├── Picked/<epoch>_<filename>      # Bản sao tạm từ UIDocumentPickerViewController
└── Incoming/<epoch>_<filename>    # Bản sao tạm khi mở file từ Tệp / AirDrop / Share Sheet
```

### 5.2. iOS Keychain & SharedPreferences
- **iOS Keychain (`SecureSessionStore`)**: Lưu JSON `AppleSession` (gồm `email`, `firstName`, `lastName`, `teamId`, `teamName`, `spdBase64`, `accountLabel`) dưới key `com.ndk.ipa_auto_sign.apple_session` với `KeychainAccessibility.first_unlock`.
- **`SharedPreferences` (`SettingsController`)**:
  - `settings.vpn_ip` (`String`, mặc định `'10.7.0.1'`)
  - `settings.anisette_url` (`String`, mặc định `'https://ani.iloader.app'`)
  - `settings.auto_refresh_enabled` (`bool`, mặc định `true`)
  - `settings.auto_refresh_threshold_days` (`int`, mặc định `2`, clamp `1..5` trong controller, UI segmented `1..3`)
  - `settings.notifications_enabled` (`bool`, mặc định `true`)
  - `settings.reuse_main_extensions` (`bool`, mặc định `true`)
  - `settings.pairing_file_name`, `settings.pairing_udid`
  - `settings.last_auto_refresh_epoch`, `settings.last_auto_refresh_msg`

### 5.3. Đặc tả định dạng file `.ipasignaccount` (`ipa_auto_sign_account_v1`)

File sao lưu tài khoản được định nghĩa trong `rust/ipa_signer_core/src/account_backup.rs`:

**1. Envelope bên ngoài (luôn ở dạng JSON cleartext để xem trước trước khi mở khoá):**
```json
{
  "format": "ipa_auto_sign_account_v1",
  "exportedAtEpoch": 1795600000,
  "accountLabel": "Apple Development: user@example.com (TEAMID)",
  "email": "user@example.com",
  "teamId": "TEAMID",
  "teamName": "Personal Team",
  "encrypted": true,
  "includesPairing": true,
  "saltBase64": "...",
  "nonceBase64": "...",
  "payloadBase64": "..."
}
```

**2. Payload giải mã (`AccountBackupPayload`):**
Chứa `email`, `firstName`, `lastName`, `teamId`, `teamName`, `accountLabel`, `spdBase64`, `anisetteUrl`, `anisetteStateBase64`, `devPrivateKeyBase64`, `pairingFileBase64`.

**3. Cơ chế mã hoá khi có `passphrase`:**
- Sinh ngẫu nhiên `salt` (16 bytes) và `nonce` (12 bytes) bằng `rand::thread_rng()`.
- Dẫn xuất khoá 256-bit bằng **PBKDF2-HMAC-SHA256** (`100_000` vòng lặp).
- Mã hoá JSON `AccountBackupPayload` bằng **AES-256-GCM**.
- Khi import, `devPrivateKeyBase64` được ghi lại đúng vị trí `{sha256(email_bytes)}/key` trong `isideload_store` (đồng bộ với cơ chế khoá của `isideload`) và `anisetteStateBase64` được ghi lại vào `ANISETTE_STATE_KEY`.

---

## 6. Build Pipeline, Testing & Troubleshooting

### 6.1. Pipeline Build Rust, Đóng gói IPA & Cài đặt thiết bị (`scripts/`)
- **`scripts/build_rust_ios.sh`**:
  1. Compile staticlib cho thiết bị thật: `IPHONEOS_DEPLOYMENT_TARGET=15.0 cargo build --release --target aarch64-apple-ios`.
  2. Compile staticlib cho simulator: `IPHONEOS_DEPLOYMENT_TARGET=15.0 cargo build --release --target aarch64-apple-ios-sim`.
  3. Compile dynamic library host macOS: `cargo build --release` (tạo `libipa_signer_core.dylib` để chạy `flutter test` trực tiếp trên macOS).
  4. Đóng gói `ios/IpaSignerCore/IpaSignerCore.xcframework` kèm header `ipa_signer_core.h` bằng `xcodebuild -create-xcframework`.
- **`scripts/build_release_ipa.sh`** (`[--skip-rust]`):
  - Tự động chạy `build_rust_ios.sh` (trừ khi truyền `--skip-rust` và đã có XCFramework), `flutter pub get`, `flutter build ios --release` (tự động fallback `xcodebuild -allowProvisioningUpdates build` nếu thiếu profile cache), kiểm tra `codesign --verify --deep --strict` + `>= 20` symbol `autosign_*`, rồi đóng gói `dist/IPA-Auto-Sign-Release.ipa`.
- **`scripts/install_ios_device.sh`** (`[device-name-or-uuid] [--skip-rust] [--skip-build]`):
  - Tự tìm iPhone ở trạng thái `available (paired)` qua `xcrun devicectl list devices`, build Release (nếu chưa truyền `--skip-build`), xác thực `embedded.mobileprovision` + symbol FFI, rồi cài đè trực tiếp bằng `xcrun devicectl device install app` (không gỡ app cũ để giữ nguyên dữ liệu đăng nhập & container) và khởi chạy ứng dụng.

Pod `IpaSignerCore.podspec` liên kết thêm `c++`, `resolv`, `Security`, `SystemConfiguration` và bật `DEFINES_MODULE = YES` để `AppDelegate.swift` có thể `import IpaSignerCore`.

### 6.2. Kiểm chứng Build Release & Symbol FFI
Các bước kiểm tra thủ công tương đương với bước verify tự động trong `scripts/build_release_ipa.sh`:
```bash
# 1. Xác nhận chữ ký & embedded.mobileprovision
codesign -dvv build/ios/iphoneos/Runner.app
ls -la build/ios/iphoneos/Runner.app/embedded.mobileprovision

# 2. Xác nhận toàn bộ 20 symbol _autosign_* KHÔNG bị dead-strip
nm -gU build/ios/iphoneos/Runner.app/Frameworks/IpaSignerCore.framework/IpaSignerCore | grep autosign_
```

### 6.3. Chiến lược Kiểm thử
- **Rust Unit Tests** (`cargo test --manifest-path rust/ipa_signer_core/Cargo.toml` — 17 tests):
  - `ffi`: khởi tạo runtime, `list_apps`, `get_progress` roundtrip.
  - `models`: toán học tính ngày/giây còn lại và ngưỡng gia hạn (`remaining_days_ceil`, `needs_refresh`).
  - `storage`: upsert, deduplicate theo `original_bundle_id`, toggle `auto_refresh`, remove app + xoá file, tự chữa lành đường dẫn khi đổi container UUID (`load_apps_heals_stale_container_uuid_paths`).
  - `ipa`: parse `.mobileprovision` bọc CMS + X.509 CN + `developer_cert_sha256`, đóng gói bundle thành IPA (strip `_CodeSignature` & `.TEAM_ID`), inspect metadata/icon, giải mã `CgBI` BGRA → RGBA PNG.
  - `signer`: `sync_self_app` trên mock bundle `Runner.app`, bảo toàn hạn mới từ `misagent` (`sync_self_app_preserves_newer_misagent_expiry`), đối chiếu SHA-256 cert (`profiles_share_signing_cert_detects_overlap_and_revocation`), phân tầng thu hồi cert và giữ Bundle ID gốc.
  - `account_backup`: roundtrip export/inspect/import cả dạng mã hoá AES-256-GCM và dạng không mã hoá, kiểm tra mã lỗi `INVALID_PASSPHRASE`.
- **Flutter Tests** (`flutter test` — 16 tests + `notification_service_test.dart`):
  - `tracked_app_test.dart`: formatting badge (`ngày`/`giờ`/`Hết hạn`) và severity (`healthy`/`warning`/`critical`).
  - `notification_service_test.dart`: lập lịch 5 mốc nhắc hạn, tránh trùng mốc 1 ngày khi `thresholdDays == 1`, bỏ qua mốc quá khứ và giới hạn 10 app / 50 thông báo.
  - `apps_controller_and_widget_test.dart`: kiểm thử `AppsController`, `AuthController`, `AppsScreen`, `AutoRefreshScreen`, `IpaAutoSignApp._boot()` qua `FakeSignerBackend`, `FakeSessionStore`, `FakeNativeBridge`, `FakeNotifier` (cài IPA, threshold auto refresh, xử lý `AUTH_EXPIRED`, widget tap badge 1-tap refresh, self-app sync, account export/import, xin quyền thông báo khi boot, banner cảnh báo sắp/đã hết hạn, cảnh báo quyền & gửi thử thông báo).
  - `ffi_smoke_test.dart`: kiểm thử `FfiSignerBackend` gọi trực tiếp `libipa_signer_core.dylib` thật trên macOS.

### 6.4. Troubleshooting thực tế

| Triệu chứng / Lỗi | Nguyên nhân | Cách khắc phục |
|---|---|---|
| `No profiles for 'com.ndk.ipaautosign' were found` khi `flutter build ios --release` | Máy build chưa cache Provisioning Profile cho Bundle ID này. | Chạy `xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Release -sdk iphoneos -destination 'id=<UDID>' -allowProvisioningUpdates build` (hoặc mở Xcode bật Automatically manage signing) để tạo/tải profile, sau đó build lại. |
| `The attribute 'name' is invalid: 'XC ...'` khi auto-provisioning | Apple Developer Portal từ chối ký tự gạch dưới (`_`) trong tên App ID tự sinh từ Bundle ID. | Dùng Bundle ID không chứa dấu gạch dưới (ví dụ `com.ndk.ipaautosign` thay vì `com.ndk.ipa_auto_sign`). |
| App crash lúc khởi động bản Release với lỗi `Failed to lookup symbol autosign_...` | Linker đã dead-strip symbol Rust khỏi `Runner`. | Kiểm tra `IpaSignerForceLink.exportedSymbols()` có đủ tên hàm mới thêm và đã được gọi trong `AppDelegate.swift`, sau đó kiểm tra lại bằng `nm -gU ... \| grep autosign_`. |
| `devicectl` báo `CoreDeviceError error 10003` (`The device was still locked`) | iPhone đang khoá màn hình hoặc vừa khởi động lại chưa mở khoá qua Wi-Fi/cáp. | Mở khoá iPhone (nhập passcode/Face ID) rồi chạy lại `xcrun devicectl device install app` / `process launch`. |
| `VPN_TIMEOUT` / `VPN_UNREACHABLE` (`10.7.0.1:62078`) | Chưa bật `StosVPN` / `LocalDevVPN`, sai `vpnIp` hoặc `Pairing File` không khớp máy hiện tại. | Bật VPN trước khi ký/sync; tạo lại `.mobiledevicepairing` bằng `idevice_pair` hoặc `JitterbugPair` nếu vừa restore/đổi máy và import lại trong Cài đặt. |
| `device socket io failed` khi cài / gia hạn qua Loopback VPN | `lockdownd` tự ngắt socket `afc`/`installation_proxy`/`misagent` do thiếu `HeartbeatClient` (`com.apple.mobile.heartbeat`) hoặc tunnel VPN bị gián đoạn giữa chừng. | Đã xử lý bằng `start_heartbeat` (Marco/Polo) + retry staging 1 lần trong `signer.rs`; nếu vẫn gặp lỗi do tunnel bị sleep, tắt rồi bật lại `StosVPN` / `LocalDevVPN`. |
| `Developer error 7252: There is no 'ios' certificate ...` khi đạt giới hạn cert (`7460`) | Team có chứng chỉ universal `"Apple Development"` từ Xcode; `isideload` gọi endpoint `/ios/revokeDevelopmentCert.action` nên Apple từ chối. | Đã xử lý trong `retrieve_cert_identity()` (`signer.rs`): thử thu hồi qua `DeveloperDeviceType::Any` (`QH65B2/revokeDevelopmentCert.action`) trước rồi mới fallback `/ios/`. |
| Cài/gia hạn app thành app trùng lặp có đuôi `.{TEAM_ID}` thay vì cài đè | `isideload` mặc định luôn đổi `CFBundleIdentifier` thành `<bundle_id>.<team_id>`. | Đã thay bằng `resolve_target_bundle_id()` (`signer.rs`): giữ nguyên Bundle ID gốc khi đã thuộc team hoặc đăng ký được trực tiếp trên portal, giúp cài đè tại chỗ (cần gỡ bản cũ mang đuôi `.{TEAM_ID}` trước một lần nếu đã lỡ cài tách riêng). |
| Lỗi cài đặt từ Apple / `InstallationProxy` với tài khoản Free | Đạt giới hạn 3 app active hoặc 10 App ID trong 7 ngày của Free Apple ID. | Gỡ bớt app sideload không dùng trên iPhone; đảm bảo bật **Dùng chung App ID cho Extension** trong tab Cài đặt. |
| `AUTH_EXPIRED` / `GrandSlam Auth error -22411` khi khôi phục phiên | `GsIdmsToken` trong `SPD` hết hạn (~1 giờ), hoặc người dùng đổi mật khẩu / Apple yêu cầu 2FA lại. | Đăng nhập Apple ID lại một lần (hoặc import file `.ipasignaccount` có mã hoá mật khẩu) để ứng dụng lưu mật khẩu trong iOS Keychain và tự SRP re-login khi `SPD` hết hạn; riêng IPA đã ký sẵn từ Xcode hợp lệ với UDID máy được cài thẳng qua Direct Install không cần đăng nhập. |
