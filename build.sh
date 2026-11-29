#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 默认安装到 ~/Applications（可通过 APP_DIR 覆盖），避免依赖临时项目目录
APP_DIR="${APP_DIR:-${HOME}/Applications/MicAirHotkey.app}"
MACOS_DIR="${APP_DIR}/Contents/MacOS"
PLIST_PATH="${APP_DIR}/Contents/Info.plist"
BIN_PATH="${MACOS_DIR}/MicAirHotkey"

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

swiftc -O "${SCRIPT_DIR}/main.swift" -o "${BIN_PATH}"

DEFAULT_IDENTITY="D995CAF7456CE9A2210AB48CAA847AAB86F041DC"
SIGN_ID="${CODESIGN_IDENTITY:-}"

if [[ -z "${SIGN_ID}" ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -q "${DEFAULT_IDENTITY}"; then
        SIGN_ID="${DEFAULT_IDENTITY}"
    else
        SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1 || true)"
    fi
fi

if [[ -z "${SIGN_ID}" ]]; then
    SIGN_ID="-"
fi

codesign --force --deep --sign "${SIGN_ID}" "${APP_DIR}"
codesign --verify --deep --strict "${APP_DIR}"
echo "Built & signed (${SIGN_ID}): ${APP_DIR}"
