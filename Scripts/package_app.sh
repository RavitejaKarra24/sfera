#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIG="${1:-release}"
APP="$ROOT/Sfera.app"
BUNDLE_ID="dev.sfera.renderer"
VERSION="1.0.0"
# The commit the app was built from, in every launch line of ~/Library/Logs/Sfera.log.
COMMIT="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [ -n "$(git -C "$ROOT" status --porcelain -- Sources Package.swift 2>/dev/null)" ]; then COMMIT="$COMMIT+changes"; fi

echo "▸ building ($CONFIG)"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

echo "▸ assembling bundle"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
STAGING="$TMP_DIR/Sfera.app"
mkdir -p "$STAGING/Contents/MacOS" "$STAGING/Contents/Resources"
cp "$BIN_DIR/Sfera" "$STAGING/Contents/MacOS/Sfera"

if [ ! -f "$ROOT/Icon.icns" ]; then
  echo "▸ generating icon"
  swift "$ROOT/Scripts/make_icon.swift" "$ROOT/Icon.png" >/dev/null
  ICONSET="$TMP_DIR/Icon.iconset"
  mkdir -p "$ICONSET"
  for size in 16 32 64 128 256 512; do
    sips -z $size $size "$ROOT/Icon.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z $double $double "$ROOT/Icon.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$ROOT/Icon.icns"
fi
cp "$ROOT/Icon.icns" "$STAGING/Contents/Resources/AppIcon.icns"

cat > "$STAGING/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Sfera</string>
  <key>CFBundleDisplayName</key><string>Sfera</string>
  <key>CFBundleExecutable</key><string>Sfera</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>SferaCommit</key><string>${COMMIT}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>Spatial audio for headphones. Not affiliated with Dolby Laboratories.</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>Sfera listens to Apple Music (or other apps) so it can spatialise them live for your headphones. Audio never leaves your Mac.</string>
  <key>NSMicrophoneUsageDescription</key><string>macOS counts BlackHole as a microphone. Sfera reads it only to spatialise the surround and Atmos audio your apps play into it. Nothing is recorded and audio never leaves your Mac.</string>
</dict>
</plist>
PLIST

# Sign with a stable identity when there is one. macOS ties privacy permissions (microphone
# for BlackHole, Screen & System Audio Recording for the tap) to the signature. An ad-hoc
# signature changes with every build, so after a rebuild macOS asks again and, until it's
# answered, Core Audio stalls. SIGN_IDENTITY overrides the choice; SIGN_IDENTITY=- forces ad hoc.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | awk -F'"' '/"(Apple Development|Developer ID Application): / { print $2; exit }')}"
if [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ] && codesign --force --timestamp=none --sign "$IDENTITY" "$STAGING"; then
  echo "▸ signed: $IDENTITY (permissions carry over between builds)"
else
  codesign --force --sign - "$STAGING"
  echo "▸ signed ad hoc: macOS will ask for permissions again after every rebuild"
fi

# Swap into place only after assembly and signing succeed so a failure keeps the previous bundle.
BACKUP="$TMP_DIR/Sfera.previous.app"
if [ -e "$APP" ]; then mv "$APP" "$BACKUP"; fi
if ! mv "$STAGING" "$APP"; then
  if [ -e "$BACKUP" ]; then mv "$BACKUP" "$APP"; fi
  echo "✗ failed to install $APP" >&2
  exit 1
fi

echo "✓ built $APP"
du -sh "$APP"
