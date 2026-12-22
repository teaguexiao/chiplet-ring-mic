import XCTest
@testable import RingCore

final class RingCoreTests: XCTestCase {
    func hex(_ s: String) -> [UInt8] {
        var out = [UInt8](); var i = s.startIndex
        while i < s.endIndex { let j = s.index(i, offsetBy: 2); out.append(UInt8(s[i..<j], radix: 16)!); i = j }
        return out
    }
    func pcmBytes(_ s: [Int16]) -> [UInt8] { s.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] } }

    /// Reference: an independent textbook IMA-ADPCM decoder (tools/gen_ima_reference.py) over every byte value
    /// plus a continuation packet. Synthetic input only.
    func testDecoderMatchesReference() throws {
        let url = Bundle.module.url(forResource: "ima-reference", withExtension: "json", subdirectory: "Fixtures")!
        let oracle = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: String]
        let input = hex(oracle["input"]!)
        XCTAssertEqual(input.count, 260)
        for (mode, codec) in [("mono", AudioCodec.imaMono), ("stereo", AudioCodec.imaStereo)] {
            var d = RingDecoder(codec: codec)
            let pcm = d.decode(Array(input.prefix(256))) + d.decode(Array(input.suffix(4)))
            XCTAssertEqual(pcmBytes(pcm), hex(oracle[mode]!), mode)
        }
    }

    func testAudioPacketParsing() {
        // [0, frame, 71, 08, len=4, seq=7, data]
        let f = RingFrame(Data(hex("0005710804000700000012345678")))!
        let p = AudioPacket(f)!
        XCTAssertEqual(p.codec, .imaMono); XCTAssertEqual(p.sequence, 7); XCTAssertEqual(p.payload, [0x12, 0x34, 0x56, 0x78])
        XCTAssertEqual(p.frames, 8)
        XCTAssertNil(AudioPacket(RingFrame(Data(hex("0009710101")))!))   // start ack is not audio
    }

    func testCommands() {
        XCTAssertEqual(Array(RingFrame.request(frame: 9, cmd: 0x71, sub: 1, payload: [1])), hex("0009710101"))
        let p = RingCommands.setHID(touch: 4, gesture: 255, system: 1, model: "Mac", height: 1080, width: 1920)
        XCTAssertEqual(p.count, 27)
        XCTAssertEqual(Array(p.prefix(6)), [4, 255, 1, 0x4d, 0x61, 0x63])
        XCTAssertEqual(Array(p.suffix(4)), [0x38, 0x04, 0x80, 0x07])
    }

    func testHIDCode() {
        var b: [UInt8] = [0, 1, 0x85, 3, 1, 0x17] + [UInt8](repeating: 0, count: 15)
        b[13] = 0x01
        let c = HIDCode(RingFrame(Data(b))!)!
        XCTAssertTrue(c.hidSupported); XCTAssertTrue(c.isTouchAudioUploadSupported); XCTAssertTrue(c.touchPhoto)
    }

    func testChirpDetection() {
        let tpl = Chirp.make(rate: 8000)
        var sig = [Float](repeating: 0, count: 8000)
        for i in 0..<sig.count { sig[i] = Float.random(in: -0.05...0.05) }
        for (i, v) in tpl.enumerated() { sig[3000 + i] += v * 0.5 }
        let hit = Chirp.detect(sig, template: tpl, from: 0, to: 7000)!
        XCTAssertEqual(hit.index, 3000, accuracy: 0.6); XCTAssertGreaterThan(hit.score, 0.8)
    }

    func testAdvertisement() {
        // Synthetic address: manufacturer data is 11 ff followed by the MAC in reverse byte order.
        let r = RingAdvertisement(localName: nil, cachedName: nil, services: ["1812"], manufacturer: Data(hex("11ff665544332211")))
        XCTAssertEqual(r?.mac, "11:22:33:44:55:66")
        XCTAssertNil(RingAdvertisement(localName: nil, cachedName: nil, services: ["1812"], manufacturer: Data(hex("11ff000000000000"))))
    }

    /// Round trip: a synthetic 440 Hz tone, IMA-encoded here and decoded by RingDecoder, keeps > 20 dB SNR.
    func testSineRoundTrip() {
        let n = 8000
        let tone = (0..<n).map { Int16(12000 * sin(2 * Double.pi * 440 * Double($0) / 8000)) }
        var enc = [UInt8](), pred = 0, idx = 0
        var nibbles = [UInt8]()
        for x in tone {
            let step = IMAState.stepTable[idx]
            var diff = Int(x) - pred, code: UInt8 = 0
            if diff < 0 { code = 8; diff = -diff }
            var delta = step >> 3
            if diff >= step { code |= 4; diff -= step; delta += step }
            if diff >= step >> 1 { code |= 2; diff -= step >> 1; delta += step >> 1 }
            if diff >= step >> 2 { code |= 1; delta += step >> 2 }
            pred = max(-32768, min(32767, code & 8 != 0 ? pred - delta : pred + delta))
            idx = max(0, min(88, idx + IMAState.indexTable[Int(code & 7)]))
            nibbles.append(code)
        }
        for i in stride(from: 0, to: nibbles.count, by: 2) { enc.append(nibbles[i] << 4 | nibbles[i + 1]) }
        var d = RingDecoder(codec: .imaMono)
        let out = stride(from: 0, to: enc.count, by: 100).flatMap { d.decode(Array(enc[$0..<min($0 + 100, enc.count)])) }
        XCTAssertEqual(out.count, n)
        var sig = 0.0, err = 0.0
        for i in 200..<n { sig += Double(tone[i]) * Double(tone[i]); err += pow(Double(tone[i]) - Double(out[i]), 2) }
        XCTAssertGreaterThan(10 * log10(sig / err), 20)
    }

    func testDangerousCommandsAreBlocked() {
        // Every listed command is refused, including the exact (cmd, sub) pairs this project relies on never sending.
        for (cmd, sub) in [(0xA0, 0x00), (0xA0, 0x01), (0xA0, 0x02), (0x37, 0x02), (0x37, 0x03),
                           (0x36, 0x13), (0xF2, 0x05), (0xF2, 0x09), (0xF2, 0x45)] as [(UInt8, UInt8)] {
            XCTAssertTrue(RingDangerous.isBlocked(cmd, sub), String(format: "%02x %02x should be blocked", cmd, sub))
        }
        XCTAssertEqual(RingDangerous.blocked.count, 9)
        // Commands the app does send must stay allowed; matching is on the (cmd, sub) pair, not cmd alone.
        let allowed: [(UInt8, UInt8)] = [(RingCmd.audio, AudioSub.controlADPCM), (RingCmd.audio, AudioSub.pushInfo),
                                         (RingCmd.audio, AudioSub.getControl), (RingCmd.hid, 0x01), (RingCmd.hid, 0x02),
                                         (RingCmd.hid, 0x03), (RingCmd.battery, 0x00), (0xA0, 0x03), (0x37, 0x01), (0xF2, 0x06)]
        for (cmd, sub) in allowed {
            XCTAssertFalse(RingDangerous.isBlocked(cmd, sub), String(format: "%02x %02x should be allowed", cmd, sub))
        }
    }
}
