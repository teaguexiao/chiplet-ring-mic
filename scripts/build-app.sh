#!/bin/zsh
# Build, sign and install "Chiplet Ring.app" (menu-bar app). No sudo needed.
#
#   ./scripts/build-app.sh                  # ad-hoc signature (default)
#   SIGN_ID="Apple Development: …" ./scripts/build-app.sh
#   INSTALL=0 ./scripts/build-app.sh        # build only, do not copy to /Applications
#
# macOS ties privacy permissions (Bluetooth, Input Monitoring, Accessibility) to the code signature.
# With the default ad-hoc signature every rebuild looks like a new app, so permissions have to be granted
# again. To keep them across rebuilds, sign with a stable identity from your keychain via SIGN_ID
# (see `security find-identity -v -p codesigning`).
set -e
set -o pipefail
cd "$(dirname "$0")/.."
BUNDLE_ID="${BUNDLE_ID:-io.github.teaguexiao.chiplet-ring-mic}"
SIGN_ID="${SIGN_ID:--}"
swift build -c release
APP="build/Chiplet Ring.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp app/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
cp .build/release/ringmic "$APP/Contents/MacOS/Chiplet Ring"
# Menu-bar artwork (see app/menubar-icons/README.md).
find app/menubar-icons -maxdepth 1 \( -name '*.pdf' -o -name '*.png' \) -exec cp {} "$APP/Contents/Resources/" \;
codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" --timestamp=none "$APP"
codesign --verify --strict --verbose=2 "$APP"
[ "$SIGN_ID" = "-" ] && echo "注意：用的是 ad-hoc 签名，每次重新编译后都要重新授予蓝牙 / 输入监控 / 辅助功能权限。"
[ "${INSTALL:-1}" = "1" ] || { echo "已编译：$APP"; exit 0; }
DEST=/Applications
[ -w "$DEST" ] || DEST="$HOME/Applications"
mkdir -p "$DEST"
# Quit a running copy before replacing it.
pkill -f "Chiplet Ring.app/Contents/MacOS/Chiplet Ring" 2>/dev/null && sleep 1 || true
rm -rf "$DEST/Chiplet Ring.app"; cp -R "$APP" "$DEST/"
echo "已安装：$DEST/Chiplet Ring.app"
echo "启动：open \"$DEST/Chiplet Ring.app\"    日志：tail -f ~/Library/Logs/Chiplet\\ Ring/ringmic.log"
