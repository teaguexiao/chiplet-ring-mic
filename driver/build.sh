#!/bin/bash
# 编译 "Chiplet Ring" 虚拟麦克风（改名版 BlackHole）。不需要 sudo。
# 产物：driver/build/ChipletRing.driver（build/ 已被 .gitignore 忽略）
#
# 可用环境变量：
#   CHANNELS=1            声道数（默认 1，单声道麦克风）
#   SAMPLE_RATES=48000    采样率列表，逗号分隔（默认只给 48000）
#   FEED_VISIBLE=0        1 = 让 ringmic 写入用的 "Chiplet Ring Feed" 输出设备在各 App 里可见
#   SIGN_IDENTITY=-       codesign 身份，默认 "-"（ad-hoc）
#   TRANSPORT=pci         设备类型（kAudioDevicePropertyTransportType）：pci（默认）/ usb / bluetooth / virtual。
#                         BlackHole 原本是 virtual；基于 Chromium 的 App 会给它加 "(Virtual)" 后缀，有的 App 会因此隐藏它。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
BUILD="$HERE/build"
SRC="$BUILD/BlackHole-src"

# 固定的 BlackHole 版本（GPL-3.0）
BH_REPO="https://github.com/ExistentialAudio/BlackHole.git"
BH_TAG="v0.7.3"
BH_COMMIT="fd80bb03a7e64de91f95698acff67168d28ab195"

DRIVER_NAME="ChipletRing"                      # bundle 文件名（和 ChipletRingConfig.h 的 kDriver_Name 一致）
BUNDLE_ID="io.github.teaguexiao.chiplet-ring-mic.driver" # 和 kPlugIn_BundleID 一致，不与 audio.existential.* 重复
# 设备名等其余定制项在 ChipletRingConfig.h 里
# 新的 CFPlugIn factory UUID，避免和 BlackHole 的 e395c745-... 撞车
FACTORY_UUID="7C1E5A2B-3D4F-4E6A-9B8C-1A2B3C4D5E6F"

CHANNELS="${CHANNELS:-1}"
SAMPLE_RATES="${SAMPLE_RATES:-48000}"
FEED_VISIBLE="${FEED_VISIBLE:-0}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
TRANSPORT="${TRANSPORT:-pci}"
case "$TRANSPORT" in
  pci) TRANSPORT_CONST=kAudioDeviceTransportTypePCI ;;
  usb) TRANSPORT_CONST=kAudioDeviceTransportTypeUSB ;;
  bluetooth) TRANSPORT_CONST=kAudioDeviceTransportTypeBluetooth ;;
  virtual) TRANSPORT_CONST=kAudioDeviceTransportTypeVirtual ;;
  *) echo "TRANSPORT 只能是 pci / usb / bluetooth / virtual"; exit 1 ;;
esac
if [ "$FEED_VISIBLE" = "1" ]; then FEED_HIDDEN=false; else FEED_HIDDEN=true; fi

mkdir -p "$BUILD"
if [ ! -d "$SRC/.git" ]; then
  git clone --quiet "$BH_REPO" "$SRC"
fi
git -C "$SRC" fetch --quiet --tags origin
git -C "$SRC" checkout --quiet --force "$BH_COMMIT"
git -C "$SRC" clean -fdxq
[ "$(git -C "$SRC" rev-parse HEAD)" = "$BH_COMMIT" ] || { echo "BlackHole 源码版本不对"; exit 1; }

# 换 factory UUID（源码 plist 里写死的）
/usr/libexec/PlistBuddy -c "Delete :CFPlugInFactories" "$SRC/BlackHole/BlackHole.plist"
/usr/libexec/PlistBuddy -c "Delete :CFPlugInTypes" "$SRC/BlackHole/BlackHole.plist"
/usr/libexec/PlistBuddy \
  -c "Add :CFPlugInFactories dict" \
  -c "Add :CFPlugInFactories:$FACTORY_UUID string BlackHole_Create" \
  -c "Add :CFPlugInTypes dict" \
  -c "Add :CFPlugInTypes:443ABAB8-E7B3-491A-B985-BEB9187030DB array" \
  -c "Add :CFPlugInTypes:443ABAB8-E7B3-491A-B985-BEB9187030DB:0 string $FACTORY_UUID" \
  "$SRC/BlackHole/BlackHole.plist"

# 设备类型：BlackHole.c 里写死了 kAudioDeviceTransportTypeVirtual，换成可配置的宏。
N=$(grep -c "kAudioDeviceTransportTypeVirtual" "$SRC/BlackHole/BlackHole.c" || true)
[ "$N" -ge 1 ] || { echo "BlackHole.c 里找不到 kAudioDeviceTransportTypeVirtual"; exit 1; }
sed -i '' 's/kAudioDeviceTransportTypeVirtual/kDevice_TransportType/g' "$SRC/BlackHole/BlackHole.c"
echo "设备类型：${TRANSPORT}（替换了 ${N} 处）"

# Box 的厂商名和 Box 名在 BlackHole.c 里写死成上游的名字，换成本项目的。
M=$(grep -c 'CFSTR("Existential Audio Inc.")' "$SRC/BlackHole/BlackHole.c" || true)
[ "$M" -ge 1 ] || { echo "BlackHole.c 里找不到写死的厂商名"; exit 1; }
sed -i '' 's/CFSTR("Existential Audio Inc.")/CFSTR(kManufacturer_Name)/g' "$SRC/BlackHole/BlackHole.c"
grep -q 'CFSTR("BlackHole Box")' "$SRC/BlackHole/BlackHole.c" || { echo "BlackHole.c 里找不到 Box 名"; exit 1; }
sed -i '' 's/CFSTR("BlackHole Box")/CFSTR("Chiplet Ring Box")/' "$SRC/BlackHole/BlackHole.c"

DEFS='$(inherited)'
DEFS+=" kNumber_Of_Channels=$CHANNELS kSampleRates=$SAMPLE_RATES kDevice2_IsHidden=$FEED_HIDDEN kDevice_TransportType=$TRANSPORT_CONST"

# -Wno-format-extra-args：kHas_Driver_Name_Format=false 时 BlackHole.c 的格式串里没有 %d，多给的声道数参数用不到（无害）。
rm -rf "$BUILD/xcode" "$BUILD/$DRIVER_NAME.driver"
xcodebuild -quiet \
  -project "$SRC/BlackHole.xcodeproj" \
  -target BlackHole \
  -configuration Release \
  SYMROOT="$BUILD/xcode" OBJROOT="$BUILD/xcode/obj" \
  PRODUCT_NAME="$DRIVER_NAME" \
  PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
  MARKETING_VERSION="0.7.3-chiplet1" \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" \
  GCC_PREPROCESSOR_DEFINITIONS="$DEFS" \
  OTHER_CFLAGS='$(inherited) -Wno-format-extra-args -include "'"$HERE/ChipletRingConfig.h"'"'

cp -R "$BUILD/xcode/Release/$DRIVER_NAME.driver" "$BUILD/"
OUT="$BUILD/$DRIVER_NAME.driver"
# 不带上游的图标和说明文件（BlackHole 的名称和图标素材不在 GPL 授权范围内），换成本项目自己的图标。
rm -f "$OUT/Contents/Resources/BlackHole.icns" "$OUT/Contents/Resources/README.md" "$OUT/Contents/Resources/CHANGELOG.md" "$OUT/Contents/Resources/VERSION"
cp "$HERE/ChipletRing.icns" "$OUT/Contents/Resources/ChipletRing.icns"
if grep -rlq "Existential Audio" "$OUT/Contents/MacOS"; then echo "驱动二进制里还有上游厂商名"; exit 1; fi
echo "Resources：$(ls "$OUT/Contents/Resources" | tr '\n' ' ')"
codesign --force --deep --timestamp=none --sign "$SIGN_IDENTITY" "$OUT"
codesign --verify --verbose=2 "$OUT"

echo
echo "编译完成：$OUT"
/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$OUT/Contents/Info.plist"
strings "$OUT/Contents/MacOS/$DRIVER_NAME" | grep -E "^(Chiplet|ChipletRing)" | sort -u

# 测试工具（不需要 sudo）
swiftc -O "$HERE/test/ringcheck.swift" -o "$BUILD/ringcheck"
echo "测试工具：$BUILD/ringcheck"
