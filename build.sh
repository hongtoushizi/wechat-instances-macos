#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
IFS= read -r VERSION < VERSION
IFS= read -r BUILD_NUMBER < BUILD_NUMBER
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]; then
  printf 'Invalid VERSION or BUILD_NUMBER.\n' >&2
  exit 1
fi
BUILD_DIR="${BUILD_DIR:-$PWD/build}"
mkdir -p "$BUILD_DIR"
xcrun swiftc -swift-version 5 -O -framework AppKit Sources/*.swift -o "$BUILD_DIR/WeChatInstances"
APP="${APP_OUTPUT:-$BUILD_DIR/微信分身管理器.app}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD_DIR/WeChatInstances" "$APP/Contents/MacOS/WeChatInstances"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>WeChatInstances</string>
<key>CFBundleIdentifier</key><string>local.yuan.WeChatInstances</string>
<key>CFBundleName</key><string>微信分身管理器</string>
<key>CFBundleDisplayName</key><string>微信分身管理器</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
<key>ManagerUpdateProtocol</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleIconFile</key><string>AppIcon</string>
</dict></plist>
PLIST
"$BUILD_DIR/WeChatInstances" --make-icon "$BUILD_DIR/AppIcon.png"
mkdir -p "$BUILD_DIR/AppIcon.iconset"
for size in 16 32 128 256 512; do
 sips -z "$size" "$size" "$BUILD_DIR/AppIcon.png" --out "$BUILD_DIR/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
 sips -z "$((size*2))" "$((size*2))" "$BUILD_DIR/AppIcon.png" --out "$BUILD_DIR/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
printf 'Built: %s\n' "$APP"
