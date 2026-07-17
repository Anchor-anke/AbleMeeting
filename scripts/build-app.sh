#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
APP_PATH="$ROOT_DIR/dist/AbleMeeting.app"
ASSET_CATALOG="$ROOT_DIR/Sources/AbleMeeting/Resources/Assets.xcassets"
ASSET_BUILD_DIR="$ROOT_DIR/.build/AbleMeetingAssets"

rm -rf "$APP_PATH"
mkdir -p "$APP_PATH/Contents/MacOS"
mkdir -p "$APP_PATH/Contents/Resources"
rm -rf "$ASSET_BUILD_DIR"
mkdir -p "$ASSET_BUILD_DIR"

cp "$BIN_DIR/AbleMeeting" "$APP_PATH/Contents/MacOS/AbleMeeting"
cp "$ROOT_DIR/Info.plist" "$APP_PATH/Contents/Info.plist"
xcrun actool \
    --compile "$ASSET_BUILD_DIR" \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --app-icon AppIcon \
    --output-partial-info-plist "$ASSET_BUILD_DIR/asset-info.plist" \
    --output-format binary1 \
    "$ASSET_CATALOG" >/dev/null
cp "$ASSET_BUILD_DIR/AppIcon.icns" "$APP_PATH/Contents/Resources/AppIcon.icns"
cp "$ASSET_BUILD_DIR/Assets.car" "$APP_PATH/Contents/Resources/Assets.car"

echo "Built $APP_PATH"
