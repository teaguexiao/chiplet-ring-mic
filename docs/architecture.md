# 程序结构

```
戒指 ──BLE──▶ RingLink ──▶ AudioSession ──▶ JitterBuffer ──▶ RingPlayer ──▶ Chiplet Ring Feed ═╗
  (IMA-ADPCM 通知)   (CoreBluetooth)   (序号检查、解码)   (缓冲 + 自适应重采样)   (AVAudioEngine)    (隐藏的输出设备)  ║ 驱动里共用一块环形缓冲区
                                                                                                   ╚▶ Chiplet Ring（输入设备）──▶ 别的 App
```

## 组成

| 部分 | 位置 | 作用 |
|---|---|---|
| RingCore | `Sources/RingCore/` | 帧解析、IMA-ADPCM 解码、WAV 读写、统计、扫频和匹配滤波。不依赖 CoreBluetooth / CoreAudio，方便以后复用 |
| ringmic | `Sources/ringmic/` | 命令行工具和菜单栏 App（同一个程序：在 `.app` 包里运行，或者用 `ringmic app` 启动时进入菜单栏模式） |
| 驱动 | `driver/` | 基于 BlackHole 的 HAL 插件，提供 “Chiplet Ring” 输入设备和隐藏的 “Chiplet Ring Feed” 输出设备 |

## 连接（`BLE.swift`、`main.swift` 里的 `StreamRig`）

- 每个控制周期（约 10 ms）检查一次连接；断了就挂起一个 30 s 的连接请求，戒指一出现广播就马上连上。连续失败越多，重试间隔越长（0.3 s → 5 s → 15 s），日志只在第一次失败和之后每 10 分钟写一次。
- 每次连上以后：读回触摸模式，不对就改；如果当时有 App 在用麦克风，马上补发开麦，否则补发一次关麦（戒指重连后会自己恢复断开前的推流状态，要明确告诉它）。
- 指令回复按帧号匹配；危险指令在发送前直接拒绝。

## 解码（`Session.swift`）

- 按 `seq` 检查丢包、重复、乱序。丢包用静音补齐，从上一个样本淡出到 0，再从 0 继续解码。
- 每次开始推流（序号回到 0/1、或者主动重新开麦）就算一个新的“段”，播放缓冲从头开始攒。
- 常驻运行的 App 不建抓包目录、不写抓包文件，也不在内存里保留历史；命令行测试时会把原始通知、ADPCM 负载、解码后的 WAV、每包到达时间都存到 `captures/`。

## 播放和重采样（`Audio.swift`）

- 戒指的采样率在 8134–8180 Hz 之间漂移，而且一批一批地到。`JitterBuffer` 用线性插值按“速率比”读取输入，用一个 PI 环调节速率比，让缓冲 1 秒内的最低水位保持在一个小余量附近（默认 30 ms）：
  - 积分项只在误差小于 60 ms 时才更新，并限制在 0–3.5%，避免开播时的大误差把它推到饱和（曾经出过这个问题：速率比一路涨到上限，每隔几秒就欠载）。
  - 欠载时余量 +10 ms；连续 5 s 没欠载，余量 -10 ms；每段新的说话开始时，余量减半向下限靠拢。
  - 余量的下限跟着信号强度变：≥ -72 dBm 30 ms，-73 ~ -78 70 ms，< -78 110 ms。
- 开播门槛是一整批（250 ms）再加 40 ms。门槛设得比一批还高的话，就要多等一整批，延迟会多约 245 ms。
- 每段开头淡入 10 ms，欠载或结束时淡出，不会有咔哒声。
- `RingPlayer` 用 AVAudioEngine 输出到隐藏的 Feed 设备，IO 缓冲 128 帧（2.7 ms）。音频设备配置一变（换默认设备、coreaudiod 重启……），AVAudioEngine 会自己停下：程序会收到通知并重启引擎、按 UID 重新找设备；另外还有看门狗，输出端超过 1.5 s 没来取数据也会重启。

## 自动开麦（`AutoMic.swift`）

- 每 10 ms 读一次 Chiplet Ring 输入设备的 `kAudioDevicePropertyDeviceIsRunningSomewhere`（每秒按 UID 重新查一次设备 ID，因为 coreaudiod 重启后 ID 会变）。往 Feed 写数据不会让 Chiplet Ring 显示成“在用”。
- 和按键说话合在一起（`TriggerMixer`）：任何一方要收音就开麦。
- 关麦的节奏（`PTTController`）：停止使用后留 300 ms 尾巴（还能听到），然后静音，再推流 4 s 待命，最后才发 `71 01 00`。待命期间再有人用，直接放开声音，没有启动延迟。这样做是因为戒指在关麦后约 1.1 s 内收到的开麦指令，会被拖到关麦后约 1.05 s 才生效。

## 省电（`App.swift`）

- 监听锁屏、解锁（`com.apple.screenIsLocked` / `screenIsUnlocked`）和睡眠、唤醒（`NSWorkspace`），启动时也读一次当前是否锁屏。
- 锁屏、睡眠，或者连续 N 分钟没人用麦克风时断开；解锁、唤醒时提前重连；断开期间有 App 打开麦克风就立刻重连并开麦。

## 按键（`PTT.swift`、`HotkeyRelay.swift`）

- 按键说话：右 Option 用只监听的 CGEventTap（需要“输入监控”）；备选的 ⌃⌥空格 用 Carbon `RegisterEventHotKey`（不需要权限）。
- 戒指长按：收到 `61 00 00` 后，用 CGEventPost 替你按下设置好的快捷键（需要“辅助功能”）。程序发出的事件都带一个来源标记，“真实按键”监听会忽略它们，这样按住期间才能可靠地判断你有没有碰键盘。

## 菜单栏图标（`App.swift` 里的 `MenubarIcon`）

按状态从 App 包里按名字加载 PDF 模板图（`app/menubar-icons/`）。除了“收音中”是橙色，其他都是模板图，会自动适配深色和浅色菜单栏。
