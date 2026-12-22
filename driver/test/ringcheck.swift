// ringcheck：检查 Chiplet Ring 虚拟声卡（不需要戒指）。
//
//   ringcheck list                       列出所有音频设备（含隐藏设备）和系统默认输入/输出
//   ringcheck loopback [选项]             往 Feed（输出）写测试音，从 Chiplet Ring（输入）读回来比对
//       --out-uid UID   写入的设备 UID（默认 ChipletRing_2_UID，即隐藏的 "Chiplet Ring Feed"）
//       --in-uid  UID   读取的设备 UID（默认 ChipletRing_UID，即 "Chiplet Ring"）
//       --buffer N      两个设备的 IO 缓冲帧数（默认不改）
//       --wav PATH      把写入/读回的信号存成 wav（2 声道：左=写入，右=读回）
//
// 编译：swiftc -O driver/test/ringcheck.swift -o driver/build/ringcheck
import CoreAudio
import Foundation

// MARK: - CoreAudio helpers

func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ initial: T) -> T? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var v = initial
    var size = UInt32(MemoryLayout<T>.size)
    let err = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
    return err == noErr ? v : nil
}

func str(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cf: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cf) == noErr, let s = cf?.takeRetainedValue() else { return "" }
    return s as String
}

func channels(_ id: AudioObjectID, input: Bool) -> Int {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                          mScope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
    return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
}

func deviceIDs() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / 4)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}

/// 用 UID 找设备；隐藏设备不在 kAudioHardwarePropertyDevices 里，只能这样找。
func deviceForUID(_ uid: String) -> AudioDeviceID? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cf = uid as CFString
    var id = AudioDeviceID(0)
    var size = UInt32(4)
    let err = withUnsafeMutablePointer(to: &cf) { p in
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), p, &size, &id)
    }
    return (err == noErr && id != kAudioObjectUnknown) ? id : nil
}

func describe(_ id: AudioDeviceID) -> String {
    let sr = prop(id, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(0)) ?? 0
    let hidden = prop(id, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0
    return String(format: "id=%-4d %-28@ uid=%-32@ in=%d out=%d %.0fHz%@", id, str(id, kAudioObjectPropertyName) as NSString,
                  str(id, kAudioDevicePropertyDeviceUID) as NSString, channels(id, input: true), channels(id, input: false), sr,
                  hidden != 0 ? " [隐藏]" : "")
}

func defaultDevice(_ sel: AudioObjectPropertySelector) -> AudioDeviceID {
    prop(AudioObjectID(kAudioObjectSystemObject), sel, kAudioObjectPropertyScopeGlobal, AudioDeviceID(0)) ?? 0
}

func list() {
    print("== 设备（kAudioHardwarePropertyDevices，各 App 看到的列表）==")
    for id in deviceIDs() { print(describe(id)) }
    print("== 用 UID 找隐藏设备 ==")
    for uid in ["ChipletRing_UID", "ChipletRing_2_UID", "BlackHole2ch_UID"] {
        if let id = deviceForUID(uid) { print(describe(id)) } else { print("(没有) \(uid)") }
    }
    print("== 系统默认 ==")
    print("默认输入:   " + describe(defaultDevice(kAudioHardwarePropertyDefaultInputDevice)))
    print("默认输出:   " + describe(defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)))
    print("系统提示音: " + describe(defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice)))
}

// MARK: - Loopback

let tbInfo: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
func hostToSec(_ h: UInt64) -> Double { Double(h) * Double(tbInfo.numer) / Double(tbInfo.denom) / 1e9 }

struct Block { let wall: UInt64; let tsHost: UInt64; let tsSample: Double; let start: Int; let count: Int }

final class Recorder {
    var lock = os_unfair_lock()
    var samples: [Float] = []
    var blocks: [Block] = []
    init(capacity: Int) { samples.reserveCapacity(capacity) }
}

final class Generator {
    let rate: Double
    let signal: [Float]
    var pos = 0
    let rec: Recorder
    init(rate: Double, rec: Recorder) {
        self.rate = rate; self.rec = rec
        var s: [Float] = []
        let lead = Int(rate * 0.3)                          // 0.3 s 静音
        s += [Float](repeating: 0, count: lead)
        for i in 0..<Int(rate * 1.0) {                      // 1 s 1 kHz 正弦，-6 dBFS
            s.append(0.5 * Float(sin(2 * Double.pi * 1000 * Double(i) / rate)))
        }
        s += [Float](repeating: 0, count: Int(rate * 0.2))
        let dur = 2.0, f0 = 50.0, f1 = 20000.0, k = log(f1 / f0)  // 2 s 对数扫频 50 Hz–20 kHz
        for i in 0..<Int(rate * dur) {
            let t = Double(i) / rate
            s.append(0.5 * Float(sin(2 * Double.pi * f0 * dur / k * (exp(t / dur * k) - 1))))
        }
        s += [Float](repeating: 0, count: Int(rate * 0.2))
        var rng = SystemRandomNumberGenerator()              // 1 s 白噪声（做互相关定位用）
        for _ in 0..<Int(rate * 1.0) { s.append(Float.random(in: -0.4...0.4, using: &rng)) }
        s += [Float](repeating: 0, count: Int(rate * 0.5))
        signal = s
    }
    var done: Bool { pos >= signal.count }
}

func loopback(outUID: String, inUID: String, bufferFrames: UInt32?, wavPath: String?) -> Int32 {
    guard let outID = deviceForUID(outUID) else { print("找不到输出设备 UID \(outUID)"); return 1 }
    guard let inID = deviceForUID(inUID) else { print("找不到输入设备 UID \(inUID)"); return 1 }
    print("写入: " + describe(outID))
    print("读取: " + describe(inID))
    if let running = prop(outID, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, UInt32(0)), running != 0 {
        print("注意：输出设备已经有别的程序在用，测试音会和它混在一起。")
    }
    if let b = bufferFrames {
        for id in [outID, inID] {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var v = b
            let e = AudioObjectSetPropertyData(id, &addr, 0, nil, 4, &v)
            if e != noErr { print("设置缓冲 \(b) 失败 \(e)") }
        }
    }
    let rate = prop(outID, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(0)) ?? 48000
    let inRate = prop(inID, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(0)) ?? 0
    guard rate == inRate else { print("两边采样率不同 \(rate) vs \(inRate)"); return 1 }
    for (name, id, input) in [("写入", outID, false), ("读取", inID, true)] {
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        let buf = prop(id, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0
        let lat = prop(id, kAudioDevicePropertyLatency, scope, UInt32(0)) ?? 0
        let safety = prop(id, kAudioDevicePropertySafetyOffset, scope, UInt32(0)) ?? 0
        print(String(format: "%@ 设备：IO 缓冲 %d 帧 (%.2f ms)，latency %d 帧，safety offset %d 帧", name, buf, Double(buf) / rate * 1000, lat, safety))
    }

    let outRec = Recorder(capacity: Int(rate * 8))
    let inRec = Recorder(capacity: Int(rate * 10))
    let gen = Generator(rate: rate, rec: outRec)
    let outCh = channels(outID, input: false)

    var outProc: AudioDeviceIOProcID?
    var inProc: AudioDeviceIOProcID?
    var st = AudioDeviceCreateIOProcIDWithBlock(&outProc, outID, nil) { _, _, _, outData, outTime in
        let wall = mach_absolute_time()
        let abl = UnsafeMutableAudioBufferListPointer(outData)
        guard let b0 = abl.first, let p0 = b0.mData?.assumingMemoryBound(to: Float.self) else { return }
        let nch = Int(b0.mNumberChannels)
        let frames = Int(b0.mDataByteSize) / 4 / max(nch, 1)
        os_unfair_lock_lock(&outRec.lock)
        let start = outRec.samples.count
        for f in 0..<frames {
            let v: Float = gen.pos < gen.signal.count ? gen.signal[gen.pos] : 0
            gen.pos += 1
            for c in 0..<nch { p0[f * nch + c] = v }
            outRec.samples.append(v)
        }
        outRec.blocks.append(Block(wall: wall, tsHost: outTime.pointee.mHostTime, tsSample: outTime.pointee.mSampleTime, start: start, count: frames))
        os_unfair_lock_unlock(&outRec.lock)
        for b in abl.dropFirst() { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
    }
    guard st == noErr, let op = outProc else { print("创建输出 IOProc 失败 \(st)"); return 1 }
    st = AudioDeviceCreateIOProcIDWithBlock(&inProc, inID, nil) { _, inData, inTime, _, _ in
        let wall = mach_absolute_time()
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        guard let b0 = abl.first, let p0 = b0.mData?.assumingMemoryBound(to: Float.self) else { return }
        let nch = Int(b0.mNumberChannels)
        let frames = Int(b0.mDataByteSize) / 4 / max(nch, 1)
        os_unfair_lock_lock(&inRec.lock)
        let start = inRec.samples.count
        for f in 0..<frames { inRec.samples.append(p0[f * nch]) }
        inRec.blocks.append(Block(wall: wall, tsHost: inTime.pointee.mHostTime, tsSample: inTime.pointee.mSampleTime, start: start, count: frames))
        os_unfair_lock_unlock(&inRec.lock)
    }
    guard st == noErr, let ip = inProc else { print("创建输入 IOProc 失败 \(st)"); return 1 }

    // 先开输入，确保读取端从头开始录
    st = AudioDeviceStart(inID, ip); guard st == noErr else { print("启动输入失败 \(st)"); return 1 }
    Thread.sleep(forTimeInterval: 0.3)
    st = AudioDeviceStart(outID, op); guard st == noErr else { print("启动输出失败 \(st)"); return 1 }
    while true {
        Thread.sleep(forTimeInterval: 0.1)
        os_unfair_lock_lock(&outRec.lock); let d = gen.done; os_unfair_lock_unlock(&outRec.lock)
        if d { break }
    }
    Thread.sleep(forTimeInterval: 0.5)
    AudioDeviceStop(outID, op); AudioDeviceStop(inID, ip)
    AudioDeviceDestroyIOProcID(outID, op); AudioDeviceDestroyIOProcID(inID, ip)
    print("输出通道 \(outCh)；写入 \(outRec.samples.count) 帧 / \(outRec.blocks.count) 块，读回 \(inRec.samples.count) 帧 / \(inRec.blocks.count) 块")

    // ---- 分析 ----
    let tx = outRec.samples, rx = inRec.samples
    let peakRx = rx.map(abs).max() ?? 0
    if peakRx == 0 {
        print("读回全是 0：要么驱动没把数据传过去，要么本进程没有麦克风权限（系统设置 > 隐私与安全性 > 麦克风）。")
        return 2
    }
    // 用第一个非零样本粗定位，再在 ±2000 帧内做互相关精确定位
    guard let txFirst = tx.firstIndex(where: { $0 != 0 }), let rxFirst = rx.firstIndex(where: { abs($0) > 1e-6 }) else { return 2 }
    let rough = rxFirst - txFirst
    var best = (lag: rough, score: -Double.infinity)
    let probeStart = txFirst, probeLen = min(Int(rate * 0.5), tx.count - txFirst)
    for lag in (rough - 2000)...(rough + 2000) {
        var acc = 0.0
        for i in stride(from: probeStart, to: probeStart + probeLen, by: 1) {
            let j = i + lag
            if j >= 0 && j < rx.count { acc += Double(tx[i]) * Double(rx[j]) }
        }
        if acc > best.score { best = (lag, acc) }
    }
    let lag = best.lag
    // 逐样本比对
    var maxDiff: Float = 0, sigE = 0.0, errE = 0.0, n = 0
    for i in txFirst..<tx.count {
        let j = i + lag
        guard j >= 0 && j < rx.count else { break }
        let d = rx[j] - tx[i]
        maxDiff = max(maxDiff, abs(d)); sigE += Double(tx[i] * tx[i]); errE += Double(d * d); n += 1
    }
    let snr = errE == 0 ? Double.infinity : 10 * log10(sigE / errE)
    print(String(format: "样本对齐：读回流比写入流晚 %d 个样本位置（相对各自录音起点，含输入先开的 0.3 s，不是延迟）", lag))
    print(String(format: "逐样本比对 %d 个样本：最大差值 %.3g，信噪比 %@ dB，%@", n, maxDiff, snr.isInfinite ? "∞" : String(format: "%.1f", snr),
                 maxDiff < 1e-6 ? "完全一致（bit-exact）" : "不一致"))

    // 延迟：同一个样本，写入回调开始的时刻 → 读取回调拿到它的时刻
    func blockOf(_ blocks: [Block], _ idx: Int) -> Block? {
        var lo = 0, hi = blocks.count - 1
        while lo <= hi { let m = (lo + hi) / 2; let b = blocks[m]
            if idx < b.start { hi = m - 1 } else if idx >= b.start + b.count { lo = m + 1 } else { return b } }
        return nil
    }
    var wallLat: [Double] = [], tsLat: [Double] = []
    for i in stride(from: txFirst, to: tx.count - Int(rate * 0.5), by: 64) {
        guard let ob = blockOf(outRec.blocks, i), let ib = blockOf(inRec.blocks, i + lag) else { continue }
        wallLat.append(hostToSec(ib.wall) - hostToSec(ob.wall))
        // 时间戳口径：样本的"播放时刻" vs "采集时刻"
        let outT = hostToSec(ob.tsHost) + Double(i - ob.start) / rate
        let inT = hostToSec(ib.tsHost) + Double(i + lag - ib.start) / rate
        tsLat.append(inT - outT)
    }
    func stats(_ a: [Double]) -> String {
        let s = a.sorted(); guard !s.isEmpty else { return "无" }
        return String(format: "中位 %.2f ms，最小 %.2f ms，最大 %.2f ms（%d 个点）", s[s.count / 2] * 1000, s.first! * 1000, s.last! * 1000, s.count)
    }
    print("实际延迟（写入回调交出数据 → 读取回调收到同一样本，墙钟）：" + stats(wallLat))
    print("时间戳延迟（输出时间戳 → 输入时间戳，CoreAudio 口径）：     " + stats(tsLat))

    if let path = wavPath { writeWav(path, rate: rate, l: tx, r: rx, lag: lag); print("已写 \(path)") }
    return maxDiff < 1e-6 ? 0 : 3
}

func writeWav(_ path: String, rate: Double, l: [Float], r: [Float], lag: Int) {
    let n = l.count
    var d = Data()
    func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
    d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + n * 8)); d.append("WAVEfmt ".data(using: .ascii)!)
    u32(16); u16(3); u16(2); u32(UInt32(rate)); u32(UInt32(rate) * 8); u16(8); u16(32)
    d.append("data".data(using: .ascii)!); u32(UInt32(n * 8))
    for i in 0..<n {
        var a = l[i], b: Float = (i + lag >= 0 && i + lag < r.count) ? r[i + lag] : 0
        d.append(Data(bytes: &a, count: 4)); d.append(Data(bytes: &b, count: 4))
    }
    try? d.write(to: URL(fileURLWithPath: path))
}

// MARK: - main

var args = Array(CommandLine.arguments.dropFirst())
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
switch args.first {
case "list": list()
case "loopback":
    exit(loopback(outUID: opt("--out-uid") ?? "ChipletRing_2_UID", inUID: opt("--in-uid") ?? "ChipletRing_UID",
                  bufferFrames: opt("--buffer").flatMap(UInt32.init), wavPath: opt("--wav")))
default:
    print("用法: ringcheck list | ringcheck loopback [--out-uid UID] [--in-uid UID] [--buffer N] [--wav PATH]")
    exit(1)
}
