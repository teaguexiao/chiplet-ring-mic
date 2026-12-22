# Chiplet Ring Mic（非官方）

> **English.** Chiplet Ring Mic turns a BraveChip (勇芯) "BCL" smart ring with a built-in microphone into a
> microphone for macOS. A small menu-bar app keeps a Bluetooth LE connection to the ring, decodes its
> IMA-ADPCM audio and feeds it into a virtual input device called **Chiplet Ring** (a modified build of
> [BlackHole](https://github.com/ExistentialAudio/BlackHole)), so any app — dictation tools, meeting apps,
> QuickTime — can simply pick "Chiplet Ring" as its microphone. The ring starts streaming automatically
> whenever an app opens that microphone. This is an unofficial, independent project, tested only with a
> BCL603 ring on firmware 6.0.1.8Z62. Documentation is in Chinese.

**声明**：这是一个非官方的个人项目，和 BraveChip / 勇芯 没有任何关系，也没有得到他们的授权或支持。本仓库只包含为了互通而自己编写的代码，以及对戒指蓝牙行为的观察记录，不包含厂家的 SDK 或代码。

**商标**：“Chiplet Ring”“BraveChip / 勇芯”“BlackHole”“Typeless”等名称和商标归各自权利人所有，本项目只用它们来说明兼容哪种硬件和软件。

## 这是什么

勇芯（BraveChip）的 BCL 系列智能戒指带麦克风，但官方只支持手机等平台，没有 macOS 版。这个项目在 Mac 上直接用 CoreBluetooth 和戒指通信，让它变成一个普通的系统麦克风：

- 系统里多出一个叫 **“Chiplet Ring”** 的输入设备，任何 App 都能像选普通麦克风一样选它。
- **自动开麦**：有 App 开始用 Chiplet Ring 麦克风时，戒指自动开始推流；App 停了，戒指再推流几秒后自动停。配合语音输入 App（如 Typeless）时，不需要再额外按键。
- **可选的按键说话**：按住右 Option（或 ⌃⌥空格），松开后自动关麦。
- **戒指长按当快捷键**（默认关）：长按戒指触摸区，替你按下语音输入 App 的快捷键。
- **省电**：Mac 锁屏、睡眠或长时间没人用时，自动断开戒指；解锁、唤醒时提前连上。
- 菜单栏小图标显示连接、收音、电量等状态；运行日志可以用 `tail -f` 实时看。

## 已知限制

- **延迟约 0.3 秒**：从戒指收到声音到别的 App 收到，平均约 290–340 ms。大头来自戒指固件：它每约 245 ms 才把攒好的 10 个音频包一起发出来，Mac 这边必须缓冲至少这么久。详见 [docs/latency.md](docs/latency.md)。
- **每次开麦的开头和结尾**：隔了一阵第一次开麦时，戒指麦克风大约要 0.2 秒才开始出声，建议按下后等约半秒再开口；App 一停，最后约 0.35–0.4 秒还在路上的声音会丢，建议说完停半秒再松键。
- **戴在手上信号弱时容易断**：信号低于约 -75 dBm 时断线明显增多（见 [docs/troubleshooting.md](docs/troubleshooting.md)）。断线后会自动重连，一般 1–2 秒恢复。
- **只在一种戒指上验证过**：BCL603，硬件 603V1.23.2，固件 6.0.1.8Z62。其他型号或固件的指令、音频格式可能不同。
- 音质是戒指本身的 8 kHz 单声道，适合语音输入、会议，不适合录音乐。
- 戒指同时只能连一台设备：用 Mac 时，要先在手机上断开戒指。
- 戒指没有可用的震动马达（试过多种震动指令都没反应），所以按键反馈只在 Mac 屏幕上显示。

## 系统要求

- Apple 芯片的 Mac，macOS 14 或更新（开发和测试都在较新的 macOS 版本上进行）。
- Xcode（用来编译 Swift 程序和驱动）。
- 一只 BCL 系列带麦克风的戒指（已验证 BCL603 / 6.0.1.8Z62）。

## 快速开始

### 1. 编译、安装虚拟麦克风驱动

驱动基于 BlackHole v0.7.3 修改，详见 [driver/README.md](driver/README.md)。

```sh
./driver/build.sh                      # 编译，不需要 sudo；会从 GitHub 拉取固定版本的 BlackHole 源码
sudo ./driver/scripts/install.sh       # 安装到 /Library/Audio/Plug-Ins/HAL/，会重启 coreaudiod（所有声音断一两秒）
./driver/build/ringcheck list          # 检查：应能看到 “Chiplet Ring”（输入）和隐藏的 “Chiplet Ring Feed”
```

### 2. 编译、安装菜单栏 App

```sh
swift test                             # 单元测试
./scripts/build-app.sh                 # 编译并装到 /Applications（写不了就装到 ~/Applications），不需要 sudo
open "/Applications/Chiplet Ring.app"  # 一定要用 open 或在访达里双击启动，权限才会记在 App 名下
```

默认用 ad-hoc 签名。macOS 的隐私权限和签名绑定，ad-hoc 签名每次重新编译都要重新授权。想让权限在重新编译后保留，可以用钥匙串里自己的签名身份：

```sh
security find-identity -v -p codesigning
SIGN_ID="你的签名身份名称或 SHA-1" ./scripts/build-app.sh
```

### 3. 授予权限

| 权限 | 用来做什么 | 什么时候需要 |
|---|---|---|
| 蓝牙 | 连接戒指 | 必须。第一次启动时系统会弹窗 |
| 输入监控 | 监听右 Option 等按键说话的快捷键；按住快捷键期间检测你是否碰了键盘 | 只在用“按键说话”或“戒指长按”时 |
| 辅助功能 | 戒指长按时替你按下语音输入 App 的快捷键 | 只在用“戒指长按”时 |

都在“系统设置 → 隐私与安全性”里，打开 **Chiplet Ring** 的开关。缺权限时，菜单里会提示，并有按钮直接打开对应的设置页。

### 4. 在别的 App 里选麦克风

在会议软件、语音输入 App、QuickTime 等的麦克风设置里选 **“Chiplet Ring”**。只要它开始录音，戒指就会自动开麦，菜单栏图标变成橙色的收音状态。

## 菜单栏 App 的用法

- **图标**：待机、收音中（橙色）、暂停、没连上、需要处理（缺权限、蓝牙关了等）、低电量（待机且电量 ≤ 20%）。图标源文件在 `design/menubar-icons/`，是本项目自己画的。
- **菜单**：连接状态、信号强度、电量；“自动开麦”“按键说话”“暂停”三个开关；“详情”里有缓冲、丢包、输出设备；“设置”里有快捷键、开机启动、省电断开时间、戒指双击开关、戒指长按。
- **日志**：`tail -f ~/Library/Logs/Chiplet\ Ring/ringmic.log`，每秒一行 `[MON]`，包括连接状态、信号、每秒包数、丢包、缓冲水位、电量。
- **自动开麦**：每 10 ms 检查一次 Chiplet Ring 设备有没有被别的 App 打开（`kAudioDevicePropertyDeviceIsRunningSomewhere`）。打开就立刻开麦；关掉后先留 300 ms 尾巴，再继续推流 4 秒（这期间再打开就不用重新开麦，没有启动延迟），然后关麦。
- **按键说话**（默认关）：按住右 Option 说话。右 Option 配合了别的键（比如打特殊字符）时，当作普通组合键，不算说话。不想开“输入监控”权限的话，可以改用 ⌃⌥空格。
- **省电**：锁屏、睡眠，或连续 30 分钟（可改成 10 / 60 分钟，或只在锁屏和睡眠时）没有 App 用麦克风时断开戒指；解锁、唤醒时提前重连，约 5 秒后可用；断开期间有 App 打开麦克风时立刻连接并开麦，约 3.5–4 秒后有声音。有 App 在用麦克风时绝不断开。
- **戒指双击开关推流**（默认关）：打开后戒指的触摸模式设成“上传实时音频”，双击戒指可以开关推流。默认关，因为戴在手上时容易误触。
- **戒指长按**：见下一节。

## 配合语音输入 App（以 Typeless 为例）

### 选麦克风

Typeless 的“选择麦克风”列表会隐藏名字带 “(Virtual)” 的设备。本项目的驱动把设备类型设成了 PCI，基于 Chromium 的 App 会显示成 “Chiplet Ring (PCI)”，所以能出现在列表里。如果没看到，先退出 Typeless 再打开。

在 Typeless 的菜单栏图标 → “选择麦克风” → 选 “Chiplet Ring”。如果它提示“检测到更好的麦克风”，选“取消”。

### 只用自动开麦

选好麦克风以后，照常按 Typeless 的听写键（默认按住 Fn）就行：Typeless 一打开麦克风，戒指就自动开麦。

### 用戒指长按代替按键

这个功能默认关闭，需要时在“设置 → 戒指长按”里打开，可以把长按戒指变成一个快捷键：

- **点按式**（默认）：每次长按 = 按一下快捷键。适合“按一下开始、再按一下结束”。
- **按住式**：第一次长按 = 按下快捷键不放，第二次长按 = 松开。适合“按住说话”。
- **按键**：⌃⌥R（默认）、⌃⌥空格、Fn、右 Option，或“录制组合键…”。
- **安全**：按住式下，碰了键盘上任何真实的键、按住超过 60 秒（可选 30 / 60 / 120 秒）、或者戒指断开时，都会自动松开。只认长按，单击、双击、滑动都只记日志。
- **反馈**：屏幕下方弹约 1 秒的小提示；提示音可选，默认关（免得开会时出声，或者被麦克风录进去）。
- 需要“辅助功能”权限。打开功能时会请求；没给权限时菜单栏图标显示“需要处理”，菜单第一项可以直接打开设置页。

配合 Typeless 时：

1. 打开 Typeless 设置 → “快捷键” → **“口述”**这一项（不是“随便问”）。
2. 点 **“再加一个”**，在键盘上按 **⌃⌥R** 保存。这样原来的 Fn 照样能用，戒指长按走 ⌃⌥R。
3. 在 Chiplet Ring 里打开“戒指长按”，确认是“点按式”和“⌃⌥R”。

注意：

- **为什么默认不用 ⌃⌥空格**：macOS 常把 ⌃⌥空格 设成“选择输入法菜单中的下一个输入法”，开着的话按它会切换输入法，很多 App 也不允许录制系统占用的快捷键。
- **为什么默认不用 Fn**：有的 App（包括 Typeless）只认键盘硬件发出的 Fn，程序模拟出来的 Fn 它们可能认不出来。

## 命令行工具 `ringmic`

App 和命令行是同一个程序。`swift build -c release` 以后：

```sh
.build/release/ringmic scan              # 扫描戒指广播
.build/release/ringmic info              # 固件、硬件、电量、触摸模式
.build/release/ringmic stream            # 指令推流，写进 Chiplet Ring（找不到驱动时退回 BlackHole 2ch）
.build/release/ringmic ptt               # 命令行版按键说话
.build/release/ringmic latency --chirps 20 --out ChipletRing_2_UID   # 放扫频，测端到端延迟（会从扬声器出声）
.build/release/ringmic selftest --rate 8171                           # 离线测试重采样
.build/release/ringmic help              # 全部命令和参数
```

注意：App 和命令行不能同时连戒指，用命令行前先在菜单里退出 App。抓包和测试录音默认存在当前目录的 `captures/` 下（已在 `.gitignore` 里），里面可能有你说话的声音，不要提交到公开仓库。

开发调试时可以加 `--debug-control`：程序会建一个只有你自己能访问的目录 `~/Library/Application Support/Chiplet Ring/debug/`（权限 0700），读取里面 `ctl` 文件的测试指令。不加这个参数时不读任何控制文件。

## 卸载

```sh
osascript -e 'quit app "Chiplet Ring"'
rm -rf "/Applications/Chiplet Ring.app"
sudo ./driver/scripts/uninstall.sh       # 删除驱动，会重启 coreaudiod
rm -rf ~/Library/Logs/Chiplet\ Ring ~/Library/Application\ Support/Chiplet\ Ring
```

如果打开过“开机启动”，先在菜单里关掉再删 App。

## 目录结构

```
Sources/RingCore/      协议解析、IMA-ADPCM 解码、WAV、统计、扫频检测（不依赖系统框架）
Sources/ringmic/       CoreBluetooth 连接、播放和重采样、菜单栏 App、按键、测量工具
Tests/RingCoreTests/   单元测试（数据全部是程序合成的）
app/                   App 的 Info.plist 和菜单栏图标（PDF）
design/menubar-icons/  菜单栏图标源文件（SVG）
design/driver-icon/    驱动图标源文件（SVG，用 tools/make-driver-icon.swift 生成 driver/ChipletRing.icns）
driver/                虚拟麦克风驱动（基于 BlackHole，GPL-3.0）
scripts/build-app.sh   编译、签名、安装 App
tools/                 辅助脚本（见各文件开头的说明）
docs/                  协议、架构、延迟、排错
```

## 文档

- [docs/protocol.md](docs/protocol.md)：戒指的蓝牙协议（互通观察）
- [docs/architecture.md](docs/architecture.md)：程序结构和数据流
- [docs/latency.md](docs/latency.md)：延迟构成和测量方法
- [docs/troubleshooting.md](docs/troubleshooting.md)：常见问题

## 许可证

- `driver/` 目录：GPL-3.0（它是 BlackHole 的修改版，见 [driver/LICENSE](driver/LICENSE) 和 [driver/README.md](driver/README.md)）。
- 其余代码和文档：见 [LICENSE](LICENSE)。
