#!/bin/zsh
# Compile MacBar.app à côté de ce script.
set -e
cd "$(dirname "$0")"
APP=MacBar.app
TMP="${TMPDIR:-/tmp}/macbar-build"
mkdir -p "$TMP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O main.swift Details.swift Dashboard.swift -o "$APP/Contents/MacOS/MacBar" \
  -module-cache-path "$TMP/mc" -framework AppKit -framework ServiceManagement -framework IOKit \
  -framework SwiftUI -framework SceneKit -framework Charts
# Petit outil administrateur pour les ventilateurs (installé seulement si tu l'actives)
swiftc -O smc-helper.swift -o "$APP/Contents/Resources/smc-helper" -module-cache-path "$TMP/mc" -framework IOKit

# Icône
rm -rf "$TMP/AppIcon.iconset"
"$APP/Contents/MacOS/MacBar" --render-icon "$TMP/AppIcon.iconset"
iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns" || echo "(icône ignorée)"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>fr.macbar.app</string>
  <key>CFBundleName</key><string>MacBar</string>
  <key>CFBundleDisplayName</key><string>MacBar</string>
  <key>CFBundleExecutable</key><string>MacBar</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
echo "OK → $(pwd)/$APP"
