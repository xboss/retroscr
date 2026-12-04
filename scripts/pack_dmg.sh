#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

APP="$PWD/dist/retroscr.app"
DMG="$PWD/dist/retroscr-macos-universal.dmg"
BINARY="$APP/Contents/MacOS/retroscr"

# Check application
if [[ ! -f "$BINARY" ]]; then
    echo "Application not found: $APP" >&2
    exit 1
fi

# Verify Universal Binary
ARCHS="$(lipo -archs "$BINARY")"

for arch in arm64 x86_64; do
    if [[ " $ARCHS " != *" $arch "* ]]; then
        echo "Missing architecture: $arch" >&2
        exit 1
    fi
done

echo "Universal Binary verified: $ARCHS"

# Verify application signature
codesign --verify --strict "$APP"

# Create temporary staging directory
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

# Copy application
ditto "$APP" "$STAGING/retroscr.app"

# Create Applications shortcut
ln -s /Applications "$STAGING/Applications"

# Create compressed DMG
hdiutil create \
    -volname "retroscr" \
    -srcfolder "$STAGING" \
    -fs HFS+ \
    -format UDZO \
    -ov \
    "$DMG"

# Verify DMG
hdiutil verify "$DMG"

printf '\nBuilt: %s\n' "$DMG"
