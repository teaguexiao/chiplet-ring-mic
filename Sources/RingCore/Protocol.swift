import Foundation

/// Chiplet Ring (BraveChip BCL) private GATT protocol.
///
/// Field layouts are interoperability observations: what the ring sends and accepts over BLE,
/// checked on a BCL603 / firmware 6.0.1.8Z62 ring. Not an official specification.
/// Frame: `[0x00, frame/random, cmd, subcmd, payload...]`, little endian, no checksum.
public enum RingGATT {
    public static let service = "BAE80001-4F05-4503-8E65-3AF1F7329D1F"
    /// Write (app -> ring).
    public static let tx = "BAE80010-4F05-4503-8E65-3AF1F7329D1F"
    /// Notify (ring -> app).
    public static let rx = "BAE80011-4F05-4503-8E65-3AF1F7329D1F"
}

public enum RingCmd {
    public static let version: UInt8 = 0x11   // sub 0 firmware, sub 1 hardware (UTF-8 at offset 4)
    public static let battery: UInt8 = 0x12   // sub 0 query, sub 2 push
    public static let audio: UInt8 = 0x71     // see AudioSub
    public static let hid: UInt8 = 0x85       // sub 1 set, sub 2 get, sub 3 get function code
    public static let key: UInt8 = 0x61       // sub 0 push: [key] 0 long press, 1 single, 2 double, 3 triple, 4-7 swipes
}

public enum AudioSub {
    /// Start / stop streaming: payload [1]=start, [0]=stop.
    /// On Z62 start is acked with a 5-byte frame, stop has no reply; audio arrives as sub 0x08.
    public static let controlADPCM: UInt8 = 0x01
    /// Sent with [1] before ring-initiated (touch) streaming so the ring pushes its audio to us.
    public static let pushInfo: UInt8 = 0x02
    /// Query the streaming state (`ringmic info` prints the raw reply).
    public static let getControl: UInt8 = 0x03
    /// Ring-initiated (double-tap, HID touch=4) stream finished.
    public static let touchFinish: UInt8 = 0x04
    public static let imaMono: UInt8 = 0x08
    public static let imaStereo: UInt8 = 0x09
    /// Packets with a self-describing header (type, rate, bits, encoding). Not seen on Z62; parsed best-effort.
    public static let transmission: UInt8 = 0x0A
}

public struct RingFrame: CustomStringConvertible {
    public let bytes: [UInt8]
    public var frame: UInt8 { bytes[1] }
    public var cmd: UInt8 { bytes[2] }
    public var sub: UInt8 { bytes[3] }

    public init?(_ data: Data) {
        let b = Array(data)
        guard b.count >= 4, b[0] == 0 else { return nil }
        bytes = b
    }

    public static func request(frame: UInt8, cmd: UInt8, sub: UInt8, payload: [UInt8] = []) -> Data {
        Data([0, frame, cmd, sub] + payload)
    }

    public func u(_ offset: Int, _ length: Int) -> Int? {
        guard offset >= 0, length > 0, length <= 8, offset + length <= bytes.count else { return nil }
        return (0..<length).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) }
    }

    public func text(_ offset: Int) -> String? {
        guard offset < bytes.count else { return nil }
        return String(bytes: bytes[offset...].prefix { $0 != 0 }, encoding: .utf8)
    }

    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }
    public var description: String { hex }
}

public enum AudioCodec: String {
    case imaMono = "IMA-ADPCM mono"
    case imaStereo = "IMA-ADPCM stereo"
    case yma = "other ADPCM variant (not supported)"
    case pcm16 = "PCM s16le"
    case opus = "Opus (not supported)"
    case unknown

    public var supported: Bool { self == .imaMono || self == .imaStereo || self == .pcm16 }
}

public struct AudioPacket {
    public let sub: UInt8
    public let sequence: Int
    public let payload: [UInt8]
    public let codec: AudioCodec
    public let sampleRate: Int
    public let channels: Int

    /// PCM samples (per channel) represented by this packet.
    public var frames: Int {
        switch codec {
        case .imaMono: return payload.count * 2
        case .imaStereo: return payload.count          // 2 nibbles/byte, 2 channels
        case .pcm16: return payload.count / (2 * channels)
        default: return 0
        }
    }

    /// Returns nil for non-audio frames (acks etc.).
    public init?(_ f: RingFrame) {
        guard f.cmd == RingCmd.audio else { return nil }
        switch f.sub {
        case AudioSub.controlADPCM, AudioSub.imaMono, AudioSub.imaStereo:
            // [0,f,71,sub,len(2),seq(4),data(len)]
            guard f.bytes.count > 10, let len = f.u(4, 2), let seq = f.u(6, 4), len == f.bytes.count - 10 else { return nil }
            sub = f.sub; sequence = seq; payload = Array(f.bytes[10...])
            switch f.sub {
            case AudioSub.imaMono: codec = .imaMono; sampleRate = 8000; channels = 1
            case AudioSub.imaStereo: codec = .imaStereo; sampleRate = 16000; channels = 2
            default: codec = .yma; sampleRate = 8000; channels = 1
            }
        case AudioSub.transmission:
            // [0,f,71,0a,type(1=mono,2=stereo),fs,bits,enc(1 yma,2 ima,3 opus,4 pcm),packnum(2),data...]
            guard f.bytes.count > 10 else { return nil }
            sub = f.sub
            let type = Int(f.bytes[4]), fsCode = Int(f.bytes[5]), enc = Int(f.bytes[7])
            channels = type == 2 ? 2 : 1
            // fs code is not documented; 1 -> 8 kHz, 2 -> 16 kHz is our best guess, raw value kept in logs.
            sampleRate = fsCode == 2 || fsCode == 16 ? 16000 : 8000
            sequence = f.u(8, 2) ?? 0
            payload = Array(f.bytes[10...])
            switch enc {
            case 1: codec = .yma
            case 2: codec = channels == 2 ? .imaStereo : .imaMono
            case 3: codec = .opus
            case 4: codec = .pcm16
            default: codec = .unknown
            }
        default:
            return nil
        }
    }
}

/// Key push (0x61 0x00 [key]): touch gestures recognised by the ring.
public enum RingKey {
    public static func name(_ k: Int) -> String {
        ["长按", "单击", "双击", "三击", "上滑", "下滑", "左滑", "右滑"].indices.contains(k)
            ? ["长按", "单击", "双击", "三击", "上滑", "下滑", "左滑", "右滑"][k] : "未知(\(k))"
    }
}

/// Battery value: 0-100 %; values above 100 are status codes (101 charging, 102 full).
public enum RingBattery {
    public static func describe(_ v: Int) -> String { v == 101 ? "充电中" : v == 102 ? "充满" : (0...100).contains(v) ? "\(v)%" : "未知(\(v))" }
}

/// Commands this project must never send (data loss, factory reset, ship mode, reboot, identity rewrite,
/// or advancing the health-sync cursor). `RingLink.command` refuses them.
public enum RingDangerous {
    public static let blocked: [(UInt8, UInt8)] = [(0xA0, 0x00), (0xA0, 0x01), (0xA0, 0x02), (0x37, 0x02), (0x37, 0x03),
                                                    (0x36, 0x13), (0xF2, 0x05), (0xF2, 0x09), (0xF2, 0x45)]
    public static func isBlocked(_ cmd: UInt8, _ sub: UInt8) -> Bool { blocked.contains { $0.0 == cmd && $0.1 == sub } }
}

/// Touch / gesture mode query (0x85 0x02) reply: [touchMode, gestureMode, system].
public struct HIDMode: CustomStringConvertible {
    public let touch: Int, gesture: Int, system: Int
    public init?(_ f: RingFrame) {
        guard f.cmd == RingCmd.hid, f.sub == 2, f.bytes.count >= 7 else { return nil }
        touch = Int(f.bytes[4]); gesture = Int(f.bytes[5]); system = Int(f.bytes[6])
    }
    public static func touchName(_ v: Int) -> String {
        ["刷视频", "拍照", "音乐", "PPT", "上传实时音频"].indices.contains(v)
            ? ["刷视频", "拍照", "音乐", "PPT", "上传实时音频"][v] : (v == 255 ? "关闭" : "未知")
    }
    public var description: String { "touch=\(touch)(\(Self.touchName(touch))) gesture=\(gesture) system=\(system)" }
}

/// Supported-function query (0x85 0x03) reply: 17 bytes at offset 4; [0]=HID supported,
/// [1]=touch bitmap (bit0 photo, bit1 video, bit2 music, bit4 audio upload), [9]=gesture bitmap.
public struct HIDCode: CustomStringConvertible {
    public let raw: [UInt8]
    public init?(_ f: RingFrame) {
        guard f.cmd == RingCmd.hid, f.sub == 3, f.bytes.count >= 4 + 10 else { return nil }
        raw = Array(f.bytes[4...])
    }
    public var hidSupported: Bool { raw[0] == 1 }
    public var touchBits: UInt8 { raw[1] }
    public var gestureBits: UInt8 { raw[9] }
    public var touchPhoto: Bool { touchBits & 0x01 != 0 }
    public var touchVideo: Bool { touchBits & 0x02 != 0 }
    public var touchMusic: Bool { touchBits & 0x04 != 0 }
    public var touchPPT: Bool { touchBits & 0x08 != 0 }
    public var isTouchAudioUploadSupported: Bool { touchBits & 0x10 != 0 }
    public var description: String {
        String(format: "hid=%@ touchBits=0x%02x(photo=%d video=%d music=%d ppt?=%d audioUpload=%d) gestureBits=0x%02x raw=%@",
               hidSupported ? "yes" : "no", touchBits, touchPhoto ? 1 : 0, touchVideo ? 1 : 0, touchMusic ? 1 : 0,
               touchPPT ? 1 : 0, isTouchAudioUploadSupported ? 1 : 0, gestureBits,
               raw.map { String(format: "%02x", $0) }.joined())
    }
}

public enum RingCommands {
    /// Set touch / gesture mode (0x85 0x01) payload: [1, touch, gesture, system, model(20), h(2), w(2)].
    public static func setHID(touch: Int, gesture: Int, system: Int, model: String = "Mac",
                              height: Int = 1080, width: Int = 1920) -> [UInt8] {
        var p: [UInt8] = [UInt8(truncatingIfNeeded: touch), UInt8(truncatingIfNeeded: gesture), UInt8(truncatingIfNeeded: system)]
        var name = Array(model.utf8.prefix(20)); name += [UInt8](repeating: 0, count: 20 - name.count)
        p += name
        p += [UInt8(height & 0xff), UInt8((height >> 8) & 0xff), UInt8(width & 0xff), UInt8((width >> 8) & 0xff)]
        return p
    }
}

/// Ring advertisement matcher (the 603 advertises HID 0x1812 and
/// manufacturer bytes `11 ff` + reversed MAC, often with no local name).
public struct RingAdvertisement {
    public let name: String
    public let mac: String
    public init?(localName: String?, cachedName: String?, services: [String], manufacturer: Data?) {
        let name = [localName, cachedName].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        let services = services.map { $0.uppercased() }
        let bytes = Array(manufacturer ?? Data())
        var mac = ""
        if bytes.count == 8, bytes[0] == 0x11, bytes[1] == 0xff {
            let address = Array(bytes[2...].reversed())
            if address.contains(where: { $0 != 0 }) && address.contains(where: { $0 != 0xff }) {
                mac = address.map { String(format: "%02X", $0) }.joined(separator: ":")
            }
        }
        let hid = services.contains("1812") || services.contains("00001812-0000-1000-8000-00805F9B34FB")
        guard services.contains(RingGATT.service) || name.uppercased().hasPrefix("BCL") || (hid && !mac.isEmpty) else { return nil }
        self.name = name.isEmpty ? "ChipletRing" : name
        self.mac = mac
    }
}
