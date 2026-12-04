#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ "$(uname -s)" != Darwin ]]; then
    echo "This script must run on macOS." >&2
    exit 1
fi

# Minimum supported macOS version
export MACOSX_DEPLOYMENT_TARGET=13.0

# Build Apple Silicon version
cargo build --release \
    --target aarch64-apple-darwin \
    --target-dir "$PWD/target"

# Build Intel version
cargo build --release \
    --target x86_64-apple-darwin \
    --target-dir "$PWD/target"

app="$PWD/dist/retroscr.app"

rm -rf "$app"

mkdir -p "$app/Contents/MacOS"
mkdir -p "$app/Contents/Resources"

# Create Universal Binary
lipo -create \
    target/aarch64-apple-darwin/release/retroscr \
    target/x86_64-apple-darwin/release/retroscr \
    -output "$app/Contents/MacOS/retroscr"

# Info.plist
cp packaging/Info.plist \
    "$app/Contents/Info.plist"

# Application icon
cp packaging/AppIcon.icns \
    "$app/Contents/Resources/AppIcon.icns"

chmod +x "$app/Contents/MacOS/retroscr"

# Validate
plutil -lint "$app/Contents/Info.plist"

# Sign
codesign --force --sign - "$app"
codesign --verify --strict "$app"

# Verify architectures
lipo -info "$app/Contents/MacOS/retroscr"

printf '\nBuilt: %s\n' "$app"
