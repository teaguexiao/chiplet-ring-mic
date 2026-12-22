import CoreBluetooth
import Foundation
import RingCore

func log(_ s: String) {
    let t0 = startTicks
    let wall = DateFormatter.ringmic.string(from: Date())
    let line = "[\(String(format: "%.3f", MachClock.seconds(MachClock.now() &- t0)))|\(wall)] " + s + "\n"
    FileHandle.standardError.write(Data(line.utf8))
}
let startTicks = MachClock.now()
extension DateFormatter {
    static let ringmic: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()
}

struct ScanResult {
    let peripheral: CBPeripheral
    let name: String
    let mac: String
    let rssi: Int
    let manufacturer: Data?
    let services: [String]
    let isRing: Bool
}

/// CoreBluetooth link to the ring. All delegate callbacks run on `queue`;
/// the control flow (main thread) blocks on semaphores via the sync helpers.
final class RingLink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let queue = DispatchQueue(label: "ring.ble", qos: .userInteractive)
    private(set) var central: CBCentralManager!
    private let poweredOn = DispatchSemaphore(value: 0)
    private var poweredState: CBManagerState = .unknown

    var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var connectSem: DispatchSemaphore?
    private var connectError: String?
    private(set) var deviceInfo: [String: String] = [:]
    private var pendingDIS = 0

    // scan
    private var scanHandler: ((ScanResult) -> Void)?

    // commands
    private var frameCounter: UInt8 = 0
    private var lastCommandTicks: UInt64 = 0
    private var expected: (frame: UInt8, cmd: UInt8, sub: UInt8)?
    private var replySem: DispatchSemaphore?
    private var reply: RingFrame?
    private var writeAckSem: DispatchSemaphore?

    /// Audio and other unsolicited frames, with arrival mach ticks.
    var onFrame: ((RingFrame, UInt64) -> Void)?
    var onDisconnect: ((String) -> Void)?
    var onRSSI: ((Int) -> Void)?
    private(set) var connected = false
    /// Wait after notifications are enabled before the first command.
    /// Suppress per-attempt connect logging (while waiting for an absent ring).
    var quiet = false
    var warmup: Double = 0.5         // 0.5 s was reliable in repeated reconnect tests
    /// Delay between GATT connect and service discovery.
    var discoverDelay: Double = 0.3  // 0.3 s was reliable in repeated reconnect tests
    /// ATT write-response time of the last command (link-level round trip, no firmware app logic).
    private(set) var lastWriteAckMs = 0.0
    var traceCommands = true

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    func waitPoweredOn(timeout: Double = 10) throws {
        if poweredState == .poweredOn { return }
        _ = poweredOn.wait(timeout: .now() + timeout)
        guard poweredState == .poweredOn else {
            switch poweredState {
            case .unauthorized: throw CLIError("蓝牙权限被拒绝：请在 系统设置 > 隐私与安全性 > 蓝牙 里允许运行 ringmic 的终端 App")
            case .poweredOff: throw CLIError("蓝牙已关闭")
            default: throw CLIError("蓝牙不可用 (state=\(poweredState.rawValue))")
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        poweredState = central.state
        if central.state != .unknown && central.state != .resetting { poweredOn.signal() }
        if central.state != .poweredOn && connected { connected = false; onDisconnect?("bluetooth state \(central.state.rawValue)") }
    }

    // MARK: scan

    func scan(seconds: Double, handler: @escaping (ScanResult) -> Void) {
        queue.sync { scanHandler = handler }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        Thread.sleep(forTimeInterval: seconds)
        central.stopScan()
        queue.sync { scanHandler = nil }
    }

    /// Finds the ring: already-connected (HID) peripherals first, then a scan.
    func findRing(id: UUID?, seconds: Double = 12) -> ScanResult? {
        if let id = id, let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            return ScanResult(peripheral: p, name: p.name ?? "?", mac: "", rssi: 0, manufacturer: nil, services: [], isRing: true)
        }
        let known = central.retrieveConnectedPeripherals(withServices: [CBUUID(string: RingGATT.service)])
        if let p = known.first {
            log("系统里已连接的戒指：\(p.name ?? "?") \(p.identifier)")
            return ScanResult(peripheral: p, name: p.name ?? "?", mac: "", rssi: 0, manufacturer: nil, services: [], isRing: true)
        }
        var found: ScanResult?
        let sem = DispatchSemaphore(value: 0)
        queue.sync {
            scanHandler = { r in
                guard r.isRing, found == nil else { return }
                found = r; sem.signal()
            }
        }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        _ = sem.wait(timeout: .now() + seconds)
        central.stopScan()
        queue.sync { scanHandler = nil }
        return found
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData ad: [String: Any], rssi RSSI: NSNumber) {
        guard let h = scanHandler else { return }
        let services = ((ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []).map { $0.uuidString }
        let mfg = ad[CBAdvertisementDataManufacturerDataKey] as? Data
        let local = ad[CBAdvertisementDataLocalNameKey] as? String
        let ring = RingAdvertisement(localName: local, cachedName: peripheral.name, services: services, manufacturer: mfg)
        h(ScanResult(peripheral: peripheral, name: ring?.name ?? local ?? peripheral.name ?? "", mac: ring?.mac ?? "",
                     rssi: RSSI.intValue, manufacturer: mfg, services: services, isRing: ring != nil))
    }

    // MARK: connect

    func connect(_ p: CBPeripheral, timeout: Double = 20) throws {
        let sem = DispatchSemaphore(value: 0)
        queue.sync {
            peripheral = p; p.delegate = self; connectSem = sem; connectError = nil; deviceInfo = [:]
        }
        if !quiet { log("连接 \(p.name ?? "?") \(p.identifier) …") }
        central.connect(p, options: nil)
        guard sem.wait(timeout: .now() + timeout) == .success else {
            central.cancelPeripheralConnection(p)
            throw CLIError("连接超时（戒指是否被手机占用？戒指同时只能连一台设备）")
        }
        if let e = connectError { throw CLIError(e) }
        // Give the ring a moment after notifications are enabled; commands sent at once are sometimes dropped.
        Thread.sleep(forTimeInterval: warmup)
        guard connected, p.state == .connected else { throw CLIError("连接在预热期内断开") }
        let mtu = p.maximumWriteValueLength(for: .withoutResponse) + 3
        log("就绪：ATT MTU≈\(mtu)")
        deviceInfo["attMTU"] = "\(mtu)"
    }

    func disconnect() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connected = true
        log(String(format: "GATT 已连接，%.1f 秒后发现服务", discoverDelay))
        // A short pause before discovery avoids a connect race seen on the 603.
        queue.asyncAfter(deadline: .now() + discoverDelay) {
            peripheral.discoverServices([CBUUID(string: RingGATT.service), CBUUID(string: "180A")])
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectError = "连接失败: \(error?.localizedDescription ?? "?")"; connectSem?.signal(); connectSem = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connected = false
        let why = error?.localizedDescription ?? "正常断开"
        if let s = connectSem { connectError = "连接中断: \(why)"; s.signal(); connectSem = nil }
        replySem?.signal()
        writeAckSem?.signal()
        onDisconnect?(why)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else {
            connectError = "服务发现失败: \(error?.localizedDescription ?? "?")"; connectSem?.signal(); connectSem = nil; return
        }
        guard let svc = services.first(where: { $0.uuid == CBUUID(string: RingGATT.service) }) else {
            connectError = "没有 BAE80001 服务"; connectSem?.signal(); connectSem = nil; return
        }
        if let dis = services.first(where: { $0.uuid == CBUUID(string: "180A") }) {
            peripheral.discoverCharacteristics(nil, for: dis)
        }
        peripheral.discoverCharacteristics(nil, for: svc)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if service.uuid == CBUUID(string: "180A") {
            for c in service.characteristics ?? [] where c.properties.contains(.read) { pendingDIS += 1; peripheral.readValue(for: c) }
            return
        }
        let chars = service.characteristics ?? []
        for c in chars { log("  特征 \(c.uuid.uuidString) props=0x\(String(c.properties.rawValue, radix: 16))") }
        guard let t = chars.first(where: { $0.uuid == CBUUID(string: RingGATT.tx) }),
              let r = chars.first(where: { $0.uuid == CBUUID(string: RingGATT.rx) }) else {
            connectError = "缺少 BAE80010/BAE80011 特征"; connectSem?.signal(); connectSem = nil; return
        }
        tx = t; rx = r
        peripheral.setNotifyValue(true, for: r)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == rx?.uuid else { return }
        if let e = error { connectError = "订阅通知失败: \(e.localizedDescription)" }
        connectSem?.signal(); connectSem = nil
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let t = MachClock.now()
        guard let data = characteristic.value else { return }
        if characteristic.uuid != rx?.uuid {
            // Device Information Service
            let names = ["2A29": "manufacturer", "2A24": "model", "2A25": "serial", "2A26": "firmwareRev",
                         "2A27": "hardwareRev", "2A28": "softwareRev", "2A23": "systemId", "2A50": "pnpId"]
            let key = names[characteristic.uuid.uuidString] ?? characteristic.uuid.uuidString
            let s = String(data: data, encoding: .utf8).flatMap { $0.allSatisfy { !$0.isASCII || $0.isPrintable } ? $0 : nil }
            deviceInfo["dis." + key] = s ?? data.map { String(format: "%02x", $0) }.joined()
            return
        }
        guard let f = RingFrame(data) else {
            log("非标准通知: \(data.map { String(format: "%02x", $0) }.joined())"); return
        }
        if let e = expected, f.frame == e.frame, f.cmd == e.cmd, f.sub == e.sub, AudioPacket(f) == nil {
            reply = f; expected = nil; replySem?.signal(); return
        }
        onFrame?(f, t)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let e = error { log("写入失败: \(e.localizedDescription)") }
        writeAckSem?.signal()
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if error == nil { onRSSI?(RSSI.intValue) }
    }

    func readRSSI() { queue.async { self.peripheral?.readRSSI() } }

    // MARK: commands (call from the control thread, never from `queue`)

    /// Sends one command, keeping commands ~200 ms apart (conservative); waits for the matching reply if asked.
    @discardableResult
    func command(_ cmd: UInt8, _ sub: UInt8, _ payload: [UInt8] = [], expectReply: Bool = true, timeout: Double = 3) -> RingFrame? {
        guard !RingDangerous.isBlocked(cmd, sub) else { log(String(format: "⛔ 拒绝发送危险指令 %02x %02x", cmd, sub)); return nil }
        guard let p = peripheral, let t = tx, connected else { log("未连接，跳过指令"); return nil }
        let gap = MachClock.seconds(MachClock.now() - lastCommandTicks)
        if gap < 0.22 { Thread.sleep(forTimeInterval: 0.22 - gap) }
        let sem = DispatchSemaphore(value: 0), ack = DispatchSemaphore(value: 0)
        var data = Data()
        queue.sync {
            frameCounter &+= 1
            data = RingFrame.request(frame: frameCounter, cmd: cmd, sub: sub, payload: payload)
            reply = nil
            expected = expectReply ? (frameCounter, cmd, sub) : nil
            replySem = sem; writeAckSem = ack
        }
        let type: CBCharacteristicWriteType = t.properties.contains(.write) ? .withResponse : .withoutResponse
        if traceCommands { log("→ \(data.map { String(format: "%02x", $0) }.joined())") }
        p.writeValue(data, for: t, type: type)
        let w0 = MachClock.now()
        if type == .withResponse { _ = ack.wait(timeout: .now() + 2); lastWriteAckMs = MachClock.seconds(MachClock.now() - w0) * 1000 }
        lastCommandTicks = MachClock.now()
        guard expectReply else { return nil }
        let ok = sem.wait(timeout: .now() + timeout) == .success
        var r: RingFrame?
        queue.sync { r = reply; expected = nil; replySem = nil }
        if traceCommands { log(ok && r != nil ? "← \(r!.hex)" : "← (\(timeout)s 内无回复)") }
        return r
    }
}

extension Character {
    var isPrintable: Bool { asciiValue.map { $0 >= 0x20 && $0 < 0x7f } ?? false }
}

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}
