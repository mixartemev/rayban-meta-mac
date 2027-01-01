#!/bin/bash
# Builds "Glasses Videos.app" (one window: copies what is new, checks it, clears the glasses) into ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --product glasses-videos 2>&1 | tail -1
swift build -c release --product visor-mac 2>&1 | tail -1
ID=io.github.rayban-meta-mac.glasses-videos; APP="$HOME/Applications/Glasses Videos.app"; NEW="$(mktemp -d)/Glasses Videos.app"
mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Resources"
cp .build/release/glasses-videos .build/release/visor-mac "$NEW/Contents/MacOS/"
cp -R glasses-videos-strings/*.lproj "$NEW/Contents/Resources/"
T=$(mktemp -d); qlmanage -t -s 1024 -o "$T" web/icon.svg >/dev/null 2>&1; mkdir "$T/i.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$T/icon.svg.png" --out "$T/i.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$T/icon.svg.png" --out "$T/i.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$T/i.iconset" -o "$NEW/Contents/Resources/AppIcon.icns"
cat > "$NEW/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Glasses Videos</string>
  <key>CFBundleDisplayName</key><string>Glasses Videos</string>
  <key>LSHasLocalizedDisplayName</key><true/>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleExecutable</key><string>glasses-videos</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Glasses Videos finds your glasses over Bluetooth and reads which videos are on them.</string>
  <key>NSLocalNetworkUsageDescription</key><string>Glasses Videos brings the videos over the Wi-Fi network the glasses create.</string>
</dict></plist>
PLIST
# A fixed requirement: macOS keeps the permissions after a rebuild.
codesign --force -s - "$NEW/Contents/MacOS/visor-mac"
codesign --force -s - --identifier "$ID" -r="designated => identifier \"$ID\"" "$NEW"
codesign --verify --strict "$NEW"
pkill -x glasses-videos 2>/dev/null && sleep 1 || true
if [ -d "$APP" ]; then
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")" = "$ID" ] || { echo "$APP is something else, not replacing it"; exit 1; }
  rm -rf "$APP"
fi
mkdir -p "$(dirname "$APP")"; mv "$NEW" "$APP"; rm -rf "$T"
echo "Built $APP"
