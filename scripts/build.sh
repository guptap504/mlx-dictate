#!/usr/bin/env bash
# Build MLX Dictate.app from the SwiftPM target, generate its icon, ad-hoc
# code-sign it, and install it in ~/Applications.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="MLX Dictate"
EXECUTABLE="MLXDictate"
APP="$HOME/Applications/$APP_NAME.app"
mkdir -p "$HOME/Applications"

echo "▸ swift build -c release"
swift build -c release

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/Info.plist"

ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for spec in \
    "16x16:16" "16x16@2x:32" \
    "32x32:32" "32x32@2x:64" \
    "128x128:128" "128x128@2x:256" \
    "256x256:256" "256x256@2x:512" \
    "512x512:512" "512x512@2x:1024"; do
    IFS=: read -r name pixels <<< "$spec"
    magick "$ROOT/Resources/AppIcon.svg" \
        -background none -resize "${pixels}x${pixels}" \
        "$ICONSET/icon_${name}.png"
done
iconutil --convert icns --output "$APP/Contents/Resources/AppIcon.icns" "$ICONSET"
cp .build/release/"$EXECUTABLE" "$APP/Contents/MacOS/$EXECUTABLE"

codesign --force --deep --sign - "$APP"
echo "✓ built $APP"

if [[ "${1:-}" == "--run" ]]; then
    # Replace a running copy before relaunching so TCC grants are stable.
    pkill -f "$APP/Contents/MacOS/$EXECUTABLE" 2>/dev/null || true
    sleep 0.3
    open "$APP"
    echo "✓ launched $APP_NAME"
fi
