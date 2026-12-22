import Foundation
import RingCore

struct ChirpConfig {
    var count = 15
    var interval = 1.0
    var gain: Float = 0.6
    static let f0 = 400.0, f1 = 3200.0, duration = 0.12
}

/// Matches each emitted chirp in the Mac-mic reference and in the ring stream.
/// Times are mach host seconds. For the ring, two timelines are evaluated:
///  - arrival:  sample i at the arrival time of its packet, minus the samples after it in that
///              packet (= "available on the Mac"; equals capture->arrival of the packet's last sample)
///  - playout:  sample i at the host time it was handed to the output device + device latency
func analyzeLatency(session: AudioSession, mic: MacReference, chirpTimes: [UInt64], consumes: [JitterBuffer.Consume],
                    player: RingPlayer, dir: URL, loopback: MacReference? = nil) -> [String: Any] {
    let tl = session.timeline()
    let snap = mic.snapshot()
    let ringRate = Double(tl.rate)
    let micTpl = Chirp.make(rate: mic.rate, f0: ChirpConfig.f0, f1: ChirpConfig.f1, duration: ChirpConfig.duration)
    let ringTpl = Chirp.make(rate: ringRate, f0: ChirpConfig.f0, f1: ChirpConfig.f1, duration: ChirpConfig.duration)
    let outLat = player.outputLatency
    let outDev = player.device?.latency(input: false)

    func arrivalTime(_ i: Double) -> Double? {
        guard !tl.ends.isEmpty else { return nil }
        var lo = 0, hi = tl.ends.count - 1, p = -1
        while lo <= hi { let m = (lo + hi) / 2; if Double(tl.ends[m]) > i { p = m; hi = m - 1 } else { lo = m + 1 } }
        guard p >= 0 else { return nil }
        return MachClock.seconds(tl.arrivals[p]) - (Double(tl.ends[p]) - 1 - i) / ringRate
    }
    var usedHost = 0, usedCall = 0
    func playoutTime(_ i: Double) -> Double? {
        var lo = 0, hi = consumes.count - 1, c = -1
        while lo <= hi { let m = (lo + hi) / 2; if consumes[m].start <= i { c = m; lo = m + 1 } else { hi = m - 1 } }
        guard c >= 0, i < consumes[c].start + Double(consumes[c].count) * consumes[c].ratio + 1 else { return nil }
        let e = consumes[c]
        let base: Double
        if e.hostTime != 0 { base = MachClock.seconds(e.hostTime); usedHost += 1 }
        else { base = MachClock.seconds(e.callTime) + (outDev?.buffer ?? 0) + (outDev?.safety ?? 0); usedCall += 1 }
        return base + (i - e.start) / (ringRate * e.ratio) + outLat
    }
    // Index range of ring stream samples whose arrival lies inside [t0, t1].
    func ringRange(_ t0: Double, _ t1: Double) -> (Int, Int)? {
        var a: Int?, b: Int?
        for p in 0..<tl.arrivals.count {
            let t = MachClock.seconds(tl.arrivals[p])
            if a == nil && t >= t0 { a = p == 0 ? 0 : Int(tl.ends[p - 1]) }
            if t <= t1 { b = Int(tl.ends[p]) }
        }
        guard let s = a, let e = b, e > s else { return nil }
        return (s, e)
    }

    // First stream index whose arrival-timeline time is >= t (capture cannot precede emission).
    func ringIndex(atArrival t: Double) -> Int? {
        guard let first = tl.ends.first else { return nil }
        var lo = 0, hi = Int(tl.ends.last!) - 1
        guard hi > lo, let tl0 = arrivalTime(Double(lo)), tl0 < t else { return first > 0 ? 0 : nil }
        while lo < hi { let m = (lo + hi) / 2; if (arrivalTime(Double(m)) ?? 0) < t { lo = m + 1 } else { hi = m } }
        return lo
    }
    let lbSnap = loopback?.snapshot()
    let lbTpl = loopback.map { Chirp.make(rate: $0.rate, f0: ChirpConfig.f0, f1: ChirpConfig.f1, duration: ChirpConfig.duration) }
    var loopLags: [Double] = []
    var rows: [[String: Any]] = []
    var arrivalLags: [Double] = [], playoutLags: [Double] = [], macLoop: [Double] = [], residence: [Double] = []
    guard let firstBlock = snap.blocks.first else { return ["error": "mic recorded nothing"] }
    let micT0 = MachClock.seconds(firstBlock.host)
    for (k, st) in chirpTimes.enumerated() {
        let s = MachClock.seconds(st)
        var row: [String: Any] = ["chirp": k]
        let mi0 = Int((s - 0.05 - micT0) * mic.rate), mi1 = Int((s + 0.5 - micT0) * mic.rate)
        guard let mh = Chirp.detect(snap.samples, template: micTpl, from: mi0, to: mi1), mh.score > 0.25,
              let tm = MacReference.time(of: mh.index, blocks: snap.blocks, rate: mic.rate) else {
            row["error"] = "mic miss"; rows.append(row); continue
        }
        row["micScore"] = mh.score; row["macSpeakerToMicMs"] = (tm - s) * 1000; macLoop.append((tm - s) * 1000)
        // The ring copy must arrive after emission and before the next chirp could be confused with it.
        let next = k + 1 < chirpTimes.count ? MachClock.seconds(chirpTimes[k + 1]) : s + 2
        guard let (r0, r1) = ringRange(s, min(s + 0.9, next + 0.0) + ChirpConfig.duration),
              let rh = Chirp.detect(tl.mono, template: ringTpl, from: max(r0, ringIndex(atArrival: s) ?? r0), to: r1), rh.score > 0.2,
              let ta = arrivalTime(rh.index) else {
            row["error"] = "ring miss"; rows.append(row); continue
        }
        row["ringScore"] = rh.score
        let la = (ta - tm) * 1000
        row["arrivalLagMs"] = la; arrivalLags.append(la)
        if let tp = playoutTime(rh.index) {
            let lp = (tp - tm) * 1000
            row["playoutLagMs"] = lp; playoutLags.append(lp)
            residence.append((tp - outLat - ta) * 1000)
        }
        // What another app reading BlackHole's input actually sees.
        if let lb = loopback, let lbT0 = lbSnap?.blocks.first.map({ MachClock.seconds($0.host) }) {
            let li0 = Int((s - lbT0) * lb.rate), li1 = Int((s + 1.2 - lbT0) * lb.rate)
            if let h = Chirp.detect(lbSnap!.samples, template: lbTpl!, from: li0, to: li1), h.score > 0.2,
               let tl2 = MacReference.time(of: h.index, blocks: lbSnap!.blocks, rate: lb.rate) {
                let l = (tl2 - tm) * 1000
                row["loopbackLagMs"] = l; row["loopbackScore"] = h.score; loopLags.append(l)
            }
        }
        rows.append(row)
    }
    let decode = Summary(session.decodeNs.map { $0 / 1000 })
    let packetMs = Double(tl.fpp) * 1000 / ringRate
    let a = Summary(arrivalLags), p = Summary(playoutLags), m = Summary(macLoop), r = Summary(residence)
    let ble = BLEStats(arrivals: tl.arrivals, seqs: tl.seqs, sizes: tl.sizes, bursts: tl.bursts, fpp: tl.fpp, rate: tl.rate,
                       lost: session.lostPackets, dup: session.duplicates, ooo: session.outOfOrder)
    let result: [String: Any] = [
        "chirps": rows,
        "detected": arrivalLags.count, "emitted": chirpTimes.count,
        "arrivalLagMs": a.json, "playoutLagMs": p.json, "macSpeakerToMicMs": m.json,
        "bufferResidenceMs": r.json,
        "loopbackLagMs": Summary(loopLags).json, "loopbackDevice": loopback?.inputDevice?.name ?? "",
        "decodeMicrosPerPacket": decode.json,
        "packetAudioMs": packetMs,
        "outputDevice": player.outputLatencyDetail,
        "outputLatencyAddedMs": outLat * 1000,
        "playoutTimestampSource": ["hostTime": usedHost, "renderCallEstimate": usedCall],
        "jitterTargetMs": Double(player.buffer.targetFrames) * 1000 / ringRate,
        "underruns": player.buffer.underruns, "finalMarginMs": player.buffer.marginMs, "adaptive": player.buffer.adaptive, "droppedFrames": player.buffer.dropped,
        "micDevice": mic.inputDevice?.name ?? "?", "micRate": mic.rate,
        "ble": ble.json,
    ]
    print(ble.text)
    print("""
    端到端（\(arrivalLags.count)/\(chirpTimes.count) 个扫频被戒指和 Mac 麦克风同时检出）：
      戒指→Mac 可用（以包内最后样本计）(ms) \(a)
      戒指→输出设备播出 端到端(ms)         \(p)
      其中 抖动缓冲+重采样驻留(ms)         \(r)
      别的 App 从 \(loopback?.inputDevice?.name ?? "（未启用回采）") 读到(ms) \(Summary(loopLags))
      输出设备延迟加算 \(String(format: "%.2f", outLat * 1000)) ms：\(player.outputLatencyDetail)
      解码耗时(µs/包) \(decode)
      参考：Mac 扬声器→Mac 麦克风(ms)      \(m)
    """)
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: dir.appendingPathComponent("latency.json"))
        if arrivalLags.count > 0 {
            let last: [String: Any] = ["arrivalLagMeanMs": a.mean, "arrivalLagP95Ms": a.p95, "dir": dir.lastPathComponent]
            try? JSONSerialization.data(withJSONObject: last).write(to: capturesRoot().appendingPathComponent("last-latency.json"))
        }
    }
    return result
}

func capturesRoot() -> URL {
    let env = ProcessInfo.processInfo.environment["RINGMIC_CAPTURES"]
    let u = URL(fileURLWithPath: env ?? FileManager.default.currentDirectoryPath).appendingPathComponent(env == nil ? "captures" : "")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

func lastMeasuredArrivalLag() -> Double? {
    guard let d = try? Data(contentsOf: capturesRoot().appendingPathComponent("last-latency.json")),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return j["arrivalLagMeanMs"] as? Double
}
