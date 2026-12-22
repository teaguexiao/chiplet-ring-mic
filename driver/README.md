# Chiplet Ring 虚拟麦克风驱动

基于 [BlackHole](https://github.com/ExistentialAudio/BlackHole)（© Existential Audio Inc.，GPL-3.0）修改的 macOS 音频驱动（HAL 插件）。本目录不包含 BlackHole 源码，`build.sh` 编译时会从 GitHub 拉取**固定版本**：tag `v0.7.3`，commit `fd80bb03a7e64de91f95698acff67168d28ab195`，并核对 commit 是否一致。

本目录（`ChipletRingConfig.h`、`build.sh`、`scripts/`、`test/`）和编译出来的驱动都按 **GPL-3.0** 发布，许可证全文见 [LICENSE](LICENSE)。

## 提供的设备

驱动 `ChipletRing.driver` 里有两个设备，共用同一块环形缓冲区：

| 设备 | UID | 方向 | 可见 | 谁用 |
|---|---|---|---|---|
| **Chiplet Ring** | `ChipletRing_UID` | 只有输入 | 可见 | 各 App 选它当麦克风 |
| **Chiplet Ring Feed** | `ChipletRing_2_UID` | 只有输出 | 隐藏 | ringmic 往这里写 |

写进 Feed 的声音，就是从 Chiplet Ring 读到的声音。读回测试：一个样本都不差；驱动本身不加延迟，只多 1–2 个 IO 缓冲周期（128 帧时约 5.6 ms，512 帧时约 20 ms）。

## 对 BlackHole 做了哪些改动

全部通过编译参数和构建脚本完成，仓库里不放修改过的 BlackHole 源文件：

1. 用 BlackHole 自带的定制宏（`ChipletRingConfig.h`，编译时用 `-include` 插到 `BlackHole.c` 最前面）改了：驱动名和 UID 前缀（`ChipletRing`）、bundle ID、厂商名、设备名；主设备只有输入、镜像设备（`kDevice2_*`）只有输出并且隐藏；1 声道、只提供 48000 Hz。
2. `build.sh` 用 sed 把 `BlackHole.c` 里写死的设备类型 `kAudioDeviceTransportTypeVirtual` 换成宏 `kDevice_TransportType`，默认值是 PCI（`TRANSPORT=pci|usb|bluetooth|virtual` 可改）。原因：基于 Chromium 的 App 会把 Virtual 类型的设备显示成 “… (Virtual)”，有的 App 会在设备列表里隐藏这类设备。
3. `build.sh` 用 PlistBuddy 换了 CFPlugIn factory UUID，避免和已经装好的 BlackHole 冲突；两者可以同时安装。
4. `BlackHole.c` 里写死的 Box 厂商名和 Box 名，`build.sh` 用 sed 换成 `kManufacturer_Name`（`chiplet-ring-mic (unofficial)`）和 “Chiplet Ring Box”。
5. 用户能看到的地方（设备名、厂商名、图标）都不用 BlackHole 的名称和图标；BlackHole 只作为出处在文档里注明。`build.sh` 从驱动包里删掉上游的 `BlackHole.icns`、`README.md`、`CHANGELOG.md`、`VERSION`（只保留上游的 `LICENSE`），换上本项目自己画的 `ChipletRing.icns`（源文件 `design/driver-icon/ChipletRing.svg`，用 `swift tools/make-driver-icon.swift` 生成）。

## 编译、安装、卸载

```sh
./driver/build.sh                     # 产物：driver/build/ChipletRing.driver 和测试工具 driver/build/ringcheck；不需要 sudo
sudo ./driver/scripts/install.sh      # 拷到 /Library/Audio/Plug-Ins/HAL/，重启 coreaudiod（所有声音断一两秒）
sudo ./driver/scripts/uninstall.sh    # 只删 ChipletRing.driver，不碰其他驱动
```

可选环境变量：`CHANNELS=2`、`SAMPLE_RATES=44100,48000`、`FEED_VISIBLE=1`（让 Feed 出现在输出设备列表里）、`TRANSPORT=virtual`、`SIGN_IDENTITY=…`（默认 ad-hoc 签名，本机自己编译安装够用；要发给别人装的话，应该用 Developer ID 签名并公证）。

## 分发编译好的驱动

驱动是 GPL-3.0 的衍生作品。如果把编译好的 `ChipletRing.driver` 发给别人（例如放在 Release 里），必须同时提供对应的完整源码：本目录的文件，加上 BlackHole 在上面那个 commit 的源码（`build.sh` 只是在编译时从 GitHub 拉取它，GitHub 上游不可达时就无法编译，所以分发二进制时最好把那份源码一起打包）。

## 检查

```sh
./driver/build/ringcheck list         # 设备列表（包括隐藏设备）和系统默认输入 / 输出
./driver/build/ringcheck loopback     # 往 Feed 写测试信号，从 Chiplet Ring 读回来逐样本比对并测延迟
system_profiler SPAudioDataType       # 应能看到 Chiplet Ring（Transport: PCI，1 个输入声道）
```

## 已知问题

- 设备带音量控件（BlackHole 默认就有）。系统设置里的输入音量、或会议软件的“自动调节麦克风音量”，会改变戒指声音的大小。
- 只提供 48 kHz。如果某个 App 把设备改成别的采样率会失败，这是故意的：两个设备共用一个采样率，换了会打断 ringmic 的写入。
