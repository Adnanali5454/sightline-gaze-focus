#!/bin/bash
# Builds Sightline with SwiftPM and assembles a signed build/Sightline.app (hardened runtime, camera
# entitlement, stable local signing identity from scripts/setup-signing.sh).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=${CONFIG:-release}
APP=build/Sightline.app
SIGN_DIR="$HOME/Library/Application Support/Sightline Build"
KEYCHAIN="$SIGN_DIR/signing.keychain-db"

scripts/setup-signing.sh >/dev/null
HASH=$(cat "$SIGN_DIR/identity-sha1")

swift build -c "$CONFIG" --product Sightline
BIN_DIR=$(swift build -c "$CONFIG" --show-bin-path)

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Sightline" "$APP/Contents/MacOS/Sightline"
cp Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%Y%m%d%H%M%S)" "$APP/Contents/Info.plist"
if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi
# SwiftPM resource bundles (none today; kept so adding one later just works).
for bundle in "$BIN_DIR"/*.bundle; do
    [ -e "$bundle" ] || continue
    cp -R "$bundle" "$APP/Contents/Resources/"
done
printf 'APPL????' > "$APP/Contents/PkgInfo"

security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password")" "$KEYCHAIN"
codesign --force --sign "$HASH" --keychain "$KEYCHAIN" --options runtime \
    --entitlements Resources/Sightline.entitlements --timestamp=none "$APP"
codesign --verify --strict "$APP"
echo "Built and signed $APP ($(codesign -d -r- "$APP" 2>&1 | grep designated | sed 's/^# //'))"
