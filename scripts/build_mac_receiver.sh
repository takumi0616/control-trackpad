#!/bin/bash
# Mac の受け手（ControlMac）を組み立てて署名し、~/Applications/ControlMac.app に置いて起動する。
# Build the Mac receiver, sign it, install it to ~/Applications/ControlMac.app and launch it.
#   SIGN_ID="Apple Development: ..." scripts/build_mac_receiver.sh   （省くと Keychain の最初の Apple Development／Developer ID）
#   LAUNCH=no で起動しない
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/ControlKit"
APP="$HOME/Applications/ControlMac.app"
cd "$PKG"
swift build -c release --product ControlMac
BIN="$(swift build -c release --show-bin-path)/ControlMac"
ID="${SIGN_ID:-$(security find-identity -v -p codesigning | awk '/Developer ID Application|Apple Development/ {print $2; exit}')}"
[ -n "$ID" ] || { echo "No code signing identity found / 署名の証明書が見つかりません"; exit 1; }
NEW="$APP.new"; rm -rf "$NEW"; mkdir -p "$NEW/Contents/MacOS"
cp "$BIN" "$NEW/Contents/MacOS/ControlMac"
cp "$PKG/Sources/ControlMac/Info.plist" "$NEW/Contents/Info.plist"
codesign --force --options runtime --timestamp=none --sign "$ID" "$NEW"
codesign --verify --strict "$NEW"
pkill -x ControlMac 2>/dev/null && sleep 1 || true
rm -rf "$APP"; mkdir -p "$HOME/Applications"; mv "$NEW" "$APP"
echo "Installed: $APP"
[ "${LAUNCH:-yes}" = no ] || open "$APP"
