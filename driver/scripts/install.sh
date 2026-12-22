#!/bin/bash
# 安装 Chiplet Ring 虚拟麦克风。需要 sudo：
#   sudo ./driver/scripts/install.sh
# 只会写入 /Library/Audio/Plug-Ins/HAL/ChipletRing.driver，不会碰 BlackHole2ch.driver。
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$HERE/build/ChipletRing.driver"
HAL="/Library/Audio/Plug-Ins/HAL"
DST="$HAL/ChipletRing.driver"

[ "$(id -u)" = 0 ] || { echo "请用 sudo 运行：sudo $0"; exit 1; }
[ -d "$SRC" ] || { echo "找不到 $SRC，先运行 ./driver/build.sh（不需要 sudo）"; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SRC/Contents/Info.plist")" = "io.github.teaguexiao.chiplet-ring-mic.driver" ] \
  || { echo "bundle ID 不对，拒绝安装"; exit 1; }
codesign --verify "$SRC"

mkdir -p "$HAL"
rm -rf "$DST"
cp -R "$SRC" "$DST"
chown -R root:wheel "$DST"
chmod -R go-w "$DST"
xattr -dr com.apple.quarantine "$DST" 2>/dev/null || true
echo "已拷贝到 $DST"

echo "重启 coreaudiod（声音会断一两秒）..."
launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod
sleep 3
ls "$HAL"
echo "完成。可以运行 ./driver/build/ringcheck list 检查设备列表。"
