#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="${ROOT_DIR}/build/ios/iphoneos/Runner.app"
DIST_DIR="${ROOT_DIR}/dist"
IPA_PATH="${DIST_DIR}/IPA-Auto-Sign-Release.ipa"
XCFRAMEWORK_PATH="${ROOT_DIR}/ios/IpaSignerCore/IpaSignerCore.xcframework"

SKIP_RUST=false
for arg in "$@"; do
  case "$arg" in
    --skip-rust) SKIP_RUST=true ;;
    -h|--help)
      echo "Usage: $0 [--skip-rust]"
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $arg" >&2
      echo "Usage: $0 [--skip-rust]" >&2
      exit 1
      ;;
  esac
done

cd "${ROOT_DIR}"

echo "[1/4] Building Rust core XCFramework..."
if [ "$SKIP_RUST" = true ] && [ -d "$XCFRAMEWORK_PATH" ]; then
  echo "  -> Skipped (--skip-rust, XCFramework already exists)."
else
  ./scripts/build_rust_ios.sh
fi

echo "[2/4] Fetching Flutter dependencies and building iOS Release..."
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

echo "[3/4] Verifying signed Runner.app bundle & FFI symbols..."
if [ ! -d "${APP_PATH}" ]; then
  echo "ERROR: Missing signed app bundle at ${APP_PATH}" >&2
  exit 1
fi
if [ ! -f "${APP_PATH}/embedded.mobileprovision" ]; then
  echo "ERROR: Missing embedded.mobileprovision inside ${APP_PATH}" >&2
  exit 1
fi

codesign --verify --deep --strict "${APP_PATH}"
codesign -dvv "${APP_PATH}" 2>&1 | grep -E '^(Identifier|TeamIdentifier|Authority)=' || true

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

echo "[4/4] Packaging IPA archive..."
mkdir -p "${DIST_DIR}"
STAGE_DIR="$(mktemp -d /tmp/ipa_autosign_stage.XXXXXX)"
trap 'rm -rf "${STAGE_DIR}"' EXIT

mkdir -p "${STAGE_DIR}/Payload"
ditto "${APP_PATH}" "${STAGE_DIR}/Payload/Runner.app"
rm -f "${IPA_PATH}"
(cd "${STAGE_DIR}" && zip -qry "${IPA_PATH}" Payload)

echo "Created ${IPA_PATH} ($(du -sh "${IPA_PATH}" | awk '{print $1}'))"
