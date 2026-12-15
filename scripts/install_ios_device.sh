#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="${ROOT_DIR}/build/ios/iphoneos/Runner.app"
XCFRAMEWORK_PATH="${ROOT_DIR}/ios/IpaSignerCore/IpaSignerCore.xcframework"
BUNDLE_ID="com.ndk.ipaautosign"

SKIP_RUST=false
SKIP_BUILD=false
DEVICE_FILTER=""

for arg in "$@"; do
  case "$arg" in
    --skip-rust) SKIP_RUST=true ;;
    --skip-build) SKIP_BUILD=true ;;
    -h|--help)
      echo "Usage: $0 [device-name-or-uuid] [--skip-rust] [--skip-build]"
      exit 0
      ;;
    -*)
      echo "ERROR: Unknown option: $arg" >&2
      echo "Usage: $0 [device-name-or-uuid] [--skip-rust] [--skip-build]" >&2
      exit 1
      ;;
    *)
      if [ -n "$DEVICE_FILTER" ]; then
        echo "ERROR: Multiple device filters provided: '$DEVICE_FILTER' and '$arg'" >&2
        exit 1
      fi
      DEVICE_FILTER="$arg"
      ;;
  esac
done

cd "${ROOT_DIR}"

echo "[1/3] Detecting connected paired iOS device..."
ALL_DEVICES="$(xcrun devicectl list devices)"
PAIRED_LINES="$(printf '%s\n' "$ALL_DEVICES" | grep 'available (paired)' || true)"

if [ -n "$DEVICE_FILTER" ]; then
  MATCHED_LINES="$(printf '%s\n' "$PAIRED_LINES" | grep -iF -- "$DEVICE_FILTER" || true)"
else
  MATCHED_LINES="$PAIRED_LINES"
fi

MATCH_COUNT="$(printf '%s\n' "$MATCHED_LINES" | sed '/^[[:space:]]*$/d' | wc -l | tr -d ' ')"
if [ "$MATCH_COUNT" -eq 0 ]; then
  echo "ERROR: Không tìm thấy iPhone đã ghép nối phù hợp (filter: '${DEVICE_FILTER:-<none>}')." >&2
  printf '%s\n' "$ALL_DEVICES" >&2
  exit 1
fi
if [ "$MATCH_COUNT" -gt 1 ]; then
  echo "ERROR: Tìm thấy ${MATCH_COUNT} thiết bị phù hợp. Hãy truyền tên máy hoặc UUID cụ thể:" >&2
  printf '%s\n' "$MATCHED_LINES" >&2
  exit 1
fi

DEVICE_LINE="$(printf '%s\n' "$MATCHED_LINES" | sed '/^[[:space:]]*$/d')"
DEVICE_ID="$(printf '%s\n' "$DEVICE_LINE" | grep -oE '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}' | head -n 1)"
if [ -z "$DEVICE_ID" ]; then
  echo "ERROR: Không tách được CoreDevice UUID từ dòng: $DEVICE_LINE" >&2
  exit 1
fi
echo "  -> Target device: $DEVICE_LINE"

echo "[2/3] Preparing Release build (${BUNDLE_ID})..."
if [ "$SKIP_BUILD" = true ] && [ -d "$APP_PATH" ]; then
  echo "  -> Skipped build (--skip-build, using existing Runner.app)."
else
  if [ "$SKIP_RUST" = true ] && [ -d "$XCFRAMEWORK_PATH" ]; then
    echo "  -> Skipped Rust build (--skip-rust, XCFramework already exists)."
  else
    ./scripts/build_rust_ios.sh
  fi

  flutter pub get
  if ! flutter build ios --release; then
    echo "  -> flutter build ios --release failed; updating provisioning profile via xcodebuild -allowProvisioningUpdates..."
    xcodebuild \
      -workspace ios/Runner.xcworkspace \
      -scheme Runner \
      -configuration Release \
      -sdk iphoneos \
      -allowProvisioningUpdates \
      build
    flutter build ios --release
  fi
fi

if [ ! -f "${APP_PATH}/embedded.mobileprovision" ]; then
  echo "ERROR: Missing embedded.mobileprovision inside ${APP_PATH}" >&2
  exit 1
fi

FFI_BIN="${APP_PATH}/Frameworks/IpaSignerCore.framework/IpaSignerCore"
if [ ! -f "${FFI_BIN}" ]; then
  FFI_BIN="${APP_PATH}/Runner"
fi
SYMBOL_COUNT="$(nm -gU "${FFI_BIN}" 2>/dev/null | grep -c 'autosign_' || true)"
echo "  -> Exported autosign_* FFI symbols: ${SYMBOL_COUNT}"
if [ "${SYMBOL_COUNT}" -lt 20 ]; then
  echo "ERROR: Expected at least 20 exported autosign_* symbols, found ${SYMBOL_COUNT}" >&2
  exit 1
fi

echo "[3/3] Installing Release build in-place (preserving existing app data)..."
xcrun devicectl device install app --device "$DEVICE_ID" "$APP_PATH"

echo "  -> Launching ${BUNDLE_ID}..."
if ! xcrun devicectl device process launch --device "$DEVICE_ID" "$BUNDLE_ID"; then
  echo ""
  echo "Đã cài đè thành công (giữ nguyên dữ liệu). Hãy mở khoá iPhone và Tin cậy chứng chỉ trong Cài đặt > Cài đặt chung > Quản lý VPN & Thiết bị rồi mở app."
fi
