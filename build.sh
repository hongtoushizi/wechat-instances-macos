#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
xcrun swiftc -swift-version 5 -O -framework AppKit Sources/*.swift -o build/WeChatInstances
APP="${APP_OUTPUT:-$PWD/build/微信分身管理器.app}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/WeChatInstances "$APP/Contents/MacOS/WeChatInstances"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>WeChatInstances</string>
<key>CFBundleIdentifier</key><string>local.yuan.WeChatInstances</string>
<key>CFBundleName</key><string>微信分身管理器</string>
<key>CFBundleDisplayName</key><string>微信分身管理器</string>
<key>CFBundleShortVersionString</key><string>1.10.0</string>
<key>CFBundleVersion</key><string>12</string>
<key>ManagerUpdateProtocol</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleIconFile</key><string>AppIcon</string>
</dict></plist>
PLIST
build/WeChatInstances --make-icon build/AppIcon.png
mkdir -p build/AppIcon.iconset
for size in 16 32 128 256 512; do
 sips -z "$size" "$size" build/AppIcon.png --out "build/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
 sips -z "$((size*2))" "$((size*2))" build/AppIcon.png --out "build/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
printf 'Built: %s\n' "$APP"
