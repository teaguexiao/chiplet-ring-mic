import AppKit
import CoreBluetooth
import CoreGraphics
import Foundation
import RingCore
import ServiceManagement

/// Menu-bar app "Chiplet Ring" (same binary as `ringmic`, runs this when launched from its .app bundle
/// or with `ringmic app`). Push-to-talk into the Chiplet Ring virtual mic; status in the menu bar;
/// the monitor line goes to a log file for `tail -f`.
final class ChipletRingApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum HotKeyChoice: String { case rightOption, ctrlAltSpace }
    static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Chiplet Ring")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ringmic.log")
    }()

    let defaults = UserDefaults.standard
    let events = PTTEvents()
    lazy var right = RightOptionKey(events: events)
    lazy var carbon = CarbonHotKey(events: events)
    var item: NSStatusItem!
    let menu = NSMenu()

    // State shared with the control thread (simple values; read on the main thread for display).
    private var lock = os_unfair_lock()
    private var _rig: StreamRig?
    private var _ctl: PTTController?
    private var _mon: Monitor?
    private var _status = "正在启动…"
    var paused = false

    /// Auto: the ring records whenever some app is using the Chiplet Ring microphone (default on).
    var autoMode: Bool {
        get { defaults.object(forKey: "autoMode") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoMode") }
    }
    /// Push-to-talk key (default off: with dictation apps their own hot key is enough).
    var keyPTT: Bool {
        get { defaults.object(forKey: "keyPTT") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "keyPTT") }
    }
    private var _mixer: TriggerMixer?

    // MARK: power saving: drop the ring on lock / sleep / long idle, reconnect on unlock / wake / demand
    /// Minutes without any app using the Chiplet Ring mic before disconnecting (0 = only on lock / sleep).
    /// Ring double-tap toggles streaming (HID touch=4). Off by default: with auto mode it only causes
    /// accidental stops when the ring is worn.
    var doubleTapToggle: Bool {
        get { defaults.object(forKey: "doubleTapToggle") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "doubleTapToggle") }
    }
    private var hidDirty = false          // set from the menu, applied on the control thread
    private var touchFinished = false     // ring stopped its stream on its own (71 04)
    private var rssiEMA = -65.0
    let relay = RingHotkeyRelay()
    private func loadRelaySettings() {
        relay.enabled = defaults.object(forKey: "ringKeyEnabled") as? Bool ?? false   // off by default: it needs Accessibility
        relay.mode = RingHotkeyRelay.Mode(rawValue: defaults.string(forKey: "ringKeyMode") ?? "") ?? .tap
        relay.target = HotkeyTarget(stored: defaults.string(forKey: "ringKeyTarget"))
        relay.maxHold = defaults.object(forKey: "ringKeyMaxHold") as? Double ?? 60
        relay.sound = defaults.object(forKey: "ringKeySound") as? Bool ?? false
        relay.onChange = { [weak self] in self?.refresh() }
    }
    private func saveRelaySettings() {
        defaults.set(relay.enabled, forKey: "ringKeyEnabled"); defaults.set(relay.mode.rawValue, forKey: "ringKeyMode")
        defaults.set(relay.target.stored, forKey: "ringKeyTarget"); defaults.set(relay.maxHold, forKey: "ringKeyMaxHold")
        defaults.set(relay.sound, forKey: "ringKeySound")
    }
    private var initialFailures = 0

    /// Control thread, after every (re)connect or when the setting changed.
    private func applyHIDPolicy(_ rig: StreamRig) {
        guard let m = readHIDMode(rig.link) else { log("读 HID 没有回复"); return }
        let wantTouch = doubleTapToggle ? 4 : 255
        if (m.touch == 4) == (wantTouch == 4) && (wantTouch != 4 || m.system == 0) { log("HID 读回：\(m)，不用改"); return }
        let r = wantTouch == 4
            ? rig.link.command(RingCmd.hid, 1, RingCommands.setHID(touch: 4, gesture: m.gesture, system: 0))
            : rig.link.command(RingCmd.hid, 1, RingCommands.setHID(touch: 255, gesture: 255, system: 0))
        log("HID \(m) → \(wantTouch == 4 ? "touch=4（双击开关推流）" : "出厂 255/255/0（误触不会停推流）")：\(r?.hex ?? "无回复")")
    }

    var idleMinutes: Int {
        get { defaults.object(forKey: "idleMinutes") as? Int ?? 30 }
        set { defaults.set(newValue, forKey: "idleMinutes") }
    }
    private var screenLocked = false
    private var systemAsleep = false
    private var wakeEvents = 0           // bumped on unlock / wake (main thread), read by the control loop
    private var lastUse = MachClock.now()
    private var powerReason: String?     // non-nil while disconnected on purpose
    private var wakeAt: UInt64 = 0

    private func observePower() {
        // Notifications only report changes; read the current lock state once at start.
        if let d = CGSessionCopyCurrentDictionary() as? [String: Any], (d["CGSSessionScreenIsLocked"] as? Bool) == true || (d["CGSSessionScreenIsLocked"] as? Int) == 1 {
            screenLocked = true; log("🔒 启动时屏幕是锁着的")
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.onSleep() }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.onWake() }
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.onLock() }
        dn.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.onUnlock() }
        controlHookPower = { [weak self] line in
            // Test hooks: simulate the system events without locking or sleeping the Mac.
            switch line {
            case "sim-lock": DispatchQueue.main.async { self?.onLock() }
            case "sim-unlock": DispatchQueue.main.async { self?.onUnlock() }
            case "sim-sleep": DispatchQueue.main.async { self?.onSleep() }
            case "sim-wake": DispatchQueue.main.async { self?.onWake() }
            case "sim-idle": self?.lastUse = 0
            default: return false
            }
            log("🧪 测试：\(line)"); return true
        }
    }
    private func onLock() { screenLocked = true; log("🔒 锁屏") }
    private func onUnlock() { screenLocked = false; wakeEvents += 1; wakeAt = MachClock.now(); log("🔓 解锁") }
    private func onSleep() { systemAsleep = true; log("💤 睡眠") }
    private func onWake() { systemAsleep = false; wakeEvents += 1; wakeAt = MachClock.now(); log("☀️ 唤醒") }

    /// Called every control tick.
    private var seenWake = 0
    private var reportedReady = true
    private func powerPolicy(rig: StreamRig, ctl: PTTController, mixer: TriggerMixer?) {
        let now = MachClock.now()
        let inUse = (mixer?.appUsing ?? false) || (mixer?.recording ?? false) || !ctl.isIdle
        if inUse {
            lastUse = now
            if !rig.connectWanted {
                rig.connectWanted = true; powerReason = nil; reportedReady = false; wakeAt = now
                log("📥 断开期间有 App 要用麦克风：马上连接并开麦")
            }
        } else if rig.connectWanted {
            var reason: String?
            if screenLocked { reason = "锁屏" } else if systemAsleep { reason = "睡眠" }
            else if idleMinutes > 0, MachClock.seconds(now &- lastUse) > Double(idleMinutes) * 60 { reason = "\(idleMinutes) 分钟没人用" }
            if let r = reason {
                rig.connectWanted = false; powerReason = r
                log("🔋 省电：\(r)，断开戒指")
            }
        } else if wakeEvents != seenWake, !screenLocked, !systemAsleep {
            rig.connectWanted = true; powerReason = nil; lastUse = now; reportedReady = false
            log("提前连上戒指（解锁 / 唤醒）")
        }
        seenWake = wakeEvents
        if !reportedReady, rig.link.connected {
            reportedReady = true
            log(String(format: "⏱ 从解锁 / 唤醒 / 有人要用到戒指可用：%.1f s", MachClock.seconds(now &- wakeAt)))
        }
    }

    var hotKey: HotKeyChoice {
        get { HotKeyChoice(rawValue: defaults.string(forKey: "hotKey") ?? "") ?? .rightOption }
        set { defaults.set(newValue.rawValue, forKey: "hotKey") }
    }

    private func setStatus(_ s: String) { os_unfair_lock_lock(&lock); _status = s; os_unfair_lock_unlock(&lock) }
    private var snapshot: (StreamRig?, PTTController?, Monitor?, String) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return (_rig, _ctl, _mon, _status)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = MenubarIcon.image(for: .disconnected)
        menu.delegate = self
        item.menu = menu
        rebuildMenu()
        applyHotKey(requestPermission: true)
        controlHook = { [weak self] line in
            if controlHookPower?(line) == true { return true }
            switch line {
            case "relay-dryrun": KeySynth.dryRun = true; log("戒指长按：演练模式（不真的发按键）"); return true
            case "relay-live": KeySynth.dryRun = false; log("戒指长按：正常模式"); return true
            case "sim-longpress": DispatchQueue.main.async { self?.relay.longPress(connected: true) }; return true
            case "sim-maxhold-3": DispatchQueue.main.async { self?.relay.maxHold = 3 }; return true
            case "keyselftest": DispatchQueue.main.async { KeySelfTest().run() }; return true
            default: break
            }
            guard line == "iconshots" else { return false }
            DispatchQueue.main.async { self?.renderIconShots() }
            return true
        }
        observePower()
        loadRelaySettings()
        Thread.detachNewThread { [weak self] in self?.controlLoop() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        // Without permission the tap cannot be created; keep retrying so granting it takes effect without a restart.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self = self, self.keyPTT, self.hotKey == .rightOption, !self.right.running, RightOptionKey.hasPermission() else { return }
            self.applyHotKey(requestPermission: false)
        }
        log("菜单栏图标：" + MenubarIcon.State.allCases.map { "\($0.rawValue)=\(MenubarIcon.bundled(MenubarIcon.table[$0]!) != nil ? "有" : "缺")" }.joined(separator: " "))
        log("Chiplet Ring.app 启动：\(Bundle.main.bundlePath)；自动模式 \(autoMode ? "开" : "关")；按键说话 \(keyPTT ? (hotKey == .rightOption ? "右 Option" : "⌃⌥空格") : "关")")
    }

    // MARK: hot key

    func applyHotKey(requestPermission: Bool) {
        right.stop(); carbon.stop()
        guard keyPTT else { return }
        switch hotKey {
        case .rightOption:
            if !RightOptionKey.hasPermission() {
                if requestPermission { _ = CGRequestListenEventAccess() }
                log("没有“输入监控”权限，右 Option 暂时听不到（菜单里有打开设置的按钮）")
                return
            }
            do { try right.start(); log("已开始监听右 Option") } catch { log("监听右 Option 失败：\(error)") }
        case .ctrlAltSpace:
            do { try carbon.start("ctrl+alt+space"); log("已注册快捷键 ⌃⌥空格") } catch { log("注册 ⌃⌥空格 失败：\(error)") }
        }
    }

    // MARK: control thread

    private func controlLoop() {
        while !stopFlag.isSet {
            if snapshot.0 == nil {
                if CBManager.authorization == .denied || CBManager.authorization == .restricted {
                    setStatus("没有蓝牙权限"); Thread.sleep(forTimeInterval: 3); continue
                }
                setStatus("正在寻找戒指…")
                do {
                    let rig = try buildRig(tag: "app", play: true, muted: false, out: resolveOutput(defaultToMic: true))
                    rig.jitter.setMargin(ms: 30)
                    rig.jitter.targetFrames = Int(8000 * 0.25)
                    rig.jitter.recordConsumes = false
                    quietConnect = false
                    rig.urgentWarmup = defaults.object(forKey: "urgentWarmup") as? Double ?? 0.5
                    rig.afterConnect = { [weak self, weak rig] in if let self = self, let rig = rig { self.applyHIDPolicy(rig) } }
                    rig.session.onTouchFinish = { [weak self] in self?.touchFinished = true }
                    rig.session.onKey = { [weak self, weak rig] k in
                        log("戒指按键：\(RingKey.name(k))\(k == 0 ? "" : "（只记录，不做任何操作）")")
                        guard k == 0 else { return }          // only a long press may trigger the shortcut
                        let connected = rig?.link.connected ?? false
                        DispatchQueue.main.async { self?.relay.longPress(connected: connected) }
                    }
                    applyHIDPolicy(rig)
                    let ctl = PTTController(rig: rig, tail: 0.3, linger: 4.0, rearm: 0)
                    let mon = Monitor(rig)
                    let mixer = TriggerMixer(ctl: ctl)
                    mon.stateText = { [weak self] in
                        self?.paused == true ? "暂停" : (mixer.recording ? (mixer.appUsing ? "收音中（App 在用麦克风）" : "收音中（按键）") : "待机")
                    }
                    os_unfair_lock_lock(&lock); _rig = rig; _ctl = ctl; _mon = mon; _mixer = mixer; os_unfair_lock_unlock(&lock)
                    setStatus("已连接")
                } catch {
                    initialFailures += 1
                    setStatus("找不到戒指")
                    if initialFailures == 1 { log("找不到戒指（\(error)）：会在后台一直等它回来"); quietConnect = true }
                    else if initialFailures % 20 == 0 { log("仍在等待戒指（已试 \(initialFailures) 次）") }
                    Thread.sleep(forTimeInterval: initialFailures <= 3 ? 2 : 10); continue
                }
            }
            guard let rig = snapshot.0, let ctl = snapshot.1, let mon = snapshot.2 else { continue }
            var lastMon = MachClock.now()
            while !stopFlag.isSet {
                if let mixer = _mixer {
                    mixer.autoEnabled = autoMode && !paused
                    mixer.keyEnabled = keyPTT && !paused
                    mixer.update(keyEvents: events.drain())
                }
                powerPolicy(rig: rig, ctl: ctl, mixer: _mixer)
                if hidDirty, rig.link.connected { hidDirty = false; applyHIDPolicy(rig) }
                if touchFinished {
                    touchFinished = false
                    // A stray touch (double tap in touch=4) made the ring stop by itself: resume if someone listens.
                    if rig.streamOn && rig.link.connected {
                        rig.link.command(RingCmd.audio, AudioSub.controlADPCM, [1], expectReply: false)
                        log("戒指自己停了推流，但 App 还在用麦克风：重新开麦")
                    }
                }

                ctl.tick()
                rig.maintain()
                pollControlFile(rig.link, player: rig.player)
                if MachClock.seconds(MachClock.now() - lastMon) >= 1 { lastMon = MachClock.now(); mon.print1(); adaptMargin(rig: rig, rssi: mon.rssi) }
                usleep(10_000)
            }
            ctl.shutdown()
            Thread.sleep(forTimeInterval: 0.4)
            finishRig(rig)
        }
        exit(0)
    }

    // MARK: menu

    private var lastIcon = ""
    /// Test hooks also work while no ring is connected (the control loop only polls with a live rig).
    private func pollHooksWithoutRing() {
        guard debugControlEnabled, snapshot.0 == nil, let text = takeControlFile() else { return }
        for line in text.split(separator: "\n") { _ = controlHook?(line.trimmingCharacters(in: .whitespaces)) }
    }
    private func refresh() {
        pollHooksWithoutRing()
        let (rig, ctl, _, status) = snapshot
        let connected = rig?.link.connected ?? false
        let needKey = keyPTT && hotKey == .rightOption && !RightOptionKey.hasPermission()
        let needAccess = relay.enabled && !KeySynth.hasPermission()
        let btProblem = CBManager.authorization == .denied || CBManager.authorization == .restricted || status.contains("蓝牙")
        if relay.holding && !connected && !KeySynth.dryRun { relay.release(reason: "戒指断开了") }
        let state: MenubarIcon.State
        if needKey || needAccess || btProblem { state = .attention }
        else if relay.holding { state = .holdingKey }
        else if paused { state = .paused }
        else if !connected { state = .disconnected }
        else if _mixer?.recording == true || ctl?.talking == true { state = .recording }
        else { state = .idle }
        let battery = rig?.session.battery
        // Low battery is shown only while idle; recording keeps the (orange) recording icon.
        let low = battery.map { $0 <= 20 } ?? false
        let shown: MenubarIcon.State = (state == .idle && low) ? .lowBattery : state
        let key = shown.rawValue
        guard key != lastIcon, let button = item.button else { return }
        lastIcon = key
        button.image = MenubarIcon.image(for: shown)
        button.title = button.image == nil ? "Ring" : ""      // only if the artwork is missing from the bundle
        button.imagePosition = .imageOnly
        button.toolTip = "Chiplet Ring：\(MenubarIcon.label(state))\(battery.map { " · 电量 " + RingBattery.describe($0) } ?? "")"
    }

    /// Debug: render the real status-bar button for every state (what AppKit draws), plus a comparison strip
    /// against system symbols on light and dark menu bars. Works without Screen Recording permission.
    func renderIconShots() {
        guard let button = item.button else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Chiplet Ring/icon-shots")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let saved = button.image
        func png(_ rep: NSBitmapImageRep, _ name: String) { try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name)) }
        for st in MenubarIcon.State.allCases {
            button.image = MenubarIcon.image(for: st); button.display()
            if let rep = button.bitmapImageRepForCachingDisplay(in: button.bounds) {
                button.cacheDisplay(in: button.bounds, to: rep); png(rep, "button-\(st.rawValue).png")
            }
        }
        button.image = saved; lastIcon = ""; refresh()
        // Comparison strip: [wifi] [battery] [control center] | our 6 states, on a light and a dark 24 pt bar, @2x.
        let sys = ["wifi", "battery.75percent", "switch.2"]
        let cell: CGFloat = 30, h: CGFloat = 24, scale: CGFloat = 2
        let n = sys.count + MenubarIcon.State.allCases.count
        for (name, bg, fg) in [("light", NSColor(white: 0.93, alpha: 1), NSColor.black), ("dark", NSColor(white: 0.12, alpha: 1), NSColor.white)] {
            let w = cell * CGFloat(n) + 12
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w * scale), pixelsHigh: Int(h * scale), bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            rep.size = NSSize(width: w, height: h)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            bg.setFill(); NSRect(x: 0, y: 0, width: w, height: h).fill()
            func draw(_ img: NSImage, at i: Int, tint: Bool) {
                let sz = img.size
                let r = NSRect(x: 6 + CGFloat(i) * cell + (cell - sz.width) / 2, y: (h - sz.height) / 2, width: sz.width, height: sz.height)
                if tint {
                    let t = NSImage(size: sz, flipped: false) { rect in img.draw(in: rect); fg.set(); rect.fill(using: .sourceAtop); return true }
                    t.draw(in: r)
                } else { img.draw(in: r) }
            }
            for (i, sname) in sys.enumerated() {
                if let img = NSImage(systemSymbolName: sname, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) { draw(img, at: i, tint: true) }
            }
            for (j, st) in MenubarIcon.State.allCases.enumerated() {
                if let img = MenubarIcon.image(for: st) { draw(img, at: sys.count + j, tint: img.isTemplate) }
            }
            NSGraphicsContext.restoreGraphicsState()
            png(rep, "strip-\(name).png")
        }
        log("图标截图已保存：\(dir.path)")
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu() }

    private func info(_ text: String) -> NSMenuItem { let m = NSMenuItem(title: text, action: nil, keyEquivalent: ""); m.isEnabled = false; return m }
    private func action(_ text: String, _ sel: Selector, state: Bool = false) -> NSMenuItem {
        let m = NSMenuItem(title: text, action: sel, keyEquivalent: ""); m.target = self; m.state = state ? .on : .off; return m
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        let (rig, ctl, mon, status) = snapshot
        let recording = _mixer?.recording == true || ctl?.talking == true
        if let rig = rig {
            let bat = rig.session.battery.map(RingBattery.describe) ?? "—"
            if rig.link.connected { menu.addItem(info("已连接 · \(bat) · \(mon?.rssi ?? 0) dBm")) }
            else if let r = powerReason { menu.addItem(info("省电中，已断开（\(r)）")) }
            else { menu.addItem(info("找不到戒指，正在等它回来")); menu.addItem(info("若戒指连着手机，请先在手机上断开")) }
            menu.addItem(info(paused ? "已暂停" : (relay.holding ? "正在替你按住 \(relay.target.label)" : (recording ? "收音中" : "待机"))))
        } else {
            menu.addItem(info(status.count > 14 ? String(status.prefix(14)) + "…" : status))
            if status == "找不到戒指" { menu.addItem(info("若戒指连着手机，请先在手机上断开")) }
        }
        menu.addItem(.separator())
        if keyPTT && hotKey == .rightOption && !RightOptionKey.hasPermission() {
            menu.addItem(action("需要“输入监控”权限…", #selector(openInputMonitoring)))
        }
        if CBManager.authorization == .denied || CBManager.authorization == .restricted {
            menu.addItem(action("需要蓝牙权限…", #selector(openBluetooth)))
        }
        if relay.enabled && !KeySynth.hasPermission() {
            menu.addItem(action("需要“辅助功能”权限…", #selector(openAccessibility)))
        }
        if relay.holding { menu.addItem(action("松开 \(relay.target.label)", #selector(releaseHeld))) }
        menu.addItem(action("自动开麦", #selector(toggleAuto), state: autoMode))
        menu.addItem(action("按键说话", #selector(toggleKey), state: keyPTT))
        menu.addItem(action(paused ? "恢复" : "暂停", #selector(togglePause)))
        menu.addItem(.separator())

        // Details: everything long lives here.
        let details = NSMenu()
        if let rig = rig {
            details.addItem(info(String(format: "缓冲 %.0f ms · 余量 %.0f ms", rig.jitter.levelMs, rig.jitter.marginMs)))
            details.addItem(info("丢包 \(rig.session.lostPackets) · 欠载 \(rig.jitter.underruns)"))
            details.addItem(info("输出：\(rig.player?.device?.name ?? "?")"))
        }
        details.addItem(info("自动开麦：有 App 用“Chiplet Ring”麦克风时"))
        details.addItem(info("按键：\(hotKey == .rightOption ? "右 Option" : "⌃⌥空格")"))
        if keyPTT && hotKey == .rightOption && !RightOptionKey.hasPermission() {
            details.addItem(info("输入监控：系统设置 → 隐私与安全性"))
        }
        let d = NSMenuItem(title: "详情", action: nil, keyEquivalent: ""); d.submenu = details
        menu.addItem(d)

        let settings = NSMenu()
        settings.addItem(action("右 Option（要权限）", #selector(useRightOption), state: hotKey == .rightOption))
        settings.addItem(action("⌃⌥空格", #selector(useCtrlAltSpace), state: hotKey == .ctrlAltSpace))
        settings.addItem(.separator())
        settings.addItem(action("开机启动", #selector(toggleLogin), state: SMAppService.mainApp.status == .enabled))
        settings.addItem(action("戒指双击开关推流", #selector(toggleDoubleTap), state: doubleTapToggle))
        settings.addItem(.separator())
        settings.addItem(info("没人用多久就断开省电"))
        for m in [10, 30, 60, 0] {
            let it = action(m == 0 ? "只在锁屏 / 睡眠时" : "\(m) 分钟", #selector(setIdle(_:)), state: idleMinutes == m)
            it.tag = m; settings.addItem(it)
        }
        let rk = NSMenu()
        rk.addItem(action("长按戒指按快捷键", #selector(toggleRelay), state: relay.enabled))
        rk.addItem(.separator())
        rk.addItem(action("按住式（长按开始，再长按结束）", #selector(setRelayHold), state: relay.mode == .hold))
        rk.addItem(action("点按式（每次长按按一下）", #selector(setRelayTap), state: relay.mode == .tap))
        rk.addItem(.separator())
        for (i, t) in [HotkeyTarget.defaultTarget, .ctrlAltSpace, .fn, .rightOption].enumerated() {
            let it = action(t.label, #selector(setRelayTarget(_:)), state: relay.target == t); it.tag = i; rk.addItem(it)
        }
        if case .custom = relay.target, relay.target != HotkeyTarget.defaultTarget { rk.addItem(action(relay.target.label, #selector(noop), state: true)) }
        rk.addItem(action("录制组合键…", #selector(recordRelayTarget)))
        rk.addItem(.separator())
        for sec in [30, 60, 120] {
            let it = action("最长按住 \(sec) 秒", #selector(setRelayMaxHold(_:)), state: Int(relay.maxHold) == sec); it.tag = sec; rk.addItem(it)
        }
        rk.addItem(action("提示音", #selector(toggleRelaySound), state: relay.sound))
        let rki = NSMenuItem(title: "戒指长按", action: nil, keyEquivalent: ""); rki.submenu = rk
        settings.addItem(.separator()); settings.addItem(rki)
        let st = NSMenuItem(title: "设置", action: nil, keyEquivalent: ""); st.submenu = settings
        menu.addItem(st)
        menu.addItem(action("打开日志", #selector(openLog)))
        menu.addItem(action("退出", #selector(quit)))
    }

    @objc func openInputMonitoring() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!) }
    @objc func openBluetooth() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")!) }
    @objc func toggleAuto() { autoMode.toggle(); log(autoMode ? "已打开自动模式" : "已关闭自动模式"); refresh() }
    @objc func toggleKey() { keyPTT.toggle(); applyHotKey(requestPermission: true); log(keyPTT ? "已打开按键说话" : "已关闭按键说话"); refresh() }
    @objc func togglePause() { paused.toggle(); log(paused ? "⏸ 已暂停（按键不会开麦）" : "▶ 已恢复"); refresh() }
    @objc func useRightOption() { hotKey = .rightOption; applyHotKey(requestPermission: true); refresh() }
    @objc func useCtrlAltSpace() { hotKey = .ctrlAltSpace; applyHotKey(requestPermission: false); refresh() }
    /// Jitter margin follows signal strength: weak links deliver batches late and occasionally lose packets.
    /// ≥ -72 dBm: 30 ms; -73…-78: 70 ms; < -78: 110 ms (2 dB hysteresis via a smoothed RSSI).
    private var marginTier = 0
    private func adaptMargin(rig: StreamRig, rssi: Int) {
        guard rssi < 0, rig.link.connected else { return }
        rssiEMA = rssiEMA * 0.7 + Double(rssi) * 0.3        // once per second; RSSI itself is read every 2 s
        let tier: Int
        switch marginTier {
        case 0: tier = rssiEMA < -73 ? (rssiEMA < -79 ? 2 : 1) : 0
        case 1: tier = rssiEMA > -71 ? 0 : (rssiEMA < -79 ? 2 : 1)
        default: tier = rssiEMA > -77 ? (rssiEMA > -71 ? 0 : 1) : 2
        }
        guard tier != marginTier else { return }
        marginTier = tier
        let ms = [30.0, 70.0, 110.0][tier]
        rig.jitter.setMinMargin(ms: ms)
        log(String(format: "信号 %.0f dBm：抖动缓冲余量下限改为 %.0f ms", rssiEMA, ms))
    }

    @objc func openAccessibility() {
        KeySynth.requestPermission()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc func releaseHeld() { relay.release(reason: "在菜单里松开") }
    @objc func noop() {}
    @objc func toggleRelay() {
        relay.enabled.toggle()
        if !relay.enabled { relay.release(reason: "关闭了戒指长按") }
        else if !KeySynth.hasPermission() { KeySynth.requestPermission() }
        saveRelaySettings(); refresh()
    }
    @objc func setRelayHold() { relay.mode = .hold; saveRelaySettings() }
    @objc func setRelayTap() { relay.release(reason: "改成点按式"); relay.mode = .tap; saveRelaySettings() }
    @objc func setRelayTarget(_ sender: NSMenuItem) {
        relay.release(reason: "换了按键")
        relay.target = [HotkeyTarget.defaultTarget, .ctrlAltSpace, .fn, .rightOption][sender.tag]; saveRelaySettings()
        log("戒指长按的按键改为 \(relay.target.label)")
    }
    @objc func recordRelayTarget() {
        relay.release(reason: "录制新按键")
        let ok = relay.recordCombo { [weak self] t in
            guard let self = self else { return }
            self.relay.target = t; self.saveRelaySettings(); log("戒指长按的按键录制为 \(t.label)")
        }
        if !ok { log("录制组合键需要“输入监控”权限") }
    }
    @objc func setRelayMaxHold(_ sender: NSMenuItem) { relay.maxHold = Double(sender.tag); saveRelaySettings() }
    @objc func toggleRelaySound() { relay.sound.toggle(); saveRelaySettings() }
    @objc func toggleDoubleTap() { doubleTapToggle.toggle(); hidDirty = true; log(doubleTapToggle ? "已打开戒指双击开关" : "已关闭戒指双击开关"); refresh() }
    @objc func setIdle(_ sender: NSMenuItem) { idleMinutes = sender.tag; log("省电断开时间：\(sender.tag == 0 ? "只在锁屏 / 睡眠时" : "\(sender.tag) 分钟")") }
    @objc func openLog() { NSWorkspace.shared.open(Self.logURL) }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister(); log("已关闭开机自动启动") }
            else { try SMAppService.mainApp.register(); log("已打开开机自动启动") }
        } catch { log("开机自动启动设置失败：\(error)") }
    }
    @objc func quit() { log("退出"); stopFlag.set(); DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) } }
}

func runMenuBarApp() -> Never {
    if CommandLine.arguments.contains("--tcc-check") {
        // Read-only permission check (no prompts): used to confirm whose name TCC files the permissions under.
        let line = "tcc-check: listenEvent=\(CGPreflightListenEventAccess()) postEvent(辅助功能)=\(CGPreflightPostEventAccess()) bluetooth=\(CBManager.authorization.rawValue) bundle=\(Bundle.main.bundleIdentifier ?? "?") pid=\(getpid())\n"
        if let h = FileHandle(forWritingAtPath: ChipletRingApp.logURL.path) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { FileManager.default.createFile(atPath: ChipletRingApp.logURL.path, contents: Data(line.utf8)) }
        exit(0)
    }
    // Logs: everything (incl. the per-second [MON] line) goes to ~/Library/Logs/Chiplet Ring/ringmic.log.
    freopen(ChipletRingApp.logURL.path, "a", stdout)
    freopen(ChipletRingApp.logURL.path, "a", stderr)
    setvbuf(stdout, nil, _IOLBF, 0)
    // The remembered ring id (and debug output) live in Application Support, not the (read-only) cwd.
    let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Chiplet Ring")
    try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    setenv("RINGMIC_CAPTURES", support.path, 1)
    AudioSession.lightweight = true
    let app = NSApplication.shared
    let delegate = ChipletRingApp()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
    exit(0)
}

/// Menu-bar icon set: "Geometric Signet" (sources in design/menubar-icons/svg),
/// vector PDFs copied into the app bundle's Resources by scripts/build-app.sh (from app/menubar-icons/).
/// All are template images except "recording", which is deliberately orange (#FF7A00).
enum MenubarIcon {
    enum State: String, CaseIterable { case disconnected, idle, recording, paused, attention, lowBattery, holdingKey }

    static let table: [State: String] = [
        .disconnected: "ring-disconnected",   // looking for the ring / reconnecting
        .idle:         "ring-idle",           // connected, not recording
        .recording:    "ring-recording",      // ring streaming into Chiplet Ring (orange, not a template)
        .paused:       "ring-paused",
        .attention:    "ring-attention",      // missing permission, Bluetooth off, error
        .lowBattery:   "ring-low-battery",    // idle with battery ≤ 20 % (recording keeps the recording icon)
        .holdingKey:   "ring-holding",        // Chiplet Ring is holding the dictation shortcut for you (falls back to recording)
    ]

    static func label(_ s: State) -> String {
        switch s { case .disconnected: return "没连上戒指"; case .idle: return "待机"; case .recording: return "收音中"
        case .paused: return "已暂停"; case .attention: return "需要处理"; case .lowBattery: return "电量低"
        case .holdingKey: return "正在替你按住快捷键" }
    }

    static func bundled(_ name: String) -> NSImage? {
        for ext in ["pdf", "png", "svg"] {
            if let u = Bundle.main.url(forResource: name, withExtension: ext), let img = NSImage(contentsOf: u) { return img }
        }
        return nil
    }

    static func image(for s: State) -> NSImage? {
        var s = s
        var img = bundled(table[s]!)
        if img == nil && s == .holdingKey { s = .recording; img = bundled(table[s]!) }   // until "ring-holding" artwork exists
        guard let img = img else { return nil }
        img.size = NSSize(width: 18, height: 18)
        img.isTemplate = s != .recording
        return img
    }
}
