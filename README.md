# IPA Auto Sign

Ứng dụng iOS hỗ trợ **ký và cài đặt file `.ipa` trực tiếp trên iPhone** (on-device sideloading theo mô hình SideStore) cùng cơ chế **tự động gia hạn chứng chỉ 7 ngày**, được xây dựng bằng **Flutter** (UI/MVC) và **Rust Core** (`ipa_signer_core` sử dụng `isideload` & `idevice`).

> Tài liệu kiến trúc & kỹ thuật chi tiết xem tại: [docs/TECHNICAL.md](docs/TECHNICAL.md)

---

## Tính năng chính

- **Đăng nhập Apple ID & 2FA hoàn chỉnh**: Hỗ trợ xác thực Apple GrandSlam (GSA) qua Anisette v3 (`https://ani.iloader.app` hoặc `https://ani.sidestore.io`), xác thực 2 lớp (Trusted Device / SMS / Resend), lưu phiên đăng nhập (`SPD`) an toàn trong **iOS Keychain** (`KeychainAccessibility.first_unlock`).
- **Sao lưu & khôi phục tài khoản (`.ipasignaccount`)**: Xuất/nhập trọn gói phiên Apple ID, trạng thái Anisette, private key ký IPA và (tùy chọn) Pairing File để chuyển máy hoặc đăng nhập lại **không cần nhập mật khẩu / 2FA**. Hỗ trợ bảo vệ bằng mật khẩu với **AES-256-GCM + PBKDF2-HMAC-SHA256**.
- **Ký & cài đặt `.ipa` trực tiếp trên iPhone**: Đọc metadata & giải mã icon (kể cả định dạng Apple `CgBI` PNG) trực tiếp trong ZIP không giải nén ra ổ đĩa; ký chữ ký số & Provisioning Profile 7 ngày; cài đặt qua **Loopback VPN** (`StosVPN` / `LocalDevVPN`, mặc định `10.7.0.1:62078`) bằng `AFC` + `InstallationProxy` kèm **Pairing File** (`.mobiledevicepairing`).
- **Gia hạn tại chỗ siêu nhanh qua `misagent` (không restart, không cần cài lại `.ipa`)**:
  - **Với chính `IPA Auto Sign` (`self-ipa-auto-sign`)**: Gia hạn chứng chỉ/Provisioning Profile 7 ngày trực tiếp qua `com.apple.misagent` mà **không** chạy `InstallationProxy`, giúp ứng dụng không bị buộc đóng/khởi động lại giữa chừng; đồng thời bảo toàn hạn mới khi app resume.
  - **Với các app khác**: Cho phép gia hạn ngay (kể cả còn `< 3 ngày` hoặc gần hết hạn) mà **không cần cài lại file `.ipa`**, tự khôi phục đường dẫn container UUID nếu `IPA Auto Sign` vừa được cập nhật, và chỉ fallback ký lại toàn gói khi chứng chỉ gốc bị thu hồi hoặc đổi Apple Team.
- **Tự phát hiện & tự đóng gói chính IPA Auto Sign**: Tự đọc `Info.plist` và `embedded.mobileprovision` của live bundle đang chạy, đóng gói ngược thành `.ipa` sạch (tự loại `_CodeSignature`, `SC_Info`, `embedded.mobileprovision` và strip suffix `.TEAM_ID`) để sẵn sàng dùng cho các tình huống cần fallback ký lại toàn bộ.
- **Theo dõi & gia hạn 1 chạm**: Đếm ngược hạn chứng chỉ 7 ngày với trạng thái trực quan (**Xanh** > 3 ngày, **Vàng** ≤ 3 ngày, **Đỏ** < 24 giờ), hiển thị banner cảnh báo sắp/đã hết hạn ngay trên màn hình **Ứng dụng**, chạm badge để gia hạn ngay từng app hoặc bấm **Gia hạn tất cả**; hỗ trợ đồng bộ hạn thực tế trực tiếp từ `misagent` trên thiết bị.
- **Tự động gia hạn nền & Nhắc hạn thông minh**: Tự xin quyền thông báo iOS ngay khi khởi động, lên lịch 5 mốc nhắc (`ngưỡng cài đặt` (1–3 ngày), `1 ngày`, `12 giờ`, `2 giờ` và `khi hết hạn`) không làm mất thông báo đã giao; hiển thị trạng thái quyền iOS + nút **Gửi thử** trong tab **Tự động**, chạy `BGAppRefreshTask` / `BGProcessingTask` và tích hợp **iOS Shortcuts Automation** qua URL Scheme (`ipaautosign://refresh-all`, `ipaautosign://refresh?bundleId=<id>`).
- **Mở trực tiếp từ Tệp (Files) / AirDrop / Share Sheet**: Hỗ trợ mở và xử lý ngay các định dạng `.ipa`, `.mobiledevicepairing` và `.ipasignaccount`.
- **Tối ưu giới hạn Apple ID Free**: Tùy chọn `ReuseMain` để dùng chung App ID chính cho App Extensions, tiết kiệm giới hạn 10 App ID/tuần.

---

## Yêu cầu môi trường (Prerequisites)

### Môi trường Build (macOS)
- **macOS** với **Xcode 15+** (đã kiểm thử trên Xcode 26.0) & **CocoaPods** (`pod`).
- **Flutter SDK** (`>= 3.29.0`) & **Dart SDK** (`^3.7.0`).
- **Rust toolchain** (edition `2024`, đã kiểm thử trên `rustc 1.100.0`) kèm iOS targets:
  - `aarch64-apple-ios` (iPhone thật)
  - `aarch64-apple-ios-sim` (iOS Simulator)

### Thiết bị đích (iPhone)
- **iOS 15.0+** (đã bật **Developer Mode** trong *Cài đặt → Quyền riêng tư & Bảo mật → Chế độ nhà phát triển*).
- Cài sẵn ứng dụng Loopback VPN: **StosVPN** hoặc **LocalDevVPN**.
- Có **Pairing File** (`.mobiledevicepairing`) của chính chiếc iPhone đó, tạo một lần trên máy tính bằng `idevice_pair` hoặc `JitterbugPair`.

---

## Hướng dẫn Build & Chạy

### 1. Cài đặt Rust iOS targets & build Rust Core XCFramework
```bash
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
./scripts/build_rust_ios.sh
```
Script sẽ build:
- `ios/IpaSignerCore/IpaSignerCore.xcframework` (cho thiết bị `ios-arm64` và simulator `ios-arm64-simulator`)
- `rust/ipa_signer_core/target/release/libipa_signer_core.dylib` (dùng cho FFI smoke test trên macOS)

### 2. Cài đặt Flutter dependencies & CocoaPods
```bash
flutter pub get
(cd ios && pod install)
```

### 3. Cấu hình Signing Team & Bundle ID
Mở `ios/Runner.xcworkspace` bằng Xcode (hoặc chỉnh trong `ios/Runner.xcodeproj/project.pbxproj`) để chọn `Signing & Capabilities`:
- **Bundle Identifier**: `com.ndk.ipaautosign` (hoặc đổi sang Bundle ID không chứa dấu gạch dưới `_` của bạn)
- **Team**: chọn Apple Development Team của bạn.

> Lưu ý: Để Xcode tự tạo/tải Provisioning Profile khi build dòng lệnh trên máy mới, có thể dùng cờ `-allowProvisioningUpdates`.

### 4. Chạy Unit Test & Widget Test
```bash
# Rust unit tests (ipa, storage, models, account_backup, ffi)
cargo test --manifest-path rust/ipa_signer_core/Cargo.toml

# Flutter analyzer & unit/widget/FFI smoke tests
flutter analyze
flutter test
```

### 5. Build `.ipa` & Cài đè trực tiếp lên iPhone thật

#### Cách 1: Tự động build & đóng gói file `.ipa` Release (Khuyến nghị)
```bash
./scripts/build_release_ipa.sh
# Hoặc bỏ qua bước build lại Rust nếu XCFramework đã có sẵn:
./scripts/build_release_ipa.sh --skip-rust
```
Script tự động build `IpaSignerCore.xcframework`, chạy `flutter pub get` + `flutter build ios --release` (tự động chạy `xcodebuild -allowProvisioningUpdates` nếu máy chưa cache profile), kiểm tra `codesign` & đủ 20 symbol `autosign_*`, rồi xuất file cài đặt tại `dist/IPA-Auto-Sign-Release.ipa`.

#### Cách 2: Tự động build & cài đè trực tiếp lên iPhone (giữ nguyên dữ liệu)
```bash
# Tự nhận diện iPhone đang ghép nối (khi chỉ có 1 máy available)
./scripts/install_ios_device.sh

# Hoặc chỉ định theo tên thiết bị / CoreDevice UUID
./scripts/install_ios_device.sh "iPhone 14 Plus"

# Cài nhanh không build lại Rust / Flutter nếu đã build sẵn
./scripts/install_ios_device.sh "iPhone 14 Plus" --skip-rust
./scripts/install_ios_device.sh "iPhone 14 Plus" --skip-build
```
Script luôn cài đè trực tiếp qua `xcrun devicectl device install app` (**không gỡ app cũ**), giữ nguyên toàn bộ dữ liệu đăng nhập Apple ID, Pairing File và danh sách ứng dụng đã lưu.

#### Cách 3: Build & cài đặt thủ công bằng CLI
```bash
# Build bản Release cho thiết bị iOS
flutter build ios --release

# Kiểm tra danh sách thiết bị kết nối qua CoreDevice
xcrun devicectl list devices

# Cài đè và khởi chạy bằng CoreDevice CLI (thay <COREDEVICE_UUID> bằng Identifier của máy)
xcrun devicectl device install app --device <COREDEVICE_UUID> build/ios/iphoneos/Runner.app
xcrun devicectl device process launch --device <COREDEVICE_UUID> com.ndk.ipaautosign
```

Nếu đây là lần đầu cài hoặc vừa tạo Provisioning Profile mới bằng tài khoản Free / Personal Team trên iPhone, vào **Cài đặt → Cài đặt chung → Quản lý VPN & Thiết bị** để **Tin cậy (Trust)** chứng chỉ nhà phát triển trước khi mở app.

---

## Dọn dẹp dự án (Clean Flutter & Rust)

### 1. Dọn dẹp Flutter & iOS (Build artifacts / Pods)
```bash
# Xoá build/, dist/ và Pods/symlinks trong iOS
flutter clean
rm -rf dist ios/Pods ios/.symlinks ios/Flutter/Flutter.framework ios/Flutter/Flutter.podspec

# (Tuỳ chọn) Dọn cache global của Pub, CocoaPods & Xcode DerivedData để giải phóng ổ đĩa
flutter pub cache clean
pod cache clean --all
rm -rf ~/Library/Developer/Xcode/DerivedData/Runner-*
```

### 2. Dọn dẹp Rust (`target/` & `XCFramework`)
```bash
# Xoá toàn bộ artefact biên dịch Rust (target/) và XCFramework đã đóng gói
cargo clean --manifest-path rust/ipa_signer_core/Cargo.toml
rm -rf ios/IpaSignerCore/IpaSignerCore.xcframework ios/IpaSignerCore/.headers_xc

# (Tuỳ chọn) Dọn cache crate tải về toàn cục của Cargo (~/.cargo)
rm -rf ~/.cargo/registry/cache ~/.cargo/registry/src ~/.cargo/git/checkouts
```

### 3. Dọn toàn bộ (Full Clean) & Build lại từ đầu
```bash
# 1. Dọn sạch cả Flutter, iOS và Rust
flutter clean
cargo clean --manifest-path rust/ipa_signer_core/Cargo.toml
rm -rf dist ios/Pods ios/.symlinks ios/IpaSignerCore/IpaSignerCore.xcframework ios/IpaSignerCore/.headers_xc

# 2. Khôi phục & build lại theo đúng thứ tự
./scripts/build_rust_ios.sh && flutter pub get && (cd ios && pod install)
```

---

## Hướng dẫn sử dụng trên iPhone

1. **Đăng nhập Apple ID**: Mở app → nhấn pill **Đăng nhập Apple ID** (hoặc trong tab **Cài đặt**) → đăng nhập Email + Mật khẩu + mã 2FA, hoặc chọn **Nhập file TK (`.ipasignaccount`)** để khôi phục nhanh không cần 2FA.
2. **Import Pairing File & Bật VPN**: Vào tab **Cài đặt** → **Import** file `.mobiledevicepairing` (hoặc mở trực tiếp file từ Tệp/AirDrop) → bật **StosVPN** / **LocalDevVPN** → nhấn **Kiểm tra kết nối Loopback VPN** (mặc định `10.7.0.1`) để xác nhận thông với `lockdownd`.
3. **Cài đặt & Gia hạn IPA**: Nhấn **Cài IPA ngoài** ở tab **Ứng dụng**, chọn file `.ipa` → kiểm tra thông tin app & nhấn **Ký & Cài đặt**. Khi cần gia hạn sớm, chạm trực tiếp vào **badge số ngày còn lại** trên thẻ app hoặc nhấn **Gia hạn tất cả**.
4. **Tự động hoá 100% qua Phím tắt (Shortcuts)**:
   - Mở app **Phím tắt (Shortcuts)** → **Tự động hoá** → tạo mục chạy hàng ngày (ví dụ `08:00` hoặc **Khi cắm sạc**), bật **Chạy ngay lập tức**.
   - Thêm tác vụ **Connect VPN** (chọn StosVPN / LocalDevVPN).
   - Thêm tác vụ **Mở URL** với địa chỉ `ipaautosign://refresh-all` (hoặc `ipaautosign://refresh?bundleId=<bundle_id>` cho một app cụ thể).

---

## Cấu trúc thư mục tổng quan

```text
ipa_autosign/
├── lib/                        # Tầng Flutter UI, MVC Controllers & Dart Services
│   ├── main.dart               # Composition root, lifecycle observer & native event router
│   ├── core/
│   │   ├── bridge/             # SignerBackend interface & FfiSignerBackend (Isolate FFI)
│   │   ├── services/           # NativeBridgeService, SecureSessionStore, NotificationService
│   │   └── theme/              # AppColors, AppSpacing, AppTheme (Light/Dark Material 3)
│   └── features/
│       ├── apps/               # Danh sách app, countdown 7 ngày, confirm sheet, badge 1-tap
│       ├── auth/               # Đăng nhập Apple ID + 2FA, xuất/nhập .ipasignaccount
│       └── settings/           # Cấu hình Loopback VPN, Anisette v3, BGTask & Shortcuts guide
├── rust/ipa_signer_core/       # Rust Core library (GSA auth, Mach-O signing, idevice, storage)
├── ios/
│   ├── Runner/                 # AppDelegate.swift (BGTask, UIDocumentPicker, URL/File handoff), Info.plist
│   └── IpaSignerCore/          # Local CocoaPod wrapper + IpaSignerForceLink + XCFramework
├── scripts/                    # Script build Rust XCFramework, đóng gói .ipa & cài đè iPhone thật
│   ├── build_rust_ios.sh       # Build staticlib iOS/Sim, dylib macOS & XCFramework
│   ├── build_release_ipa.sh    # Build Release & đóng gói dist/IPA-Auto-Sign-Release.ipa
│   └── install_ios_device.sh   # Tự tìm iPhone paired & cài đè Release giữ nguyên data
├── test/                       # Unit tests, Widget tests & macOS FFI smoke tests
└── docs/
    └── TECHNICAL.md            # Tài liệu kỹ thuật chi tiết (kiến trúc, FFI, storage, crypto)
```

---

## Giới hạn của tài khoản Apple ID Free

- **Tối đa 3 ứng dụng active cùng lúc** trên một iPhone (bao gồm chính `IPA Auto Sign`). Cần gỡ bớt nếu đã đủ 3 slot hoặc bật App Extensions chiếm thêm slot App ID.
- **Tối đa 10 App ID mỗi 7 ngày** cho mỗi tài khoản Apple ID miễn phí (App ID đã đăng ký không thể xoá ngay trước hạn 7 ngày; nên bật tuỳ chọn **Dùng chung App ID cho Extension** trong tab Cài đặt).
- **Thời hạn chứng chỉ 7 ngày**: Mọi app ký bằng tài khoản Free sẽ hết hạn sau 7 ngày nếu không được gia hạn trước thời điểm hết hạn.
- **Hạn chế chạy nền của iOS**: Hệ điều hành iOS không cho phép app tự kích hoạt kết nối Loopback VPN khi đang ở chế độ nền (`BGTask`). Do đó chạy nền chỉ thành công khi VPN đang bật sẵn, hoặc khi người dùng kết hợp tự động hoá bật VPN qua **Phím tắt (Shortcuts)** với `ipaautosign://refresh-all`.
