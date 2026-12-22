import AVFoundation
import AudioToolbox
import Foundation
import RingCore

/// Single-producer (BLE queue) / single-consumer (audio render thread) playout buffer.
/// Indices are absolute stream frame indices so every played sample can be mapped
/// back to its BLE packet for latency accounting.
final class JitterBuffer {
    let rate: Double
    let channels: Int
    private var lock = os_unfair_lock()
    private var storage: [Float]
    private let capacityFrames: Int
    private(set) var writeIndex: Int64 = 0
    private(set) var readIndex: Int64 = 0
    var targetFrames: Int
    var maxExtraFrames: Int
    private var playing = false
    private(set) var underruns = 0
    private(set) var dropped = 0
    /// Asynchronous resampling: the ring's clock runs ~1.7-2.2 % fast and drifts
    /// (8134-8180 Hz measured). Instead of dropping samples, the reader steps through
    /// the input at `ratio` input frames per output frame (linear interpolation), and a slow
    /// PI loop steers `ratio` so the 1 s low-water mark of the buffer sits at `marginFrames`.
    var adaptive = true
    private(set) var ratio = 1.017
    private var integ = 0.017
    private var frac = 0.0
    private(set) var marginFrames: Int
    private var minMarginFrames: Int
    private var windowMin = Int.max
    private var windowOut = 0
    private var calmWindows = 0
    struct Consume { let hostTime: UInt64; let callTime: UInt64; let start: Double; let count: Int32; let ratio: Double }
    private var consumeLog: [Consume] = []
    var recordConsumes = true
    /// Set when the stream is being stopped on purpose (push-to-talk release): the final underrun is the
    /// normal end of a segment, not a reason to grow the margin or slow the clock.
    var expectEnd = false
    private(set) var segmentEnds = 0
    private(set) var underrunTimes: [UInt64] = []
    private var fadeIn = 0
    private var readyAt: UInt64 = 0
    var startHold = 0.04
    /// Output gate (push-to-talk): audio keeps flowing through the buffer, but is only heard when open.
    /// Gain ramps over ~10 ms so opening/closing never clicks.
    var gateOpen = true
    private var gain: Float = 1
    static let fadeInFrames = 80     // 10 ms at 8 kHz: no click when a segment starts
    static let fadeOutFrames = 40

    init(rate: Double, channels: Int, targetMs: Double, maxExtraMs: Double = 400) {
        self.rate = rate; self.channels = channels
        capacityFrames = Int(rate * 4)
        storage = [Float](repeating: 0, count: capacityFrames * channels)
        targetFrames = Int(rate * targetMs / 1000)
        maxExtraFrames = Int(rate * maxExtraMs / 1000)
        marginFrames = Int(rate * 0.02); minMarginFrames = marginFrames
        consumeLog.reserveCapacity(400_000)
    }

    var levelFrames: Int { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return Int(writeIndex - readIndex) }
    var marginMs: Double { Double(marginFrames) * 1000 / rate }
    var ratioNow: Double { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return ratio }
    func setMargin(ms: Double) { marginFrames = Int(rate * ms / 1000); minMarginFrames = marginFrames }
    /// Raise or lower the margin floor (e.g. from signal strength). Raising applies at once; lowering lets the
    /// margin decay normally (5 s calm windows, halving at each new segment), so it never sticks high.
    func setMinMargin(ms: Double) {
        os_unfair_lock_lock(&lock)
        minMarginFrames = Int(rate * ms / 1000)
        if marginFrames < minMarginFrames { marginFrames = minMarginFrames }
        os_unfair_lock_unlock(&lock)
    }
    var minMarginMs: Double { Double(minMarginFrames) * 1000 / rate }
    var levelMs: Double { Double(levelFrames) * 1000 / rate }

    /// Appends interleaved samples. Silence fill for lost packets goes through here too.
    func write(_ interleaved: [Float]) {
        let frames = interleaved.count / channels
        os_unfair_lock_lock(&lock)
        for f in 0..<frames {
            let slot = Int((writeIndex + Int64(f)) % Int64(capacityFrames)) * channels
            for c in 0..<channels { storage[slot + c] = interleaved[f * channels + c] }
        }
        writeIndex += Int64(frames)
        if writeIndex - readIndex > Int64(capacityFrames) { readIndex = writeIndex - Int64(capacityFrames) }
        os_unfair_lock_unlock(&lock)
    }

    /// Re-prime on a new push burst so stale audio is not played late.
    func resync() {
        os_unfair_lock_lock(&lock); readIndex = writeIndex; frac = 0; playing = false; expectEnd = false
        // A new segment starts from a clean slate: extra margin earned during a weak-signal spell
        // should not keep adding latency to later, healthy segments (halve it each time).
        if marginFrames > minMarginFrames { marginFrames = max(minMarginFrames, (marginFrames + minMarginFrames) / 2) }
        os_unfair_lock_unlock(&lock)
    }

    @inline(__always) private func sample(_ idx: Int64, _ ch: Int) -> Float {
        storage[Int(idx % Int64(capacityFrames)) * channels + ch]
    }

    /// Render-thread pull. Writes `frames` deinterleaved output frames into `abl`.
    private var lastReadTicks: UInt64 = MachClock.now()
    var secondsSinceLastRead: Double {
        let now = MachClock.now(), last = lastReadTicks       // render thread may update it concurrently
        return last >= now ? 0 : MachClock.seconds(now - last)
    }

    func read(frames: Int, abl: UnsafeMutableAudioBufferListPointer, hostTime: UInt64) {
        let now = MachClock.now()
        lastReadTicks = now
        os_unfair_lock_lock(&lock)
        var level = Int(writeIndex - readIndex)
        // Start when one full ring batch is buffered, then wait `startHold` more so the next batch
        // (≈245 ms later) has a little headroom. A threshold above one batch would cost a whole extra batch.
        if !playing && level >= max(targetFrames, 2) {
            if readyAt == 0 { readyAt = now }
            if MachClock.seconds(now - readyAt) >= startHold { playing = true; frac = 0; fadeIn = Self.fadeInFrames; readyAt = 0 }
        } else if !playing { readyAt = 0 }
        if playing && level > targetFrames + maxExtraFrames {
            // Safety valve only (e.g. after a long stall): jump back to the target depth.
            let drop = level - targetFrames
            readIndex += Int64(drop); dropped += drop; level = targetFrames
        }
        let step = adaptive ? ratio : 1.0
        let startPos = Double(readIndex) + frac
        var produced = 0
        if playing {
            for c in 0..<abl.count {
                let ptr = abl[c].mData!.assumingMemoryBound(to: Float.self)
                let ch = min(c, channels - 1)
                var r = readIndex, fr = frac, k = 0
                while k < frames, r + 1 < writeIndex {
                    let a = sample(r, ch), b = sample(r + 1, ch)
                    ptr[k] = a + Float(fr) * (b - a)
                    fr += step; let adv = Int64(fr); r += adv; fr -= Double(adv); k += 1
                }
                for f in k..<frames { ptr[f] = 0 }
                // Segment start: short fade-in. Underrun / segment end: fade the last samples to 0.
                if fadeIn > 0 {
                    let done = Self.fadeInFrames - fadeIn
                    for f in 0..<min(k, fadeIn) { ptr[f] *= Float(done + f) / Float(Self.fadeInFrames) }
                }
                if k < frames {
                    let n = min(k, Self.fadeOutFrames)
                    for j in 0..<n { ptr[k - n + j] *= Float(n - j) / Float(n + 1) }
                }
                if c == abl.count - 1 { produced = k; readIndex = r; frac = fr; fadeIn = max(0, fadeIn - k) }
            }
            // Gate ramp, applied identically to every channel.
            let target: Float = gateOpen ? 1 : 0
            if gain != target || target == 0 {
                var g = gain
                var gains = [Float](repeating: 0, count: frames)
                for f in 0..<frames { g += max(-1 / 80, min(1 / 80, target - g)); gains[f] = g }
                for c in 0..<abl.count { let ptr = abl[c].mData!.assumingMemoryBound(to: Float.self); for f in 0..<frames { ptr[f] *= gains[f] } }
                gain = g
            }
        } else {
            for c in 0..<abl.count { let ptr = abl[c].mData!.assumingMemoryBound(to: Float.self); for f in 0..<frames { ptr[f] = 0 } }
        }
        if produced > 0 && recordConsumes && consumeLog.count < consumeLog.capacity {
            consumeLog.append(Consume(hostTime: hostTime, callTime: now, start: startPos, count: Int32(produced), ratio: step))
        }
        if playing && produced < frames && expectEnd {
            playing = false; segmentEnds += 1; windowMin = Int.max; windowOut = 0
        } else if playing && produced < frames {
            playing = false; underruns += 1; calmWindows = 0
            if underrunTimes.count < 1000 { underrunTimes.append(now) }
            if adaptive {
                marginFrames = min(marginFrames + Int(rate * 0.01), Int(rate * 0.3))
                integ = max(0.0, integ - 0.003); ratio = min(1.06, max(0.97, 1 + integ))   // we were reading too fast
            }
            windowMin = Int.max; windowOut = 0
        } else if playing && adaptive {
            windowMin = min(windowMin, Int(writeIndex - readIndex))
            windowOut += frames
            if windowOut >= Int(rate) {
                // PI control on the 1 s low-water mark (ms).
                let err = Double(windowMin - marginFrames) * 1000 / rate
                // Anti-windup: integrate only near the set point, and keep the integral inside the clock
                // range this ring can plausibly have (measured 8134-8180 Hz = ratio 1.017-1.023).
                if abs(err) < 60 { integ = min(0.035, max(0.0, integ + err * 0.000008)) }
                ratio = min(1.06, max(0.97, 1 + integ + max(-0.02, min(0.02, err * 0.00008))))
                calmWindows += 1
                if calmWindows >= 5 && marginFrames > minMarginFrames {   // margin decays after 5 s without underrun
                    marginFrames = max(minMarginFrames, marginFrames - Int(rate * 0.01)); calmWindows = 0
                }
                windowMin = Int.max; windowOut = 0
            }
        }
        os_unfair_lock_unlock(&lock)
    }

    func consumes() -> [Consume] { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return consumeLog }
}

/// Plays the ring stream into an output device (speakers, or BlackHole for "system mic" use).
final class RingPlayer {
    let engine = AVAudioEngine()
    let buffer: JitterBuffer
    private(set) var device: AudioDevice?
    private var source: AVAudioSourceNode!
    private let deviceQuery: String?
    private var observer: NSObjectProtocol?
    private let restartQueue = DispatchQueue(label: "ring.player.restart")
    private var shouldRun = false
    private var lastRestart: UInt64 = 0
    private(set) var restarts = 0

    init(buffer: JitterBuffer, deviceQuery: String?, muted: Bool, ioFrames: Int = 128) throws {
        self.buffer = buffer
        self.deviceQuery = deviceQuery
        if let q = deviceQuery {
            guard let d = AudioDevice.find(q, output: true) else { throw CLIError("找不到输出设备 \(q)（ringmic devices 查看列表）") }
            device = d
            var id = d.id
            let err = AudioUnitSetProperty(engine.outputNode.audioUnit!, kAudioOutputUnitProperty_CurrentDevice,
                                           kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            guard err == noErr else { throw CLIError("切换输出设备失败 \(err)") }
        } else {
            device = AudioDevice.defaultDevice(input: false)
        }
        wantIOFrames = ioFrames
        if let d = device, ioFrames > 0, !d.setBufferFrames(UInt32(ioFrames)) { log("⚠ 设置 IO 缓冲 \(ioFrames) 帧失败") }
        let fmt = AVAudioFormat(standardFormatWithSampleRate: buffer.rate, channels: AVAudioChannelCount(buffer.channels))!
        let jb = buffer
        source = AVAudioSourceNode(format: fmt) { _, ts, frameCount, abl -> OSStatus in
            let host = ts.pointee.mFlags.contains(.hostTimeValid) ? ts.pointee.mHostTime : 0
            jb.read(frames: Int(frameCount), abl: UnsafeMutableAudioBufferListPointer(abl), hostTime: host)
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: fmt)
        engine.mainMixerNode.outputVolume = muted ? 0 : 1
        // AVAudioEngine stops itself on any configuration change (default input/output switched, a device
        // reset, coreaudiod restart...). It does not restart on its own: do it here.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.restartQueue.async { self?.restart(reason: "音频设备配置变了（AVAudioEngineConfigurationChange）") }
        }
    }

    deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }

    /// Re-binds the output device (its ID may change after a coreaudiod restart) and restarts the engine.
    func restart(reason: String) {
        guard shouldRun else { return }
        restarts += 1; lastRestart = MachClock.now()
        log("♻️ 重启播放引擎：\(reason)")
        engine.stop()
        if let q = deviceQuery, let d = AudioDevice.find(q, output: true) {
            device = d
            var id = d.id
            AudioUnitSetProperty(engine.outputNode.audioUnit!, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
                                 UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        do { try startEngine() } catch { log("⚠ 播放引擎重启失败：\(error)，稍后再试") }
        log("   重启后输出设备：\(currentOutputName())")
    }

    func currentOutputName() -> String {
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioUnitGetProperty(engine.outputNode.audioUnit!, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, &size)
        return AudioDevice.make(id).map { "\($0.name) (\($0.uid))" } ?? "id=\(id)"
    }

    /// Watchdog (call from the control loop): the render callback must keep pulling.
    func checkHealth() {
        guard shouldRun, MachClock.seconds(MachClock.now() - lastRestart) > 2 else { return }
        let idle = buffer.secondsSinceLastRead
        if !engine.isRunning || idle > 1.5 {
            restartQueue.async { [weak self] in
                self?.restart(reason: self?.engine.isRunning == false ? "引擎停了" : String(format: "输出端 %.1f 秒没取数据", idle))
            }
            lastRestart = MachClock.now()
        }
    }

    private var wantIOFrames = 0
    func start() throws { shouldRun = true; lastRestart = MachClock.now(); try startEngine() }
    private func startEngine() throws {
        engine.prepare(); try engine.start()
        // AUHAL may re-apply its own buffer size on start; set again and report what the device runs at.
        // Only touch the buffer size if the HAL did not keep it: changing it on a running engine posts a
        // configuration change, which stops AVAudioEngine (handled by restart(), but it costs a glitch).
        if let d = device, wantIOFrames > 0 {
            let cur = Int((d.latency(input: false).buffer * d.sampleRate).rounded())
            if cur != wantIOFrames { _ = d.setBufferFrames(UInt32(wantIOFrames)) }
            log(String(format: "输出设备 IO 缓冲：%.0f 帧（要求 %d）", (d.latency(input: false).buffer * d.sampleRate).rounded(), wantIOFrames))
        }
    }
    func stop() { shouldRun = false; engine.stop() }

    /// Output side latency after the render call's host time (device + safety + stream).
    var outputLatency: Double {
        guard let d = device else { return 0 }
        let l = d.latency(input: false)
        return l.device + l.stream
    }
    var outputLatencyDetail: String {
        guard let d = device else { return "?" }
        let l = d.latency(input: false)
        return String(format: "%@ @%.0fHz: device=%.2fms safety=%.2fms stream=%.2fms ioBuffer=%.2fms",
                      d.name, d.sampleRate, l.device * 1000, l.safety * 1000, l.stream * 1000, l.buffer * 1000)
    }
}

/// Records the Mac's own microphone (reference) and plays the test chirps on the default output.
final class MacReference {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    fileprivate var lock = os_unfair_lock()
    fileprivate(set) var samples: [Float] = []
    fileprivate(set) var blocks: [(host: UInt64, start: Int)] = []
    private(set) var rate: Double = 48000
    private(set) var inputDevice = AudioDevice.defaultDevice(input: true)
    let outputDevice = AudioDevice.defaultDevice(input: false)

    func start(micQuery: String?, playChirps: Bool = true) throws {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 60)
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            throw CLIError("麦克风权限未授权：系统设置 > 隐私与安全性 > 麦克风 里允许运行 ringmic 的终端 App")
        }
        inputDevice = micQuery.flatMap { AudioDevice.find($0, output: false) } ?? inputDevice
        guard let dev = inputDevice else { throw CLIError("没有可用的输入设备") }
        rate = dev.sampleRate > 0 ? dev.sampleRate : 48000
        samples.reserveCapacity(Int(rate * 120))
        // AudioQueue input on its own device (AVAudioEngine ties input+output to one device on macOS).
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                               mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        let me = Unmanaged.passUnretained(self).toOpaque()
        var q: AudioQueueRef?
        var st = AudioQueueNewInput(&asbd, { user, queue, buf, ts, _, _ in
            let ref = Unmanaged<MacReference>.fromOpaque(user!).takeUnretainedValue()
            let n = Int(buf.pointee.mAudioDataByteSize) / 4
            let host = ts.pointee.mFlags.contains(.hostTimeValid) ? ts.pointee.mHostTime : MachClock.now()
            let p = buf.pointee.mAudioData.assumingMemoryBound(to: Float.self)
            os_unfair_lock_lock(&ref.lock)
            ref.blocks.append((host, ref.samples.count))
            ref.samples.append(contentsOf: UnsafeBufferPointer(start: p, count: n))
            os_unfair_lock_unlock(&ref.lock)
            AudioQueueEnqueueBuffer(queue, buf, 0, nil)
        }, me, nil, nil, 0, &q)
        guard st == noErr, let queue = q else { throw CLIError("AudioQueueNewInput 失败 \(st)") }
        var uid: Unmanaged<CFString> = Unmanaged.passRetained(dev.uid as CFString)
        defer { uid.release() }
        st = withUnsafeMutablePointer(to: &uid) {
            AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, $0, UInt32(MemoryLayout<CFString>.size))
        }
        guard st == noErr else { throw CLIError("设置参考麦克风失败 \(st)") }
        for _ in 0..<4 {
            var b: AudioQueueBufferRef?
            AudioQueueAllocateBuffer(queue, UInt32(512 * 4), &b)
            if let b = b { AudioQueueEnqueueBuffer(queue, b, 0, nil) }
        }
        st = AudioQueueStart(queue, nil)
        guard st == noErr else { throw CLIError("参考麦克风启动失败 \(st)") }
        micQueue = queue
        guard playChirps else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        engine.prepare()
        try engine.start()
    }

    /// Offsets (s) of each chirp: irregular spacing so a late ring copy can't be confused with a neighbour.
    static func chirpOffsets(count: Int, interval: Double) -> [Double] {
        var t = 0.0, out: [Double] = []
        // Deterministic pseudo-random jitter (0-245 ms) so chirps sample every position of the ring's
        // ~245 ms / 10-packet batch instead of aliasing onto a few of them.
        var seed: UInt64 = 0x9E3779B97F4A7C15
        for k in 0..<count {
            out.append(t)
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let jitter = Double(seed >> 40) / Double(1 << 24) * 0.245
            t += interval * (1.0 + 0.45 * Double((k * 7) % 5) / 4.0) + jitter
        }
        return out
    }

    /// Schedules the chirps, the first at host time `at`; returns the intended emission host times.
    func scheduleChirps(count: Int, interval: Double, at: UInt64, template: [Float], gain: Float) -> [UInt64] {
        scheduleChirps(offsets: Self.chirpOffsets(count: count, interval: interval), at: at, template: template, gain: gain)
    }

    func scheduleChirps(offsets offs: [Double], at: UInt64, template: [Float], gain: Float) -> [UInt64] {
        let sr = 48000.0
        let total = Int(sr * ((offs.last ?? 0) + 1.0))
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(total))!
        pcm.frameLength = AVAudioFrameCount(total)
        let p = pcm.floatChannelData![0]
        for i in 0..<total { p[i] = 0 }
        var times: [UInt64] = []
        for o in offs {
            let off = Int(o * sr)
            for (i, v) in template.enumerated() where off + i < total { p[off + i] = v * gain }
            times.append(at + MachClock.ticks(seconds: o))
        }
        player.scheduleBuffer(pcm, at: nil)
        player.play(at: AVAudioTime(hostTime: at))
        return times
    }

    private var micQueue: AudioQueueRef?
    /// Pause/resume capture (the device is released while paused) — used to imitate a dictation app
    /// opening and closing the Chiplet Ring microphone.
    func pauseCapture() { if let q = micQueue { AudioQueueStop(q, true) } }
    func resumeCapture() {
        guard let q = micQueue else { return }
        // Buffers handed back during AudioQueueStop are not re-enqueued; give the queue fresh ones.
        for _ in 0..<4 {
            var b: AudioQueueBufferRef?
            AudioQueueAllocateBuffer(q, UInt32(512 * 4), &b)
            if let b = b { AudioQueueEnqueueBuffer(q, b, 0, nil) }
        }
        AudioQueueStart(q, nil)
    }
    func stop() { if let q = micQueue { AudioQueueStop(q, true); AudioQueueDispose(q, true) }; micQueue = nil; engine.stop() }

    typealias Snapshot = (samples: [Float], blocks: [(host: UInt64, start: Int)])
    func snapshot() -> (samples: [Float], blocks: [(host: UInt64, start: Int)]) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return (samples, blocks)
    }

    /// Host time (seconds) of mic sample index i.
    static func time(of i: Double, blocks: [(host: UInt64, start: Int)], rate: Double) -> Double? {
        var lo = 0, hi = blocks.count - 1, b = -1
        while lo <= hi { let m = (lo + hi) / 2; if Double(blocks[m].start) <= i { b = m; lo = m + 1 } else { hi = m - 1 } }
        guard b >= 0 else { return nil }
        return MachClock.seconds(blocks[b].host) + (i - Double(blocks[b].start)) / rate
    }
}
