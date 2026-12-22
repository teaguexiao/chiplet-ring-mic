import AudioToolbox
import CoreBluetooth
import Foundation
import RingCore

setvbuf(stdout, nil, _IOLBF, 0)

// MARK: args

var args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "help"
if !args.isEmpty { args.removeFirst() }
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func flag(_ name: String) -> Bool { args.contains("--" + name) }
func num(_ name: String, _ d: Double) -> Double { opt(name).flatMap(Double.init) ?? d }

let usage = """
ringmic — 把 Chiplet Ring 戒指当 Mac 麦克风用（命令行工具；不带参数从 Chiplet Ring.app 启动时是菜单栏 App）

  ringmic app                               以菜单栏 App 模式运行（和双击 Chiplet Ring.app 一样）
  ringmic scan [--seconds 10] [--all]       扫描广播（名字、厂商数据、服务）
  ringmic info                              连接并读固件 / 硬件 / 电量 / 触摸模式 / 功能码
  ringmic hid --touch 4 [--gesture N] [--system 1]   设置触摸模式（4 = 双击开始/停止推流，255 = 出厂值）
  ringmic hid --get                         只读当前触摸模式
  ringmic files                             只读：离线录音状态、存储容量、文件目录
  ringmic stream [选项]                      实时收音 + 播放 + 终端监视器
       --ptt              不发开始指令，等戒指自己推流（双击开始、再双击停止；会临时设 touch=4）
       --out NAME|UID     输出设备，默认 Chiplet Ring Feed（找不到时退回 BlackHole 2ch，再退回系统输出）
       --no-play          不播放，只录
       --buffer-ms 250    开播前先攒多少（固定缓冲模式下即目标深度）
       --margin-ms 20     自适应缓冲：1 秒内最低水位保持的余量（欠载会自动 +10ms）
       --fixed-buffer     关掉自适应，用固定深度
       --seconds N        N 秒后自动停止（默认一直跑，Ctrl-C 停）
       --start-hex "710101" --stop-hex "710100"   用自定义指令（cmd sub payload，至少 2 字节）开始/停止推流
  ringmic latency [选项]                     自动测端到端延迟（Mac 自己放扫频，Mac 麦克风做参考；会从扬声器出声）
       --ptt              戒指自己推流的模式（测试前双击戒指开始推流）
       --chirps 15 --interval 1.0 --gain 0.6 --buffer-ms 250 --out NAME --mic NAME（参考麦克风）
  ringmic ptt [选项]                         按住说话：按住右 Option 开麦，松开关麦（需“输入监控”权限）
       --hotkey ctrl+alt+space   改用组合键（Carbon 热键，不需要权限）
       --tail-ms 300             松开后多久关麦
       --out NAME|UID|speakers   默认写 Chiplet Ring Feed（别的 App 选麦克风“Chiplet Ring”）
       --simulate N --hold 3 --gap 2.5 [--no-chirps]   程序模拟按 N 次并出验证结果
  ringmic selftest [--rate 8171] [--seconds 120]      离线测试重采样（不连戒指）
  ringmic audiowatch [--seconds 10]         观察 Chiplet Ring / Feed 是否被 App 打开，以及哪些进程在用麦克风
  ringmic autotest --cycles 12 --hold 3 --gap 7        模拟语音输入 App 开关麦克风，测自动开麦的起声和收尾（会出声）
  ringmic openmic --seconds 3 [--save out.wav]         像 App 一样打开 Chiplet Ring 麦克风，报告声音何时到达
  ringmic reconnecttest --n 20 --discover-delay 0.3 --warmup 0.5   反复断开重连，找最短的可靠等待
  ringmic avcapture --seconds 8 [--save out.m4a] [--device UID]   用 AVCaptureSession 录音（和 QuickTime 一样）
  ringmic devices                           列出音频设备和延迟参数
  ringmic decode <payload.bin> <out.wav> [--stereo]   离线解码（对照样本用）
  ringmic help                              显示这份说明

  通用：--id <CoreBluetooth UUID>  指定戒指；抓包保存在 ./captures/<时间>/（环境变量 RINGMIC_CAPTURES 可改）
       --debug-control           调试用：读取 ~/Library/Application Support/Chiplet Ring/debug/ctl 里的测试指令
"""

// MARK: stop handling

final class StopFlag { private var v = false; private var l = os_unfair_lock()
    var isSet: Bool { os_unfair_lock_lock(&l); defer { os_unfair_lock_unlock(&l) }; return v }
    func set() { os_unfair_lock_lock(&l); v = true; os_unfair_lock_unlock(&l) } }
let stopFlag = StopFlag()
/// Set right before ringmic itself drops the link for power saving (so it is not reported as a failure).
var plannedDisconnect = false
/// Waiting for an absent ring: don't log every attempt.
var quietConnect = false
let exiting = StopFlag()
signal(SIGINT, SIG_IGN)
let sigSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
sigSrc.setEventHandler { if stopFlag.isSet { exit(130) }; stopFlag.set(); log("收到 Ctrl-C，正在停止…（再按一次强制退出）") }
sigSrc.resume()

func newCaptureDir(_ tag: String) -> URL {
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
    return capturesRoot().appendingPathComponent("\(f.string(from: Date()))-\(tag)")
}

// MARK: ring connection helper

func connectRing(_ link: RingLink) throws -> CBPeripheral {
    try link.waitPoweredOn()
    let id = opt("id").flatMap(UUID.init(uuidString:)) ?? savedRingID()
    if !quietConnect { log("寻找戒指…") }
    guard let found = link.findRing(id: id) ?? (id != nil ? link.findRing(id: nil) : nil) else {
        throw CLIError("没找到戒指：确认戒指有电、离 Mac 近，并且没有被手机上的戒指 App 连着")
    }
    if !quietConnect { log("找到 \(found.name) mac=\(found.mac.isEmpty ? "?" : found.mac) rssi=\(found.rssi) id=\(found.peripheral.identifier)") }
    try link.connect(found.peripheral)
    saveRingID(found.peripheral.identifier)
    return found.peripheral
}

func savedRingID() -> UUID? {
    (try? String(contentsOf: capturesRoot().appendingPathComponent("ring-id.txt"))).flatMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}
func saveRingID(_ id: UUID) { try? id.uuidString.write(to: capturesRoot().appendingPathComponent("ring-id.txt"), atomically: true, encoding: .utf8) }

func readHIDMode(_ link: RingLink) -> HIDMode? { link.command(RingCmd.hid, 2).flatMap(HIDMode.init) }

// MARK: commands

func cmdScan() throws {
    let link = RingLink()
    try link.waitPoweredOn()
    let secs = num("seconds", 10)
    var seen: [UUID: ScanResult] = [:]
    log("扫描 \(Int(secs)) 秒…")
    link.scan(seconds: secs) { r in
        if seen[r.peripheral.identifier] == nil && (r.isRing || flag("all")) {
            let mfg = r.manufacturer.map { $0.map { String(format: "%02x", $0) }.joined() } ?? "-"
            print("\(r.isRing ? "★ 戒指" : "  其它") name=\(r.name.isEmpty ? "-" : r.name) rssi=\(r.rssi) mac=\(r.mac.isEmpty ? "-" : r.mac) mfg=\(mfg) services=\(r.services.joined(separator: ",")) id=\(r.peripheral.identifier)")
        }
        seen[r.peripheral.identifier] = r
    }
    let rings = seen.values.filter(\.isRing)
    print("共看到 \(seen.count) 个 BLE 设备，其中戒指 \(rings.count) 个")
    let connected = link.central.retrieveConnectedPeripherals(withServices: [CBUUID(string: RingGATT.service), CBUUID(string: "1812")])
    for p in connected { print("系统已连接（HID/戒指服务）: \(p.name ?? "?") \(p.identifier)") }
}

func cmdInfo() throws {
    let link = RingLink()
    _ = try connectRing(link)
    var info: [String: Any] = link.deviceInfo
    if let f = link.command(RingCmd.version, 0) { info["firmware"] = f.text(4) ?? f.hex }
    if let f = link.command(RingCmd.version, 1) { info["hardware"] = f.text(4) ?? f.hex }
    if let f = link.command(RingCmd.battery, 0) { info["battery"] = f.bytes.count > 4 ? RingBattery.describe(Int(f.bytes[4])) : "?" }
    if let m = readHIDMode(link) { info["hidMode"] = m.description }
    for sys in [0, 1, 2] {
        if let f = link.command(RingCmd.hid, 3, [UInt8(sys)]), let c = HIDCode(f) {
            info["hidCode.system\(sys)"] = c.description   // Z62: the audio bit reads 0, yet double-tap streaming works
        }
    }
    if let f = link.command(RingCmd.audio, AudioSub.getControl) { info["audioControlState"] = f.hex }
    for (k, v) in info.sorted(by: { $0.key < $1.key }) { print("\(k): \(v)") }
    let u = capturesRoot().appendingPathComponent("device-info.json")
    try? JSONSerialization.data(withJSONObject: info.mapValues { "\($0)" }, options: [.prettyPrinted, .sortedKeys]).write(to: u)
    print("已保存 \(u.path)")
    link.disconnect(); Thread.sleep(forTimeInterval: 0.5)
}

/// Read-only: offline recording status, storage capacity and file directory. Never deletes or binds.
func cmdFiles() throws {
    let link = RingLink()
    _ = try connectRing(link)
    var extra: [RingFrame] = []
    let lock = NSLock()
    link.onFrame = { f, _ in lock.lock(); extra.append(f); lock.unlock() }
    if let f = link.command(RingCmd.audio, 0x0C) { print("离线录音状态(71 0c): \(f.hex) → \(f.bytes.count > 4 ? Int(f.bytes[4]) : -1)") }
    if let f = link.command(0x10, 0x01), f.bytes.count >= 13, let ms = f.u(4, 8) {
        let tz = Int(Int8(bitPattern: f.bytes[12]))
        print("戒指时钟(10 01): \(f.hex) → UTC \(Date(timeIntervalSince1970: Double(ms) / 1000)) 时区 \(tz)h；Mac 现在 \(Date())")
    } else { print("戒指时钟(10 01): 无有效回复") }
    if let f = link.command(0x36, 0x14) {
        print("存储(36 14): \(f.hex) total=\(f.u(4, 4) ?? -1) used=\(f.u(8, 4) ?? -1) free=\(f.u(12, 4) ?? -1)")
    }
    if let f = link.command(0x36, 0x10, timeout: 5) {
        lock.lock(); extra.insert(f, at: 0); lock.unlock()
        Thread.sleep(forTimeInterval: 4)   // the directory arrives as one notification per file
    }
    lock.lock(); let frames = extra; lock.unlock()
    let dir = frames.filter { $0.cmd == 0x36 && $0.sub == 0x10 }
    print("文件目录(36 10)：\(dir.count) 条通知")
    for f in dir {
        let count = f.u(4, 4) ?? 0
        if f.bytes.count <= 8 { print("  空目录 \(f.hex)"); continue }
        print("  共 \(count) 个 #\(f.u(8, 4) ?? -1) 大小 \(f.u(12, 4) ?? -1)B 名称 \(f.text(16) ?? "?")")
    }
    for f in frames where !(f.cmd == 0x36 && f.sub == 0x10) { print("其它通知: \(f.hex)") }
    link.disconnect(); Thread.sleep(forTimeInterval: 0.5)
}

func cmdHID() throws {
    let link = RingLink()
    _ = try connectRing(link)
    guard let before = readHIDMode(link) else { throw CLIError("读取触摸模式无回复") }
    print("当前 HID：\(before)")
    if !flag("get") {
        let touch = Int(num("touch", 4)), gesture = Int(num("gesture", Double(before.gesture))), system = Int(num("system", 0))
        let r = link.command(RingCmd.hid, 1, RingCommands.setHID(touch: touch, gesture: gesture, system: system))
        print("设置触摸模式 touch=\(touch) gesture=\(gesture) system=\(system) → \(r.map { $0.bytes.count > 4 && $0.bytes[4] == 1 ? "成功" : "失败 \($0.hex)" } ?? "无回复")")
        if let after = readHIDMode(link) { print("现在 HID：\(after)") }
        print("还原命令：ringmic hid --touch \(before.touch) --gesture \(before.gesture) --system \(before.system)")
    }
    link.disconnect(); Thread.sleep(forTimeInterval: 0.5)
}

final class StreamRig {
    let link: RingLink
    let session: AudioSession
    let jitter: JitterBuffer
    let player: RingPlayer?
    let dir: URL
    let peripheral: CBPeripheral
    /// Re-applied after every reconnect.
    var hidWanted = false
    var streamOn = false
    /// Power saving: when false the link is dropped (if nothing is streaming) and not re-established.
    var connectWanted = true
    /// Warm-up used when reconnecting because an app is waiting for audio (the App sets 0.5 s).
    var urgentWarmup = 3.0
    /// Warm-up / discovery delay for automatic reconnects (measured reliable: 0.3 s + 0.5 s; was 1 s + 3 s).
    var reconnectWarmup = 0.5
    var reconnectDiscoverDelay = 0.3
    /// Called after every successful (re)connect, on the control thread (e.g. restore HID).
    var afterConnect: (() -> Void)?
    var hidChanged = false
    var reconnects = 0
    private(set) var failures = 0
    private var firstFailure: UInt64 = 0
    private var lastWaitLog: UInt64 = 0
    private var nextAttempt: UInt64 = 0
    init(link: RingLink, session: AudioSession, jitter: JitterBuffer, player: RingPlayer?, dir: URL, peripheral: CBPeripheral) {
        self.link = link; self.session = session; self.jitter = jitter; self.player = player; self.dir = dir; self.peripheral = peripheral
    }

    /// Auto-reconnect (call from the control loop). Restores HID=4 and a command stream if they were active.
    func maintain() {
        player?.checkHealth()
        if !connectWanted {
            if link.connected && !streamOn { plannedDisconnect = true; link.disconnect() }
            return
        }
        guard !link.connected, !stopFlag.isSet, !flag("no-reconnect"), MachClock.now() >= nextAttempt else { return }
        reconnects += 1
        link.quiet = failures >= 1
        if failures == 0 { log("↻ 自动重连（第 \(reconnects) 次）…") }
        do {
            let t0 = MachClock.now()
            link.warmup = streamOn ? min(urgentWarmup, reconnectWarmup) : reconnectWarmup
            link.discoverDelay = reconnectDiscoverDelay
            // Keep the connection request pending: CoreBluetooth connects the moment the ring advertises
            // again, instead of cancelling every 10 s and missing it.
            try link.connect(peripheral, timeout: 30)
            log(String(format: "重连完成，用时 %.1f s（预热 %.1f s）%@", MachClock.seconds(MachClock.now() - t0), link.warmup,
                       failures > 0 ? String(format: "，之前等了 %.0f s", MachClock.seconds(MachClock.now() - firstFailure)) : ""))
            failures = 0; link.quiet = false
            if hidWanted { ensureHID(self) }
            afterConnect?()
            // The Z62 resumes a stream that was running when the link dropped, so make the state explicit.
            if streamOn {
                link.command(RingCmd.audio, AudioSub.controlADPCM, [1], expectReply: false)
                log("重连后恢复开麦")
            } else {
                link.command(RingCmd.audio, AudioSub.controlADPCM, [0], expectReply: false)
            }
        } catch {
            failures += 1
            if failures == 1 { firstFailure = MachClock.now(); lastWaitLog = firstFailure
                log("找不到戒指（\(error)）：已挂起连接请求，戒指回来会自动连上") }
            else if MachClock.seconds(MachClock.now() - lastWaitLog) > 600 {
                lastWaitLog = MachClock.now()
                log(String(format: "仍在等待戒指（已等 %.0f 分钟）", MachClock.seconds(MachClock.now() - firstFailure) / 60))
            }
            // Back off a little: each attempt is itself a 30 s pending connect, so this is not a busy loop.
            let wait = failures <= 3 ? 0.3 : (failures < 10 ? 5.0 : 15.0)
            nextAttempt = MachClock.now() + MachClock.ticks(seconds: wait)
        }
    }
}

/// Reads HID back and only writes when it is not touch=4 / system (default 0) — Z62 loses it on reboot.
func ensureHID(_ rig: StreamRig) {
    let sys = Int(num("system", 0))
    guard let m = readHIDMode(rig.link) else { log("读取触摸模式无回复"); return }
    if m.touch == 4 && m.system == sys { log("HID 已是 \(m)"); return }
    let r = rig.link.command(RingCmd.hid, 1, RingCommands.setHID(touch: 4, gesture: m.gesture, system: sys))
    rig.hidChanged = true
    log("HID \(m) → 设成 touch=4 system=\(sys)：\(r?.hex ?? "无回复")；读回 \(readHIDMode(rig.link)?.description ?? "无回复")")
}

func restoreHIDIfNeeded(_ rig: StreamRig) {
    guard rig.hidChanged, !flag("keep-hid"), rig.link.connected else { return }
    let r = rig.link.command(RingCmd.hid, 1, RingCommands.setHID(touch: 255, gesture: 255, system: 0))
    log("退出前恢复 HID 255/255/0 → \(r?.hex ?? "无回复")")
}

/// Connects, wires BLE → session → jitter buffer → player.
/// Output target. Default: the Chiplet Ring virtual mic feed (hidden device, by UID); if the driver is not
/// installed fall back to BlackHole 2ch, then the system output. `--out speakers` = system default output.
func resolveOutput(defaultToMic: Bool) -> String? {
    if let o = opt("out") { return ["speakers", "default", "系统"].contains(o) ? nil : o }
    guard defaultToMic else { return nil }
    if AudioDevice.forUID(AudioDevice.chipletFeedUID) != nil { return AudioDevice.chipletFeedUID }
    if AudioDevice.find("BlackHole 2ch", output: true) != nil {
        log("⚠ 没找到 Chiplet Ring 虚拟麦克风驱动（Chiplet Ring Feed），改写 BlackHole 2ch；其它 App 请选 BlackHole 2ch 当麦克风")
        return "BlackHole 2ch"
    }
    log("⚠ 没找到 Chiplet Ring 驱动，也没有 BlackHole 2ch，只能播到系统扬声器（别的 App 收不到）")
    return nil
}

/// Input device another app would record from for the given output (for loopback verification).
func loopbackInput(for out: String?) -> AudioDevice? {
    guard let o = out else { return nil }
    if o == AudioDevice.chipletFeedUID || o.localizedCaseInsensitiveContains("Chiplet Ring") { return AudioDevice.forUID(AudioDevice.chipletMicUID) }
    return AudioDevice.find(o, output: false)
}

func buildRig(tag: String, play: Bool, muted: Bool, out: String? = nil) throws -> StreamRig {
    for name in ["start-hex", "stop-hex"] {
        if let h = opt(name), try customCommand(h, option: name) == nil { throw CLIError("--\(name) 不能为空") }
    }
    let link = RingLink()
    let peripheral = try connectRing(link)
    let dir = newCaptureDir(tag)
    let session = try AudioSession(dir: dir)
    let jitter = JitterBuffer(rate: 8000, channels: 1, targetMs: num("buffer-ms", 250))
    jitter.adaptive = !flag("fixed-buffer")
    jitter.setMargin(ms: num("margin-ms", 20))
    session.jitter = jitter
    session.onBurstStart = { log("▶ 开始收到音频") }
    session.onBurstEnd = { n in log("■ 一段音频结束（\(n) 包）") }
    link.onFrame = { f, t in session.ingest(f, at: t) }
    link.onDisconnect = { why in
        if exiting.isSet { log("戒指已断开"); return }
        if plannedDisconnect { plannedDisconnect = false; log("🔋 省电：已断开戒指"); return }
        log("⚠ 戒指断开：\(why)\(flag("no-reconnect") ? "" : "（将自动重连）")"); if flag("no-reconnect") { stopFlag.set() }
    }
    var player: RingPlayer?
    if play {
        player = try RingPlayer(buffer: jitter, deviceQuery: out, muted: muted, ioFrames: Int(num("io-frames", 128)))
        try player!.start()
        log("输出：\(player!.outputLatencyDetail)\(muted ? "（静音，仅计时）" : "")")
    }
    if !AudioSession.lightweight { log("抓包目录：\(dir.path)") }
    session.onKey = { k in log("戒指按键：\(RingKey.name(k))") }
    return StreamRig(link: link, session: session, jitter: jitter, player: player, dir: dir, peripheral: peripheral)
}

func startStreaming(_ rig: StreamRig, ptt: Bool) {
    if ptt {
        // Register for ring-initiated push (harmless if already set).
        rig.link.command(RingCmd.audio, AudioSub.pushInfo, [1], timeout: 1)
        if !flag("no-set-hid") { rig.hidWanted = true; ensureHID(rig) }
        log("等待戒指推流（HID touch=4 时：双击开始，再双击停止）…")
    } else if let h = opt("start-hex") {
        let b = hexBytes(h)
        guard b.count >= 2 else { log("自定义开始指令太短"); return }
        let r = rig.link.command(b[0], b[1], Array(b.dropFirst(2)))
        log("自定义开始指令 → \(r?.hex ?? "无回复")")
    } else {
        let r = rig.link.command(RingCmd.audio, AudioSub.controlADPCM, [1])
        rig.streamOn = true
        log("开始推流指令 → \(r?.hex ?? "无回复")")
    }
}

/// Parses a `--start-hex` / `--stop-hex` value: hex digits only, even length, at least cmd + sub (2 bytes).
func customCommand(_ s: String, option: String) throws -> [UInt8]? {
    let c = s.replacingOccurrences(of: " ", with: "")
    if c.isEmpty { return nil }
    guard c.count % 2 == 0, c.allSatisfy(\.isHexDigit), c.count >= 4 else {
        throw CLIError("--\(option) 要写成十六进制、至少 2 字节（cmd sub [payload]），例如 710101")
    }
    return hexBytes(c)
}

func hexBytes(_ s: String) -> [UInt8] {
    let c = Array(s.replacingOccurrences(of: " ", with: ""))
    return stride(from: 0, to: c.count - 1, by: 2).compactMap { UInt8(String(c[$0...$0 + 1]), radix: 16) }
}

func stopStreaming(_ rig: StreamRig, ptt: Bool) {
    if let h = opt("stop-hex"), rig.link.connected, hexBytes(h).count >= 2 {
        let b = hexBytes(h); rig.link.command(b[0], b[1], Array(b.dropFirst(2)), expectReply: false)
    } else if !ptt && rig.link.connected { rig.link.command(RingCmd.audio, AudioSub.controlADPCM, [0], expectReply: false) }
    rig.streamOn = false
    Thread.sleep(forTimeInterval: 0.6)   // drain in-flight packets
    restoreHIDIfNeeded(rig)
}

/// One status line per second.
final class Monitor {
    let rig: StreamRig
    var rssi = 0
    let lastLag = lastMeasuredArrivalLag()
    init(_ rig: StreamRig) { self.rig = rig; rig.link.onRSSI = { [weak self] v in self?.rssi = v } }
    private var tick = 0
    private var active = false
    var stateText: (() -> String)?
    func print1() {
        tick += 1
        if !rig.link.connected && tick % 30 != 0 { return }      // ring away: one line every 30 s, not every second
        if tick % 2 == 0 { rig.link.readRSSI() }
        let s = rig.session
        let w = s.takeWindow()
        let iv = Summary(w.intervals)
        let idle = s.secondsSinceLastPacket
        let state = !rig.link.connected ? "断开" : (stateText?() ?? (idle < 1 ? "收音中" : (idle.isInfinite ? "等待音频" : String(format: "空闲 %.0fs", idle))))
        let buf = rig.player == nil ? 0 : rig.jitter.levelMs
        let out = (rig.player?.outputLatency ?? 0) * 1000 + (rig.player?.device?.latency(input: false).buffer ?? 0) * 1000
        let est: String
        if let l = lastLag { est = String(format: "≈%.0fms", l + buf + out) } else { est = String(format: "BLE段未测+%.0fms", buf + out) }
        let expect = Double(s.rate) / Double(max(1, s.framesPerPacket))
        if active && idle >= 1 {
            log(String(format: "■ 推流停止：最后一包在 %.2f s 前（共 %d 包，按压段 #%d）", idle, s.packets, s.bursts))
        }
        active = idle < 1
        print(String(format: "[MON] %@ RSSI %d | %@ | 包/s %d (应 %.0f) 丢 %d 累计丢 %d 断档 %d 重复 %d 乱序 %d | 间隔 p50 %.1f p95 %.1f max %.1f ms | 缓冲 %.0fms 余量 %.0fms 欠载 %d 速率比 %.4f | 电量 %@ | 端到端估 %@",
                     rig.link.connected ? "连接✓" : "连接✗", rssi, state, w.packets, expect, w.lost, s.lostPackets, s.gapEvents,
                     s.duplicates, s.outOfOrder, iv.p50, iv.p95, iv.max, buf, rig.jitter.marginMs, rig.jitter.underruns, rig.jitter.ratioNow,
                     s.battery.map(RingBattery.describe) ?? "-", est))
    }
}

func finishRig(_ rig: StreamRig) {
    rig.player?.stop()
    rig.session.close()
    if AudioSession.lightweight { exiting.set(); rig.link.disconnect(); Thread.sleep(forTimeInterval: 0.5); return }
    let tl = rig.session.timeline()
    let ble = BLEStats(arrivals: tl.arrivals, seqs: tl.seqs, sizes: tl.sizes, bursts: tl.bursts, fpp: tl.fpp, rate: tl.rate,
                       lost: rig.session.lostPackets, dup: rig.session.duplicates, ooo: rig.session.outOfOrder)
    print(ble.text)
    if let r = ble.fittedRate { patchWavRate(rig.dir.appendingPathComponent("ring.wav"), rate: r) }
    try? JSONSerialization.data(withJSONObject: ble.json, options: [.prettyPrinted, .sortedKeys]).write(to: rig.dir.appendingPathComponent("ble-stats.json"))
    print("抓包：\(rig.dir.path)  (ring.wav / payload.bin / raw-notifications.bin / packets.csv)")
    exiting.set(); rig.link.disconnect(); Thread.sleep(forTimeInterval: 0.5)
}

/// ring.wav is written with a nominal 8000 Hz header; rewrite it with the ring's measured
/// clock so playback speed and pitch are right (no samples are dropped or added).
func patchWavRate(_ url: URL, rate: Double) {
    guard let h = try? FileHandle(forUpdating: url) else { return }
    defer { try? h.close() }
    var r = UInt32(rate.rounded()).littleEndian, br = UInt32((rate * 2).rounded()).littleEndian
    try? h.seek(toOffset: 24); h.write(Data(bytes: &r, count: 4)); h.write(Data(bytes: &br, count: 4))
    log(String(format: "ring.wav 采样率按实测改为 %.0f Hz", rate))
}

func cmdStream() throws {
    let ptt = flag("ptt")
    let rig = try buildRig(tag: ptt ? "ptt" : "stream", play: !flag("no-play"), muted: false, out: resolveOutput(defaultToMic: true))
    startStreaming(rig, ptt: ptt)
    let mon = Monitor(rig)
    let limit = opt("seconds").flatMap(Double.init)
    let t0 = MachClock.now()
    var rtts: [Double] = [], acks: [Double] = []
    while !stopFlag.isSet {
        if flag("probe-rtt") {
            // Round-trip of a tiny command while audio flows: tells link-level vs firmware batching apart.
            let t = MachClock.now()
            rig.link.traceCommands = false
            if rig.link.command(RingCmd.battery, 0, timeout: 2) != nil {
                let ms = MachClock.seconds(MachClock.now() - t) * 1000; rtts.append(ms); acks.append(rig.link.lastWriteAckMs)
                log(String(format: "RTT 查电量 %.1f ms（其中 ATT 写确认 %.1f ms）", ms, rig.link.lastWriteAckMs))
            }
            Thread.sleep(forTimeInterval: 0.6)
        } else { Thread.sleep(forTimeInterval: 1) }
        rig.maintain()
        pollControlFile(rig.link)
        mon.print1()
        if let l = limit, MachClock.seconds(MachClock.now() - t0) >= l { break }
    }
    if !rtts.isEmpty { print("指令往返(ms) \(Summary(rtts))\nATT 写确认(ms) \(Summary(acks))") }
    stopStreaming(rig, ptt: ptt)
    finishRig(rig)
}

func cmdLatency() throws {
    let ptt = flag("ptt")
    var cfg = ChirpConfig()
    cfg.count = Int(num("chirps", 15)); cfg.interval = num("interval", 1.2); cfg.gain = Float(num("gain", 0.6))
    let mic = MacReference()
    try mic.start(micQuery: opt("mic"))
    log("参考麦克风：\(mic.inputDevice?.name ?? "?") @\(Int(mic.rate))Hz；扫频输出：\(mic.outputDevice?.name ?? "?")")
    // With --out BlackHole, also capture BlackHole's input like another app would.
    var loop: MacReference?
    let out = resolveOutput(defaultToMic: false)
    if let d = loopbackInput(for: out) {
        loop = MacReference(); try loop!.start(micQuery: d.uid, playChirps: false)
        log("回采：\(d.name) 输入（模拟其它 App 把它当麦克风）")
    }
    // Ring playout runs muted on the chosen device so the measured path includes real output buffering.
    let rig = try buildRig(tag: ptt ? "latency-ptt" : "latency", play: true, muted: out == nil, out: out)
    startStreaming(rig, ptt: ptt)
    let mon = Monitor(rig)
    // Wait for audio to flow.
    var waited = 0.0
    while !ptt && rig.session.packets < 20 && !stopFlag.isSet {
        Thread.sleep(forTimeInterval: 0.5); waited += 0.5
        if Int(waited * 2) % 2 == 0 { mon.print1() }
        if waited > (ptt ? 60 : 8) { throw CLIError("没有收到戒指音频") }
    }
    Thread.sleep(forTimeInterval: 1.0)
    let tpl = Chirp.make(rate: 48000, f0: ChirpConfig.f0, f1: ChirpConfig.f1, duration: ChirpConfig.duration)
    let at = MachClock.now() + MachClock.ticks(seconds: 0.5)
    let times = mic.scheduleChirps(count: cfg.count, interval: cfg.interval, at: at, template: tpl, gain: cfg.gain)
    log("播放 \(cfg.count) 个扫频（\(ChirpConfig.f0)-\(ChirpConfig.f1)Hz，\(Int(ChirpConfig.duration * 1000))ms）…")
    let chirpSpan = (MacReference.chirpOffsets(count: cfg.count, interval: cfg.interval).last ?? 0) + 2.0
    let end = at + MachClock.ticks(seconds: max(chirpSpan, num("seconds", 0)))
    while MachClock.now() < end && !stopFlag.isSet {
        Thread.sleep(forTimeInterval: 0.25)
        rig.maintain()
        pollControlFile(rig.link)
        if Int(MachClock.seconds(MachClock.now()) * 4) % 4 == 0 { mon.print1() }
    }
    stopStreaming(rig, ptt: ptt)
    mic.stop(); loop?.stop()
    let snap = mic.snapshot()
    if let w = try? WavWriter(url: rig.dir.appendingPathComponent("mac-mic.wav"), rate: Int(mic.rate), channels: 1) {
        w.write(float: snap.samples); w.close()
    }
    _ = analyzeLatency(session: rig.session, mic: mic, chirpTimes: times, consumes: rig.jitter.consumes(), player: rig.player!, dir: rig.dir, loopback: loop)
    if let lb = loop, let w = try? WavWriter(url: rig.dir.appendingPathComponent("blackhole-in.wav"), rate: Int(lb.rate), channels: 1) {
        w.write(float: lb.snapshot().samples); w.close()
    }
    finishRig(rig)
}

/// Debug control file. Off unless the process was started with `--debug-control`.
/// Lives in a private per-user directory (0700, owned by us), never in a shared location like /tmp:
/// the menu-bar app can hold Accessibility permission, so a world-writable control file would let any
/// local process make it type keys. Each line is a test hook or a hex command (cmd sub payload) sent once.
let debugControlEnabled = CommandLine.arguments.contains("--debug-control")
var controlDir: URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Chiplet Ring/debug", isDirectory: true)
}
var controlFilePath: String { controlDir.appendingPathComponent("ctl").path }

/// Create the private control directory (0700) on first use, only in debug mode.
var debugControlReady = false
func setupDebugControl() {
    guard debugControlEnabled, !debugControlReady else { return }
    debugControlReady = true
    let dir = controlDir.path
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    chmod(dir, 0o700)
    log("🧪 调试控制已开启：\(controlFilePath)")
}

/// Read and delete the control file. Returns nil unless debug mode is on and both the directory and
/// the file are owned by the current user, not symlinks, and not accessible to group or others.
func takeControlFile() -> String? {
    guard debugControlEnabled else { return nil }
    setupDebugControl()
    var st = stat()
    let dir = controlDir.path, path = controlFilePath
    guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(), (st.st_mode & 0o077) == 0 else { return nil }
    guard lstat(path, &st) == 0 else { return nil }
    guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), st.st_size < 65536 else {
        unlink(path); return nil
    }
    let text = try? String(contentsOfFile: path, encoding: .utf8)
    unlink(path)
    guard let text, !text.isEmpty else { return nil }
    return text
}

/// Optional extra handler for control-file lines (the menu-bar app uses it); return true if handled.
var controlHook: ((String) -> Bool)?
var controlHookPower: ((String) -> Bool)?

func pollControlFile(_ link: RingLink, player: RingPlayer? = nil) {
    guard let text = takeControlFile() else { return }
    for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
        if let hook = controlHook, hook(line.trimmingCharacters(in: .whitespaces)) { continue }
        if line.trimmingCharacters(in: .whitespaces) == "stopengine" {      // test hook: simulate a stalled output
            log("🧪 测试：停掉播放引擎"); player?.engine.stop(); continue
        }
        let b = hexBytes(String(line))
        guard b.count >= 2 else { continue }
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        log("控制指令 @\(f.string(from: Date())) → \(b.map { String(format: "%02x", $0) }.joined())")
        link.command(b[0], b[1], Array(b.dropFirst(2)), expectReply: false)
    }
}

/// Offline check of the playout resampler: ring clock `--rate` (default 8171 Hz), 10-packet bursts,
/// consumer pulling at 8000 Hz nominal in 85-frame chunks. Reports ratio, level, underruns and drops.
func cmdSelftest() {
    let ringRate = num("rate", 8171), seconds = num("seconds", 120)
    let jb = JitterBuffer(rate: 8000, channels: 1, targetMs: num("buffer-ms", 250))
    jb.setMargin(ms: num("margin-ms", 20))
    jb.startHold = 0   // startHold is wall-clock based; this offline loop runs much faster than real time
    let chunk = 85, batch = 2000
    let out = UnsafeMutablePointer<Float>.allocate(capacity: chunk)
    var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(chunk * 4), mData: UnsafeMutableRawPointer(out)))
    var tIn = 0.0, tOut = 0.0, phase = 0.0, written = 0
    var lastReport = 0.0
    while tOut < seconds {
        while tIn <= tOut {   // a batch arrives when its last sample is captured
            var x = [Float](repeating: 0, count: batch)
            for i in 0..<batch { x[i] = Float(sin(phase)); phase += 2 * .pi * 440 / ringRate }
            jb.write(x); written += batch
            tIn += Double(batch) / ringRate
        }
        jb.read(frames: chunk, abl: UnsafeMutableAudioBufferListPointer(&abl), hostTime: 0)
        tOut += Double(chunk) / 8000
        if tOut - lastReport >= 10 {
            lastReport = tOut
            print(String(format: "t=%5.0fs ratio=%.4f level=%.0fms margin=%.0fms underruns=%d dropped=%d",
                         tOut, jb.ratioNow, jb.levelMs, jb.marginMs, jb.underruns, jb.dropped))
        }
    }
    print(String(format: "期望速率比 %.4f；写入 %d 样本，丢弃 %d，欠载 %d", ringRate / 8000, written, jb.dropped, jb.underruns))
}

func cmdDevices() {
    for d in AudioDevice.all() {
        let o = d.latency(input: false), i = d.latency(input: true)
        print(String(format: "%@  in=%d out=%d  %.0fHz  out[lat %.1f safety %.1f buf %.1f ms] in[lat %.1f safety %.1f buf %.1f ms]  uid=%@",
                     d.name, d.inputChannels, d.outputChannels, d.sampleRate, o.device * 1000, o.safety * 1000, o.buffer * 1000,
                     i.device * 1000, i.safety * 1000, i.buffer * 1000, d.uid))
    }
    print("默认输入：\(AudioDevice.defaultDevice(input: true)?.name ?? "-")  默认输出：\(AudioDevice.defaultDevice(input: false)?.name ?? "-")")
}

func cmdDecode() throws {
    guard args.count >= 2 else { throw CLIError("用法：ringmic decode <payload.bin> <out.wav> [--stereo]") }
    let input = try Data(contentsOf: URL(fileURLWithPath: args[0]))
    var dec = RingDecoder(codec: flag("stereo") ? .imaStereo : .imaMono)
    let pcm = dec.decode([UInt8](input))
    let w = try WavWriter(url: URL(fileURLWithPath: args[1]), rate: flag("stereo") ? 16000 : 8000, channels: flag("stereo") ? 2 : 1)
    w.write(pcm); w.close()
    print("解码 \(input.count) 字节 → \(pcm.count) 样本")
}

// Launched from "Chiplet Ring.app" (LaunchServices passes no subcommand) or `ringmic app`: menu-bar mode.
if Bundle.main.bundlePath.hasSuffix(".app") || command == "app" { runMenuBarApp() }

do {
    switch command {
    case "scan": try cmdScan()
    case "info": try cmdInfo()
    case "hid": try cmdHID()
    case "files": try cmdFiles()
    case "stream": try cmdStream()
    case "latency": try cmdLatency()
    case "devices": cmdDevices()
    case "decode": try cmdDecode()
    case "selftest": cmdSelftest()
    case "ptt": try cmdPTT()
    case "audiowatch": cmdAudioWatch()
    case "autotest": try cmdAutoTest()
    case "openmic": try cmdOpenMic()
    case "reconnecttest": try cmdReconnectTest()
    case "avcapture": try cmdAVCapture()
    default: print(usage)
    }
} catch {
    FileHandle.standardError.write(Data("错误：\(error)\n".utf8))
    exit(1)
}
exit(0)
