#!/bin/bash
# Builds "Glasses Videos.app": one window that copies what is new on the glasses, checks it, and can clear them.
#   ./make-video-app.sh         for this Mac, installed into ~/Applications
#   ./make-video-app.sh --dmg   for Apple silicon and Intel, packed into dist/Glasses-Videos-<version>.dmg
set -euo pipefail
cd "$(dirname "$0")"
VERSION=0.1.0
ID=io.github.rayban-meta-mac.glasses-videos
NAME="Glasses Videos"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
NEW="$TMP/dmg/$NAME.app"; BIN="$NEW/Contents/MacOS"; RES="$NEW/Contents/Resources"
mkdir -p "$BIN" "$RES"

build() { swift build -c release --product glasses-videos "$@" && swift build -c release --product visor-mac "$@"; }
if [ "${1:-}" = "--dmg" ]; then
  for arch in arm64 x86_64; do
    SP=(--triple "$arch-apple-macosx13.0" --scratch-path ".build/dmg-$arch")
    build "${SP[@]}"
    cp -R "$(swift build -c release "${SP[@]}" --show-bin-path)/" "$TMP/$arch/"
  done
  for tool in glasses-videos visor-mac; do lipo -create "$TMP/arm64/$tool" "$TMP/x86_64/$tool" -output "$BIN/$tool"; done
else
  build
  cp .build/release/glasses-videos .build/release/visor-mac "$BIN/"
fi

cp -R glasses-videos-strings/*.lproj "$RES/"
cp LICENSE "$RES/"
qlmanage -t -s 1024 -o "$TMP" web/icon.svg >/dev/null 2>&1; mkdir "$TMP/i.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.svg.png" --out "$TMP/i.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$TMP/icon.svg.png" --out "$TMP/i.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/i.iconset" -o "$RES/AppIcon.icns"
cat > "$NEW/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>LSHasLocalizedDisplayName</key><true/>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleExecutable</key><string>glasses-videos</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Glasses Videos finds your glasses over Bluetooth and reads which videos are on them.</string>
  <key>NSLocalNetworkUsageDescription</key><string>Glasses Videos brings the videos over the Wi-Fi network the glasses create.</string>
</dict></plist>
PLIST
codesign --force -s - "$BIN/visor-mac"
codesign --force -s - "$NEW"
codesign --verify --strict "$NEW"

if [ "${1:-}" = "--dmg" ]; then
  ln -s /Applications "$TMP/dmg/Applications"
  cp glasses-videos-strings/first-start.txt "$TMP/dmg/If macOS refuses to open it.txt"
  mkdir -p dist; DMG="dist/Glasses-Videos-$VERSION.dmg"
  hdiutil create -quiet -ov -volname "$NAME" -srcfolder "$TMP/dmg" -format UDZO "$DMG"
  (cd dist && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
  echo "Built $DMG"
  exit
fi
APP="$HOME/Applications/$NAME.app"
pkill -x glasses-videos 2>/dev/null && sleep 1 || true
if [ -d "$APP" ]; then
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")" = "$ID" ] || { echo "$APP is something else, not replacing it"; exit 1; }
  rm -rf "$APP"
fi
mkdir -p "$(dirname "$APP")"; mv "$NEW" "$APP"
echo "Built $APP"
