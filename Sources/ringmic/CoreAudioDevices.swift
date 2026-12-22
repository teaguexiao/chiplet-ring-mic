import CoreAudio
import Foundation

struct AudioDevice {
    let id: AudioDeviceID
    let name: String
    let uid: String
    let inputChannels: Int
    let outputChannels: Int
    let sampleRate: Double

    /// Presentation latency of the device in the given scope, in seconds
    /// (kAudioDevicePropertyLatency + safety offset + stream latency; buffer size separately).
    func latency(input: Bool) -> (device: Double, safety: Double, stream: Double, buffer: Double) {
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        let lat = Double(uint32(kAudioDevicePropertyLatency, scope) ?? 0)
        let safety = Double(uint32(kAudioDevicePropertySafetyOffset, scope) ?? 0)
        let buf = Double(uint32(kAudioDevicePropertyBufferFrameSize, scope) ?? 0)
        var streamLat = 0.0
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        if AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size >= 4 {
            var streams = [AudioStreamID](repeating: 0, count: Int(size) / 4)
            if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &streams) == noErr, let s = streams.first {
                var a2 = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyLatency, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                var v: UInt32 = 0, sz = UInt32(4)
                if AudioObjectGetPropertyData(s, &a2, 0, nil, &sz, &v) == noErr { streamLat = Double(v) }
            }
        }
        let sr = sampleRate > 0 ? sampleRate : 48000
        return (lat / sr, safety / sr, streamLat / sr, buf / sr)
    }

    private func uint32(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0, size = UInt32(4)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }

    func setBufferFrames(_ frames: UInt32) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = frames
        return AudioObjectSetPropertyData(id, &addr, 0, nil, 4, &v) == noErr
    }

    static func all() -> [AudioDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(make)
    }

    static func make(_ id: AudioDeviceID) -> AudioDevice? {
        func str(_ sel: AudioObjectPropertySelector) -> String {
            var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var cf: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &cf) == noErr, let s = cf?.takeRetainedValue() else { return "" }
            return s as String
        }
        func channels(_ scope: AudioObjectPropertyScope) -> Int {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
            defer { raw.deallocate() }
            guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
            let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            return list.reduce(0) { $0 + Int($1.mNumberChannels) }
        }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var sr: Float64 = 0, size = UInt32(8)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &sr)
        return AudioDevice(id: id, name: str(kAudioObjectPropertyName), uid: str(kAudioDevicePropertyDeviceUID),
                           inputChannels: channels(kAudioObjectPropertyScopeInput),
                           outputChannels: channels(kAudioObjectPropertyScopeOutput), sampleRate: sr)
    }

    static func defaultDevice(input: Bool) -> AudioDevice? {
        var addr = AudioObjectPropertyAddress(mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0), size = UInt32(4)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
        return make(id)
    }

    /// Hidden devices (e.g. "Chiplet Ring Feed") are not in kAudioHardwarePropertyDevices; resolve them by UID.
    static func forUID(_ uid: String) -> AudioDevice? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf = uid as CFString
        var id = AudioDeviceID(0), size = UInt32(4)
        let err = withUnsafeMutablePointer(to: &cf) { p in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), p, &size, &id)
        }
        return err == noErr && id != kAudioObjectUnknown ? make(id) : nil
    }

    static let chipletFeedUID = "ChipletRing_2_UID"   // hidden, output only: ringmic writes here
    static let chipletMicUID = "ChipletRing_UID"      // visible, input only: other apps pick "Chiplet Ring"

    static func find(_ query: String, output: Bool) -> AudioDevice? {
        if let d = forUID(query), output ? d.outputChannels > 0 : d.inputChannels > 0 { return d }
        return all().first { ($0.name.localizedCaseInsensitiveContains(query) || $0.uid == query) && (output ? $0.outputChannels > 0 : $0.inputChannels > 0) }
    }
}
