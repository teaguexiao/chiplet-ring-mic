import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import RingCore

// MARK: - Key input

enum PTTEvent: CustomStringConvertible {
    case down, up, cancel
    var description: String { self == .down ? "按下" : self == .up ? "松开" : "组合键取消" }
}

/// Thread-safe event queue filled by the key source, drained by the control loop.
final class PTTEvents {
    private var lock = os_unfair_lock()
    private var items: [(PTTEvent, UInt64)] = []
    func push(_ e: PTTEvent) { os_unfair_lock_lock(&lock); items.append((e, MachClock.now())); os_unfair_lock_unlock(&lock) }
    func drain() -> [(PTTEvent, UInt64)] { os_unfair_lock_lock(&lock); defer { items = []; os_unfair_lock_unlock(&lock) }; return items }
}

/// Right Option alone = push-to-talk (listen-only CGEventTap, needs "Input Monitoring").
/// Any other key pressed while it is held turns it into a normal Option combo: cancel at once.
final class RightOptionKey {
    static let keycode: Int64 = 61                 // kVK_RightOption
    static let rightAltMask: UInt64 = 0x40         // NX_DEVICERALTKEYMASK
    let events: PTTEvents
    private var held = false
    private var cancelled = false
    fileprivate var tap: CFMachPort?
    private var source: CFRunLoopSource?
    var running: Bool { tap != nil }

    func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil; held = false
    }

    init(events: PTTEvents) { self.events = events }

    static func hasPermission() -> Bool { CGPreflightListenEventAccess() }

    func start() throws {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: CGEventMask(mask), callback: { _, type, event, user in
            let k = Unmanaged<RightOptionKey>.fromOpaque(user!).takeUnretainedValue()
            k.handle(type, event)
            return Unmanaged.passUnretained(event)
        }, userInfo: me) else {
            throw CLIError("无法监听键盘（没有“输入监控”权限）")
        }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        source = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
        case .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let rightDown = event.flags.rawValue & Self.rightAltMask != 0
            if code == Self.keycode {
                if rightDown && !held {
                    held = true; cancelled = false
                    // Other modifiers already down (e.g. Shift+RightOption) = a combo, not push-to-talk.
                    let others: CGEventFlags = [.maskShift, .maskControl, .maskCommand]
                    if !event.flags.intersection(others).isEmpty { cancelled = true } else { events.push(.down) }
                } else if !rightDown && held {
                    held = false
                    if !cancelled { events.push(.up) }
                }
            } else if held && !cancelled {
                // Another modifier joined while holding Right Option.
                cancelled = true; events.push(.cancel)
            }
        case .keyDown:
            if held && !cancelled { cancelled = true; events.push(.cancel) }
        default: break
        }
    }
}

/// Fallback without any permission: Carbon RegisterEventHotKey (combination, e.g. "ctrl+alt+space").
final class CarbonHotKey {
    let events: PTTEvents
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var running: Bool { ref != nil }
    func stop() {
        if let r = ref { UnregisterEventHotKey(r) }
        if let h = handler { RemoveEventHandler(h) }
        ref = nil; handler = nil
    }
    init(events: PTTEvents) { self.events = events }

    static func parse(_ spec: String) throws -> (UInt32, UInt32) {
        var mods: UInt32 = 0, key: UInt32?
        let keys: [String: Int] = ["space": kVK_Space, "return": kVK_Return, "tab": kVK_Tab, "escape": kVK_Escape,
                                   "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
                                   "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
                                   "f13": kVK_F13, "f14": kVK_F14, "f15": kVK_F15,
                                   "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
                                   "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
                                   "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
                                   "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
                                   "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
                                   "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
                                   "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9]
        for part in spec.lowercased().split(separator: "+").map(String.init) {
            switch part {
            case "ctrl", "control", "⌃": mods |= UInt32(controlKey)
            case "alt", "opt", "option", "⌥": mods |= UInt32(optionKey)
            case "cmd", "command", "⌘": mods |= UInt32(cmdKey)
            case "shift", "⇧": mods |= UInt32(shiftKey)
            default:
                guard let k = keys[part] else { throw CLIError("不认识的键：\(part)") }
                key = UInt32(k)
            }
        }
        guard let k = key else { throw CLIError("快捷键里缺少主键：\(spec)") }
        return (k, mods)
    }

    func start(_ spec: String) throws {
        let (key, mods) = try Self.parse(spec)
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            let k = Unmanaged<CarbonHotKey>.fromOpaque(user!).takeUnretainedValue()
            k.events.push(GetEventKind(event) == UInt32(kEventHotKeyPressed) ? .down : .up)
            return noErr
        }, 2, &types, me, &handler)
        let st = RegisterEventHotKey(key, mods, EventHotKeyID(signature: OSType(0x5249_4E47), id: 1), GetApplicationEventTarget(), 0, &ref)
        guard st == noErr else { throw CLIError("注册快捷键 \(spec) 失败（\(st)），可能被别的 App 占用") }
    }
}

// MARK: - Controller

/// Push-to-talk state machine. Runs on the control thread; all ring commands go out one at a time.
///  idle --down--> (start 71 01 01) talking --up--> tail (still audible) --> linger (ring still streaming,
///  output gated off) --timeout--> (stop 71 01 00) idle.  A press during tail/linger just reopens the gate,
///  so quick re-presses never send commands and have no start delay. The Z62 handles commands slowly
///  (~350 ms), so a new start is held back until `rearm` after the last stop.
final class PTTController {
    enum State { case idle, pending, talking, tail(until: UInt64), linger(until: UInt64) }
    let rig: StreamRig
    let tail: Double, linger: Double, rearm: Double
    private(set) var state = State.idle
    struct Segment { var down: UInt64; var startSent: UInt64?; var up: UInt64?; var stopSent: UInt64?; var burst: Int; var cancelled = false; var reused = false }
    private(set) var segments: [Segment] = []
    private var lastBattery: UInt64 = 0
    private var lastStop: UInt64 = 0

    init(rig: StreamRig, tail: Double, linger: Double, rearm: Double) {
        self.rig = rig; self.tail = tail; self.linger = linger; self.rearm = rearm
        rig.jitter.gateOpen = false
    }

    var isIdle: Bool { if case .idle = state { return true }; return false }
    var talking: Bool {
        switch state { case .talking, .tail, .pending: return true; default: return false }
    }

    func handle(_ e: PTTEvent, at t: UInt64) {
        switch (e, state) {
        case (.down, .idle):
            segments.append(Segment(down: t, burst: rig.session.bursts + 1))
            state = .pending
            tick()
        case (.down, .tail), (.down, .linger):
            segments.append(Segment(down: t, startSent: t, burst: rig.session.bursts, reused: true))
            rig.jitter.gateOpen = true
            state = .talking
            log("🎙 继续说话（戒指还在推流，不用重新开麦）")
        case (.up, .talking), (.up, .pending):
            if !segments.isEmpty { segments[segments.count - 1].up = t }
            if case .pending = state { state = .linger(until: t); rig.jitter.gateOpen = false; return }
            state = .tail(until: t + MachClock.ticks(seconds: tail))
        case (.cancel, .talking), (.cancel, .tail), (.cancel, .pending):
            if !segments.isEmpty { segments[segments.count - 1].cancelled = true; segments[segments.count - 1].up = t }
            rig.jitter.gateOpen = false
            state = .linger(until: t + MachClock.ticks(seconds: linger))
            log("✋ 右 Option 配合了别的键：当作普通组合键，这次不算说话")
        default: break
        }
    }

    func tick() {
        let now = MachClock.now()
        switch state {
        case .pending where MachClock.seconds(now - lastStop) >= rearm:
            rig.session.forceNewBurst()
            rig.jitter.resync()
            rig.jitter.gateOpen = true
            rig.streamOn = true
            if rig.link.connected {
                rig.link.command(RingCmd.audio, AudioSub.controlADPCM, [1], expectReply: false)
                log(String(format: "🎙 开麦（按下后 %.0f ms 发出 71 01 01）", MachClock.seconds(MachClock.now() - (segments.last?.down ?? now)) * 1000))
            } else { log("🎙 按下，但戒指没连上；重连后会自动开麦") }
            if !segments.isEmpty { segments[segments.count - 1].startSent = MachClock.now() }
            state = .talking
        case .tail(let until) where now >= until:
            rig.jitter.gateOpen = false
            state = .linger(until: now + MachClock.ticks(seconds: linger))
        case .linger(let until) where now >= until:
            stop()
        default: break
        }
        // Battery every 3 minutes while idle (the ring also pushes changes on its own).
        if case .idle = state, rig.link.connected, MachClock.seconds(now - lastBattery) > 180 {
            lastBattery = now
            if let f = rig.link.command(RingCmd.battery, 0, timeout: 1.5), f.bytes.count >= 5 { rig.session.battery = Int(f.bytes[4]) }
        }
    }

    private func stop() {
        rig.jitter.expectEnd = true
        rig.jitter.gateOpen = false
        if rig.link.connected { rig.link.command(RingCmd.audio, AudioSub.controlADPCM, [0], expectReply: false) }
        rig.streamOn = false
        lastStop = MachClock.now()
        for i in segments.indices where segments[i].stopSent == nil { segments[i].stopSent = lastStop }
        log("🔇 关麦")
        state = .idle
    }

    func shutdown() { if case .idle = state {} else { stop() } }
}

// MARK: - Command

func pttUsageAndPermission(rightOption: Bool) -> Bool {
    guard rightOption else { return true }
    if RightOptionKey.hasPermission() { return true }
    if !flag("no-request") { _ = CGRequestListenEventAccess() }   // adds the app to the list (macOS may show a dialog)
    print("""

    ⚠ 还没有“输入监控”权限，听不到右 Option 键。
      请打开：系统设置 → 隐私与安全性 → 输入监控，
      把运行 ringmic 的 App 的开关打开——macOS 把权限记在“最外层”的 App 上：
        在“终端”里运行 → 打开 “终端”；在 iTerm 里运行 → 打开 “iTerm”；在其他 App 里运行就打开那个 App。
      如果系统提示“退出并重新打开”，可以选“稍后”，不用重启那个 App；然后按 Ctrl-C 退出 ringmic，再重新运行一次。
      不想开权限的话，可以改用组合键：ringmic ptt --hotkey ctrl+alt+space

    """)
    return false
}

func cmdPTT() throws {
    let rightOption = opt("hotkey") == nil
    let sim = opt("simulate").flatMap(Int.init)
    if sim == nil && !pttUsageAndPermission(rightOption: rightOption) { exit(2) }

    let out = resolveOutput(defaultToMic: true)
    var mic: MacReference?, loop: MacReference?
    let chirps = sim != nil && !flag("no-chirps")
    if chirps {
        mic = MacReference()
        try mic!.start(micQuery: opt("mic"))
    }
    if sim != nil, let d = loopbackInput(for: out) { loop = MacReference(); try loop!.start(micQuery: d.uid, playChirps: false) }
    let rig = try buildRig(tag: sim == nil ? "ptt-key" : "ptt-sim", play: true, muted: false, out: out)
    let events = PTTEvents()
    let ctl = PTTController(rig: rig, tail: num("tail-ms", 300) / 1000, linger: num("linger-ms", 4000) / 1000, rearm: num("rearm-ms", 0) / 1000)
    rig.jitter.setMargin(ms: num("margin-ms", 30))
    rig.jitter.startHold = num("start-hold-ms", 40) / 1000
    rig.jitter.targetFrames = Int(8000 * num("buffer-ms", 250) / 1000)

    var keyName = "右 Option"
    let carbon = CarbonHotKey(events: events), right = RightOptionKey(events: events)
    if sim == nil {
        if let spec = opt("hotkey") { try carbon.start(spec); keyName = spec } else { try right.start() }
    }
    let outName = out == AudioDevice.chipletFeedUID ? "Chiplet Ring Feed（其它 App 选麦克风“Chiplet Ring”）" : (out ?? "系统扬声器")
    log("✅ 准备好了：按住【\(keyName)】说话，松开后 \(Int(ctl.tail * 1000)) ms 关麦。输出：\(outName)。Ctrl-C 退出")

    // Simulated presses + chirps for automated verification.
    var plan: [(Double, Double)] = []
    var chirpTimes: [UInt64] = [], chirpRole: [String] = []
    let t0 = MachClock.now() + MachClock.ticks(seconds: 1.5)
    if let n = sim {
        let hold = num("hold", 3.0), gap = num("gap", 2.5)
        var t = 0.0, offs: [Double] = []
        let gaps = opt("gaps").map { $0.split(separator: ",").compactMap { Double($0) } } ?? []
        for k in 0..<n {
            // Slight per-press jitter so presses do not align with the ring's ~245 ms batch phase.
            let j = gaps.isEmpty ? Double((k * 37) % 11) * 0.023 : 0
            plan.append((t + j, hold))
            for (o, role) in [(0.35, "开头"), (1.45, "中间"), (hold - ChirpConfig.duration - 0.01, "结尾（松开前 10ms 结束）")] {
                offs.append(t + j + o); chirpRole.append(role)
            }
            t += hold + (gaps.isEmpty ? gap : gaps[k % gaps.count])
        }
        if let mic = mic {
            let tpl = Chirp.make(rate: 48000, f0: ChirpConfig.f0, f1: ChirpConfig.f1, duration: ChirpConfig.duration)
            chirpTimes = mic.scheduleChirps(offsets: offs, at: t0, template: tpl, gain: Float(num("gain", 0.6)))
        }
        let p = plan
        if let drop = opt("drop-at").flatMap(Double.init) {
            // Reconnect test: drop the BLE link `drop` s into the run (the ring stays in range).
            Thread.detachNewThread {
                let a = t0 + MachClock.ticks(seconds: drop)
                while MachClock.now() < a { usleep(1000) }
                log("🧪 测试：主动断开蓝牙"); rig.link.disconnect()
            }
        }
        Thread.detachNewThread {
            for (start, hold) in p {
                let a = t0 + MachClock.ticks(seconds: start)
                while MachClock.now() < a { usleep(1000) }
                events.push(.down)
                let b = a + MachClock.ticks(seconds: hold)
                while MachClock.now() < b { usleep(1000) }
                events.push(.up)
            }
        }
    }
    let simEnd = plan.last.map { t0 + MachClock.ticks(seconds: $0.0 + $0.1 + 2.0) }

    let mon = Monitor(rig)
    mon.stateText = { ctl.talking ? "说话中" : "待机" }
    Thread.detachNewThread {
        var lastMon = MachClock.now()
        while !stopFlag.isSet {
            for (e, t) in events.drain() { ctl.handle(e, at: t) }
            ctl.tick()
            rig.maintain()
            if MachClock.seconds(MachClock.now() - lastMon) >= 1 { lastMon = MachClock.now(); mon.print1() }
            if let e = simEnd, MachClock.now() > e { break }
            usleep(10_000)
        }
        ctl.shutdown()
        Thread.sleep(forTimeInterval: 0.6)
        loop?.stop()
        if sim != nil && mic == nil {
            if let lb = loop, let w = try? WavWriter(url: rig.dir.appendingPathComponent("chiplet-ring-in.wav"), rate: Int(lb.rate), channels: 1) {
                w.write(float: lb.snapshot().samples); w.close()
            }
            reportPTT(ctl: ctl, rig: rig, result: [:], roles: [], loop: loop)
        }
        if let mic = mic {
            mic.stop()
            if let w = try? WavWriter(url: rig.dir.appendingPathComponent("mac-mic.wav"), rate: Int(mic.rate), channels: 1) { w.write(float: mic.snapshot().samples); w.close() }
            if let lb = loop, let w = try? WavWriter(url: rig.dir.appendingPathComponent("chiplet-ring-in.wav"), rate: Int(lb.rate), channels: 1) {
                w.write(float: lb.snapshot().samples); w.close()
            }
            let res = analyzeLatency(session: rig.session, mic: mic, chirpTimes: chirpTimes, consumes: rig.jitter.consumes(),
                                     player: rig.player!, dir: rig.dir, loopback: loop)
            reportPTT(ctl: ctl, rig: rig, result: res, roles: chirpRole, loop: loop)
        }
        finishRig(rig)
        exit(0)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    app.run()
}

func sgn(_ a: UInt64, _ b: UInt64) -> Double { a >= b ? MachClock.seconds(a - b) : -MachClock.seconds(b - a) }

/// Per-press metrics for the simulated run.
func reportPTT(ctl: PTTController, rig: StreamRig, result: [String: Any], roles: [String], loop: MacReference?) {
    let starts = rig.session.burstStarts()
    var firstPkt: [Double] = [], cover: [Double] = []
    var lines: [String] = []
    for (i, s) in ctl.segments.enumerated() {
        if s.reused { lines.append("第 \(i + 1) 次：戒指还在推流，直接放开声音（0 延迟启动）"); continue }
        guard let a = starts[s.burst], let ss = s.startSent else { lines.append("第 \(i + 1) 次：没收到音频"); continue }
        let ms = sgn(a, s.down) * 1000            // key down -> first audio packet on the Mac
        firstPkt.append(ms)
        // Did the ring flush its last batch after 71 01 00? Compare audio received with the open time.
        let tl = rig.session.timeline()
        let idx = tl.bursts.indices.filter { tl.bursts[$0] == s.burst }
        let rate = 8000.0 * rig.jitter.ratioNow
        let gotS = Double(idx.count * tl.fpp) / rate
        let openS = s.stopSent.map { sgn($0, ss) } ?? 0
        let lastAfterStop = (s.stopSent != nil && !idx.isEmpty) ? sgn(tl.arrivals[idx.last!], s.stopSent!) * 1000 : .nan
        // Audio received beyond the moment the key was released (must be > 0: nothing swallowed at the end).
        let heldS = s.up.map { sgn($0, ss) } ?? openS
        cover.append((gotS - heldS) * 1000)
        let sinceStop = i > 0 ? (ctl.segments[..<i].last { $0.stopSent != nil }?.stopSent).map { sgn(ss, $0) } ?? .nan : .nan
        lines.append(String(format: "（距上次关麦 %.2f s）", sinceStop))
        lines.append(String(format: "第 %d 次：按下→发出指令 %.0f ms，按下→第一包到 %.0f ms；开麦 %.2f s，收到音频 %.2f s（差 %+.0f ms），最后一包在关麦指令后 %.0f ms 到",
                            i + 1, sgn(ss, s.down) * 1000, ms, openS, gotS, (gotS - openS) * 1000, lastAfterStop))
    }
    let rows = (result["chirps"] as? [[String: Any]]) ?? []
    var byRole: [String: (hit: Int, total: Int, lags: [Double])] = [:]
    for (k, r) in rows.enumerated() where k < roles.count {
        var e = byRole[roles[k]] ?? (0, 0, [])
        e.total += 1
        if let l = r["loopbackLagMs"] as? Double ?? r["playoutLagMs"] as? Double { e.hit += 1; e.lags.append(l) }
        byRole[roles[k]] = e
    }
    // Clicks / gaps at segment edges in what another app records.
    var edge = "（没有回采）"
    if let lb = loop {
        let x = lb.snapshot().samples
        let fs = lb.rate
        var segs: [(Int, Int)] = [], inSeg = false, s0 = 0, quiet = 0
        for (i, v) in x.enumerated() {
            if v != 0 { if !inSeg { inSeg = true; s0 = i }; quiet = 0 } else if inSeg { quiet += 1; if quiet > Int(fs * 0.15) { segs.append((s0, i - quiet)); inSeg = false } }
        }
        if inSeg { segs.append((s0, x.count - 1)) }
        var worst = 0.0, gaps = 0
        for (a, b) in segs where b - a > Int(fs * 0.3) {
            for (lo, hi) in [(a, min(b, a + Int(fs * 0.02))), (max(a, b - Int(fs * 0.02)), b)] {
                var m = 0.0; for i in lo..<hi { m = max(m, Double(abs(x[i + 1] - x[i]))) }; worst = max(worst, m)
            }
            var run = 0
            for i in a...b { if x[i] == 0 { run += 1 } else { if run >= Int(fs * 0.002) { gaps += 1 }; run = 0 } }
        }
        edge = String(format: "回采里找到 %d 段说话；段首/段尾 20 ms 内相邻样本最大跳变 %.4f（满幅 1.0，淡入淡出正常时应很小）；段内 ≥2 ms 的全零断档 %d 处",
                      segs.filter { $0.1 - $0.0 > Int(fs * 0.3) }.count, worst, gaps)
    }
    print("\n===== 按住说话（模拟）=====")
    lines.forEach { print("  " + $0) }
    print("  按下→第一包到(ms) \(Summary(firstPkt))")
    let downs = ctl.segments.map { $0.down }
    for u in rig.jitter.underrunTimes {
        let k = downs.lastIndex { $0 <= u } ?? -1
        print(String(format: "  欠载：第 %d 次按下后 %.2f s", k + 1, k >= 0 ? sgn(u, downs[k]) : 0))
    }
    print("  收到的音频覆盖到松开之后多少(ms) \(Summary(cover))  ← 必须为正：松开前说的话都收到了")
    for role in ["开头", "中间", "结尾（松开前 10ms 结束）"] {
        if let e = byRole[role] { print("  \(role)的扫频：检出 \(e.hit)/\(e.total)，延迟(ms) \(Summary(e.lags))") }
    }
    print("  " + edge)
    print("  抖动缓冲：说话中欠载 \(rig.jitter.underruns) 次，正常收尾 \(rig.jitter.segmentEnds) 次")
    let summary: [String: Any] = ["startToFirstPacketMs": Summary(firstPkt).json, "receivedMinusOpenMs": Summary(cover).json,
                                  "chirpsByRole": byRole.mapValues { ["hit": $0.hit, "total": $0.total, "lagMs": Summary($0.lags).json] },
                                  "edges": edge, "underrunsWhileTalking": rig.jitter.underruns, "segmentEnds": rig.jitter.segmentEnds,
                                  "tailMs": ctl.tail * 1000]
    try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]).write(to: rig.dir.appendingPathComponent("ptt-summary.json"))
}
