#!/usr/bin/env bash
# Build MLX Dictate.app and package it as a drag-to-/Applications DMG.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

./scripts/build.sh

APP="$HOME/Applications/MLX Dictate.app"
PLIST="$APP/Contents/Info.plist"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$PLIST")"
OUT="dist/MLX-Dictate-$VERSION.dmg"
mkdir -p dist

STAGING="$(mktemp -d)"
APP_DIR="$STAGING/MLX Dictate"
mkdir -p "$APP_DIR"
cp -R "$APP" "$APP_DIR/"
ln -s /Applications "$APP_DIR/Applications"

rm -f "$OUT"
diskutil image create from "$APP_DIR" "$OUT" \
    --format UDZO \
    --volumeName "MLX Dictate" >/dev/null

rm -rf "$STAGING"
echo "✓ $OUT"
