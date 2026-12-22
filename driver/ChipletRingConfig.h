// Chiplet Ring 虚拟麦克风的定制参数。
// build.sh 用 `-include` 把这个头文件强制插到 BlackHole.c 最前面，
// 覆盖 BlackHole 源码里 #ifndef 的默认值（见 BlackHole README 的 "Customizing BlackHole"）。
// 不含空格的数值参数（声道、采样率、Feed 是否隐藏）也可以由 build.sh 用 -D 覆盖。
#pragma once

#define kDriver_Name             "ChipletRing"                       // UID 前缀：ChipletRing_UID / ChipletRing_2_UID
#define kPlugIn_BundleID         "io.github.teaguexiao.chiplet-ring-mic.driver" // 必须和 PRODUCT_BUNDLE_IDENTIFIER 一致
#define kPlugIn_Icon             "ChipletRing.icns"                  // 本项目自己的图标（design/driver-icon/）
#define kManufacturer_Name       "chiplet-ring-mic (unofficial)"
#define kHas_Driver_Name_Format  false                               // 不要在名字/UID 里加 "1ch"

// 主设备：各 App 麦克风列表里看到的就是它。只有输入。
#define kDevice_Name             "Chiplet Ring"
#define kDevice_IsHidden         false
#define kDevice_HasInput         true
#define kDevice_HasOutput        false

// 镜像设备：ringmic 往这里写。只有输出，默认隐藏（用 UID "ChipletRing_2_UID" 找）。
// 两个设备共用同一个环形缓冲区：写进 Feed 的声音就是从 Chiplet Ring 读出来的声音。
#define kDevice2_Name            "Chiplet Ring Feed"
#ifndef kDevice2_IsHidden
#define kDevice2_IsHidden        true
#endif
#define kDevice2_HasInput        false
#define kDevice2_HasOutput       true

#ifndef kNumber_Of_Channels
#define kNumber_Of_Channels      1
#endif
#ifndef kSampleRates
#define kSampleRates             48000
#endif

// 设备类型。BlackHole 原本是 Virtual。基于 Chromium 的 App 会把设备显示成 "Chiplet Ring (Virtual)"，
// 有的语音输入 App（例如 Typeless）在设备列表里会隐藏这类设备。改成 PCI 后显示为 "Chiplet Ring (PCI)"。
// build.sh 的 TRANSPORT 环境变量可改。
#ifndef kDevice_TransportType
#define kDevice_TransportType    kAudioDeviceTransportTypePCI
#endif
