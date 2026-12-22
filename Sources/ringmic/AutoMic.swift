import CoreAudio
import Foundation
import RingCore

/// Combines the two triggers: "an app is using the Chiplet Ring microphone" (auto) and the push-to-talk key.
/// The ring is on while either wants it. Events go to the PTTController as plain down/up/cancel.
final class TriggerMixer {
    let ctl: PTTController
    var autoEnabled = true
    var keyEnabled = true
    private(set) var appUsing = false
    private(set) var keyHeld = false
    private var active = false
    private var micID: AudioDeviceID?
    private var lastResolve: UInt64 = 0
    private(set) var lastChange: UInt64 = 0

    init(ctl: PTTController) {
        self.ctl = ctl
        micID = AudioDevice.forUID(AudioDevice.chipletMicUID)?.id
        if micID == nil { log("⚠ 找不到 Chiplet Ring 麦克风设备，自动模式不可用") }
    }

    /// Call every control tick (~10 ms) with the drained key events.
    func update(keyEvents: [(PTTEvent, UInt64)]) {
        for (e, t) in keyEvents where keyEnabled {
            switch e {
            case .down: keyHeld = true
            case .up: keyHeld = false
            case .cancel:
                keyHeld = false
                if !(autoEnabled && appUsing) && active { active = false; ctl.handle(.cancel, at: t) }
            }
        }
        if !keyEnabled { keyHeld = false }
        // Device IDs change when coreaudiod restarts (e.g. after a driver install): re-resolve by UID.
        if MachClock.seconds(MachClock.now() &- lastResolve) > 1 {
            lastResolve = MachClock.now()
            let id = AudioDevice.forUID(AudioDevice.chipletMicUID)?.id
            if id != micID { log("Chiplet Ring 麦克风设备 ID：\(micID.map(String.init) ?? "无") → \(id.map(String.init) ?? "无")"); micID = id }
        }
        let using = micID.map { AudioWatch.isRunningSomewhere($0) } ?? false
        if using != appUsing {
            appUsing = using; lastChange = MachClock.now()
            log(using ? "📥 有 App 开始用 Chiplet Ring 麦克风" : "📤 App 停止使用 Chiplet Ring 麦克风")
        }
        let want = (autoEnabled && appUsing) || keyHeld
        if want != active {
            active = want
            ctl.handle(want ? .down : .up, at: MachClock.now())
        }
    }

    var recording: Bool { active }
}

// MARK: - Measurement: imitate a dictation app opening / closing the Chiplet Ring microphone

/// `ringmic autotest --cycles 8 --hold 3 --gap 7`: plays chirps on the speaker, opens the Chiplet Ring input
/// like a dictation app would, and measures (1) open -> first ring audio, (2) whether speech right at the
/// moment of opening survives, (3) how much is lost at the end when the app closes the device.
func cmdAutoTest() throws {
    let cycles = Int(num("cycles", 12)), hold = num("hold", 3), gap = num("gap", 7)
    let out = resolveOutput(defaultToMic: true)
    guard out == AudioDevice.chipletFeedUID, let micDev = AudioDevice.forUID(AudioDevice.chipletMicUID) else {
        throw CLIError("需要安装 Chiplet Ring 驱动")
    }
    let ref = MacReference()
    try ref.start(micQuery: opt("mic"))
    let app = MacReference()                      // the imitated dictation app
    try app.start(micQuery: micDev.uid, playChirps: false)
    app.pauseCapture()
    Thread.sleep(forTimeInterval: 0.5)

    let rig = try buildRig(tag: "autotest", play: true, muted: false, out: out)
    let ctl = PTTController(rig: rig, tail: num("tail-ms", 300) / 1000, linger: num("linger-ms", 4000) / 1000, rearm: 0)
    rig.jitter.setMargin(ms: num("margin-ms", 30))
    rig.jitter.startHold = num("start-hold-ms", 40) / 1000
    rig.jitter.targetFrames = Int(8000 * num("buffer-ms", 250) / 1000)
    let mixer = TriggerMixer(ctl: ctl)
    mixer.keyEnabled = false

    // Per cycle: a chirp `startOff` after opening, one in the middle, one ending `endOff` before closing.
    func list(_ k: String, _ d: [Double]) -> [Double] { opt(k).map { $0.split(separator: ",").compactMap { Double($0) } } ?? d }
    let startOffs = list("start-offs", [0.0, 0.05, 0.1, 0.2]), endOffs = list("end-offs", [0.1, 0.2, 0.3, 0.4, 0.5, 0.6])
    let t0 = MachClock.now() + MachClock.ticks(seconds: 1.5)
    var opens: [UInt64] = [], closes: [UInt64] = []
    var offs: [Double] = [], roles: [(cycle: Int, kind: String, off: Double)] = []
    let dur = ChirpConfig.duration
    for k in 0..<cycles {
        let t = Double(k) * (hold + gap)
        let so = startOffs[k % startOffs.count], eo = endOffs[k % endOffs.count]
        offs += [t + so, t + hold / 2, t + hold - eo - dur]
        roles += [(k, "start", so), (k, "mid", 0), (k, "end", eo)]
        opens.append(t0 + MachClock.ticks(seconds: t)); closes.append(t0 + MachClock.ticks(seconds: t + hold))
    }
    let tpl = Chirp.make(rate: 48000, f0: ChirpConfig.f0, f1: ChirpConfig.f1, duration: dur)
    let chirpTimes = ref.scheduleChirps(offsets: offs, at: t0, template: tpl, gain: Float(num("gain", 0.6)))
    let o = opens, c = closes
    Thread.detachNewThread {
        for i in 0..<o.count {
            while MachClock.now() < o[i] { usleep(500) }
            app.resumeCapture()
            while MachClock.now() < c[i] { usleep(500) }
            app.pauseCapture()
        }
    }
    let end = closes.last! + MachClock.ticks(seconds: 6)
    let mon = Monitor(rig)
    mon.stateText = { mixer.recording ? "收音中" : "待机" }
    var lastMon = MachClock.now()
    var firstAudio: [Double] = []
    var openSeen = Array(repeating: false, count: cycles)
    while MachClock.now() < end && !stopFlag.isSet {
        mixer.update(keyEvents: [])
        ctl.tick(); rig.maintain()
        if MachClock.seconds(MachClock.now() - lastMon) >= 1 { lastMon = MachClock.now(); mon.print1() }
        usleep(5_000)
    }
    ctl.shutdown(); Thread.sleep(forTimeInterval: 0.6)
    ref.stop(); app.stop()

    // ---- analysis
    let snap = app.snapshot(), refSnap = ref.snapshot()
    let fs = app.rate
    // (1) open -> first non-silent sample the app received.
    for i in 0..<cycles {
        let a = MachClock.seconds(opens[i]), b = MachClock.seconds(closes[i])
        for blk in snap.blocks.indices {
            let bt = MachClock.seconds(snap.blocks[blk].host)
            guard bt >= a - 0.05, bt < b else { continue }
            let s0 = snap.blocks[blk].start, s1 = blk + 1 < snap.blocks.count ? snap.blocks[blk + 1].start : snap.samples.count
            if let j = (s0..<s1).first(where: { abs(snap.samples[$0]) > 1e-4 }) {
                firstAudio.append((bt + Double(j - s0) / fs - a) * 1000); openSeen[i] = true; break
            }
        }
    }
    // (2)(3) is each chirp present in what the app recorded? (search by host time, recording has gaps)
    let appTpl = Chirp.make(rate: fs, f0: ChirpConfig.f0, f1: ChirpConfig.f1, duration: dur)
    let refTpl = Chirp.make(rate: ref.rate, f0: ChirpConfig.f0, f1: ChirpConfig.f1, duration: dur)
    func indexRange(_ s: MacReference.Snapshot, _ t0: Double, _ t1: Double, _ rate: Double) -> (Int, Int)? {
        var lo: Int?, hi: Int?
        for (i, b) in s.blocks.enumerated() {
            let bt = MachClock.seconds(b.host)
            let n = (i + 1 < s.blocks.count ? s.blocks[i + 1].start : s.samples.count) - b.start
            if bt + Double(n) / rate >= t0 && lo == nil { lo = b.start + max(0, Int((t0 - bt) * rate)) }
            if bt <= t1 { hi = b.start + min(n, Int((t1 - bt) * rate)) }
        }
        guard let l = lo, let h = hi, h > l else { return nil }
        return (l, h)
    }
    var rows: [[String: Any]] = []
    var lags: [Double] = []
    for (k, st) in chirpTimes.enumerated() {
        let s = MachClock.seconds(st)
        var row: [String: Any] = ["cycle": roles[k].cycle, "kind": roles[k].kind, "offsetS": roles[k].off]
        guard let (r0, r1) = indexRange(refSnap, s - 0.05, s + 0.5, ref.rate),
              let rh = Chirp.detect(refSnap.samples, template: refTpl, from: r0, to: r1), rh.score > 0.2,
              let tm = MacReference.time(of: rh.index, blocks: refSnap.blocks, rate: ref.rate) else { row["error"] = "ref miss"; rows.append(row); continue }
        let close = MachClock.seconds(closes[roles[k].cycle])
        if let (a0, a1) = indexRange(snap, tm, min(tm + 0.9, close + 0.05), fs),
           let h = Chirp.detect(snap.samples, template: appTpl, from: a0, to: max(a0, a1 - appTpl.count)), h.score > 0.35,
           let ta = MacReference.time(of: h.index, blocks: snap.blocks, rate: fs) {
            row["heard"] = true; row["lagMs"] = (ta - tm) * 1000; row["score"] = h.score; lags.append((ta - tm) * 1000)
        } else { row["heard"] = false }
        rows.append(row)
    }
    print("\n===== 自动模式（模拟 App 打开/关闭 Chiplet Ring 麦克风）=====")
    print("  App 打开麦克风 → 收到戒指声音(ms) \(Summary(firstAudio))")
    for so in startOffs {
        let r = rows.filter { ($0["kind"] as? String) == "start" && ($0["offsetS"] as? Double) == so }
        print(String(format: "  打开后 %3.0f ms 就出声：%d/%d 次被 App 录到", so * 1000, r.filter { $0["heard"] as? Bool == true }.count, r.count))
    }
    for eo in endOffs {
        let r = rows.filter { ($0["kind"] as? String) == "end" && ($0["offsetS"] as? Double) == eo }
        print(String(format: "  关闭前 %3.0f ms 说完：%d/%d 次被 App 录到", eo * 1000, r.filter { $0["heard"] as? Bool == true }.count, r.count))
    }
    print("  App 录到的声音比实际晚(ms) \(Summary(lags))")
    print("  抖动缓冲：欠载 \(rig.jitter.underruns) 次；每段开头跳过戒指的静音启动样本共 \(rig.session.leadingZerosSkipped) 个")
    let res: [String: Any] = ["openToFirstAudioMs": Summary(firstAudio).json, "lagMs": Summary(lags).json, "rows": rows]
    try? JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted, .sortedKeys]).write(to: rig.dir.appendingPathComponent("autotest.json"))
    if let w = try? WavWriter(url: rig.dir.appendingPathComponent("app-recording.wav"), rate: Int(fs), channels: 1) { w.write(float: snap.samples); w.close() }
    finishRig(rig)
}

/// `ringmic openmic --seconds 3`: open the Chiplet Ring microphone like an app would (no ring connection),
/// report when sound starts arriving and save what was recorded.
func cmdOpenMic() throws {
    guard let d = AudioDevice.forUID(AudioDevice.chipletMicUID) else { throw CLIError("没有 Chiplet Ring 麦克风") }
    let rec = MacReference()
    try rec.start(micQuery: d.uid, playChirps: false)
    let t0 = MachClock.now()
    Thread.sleep(forTimeInterval: num("seconds", 3))
    rec.stop()
    let s = rec.snapshot()
    let first = s.samples.firstIndex { abs($0) > 1e-4 }
    let rms = sqrt(s.samples.reduce(0) { $0 + Double($1 * $1) } / Double(max(1, s.samples.count)))
    print(String(format: "录了 %.1f s；%@；整体电平 %.1f dBFS", Double(s.samples.count) / rec.rate,
                 first.map { String(format: "打开后约 %.0f ms 开始有声音", (MacReference.time(of: Double($0), blocks: s.blocks, rate: rec.rate)! - MachClock.seconds(t0)) * 1000) } ?? "全程没声音",
                 20 * log10(rms + 1e-9)))
    if let o = opt("save"), let w = try? WavWriter(url: URL(fileURLWithPath: o), rate: Int(rec.rate), channels: 1) { w.write(float: s.samples); w.close() }
}

/// `ringmic reconnecttest --n 20 --discover-delay 0.3 --warmup 0.5`: repeated connect -> mic on -> first audio
/// -> mic off -> disconnect, to find the shortest reliable waits.
func cmdReconnectTest() throws {
    let n = Int(num("n", 20))
    let link = RingLink()
    let p = try connectRing(link)              // first connection with the defaults (also finds the ring)
    var gotAudio = DispatchSemaphore(value: 0)
    link.onFrame = { f, _ in if f.cmd == RingCmd.audio && f.sub == AudioSub.imaMono { gotAudio.signal() } }
    link.traceCommands = false
    link.discoverDelay = num("discover-delay", 1); link.warmup = num("warmup", 3)
    var ok = 0, connectTimes: [Double] = [], audioTimes: [Double] = []
    for i in 1...n {
        link.disconnect()
        var w = 0; while link.connected && w < 100 { usleep(20_000); w += 1 }
        Thread.sleep(forTimeInterval: num("gap", 1.2))
        let t0 = MachClock.now()
        do { try link.connect(p, timeout: 15) } catch { log("第 \(i) 次：连接失败 \(error)"); continue }
        let tc = MachClock.seconds(MachClock.now() - t0)
        gotAudio = DispatchSemaphore(value: 0)
        let t1 = MachClock.now()
        link.command(RingCmd.audio, AudioSub.controlADPCM, [1], expectReply: false)
        if gotAudio.wait(timeout: .now() + 1.5) == .success {
            ok += 1; connectTimes.append(tc); audioTimes.append(MachClock.seconds(MachClock.now() - t1) * 1000)
            log(String(format: "第 %d 次：连接 %.2f s，开麦后 %.0f ms 收到第一包", i, tc, audioTimes.last!))
        } else { log(String(format: "第 %d 次：连接 %.2f s，但开麦后 1.5 s 没收到音频", i, tc)) }
        link.command(RingCmd.audio, AudioSub.controlADPCM, [0], expectReply: false)
        Thread.sleep(forTimeInterval: 0.3)
    }
    print(String(format: "discoverDelay=%.2f warmup=%.2f：成功 %d/%d；连接用时(s) %@；开麦→首包(ms) %@",
                 link.discoverDelay, link.warmup, ok, n, Summary(connectTimes).description, Summary(audioTimes).description))
    link.disconnect(); Thread.sleep(forTimeInterval: 0.5)
}
