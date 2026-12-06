#!/usr/bin/env bash
# Builds Central.app from the SwiftPM package.
#   scripts/build-app.sh            # release build → build/Central.app
#   scripts/build-app.sh debug      # debug build
#   scripts/build-app.sh release --open
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
OPEN="${2:-}"

echo "▸ Building Central ($CONFIG)"
swift build -c "$CONFIG" --product Central
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="build/Central.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Central" "$APP/Contents/MacOS/Central"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# SwiftPM resource bundles, if any target ever adds resources.
find "$BIN_DIR" -maxdepth 1 -name "*.bundle" -exec cp -R {} "$APP/Contents/Resources/" \;

echo "▸ Bundling fonts"
# Registered by macOS at launch through ATSApplicationFontsPath in Info.plist.
mkdir -p "$APP/Contents/Resources/Fonts"
cp Resources/Fonts/*.ttf Resources/Fonts/OFL.txt "$APP/Contents/Resources/Fonts/"
# Not registered with the app: embedded into plain email bodies, which render out of process.
cp -R Resources/WebFonts "$APP/Contents/Resources/WebFonts"

echo "▸ Building icon"
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" Resources/AppIcon-1024.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) Resources/AppIcon-1024.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Ad hoc by default. Set CENTRAL_SIGN_IDENTITY to a local signing identity (for example
# "Apple Development: …" from `security find-identity -v -p codesigning`) so each rebuild keeps
# the same code identity and macOS stops asking for keychain access to the saved sign-ins.
IDENTITY="${CENTRAL_SIGN_IDENTITY:--}"
echo "▸ Signing (${IDENTITY/#-/ad hoc})"
codesign --force --deep --sign "$IDENTITY" "$APP" >/dev/null

echo "✓ $APP"
if [[ "$OPEN" == "--open" ]]; then open "$APP"; fi
