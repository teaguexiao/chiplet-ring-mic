#!/bin/bash
# 卸载 Chiplet Ring 虚拟麦克风。需要 sudo：
#   sudo ./driver/scripts/uninstall.sh
# 只删除 /Library/Audio/Plug-Ins/HAL/ChipletRing.driver，不会碰 BlackHole2ch.driver。
set -euo pipefail
DST="/Library/Audio/Plug-Ins/HAL/ChipletRing.driver"
[ "$(id -u)" = 0 ] || { echo "请用 sudo 运行：sudo $0"; exit 1; }
if [ ! -d "$DST" ]; then
  echo "$DST 不存在，无需删除（不重启 coreaudiod）"
  exit 0
fi
rm -rf "$DST"
echo "已删除 $DST"
echo "重启 coreaudiod（声音会断一两秒）..."
launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod
sleep 3
ls /Library/Audio/Plug-Ins/HAL/
