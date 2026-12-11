#!/bin/sh
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BUNDLE="${APP_BUNDLE:-$ROOT_DIR/target/release/bundle/Meow.app}"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

MEOW_CLI_BIN="${MEOW_CLI_BIN:-$ROOT_DIR/target/release/meow}"
MEOW_APP_BIN="${MEOW_APP_BIN:-$ROOT_DIR/macos/.build/release/MeowApp}"
INFO_PLIST="$ROOT_DIR/macos/Info.plist"
MENU_ICON="$ROOT_DIR/macos/Resources/meow-menu-bar.png"

if [ ! -f "$MEOW_CLI_BIN" ]; then
    echo "error: missing $MEOW_CLI_BIN (run 'cargo build --release' first)" >&2
    exit 1
fi

if [ ! -f "$MEOW_APP_BIN" ]; then
    echo "error: missing $MEOW_APP_BIN (run 'swift build -c release --package-path macos' first)" >&2
    exit 1
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$INFO_PLIST" "$CONTENTS_DIR/Info.plist"
if [ -n "${APP_VERSION:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$CONTENTS_DIR/Info.plist"
fi
cp "$MEOW_APP_BIN" "$MACOS_DIR/MeowApp"
cp "$MEOW_CLI_BIN" "$MACOS_DIR/meow"
if [ -f "$MENU_ICON" ]; then
    cp "$MENU_ICON" "$RESOURCES_DIR/meow-menu-bar.png"
fi

chmod +x "$MACOS_DIR/MeowApp" "$MACOS_DIR/meow"

# Ad-hoc sign both the embedded CLI and the outer .app bundle so macOS TCC
# attributes Accessibility & Input Monitoring permissions consistently to Meow.app.
codesign --force --sign - "$MACOS_DIR/meow"
codesign --force --deep --sign - "$APP_BUNDLE"

echo "Bundled macOS app at: $APP_BUNDLE"
