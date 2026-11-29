#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP_PATH="$(pwd)/target/NetworkAuto.app"
BUNDLE_ID="com.nowaywastaken.csustautologin"
ARCH="${ARCH:-$(uname -m)}"
BUILD_VERSION="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
SIGN_IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:|"Developer ID Application:/ { print $2; exit }')}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

echo "🔨 正在编译 Csust-Network-Automation App (${ARCH}, build ${BUILD_VERSION})..."
rm -rf "$APP_PATH"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"
swift build -c release --product NetworkAuto --arch "$ARCH"
cp "$(swift build -c release --show-bin-path --arch "$ARCH")/NetworkAuto" "$APP_PATH/Contents/MacOS/NetworkAuto"
cp Info.plist "$APP_PATH/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_VERSION" "$APP_PATH/Contents/Info.plist"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$APP_PATH/Contents/Info.plist")" == "$BUNDLE_ID" ]]
cp Assets/NetworkAuto.icns "$APP_PATH/Contents/Resources/NetworkAuto.icns"

[[ "$SIGN_IDENTITY" == "-" ]] && echo "⚠️  使用 ad-hoc 签名（可设置 CODESIGN_IDENTITY 指定固定证书）。" || echo "🔐 使用证书签名：$SIGN_IDENTITY"
codesign --force --deep --identifier "$BUNDLE_ID" --sign "$SIGN_IDENTITY" "$APP_PATH" >/dev/null
codesign --verify --deep --strict "$APP_PATH"
swift test
bash install.sh self-test
echo -e "\n✅ 编译完成：$APP_PATH\n🚀 安装并开启自启：bash install.sh"
