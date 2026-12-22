import CoreAudio
import Foundation

/// Read-only CoreAudio observation helpers (no device / default changes).
enum AudioWatch {
    static func u32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0, size = UInt32(4)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }
    static func isRunningSomewhere(_ dev: AudioDeviceID) -> Bool { (u32(dev, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0 }

    struct Proc { let pid: Int32; let bundle: String; let input: Bool; let output: Bool }
    /// macOS 14+: per-process audio activity (kAudioHardwarePropertyProcessObjectList).
    static func processes() -> [Proc] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.map { id in
            var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var pid: Int32 = 0, s = UInt32(4)
            AudioObjectGetPropertyData(id, &a, 0, nil, &s, &pid)
            a.mSelector = kAudioProcessPropertyBundleID
            var cf: Unmanaged<CFString>?; s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let bundle = AudioObjectGetPropertyData(id, &a, 0, nil, &s, &cf) == noErr ? (cf?.takeRetainedValue() as String? ?? "") : ""
            return Proc(pid: pid, bundle: bundle, input: (u32(id, kAudioProcessPropertyIsRunningInput) ?? 0) != 0,
                        output: (u32(id, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0)
        }
    }
}

/// `ringmic audiowatch [--seconds N]`: prints Chiplet Ring / Feed running state and input-using processes on change.
func cmdAudioWatch() {
    let mic = AudioDevice.forUID(AudioDevice.chipletMicUID), feed = AudioDevice.forUID(AudioDevice.chipletFeedUID)
    print("Chiplet Ring 输入: \(mic.map { "id=\($0.id)" } ?? "没有")  Feed: \(feed.map { "id=\($0.id)" } ?? "没有")")
    let end = Date().addingTimeInterval(num("seconds", 10))
    var last = ""
    while Date() < end {
        let m = mic.map { AudioWatch.isRunningSomewhere($0.id) } ?? false
        let f = feed.map { AudioWatch.isRunningSomewhere($0.id) } ?? false
        let ins = AudioWatch.processes().filter { $0.input }.map { "\($0.bundle.isEmpty ? "pid\($0.pid)" : $0.bundle)" }.sorted()
        let fb = feed.map { AudioWatch.u32($0.id, kAudioDevicePropertyBufferFrameSize) ?? 0 } ?? 0
        let mb = mic.map { AudioWatch.u32($0.id, kAudioDevicePropertyBufferFrameSize) ?? 0 } ?? 0
        let line = "Chiplet Ring 在用=\(m) 缓冲\(mb)帧  Feed 在用=\(f) 缓冲\(fb)帧  正在用输入的进程: \(ins.joined(separator: ", "))"
        if line != last { let df = DateFormatter(); df.dateFormat = "HH:mm:ss.SSS"; print("\(df.string(from: Date())) \(line)"); last = line }
        usleep(100_000)
    }
}
