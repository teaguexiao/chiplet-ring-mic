import Foundation
import RingCore

/// Receives ring audio frames (BLE queue), checks sequence continuity, decodes,
/// feeds the jitter buffer and writes the capture files.
final class AudioSession {
    let dir: URL
    let pttGap: Double
    private(set) var codec: AudioCodec?
    private(set) var rate = 8000
    private(set) var channels = 1
    private var decoder = RingDecoder(codec: .imaMono)
    var jitter: JitterBuffer?
    private var wav: WavWriter?
    private var raw: FileHandle?        // capture files: nil in lightweight (app) mode
    private var adpcm: FileHandle?
    private var csv: FileHandle?
    private let t0: UInt64

    private var lock = os_unfair_lock()
    // sequence state
    private var expectedSeq: Int?
    private var lastSeq: Int?
    private var lastArrival: UInt64 = 0
    private(set) var framesPerPacket = 200
    // counters
    private(set) var packets = 0, bytes = 0, lostPackets = 0, gapEvents = 0, duplicates = 0, outOfOrder = 0
    private(set) var bursts = 0, unsupported = 0, otherFrames = 0
    private(set) var decodeNs: [Double] = []
    // timelines (stream frame index space)
    private(set) var arrivals: [UInt64] = []
    private(set) var seqs: [Int] = []
    private(set) var sizes: [Int] = []
    private(set) var packetEnd: [Int64] = []     // exclusive end stream index of each packet
    private(set) var burstOf: [Int] = []
    private(set) var mono: [Float] = []           // channel 0, full stream incl. silence fill
    private(set) var streamIndex: Int64 = 0
    // per-second monitor window
    private var winPackets = 0, winLost = 0, winIntervals: [Double] = []
    var onBurstStart: (() -> Void)?
    var onKey: ((Int) -> Void)?
    var onTouchFinish: (() -> Void)?
    private(set) var lastKey: Int?
    var battery: Int?
    var onBurstEnd: ((Int) -> Void)?
    private var burstPackets = 0

    /// Long-running app mode: no capture directory or files, no per-packet history in memory (only live counters).
    static var lightweight = false
    var skipLeadingZeros = true
    private(set) var leadingZerosSkipped = 0
    private let light = AudioSession.lightweight

    init(dir: URL, pttGap: Double = 1.0) throws {
        self.dir = dir; self.pttGap = pttGap
        t0 = MachClock.now()
        if light { return }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func open(_ name: String, _ header: Data = Data()) throws -> FileHandle {
            let u = dir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: u.path, contents: header)
            let h = try FileHandle(forWritingTo: u); try h.seekToEnd(); return h
        }
        // raw.bin: "RINGRAW1" then records [u64 ns since start][u16 len][notification bytes]
        raw = try open("raw-notifications.bin", Data("RINGRAW1".utf8))
        adpcm = try open("payload.bin")
        csv = try open("packets.csv", Data("index,seq,arrival_ms,bytes,frames,lost_before,burst\n".utf8))
        mono.reserveCapacity(8000 * 600)
    }

    func ingest(_ f: RingFrame, at t: UInt64) {
        var rec = Data()
        var ns = UInt64(MachClock.seconds(t &- t0) * 1e9).littleEndian
        var len = UInt16(f.bytes.count).littleEndian
        withUnsafeBytes(of: &ns) { rec.append(contentsOf: $0) }
        withUnsafeBytes(of: &len) { rec.append(contentsOf: $0) }
        rec.append(contentsOf: f.bytes)
        raw?.write(rec)

        guard let pkt = AudioPacket(f) else {
            os_unfair_lock_lock(&lock); otherFrames += 1; os_unfair_lock_unlock(&lock)
            if f.cmd == RingCmd.key, f.sub == 0, f.bytes.count >= 5 {
                // 0x61 00 [key]: touch-key push. 0 long press, 1 single, 2 double, 3 triple, 4-7 swipes.
                lastKey = Int(f.bytes[4]); log("按键推送：\(RingKey.name(Int(f.bytes[4])))（\(f.hex)）")
                onKey?(Int(f.bytes[4]))
            } else if f.cmd == RingCmd.audio, f.sub == AudioSub.touchFinish {
                // 0x71 04: ring-initiated (touch) stream finished. End the burst now instead of waiting 1 s.
                log("推流结束帧 71 04（戒指自己停了推流）")
                onTouchFinish?()
                os_unfair_lock_lock(&lock); endBurst(); os_unfair_lock_unlock(&lock)
            } else if f.cmd == RingCmd.battery, f.bytes.count >= 5 {
                os_unfair_lock_lock(&lock); battery = Int(f.bytes[4]); os_unfair_lock_unlock(&lock)
            } else { log("通知 \(f.hex)") }
            return
        }
        guard pkt.codec.supported else {
            os_unfair_lock_lock(&lock); unsupported += 1; os_unfair_lock_unlock(&lock)
            if unsupported <= 3 { log("收到不支持的音频编码 \(pkt.codec.rawValue) sub=0x\(String(pkt.sub, radix: 16)) \(pkt.payload.count)B（原始数据已保存）") }
            adpcm?.write(Data(pkt.payload))
            return
        }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        if codec == nil || codec != pkt.codec {
            codec = pkt.codec; rate = pkt.sampleRate; channels = pkt.channels
            decoder = RingDecoder(codec: pkt.codec)
            wav?.close()
            if !light { wav = try? WavWriter(url: dir.appendingPathComponent("ring.wav"), rate: rate, channels: channels) }
            log("音频格式：\(pkt.codec.rawValue) \(rate)Hz \(channels)ch，每包 \(pkt.payload.count)B = \(pkt.frames) 帧 = \(String(format: "%.1f", Double(pkt.frames) * 1000 / Double(rate)))ms")
        }
        framesPerPacket = max(1, pkt.frames)

        // New push-to-talk burst after >pttGap of silence (about 1 s without data means the burst ended).
        // A restarted stream (seq back to 0/1) is a new segment even if it follows quickly.
        let restarted = expectedSeq != nil && pkt.sequence <= 1 && (lastSeq ?? 0) > 1
        let newBurst = lastArrival <= 1 || restarted || MachClock.seconds(t &- lastArrival) > pttGap
        if newBurst {
            if lastArrival > 1 { onBurstEnd?(burstPackets) }
            bursts += 1; burstPackets = 0
            expectedSeq = nil; lastSeq = nil; decoder.reset()
            jitter?.resync()
            onBurstStart?()
            log("▶ 第 \(bursts) 段推流开始：首包 seq=\(pkt.sequence) sub=0x\(String(pkt.sub, radix: 16)) \(f.bytes.count)B")
        } else {
            winIntervals.append(MachClock.seconds(t &- lastArrival) * 1000)
        }

        var lostBefore = 0
        if let exp = expectedSeq {
            if pkt.sequence == lastSeq {
                duplicates += 1; return
            } else if pkt.sequence < exp {
                outOfOrder += 1; return     // late packet: its slot was already filled with silence
            } else if pkt.sequence > exp {
                lostBefore = pkt.sequence - exp
                if lostBefore > 200 { lostBefore = 0; decoder.reset() }  // treat as restart
                else {
                    lostPackets += lostBefore; winLost += lostBefore; gapEvents += 1
                    // Fade from the last decoded value to 0 (no click), then restart the predictor at 0.
                    let n = lostBefore * framesPerPacket
                    let (l, r) = decoder.lastSamples
                    var fill = [Int16](repeating: 0, count: n * channels)
                    let ramp = min(n, 80)
                    for k in 0..<ramp {
                        let g = 1 - Double(k + 1) / Double(ramp)
                        fill[k * channels] = Int16(Double(l) * g)
                        if channels == 2 { fill[k * 2 + 1] = Int16(Double(r) * g) }
                    }
                    appendSamples(fill)
                    decoder.resyncAfterGap()
                }
            }
        }
        expectedSeq = pkt.sequence + 1; lastSeq = pkt.sequence; lastArrival = t

        let d0 = MachClock.now()
        let pcm = decoder.decode(pkt.payload)
        if !light { decodeNs.append(MachClock.seconds(MachClock.now() - d0) * 1e9) }
        appendSamples(pcm)
        adpcm?.write(Data(pkt.payload))

        packets += 1; bytes += f.bytes.count; winPackets += 1; burstPackets += 1
        if !light {
        arrivals.append(t); seqs.append(pkt.sequence); sizes.append(f.bytes.count)
        packetEnd.append(streamIndex); burstOf.append(bursts)
        csv?.write(Data(String(format: "%d,%d,%.3f,%d,%d,%d,%d\n", packets - 1, pkt.sequence,
                              MachClock.seconds(t &- t0) * 1000, f.bytes.count, pcm.count / channels, lostBefore, bursts).utf8))
        }
    }

    private func appendSamples(_ s: [Int16]) {
        guard !s.isEmpty else { return }
        if !light { wav?.write(s) }
        let floats = s.map { Float($0) / 32768 }
        if !light { for i in stride(from: 0, to: floats.count, by: channels) { mono.append(floats[i]) } }
        streamIndex += Int64(s.count / channels)
        // The Z62 sends ~0.2 s of digital silence while its microphone starts up. Don't let it occupy
        // the playout buffer (it would only add latency); keep it in the WAV for analysis.
        if burstPackets < 20 && skipLeadingZeros && s.allSatisfy({ $0 == 0 }) { leadingZerosSkipped += s.count / channels; return }
        jitter?.write(floats)
    }

    /// Push-to-talk: the next packet starts a new segment.
    func forceNewBurst() { os_unfair_lock_lock(&lock); endBurst(); os_unfair_lock_unlock(&lock) }
    /// Arrival ticks of the first packet of each burst (1-based burst numbers).
    func burstStarts() -> [Int: UInt64] {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        var m = [Int: UInt64]()
        for (i, b) in burstOf.enumerated() where m[b] == nil { m[b] = arrivals[i] }
        return m
    }
    /// Caller holds `lock`.
    private func endBurst() {
        if lastArrival > 1 { onBurstEnd?(burstPackets) }
        lastArrival = 1          // forces a new burst on the next packet
        burstPackets = 0
    }

    /// Per-second monitor window.
    func takeWindow() -> (packets: Int, lost: Int, intervals: [Double]) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        let w = (winPackets, winLost, winIntervals)
        winPackets = 0; winLost = 0; winIntervals = []
        return w
    }

    var secondsSinceLastPacket: Double {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return lastArrival <= 1 ? .infinity : MachClock.seconds(MachClock.now() - lastArrival)
    }

    func close() {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        wav?.close(); try? raw?.close(); try? adpcm?.close(); try? csv?.close()
    }

    /// Snapshot for analysis.
    func timeline() -> (arrivals: [UInt64], seqs: [Int], sizes: [Int], ends: [Int64], bursts: [Int], mono: [Float], rate: Int, fpp: Int) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return (arrivals, seqs, sizes, packetEnd, burstOf, mono, rate, framesPerPacket)
    }
}

/// BLE-segment statistics from a capture timeline.
struct BLEStats {
    let json: [String: Any]
    let text: String
    /// Ring sample clock from seq vs. arrival over the longest burst (nil if too short).
    let fittedRate: Double?

    init(arrivals: [UInt64], seqs: [Int], sizes: [Int], bursts: [Int], fpp: Int, rate: Int, lost: Int, dup: Int, ooo: Int) {
        var intervals: [Double] = []
        var x: [Double] = [], y: [Double] = []
        var residuals: [Double] = []
        // Per-burst analysis so push-to-talk pauses do not pollute the interval stats.
        var i = 0
        let packetMs = Double(fpp) * 1000 / Double(rate)
        while i < arrivals.count {
            var j = i
            while j + 1 < arrivals.count && bursts[j + 1] == bursts[i] { j += 1 }
            if j > i {
                x = []; y = []
                for k in i...j {
                    if k > i { intervals.append(MachClock.seconds(arrivals[k] - arrivals[k - 1]) * 1000) }
                    x.append(Double(seqs[k] - seqs[i]) * packetMs); y.append(MachClock.seconds(arrivals[k] - arrivals[i]) * 1000)
                }
                let fit = linearFit(x, y)
                // Residual vs. ideal (drift-corrected) clock: how early/late each packet is.
                let r = zip(x, y).map { $1 - (fit.a + fit.b * $0) }
                let mn = r.min() ?? 0
                residuals += r.map { $0 - mn }
            }
            i = j + 1
        }
        // Longest burst -> sample clock.
        var best: (Int, Int) = (0, -1); var k0 = 0
        for k in 0...arrivals.count where k == arrivals.count || (k > 0 && bursts[k] != bursts[k - 1]) {
            if k - k0 > best.1 - best.0 + 1 { best = (k0, k - 1) }; k0 = k
        }
        if best.1 - best.0 >= 200 {
            let xs = (best.0...best.1).map { Double(seqs[$0]) }, ys = (best.0...best.1).map { MachClock.seconds(arrivals[$0]) }
            let slope = linearFit(xs, ys).b
            fittedRate = slope > 0 ? Double(fpp) / slope : nil
        } else { fittedRate = nil }
        let iv = Summary(intervals), res = Summary(residuals), sz = Summary(sizes.map(Double.init))
        let durationS = arrivals.count > 1 ? MachClock.seconds(arrivals.last! - arrivals.first!) : 0
        // Packets arriving <3 ms after the previous one share a BLE connection event.
        let sameEvent = intervals.filter { $0 < 3 }.count
        let eventGaps = intervals.filter { $0 >= 3 }
        json = ["packets": arrivals.count, "lostPackets": lost, "duplicates": dup, "outOfOrder": ooo,
                "notificationBytes": sz.json, "payloadFramesPerPacket": fpp, "audioMsPerPacket": packetMs,
                "intervalMs": iv.json, "lateness_vs_ideal_clock_ms": res.json,
                "packetsSharingConnectionEvent": sameEvent, "connectionEventGapMs": Summary(eventGaps).json,
                "durationS": durationS, "fittedSampleRateHz": fittedRate ?? 0]
        let lossPct = arrivals.isEmpty ? 0 : Double(lost) * 100 / Double(arrivals.count + lost)
        text = """
        BLE 段：\(arrivals.count) 包，丢 \(lost)（\(String(format: "%.2f", lossPct))%），重复 \(dup)，乱序 \(ooo)
          每包通知 \(String(format: "%.0f", sz.mean)) 字节，含 \(fpp) 帧 = \(String(format: "%.1f", packetMs)) ms 音频
          包间隔(ms) \(iv)
          相对理想时钟的迟到量(ms) \(res)   ← 抖动缓冲至少要盖住 P99~max
          同一连接事件内连发 \(sameEvent) 次；连接事件间隔(ms) \(Summary(eventGaps))
          戒指实际采样率（按包到达拟合）\(fittedRate.map { String(format: "%.1f Hz", $0) } ?? "样本不足")
        """
    }
}
