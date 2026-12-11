#!/bin/bash
set -euo pipefail

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

[[ $# -le 1 ]] || fail 'Usage: scripts/prepare-release.sh [output-directory]'
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IFS= read -r VERSION < "$ROOT/VERSION"
IFS= read -r BUILD_NUMBER < "$ROOT/BUILD_NUMBER"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Invalid VERSION.'
[[ "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]] || fail 'Invalid BUILD_NUMBER.'
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || fail 'Release packaging requires a native Apple Silicon macOS terminal.'

OUTPUT="${1:-$ROOT/Releases/v$VERSION}"
[[ ! -e "$OUTPUT" && ! -L "$OUTPUT" ]] || fail "Output path already exists: $OUTPUT"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wechat-release.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/微信分身管理器.app"
BUILD_DIR="$WORK/build" APP_OUTPUT="$APP" "$ROOT/build.sh"
"$APP/Contents/MacOS/WeChatInstances" --self-test

PLIST="$APP/Contents/Info.plist"
[[ "$(plutil -extract CFBundleShortVersionString raw -o - "$PLIST")" == "$VERSION" ]] || fail 'App version does not match VERSION.'
[[ "$(plutil -extract CFBundleVersion raw -o - "$PLIST")" == "$BUILD_NUMBER" ]] || fail 'App build does not match BUILD_NUMBER.'
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$PLIST")" == local.yuan.WeChatInstances ]] || fail 'Unexpected app identifier.'
[[ "$(xcrun lipo -archs "$APP/Contents/MacOS/WeChatInstances")" == arm64 ]] || fail 'Expected an arm64 executable.'
codesign --verify --deep --strict "$APP"

ZIP="WeChatInstances-$VERSION-macOS-arm64.zip"
(
  cd "$WORK"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  unzip -tq "$ZIP"
  shasum -a 256 "$ZIP" > SHA256SUMS.txt
  shasum -a 256 -c SHA256SUMS.txt
)

mkdir -p "$(dirname "$OUTPUT")"
mkdir "$OUTPUT"
cp "$WORK/$ZIP" "$WORK/SHA256SUMS.txt" "$OUTPUT/"
printf 'Release files: %s\n' "$OUTPUT"
