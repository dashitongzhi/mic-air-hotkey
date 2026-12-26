#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 默认安装到 ~/Applications（可通过 APP_DIR 覆盖），避免依赖临时项目目录
APP_DIR="${APP_DIR:-${HOME}/Applications/MicAirHotkey.app}"
MACOS_DIR="${APP_DIR}/Contents/MacOS"
PLIST_PATH="${APP_DIR}/Contents/Info.plist"
BIN_PATH="${MACOS_DIR}/MicAirHotkey"
MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
SWIFT_ARCH="${SWIFT_ARCH:-$(uname -m)}"
case "${SWIFT_ARCH}" in
    arm64|x86_64) ;;
    *) echo "Unsupported SWIFT_ARCH=${SWIFT_ARCH}; use arm64 or x86_64" >&2; exit 2 ;;
esac

mkdir -p "${MACOS_DIR}"

cat > "${PLIST_PATH}" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>MicAirHotkey</string>
    <key>CFBundleIdentifier</key>
    <string>com.kral.mic-air-hotkey</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MicAirHotkey</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMultipleInstancesProhibited</key>
    <true/>
</dict>
</plist>
EOF

swiftc -O -target "${SWIFT_ARCH}-apple-macos${MACOSX_DEPLOYMENT_TARGET}" "${SCRIPT_DIR}/main.swift" -o "${BIN_PATH}"

SIGN_ID="${CODESIGN_IDENTITY:-}"

if [[ -z "${SIGN_ID}" ]]; then
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1 || true)"
fi

if [[ -z "${SIGN_ID}" ]]; then
    SIGN_ID="-"
fi

codesign --force --deep --sign "${SIGN_ID}" "${APP_DIR}"
codesign --verify --deep --strict "${APP_DIR}"
echo "Built & signed (${SIGN_ID}) for ${SWIFT_ARCH}, macOS ${MACOSX_DEPLOYMENT_TARGET}: ${APP_DIR}"
