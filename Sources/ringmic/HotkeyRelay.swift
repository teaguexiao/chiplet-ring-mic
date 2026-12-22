import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Ring long press -> a keyboard shortcut for any dictation app.
/// The Z62 pushes `61 00 00` once when a long press is recognised and nothing on release, so:
///  - tap mode (default): every long press = one press-and-release;
///  - hold mode: 1st long press = press the shortcut and keep it down, 2nd = release it.
/// Off by default (it needs Accessibility permission); turned on in the menu.
/// Synthetic events are marked so our own "real key" watcher ignores them.
enum HotkeyTarget: Equatable {
    case fn, rightOption, ctrlAltSpace
    case custom(keyCode: UInt16, modifiers: [UInt16])   // modifier keycodes, e.g. [59, 58] = left ctrl + left alt

    static let marker: Int64 = 0x5249_4E47               // "RING" in kCGEventSourceUserData
    /// Default: ⌃⌥R. Not ⌃⌥Space: macOS often uses it for "select next input source", so it can
    /// switch the input method, and many apps refuse system-reserved shortcuts.
    static let defaultTarget = HotkeyTarget.custom(keyCode: UInt16(kVK_ANSI_R), modifiers: [UInt16(kVK_Control), UInt16(kVK_Option)])

    var label: String {
        switch self {
        case .fn: return "Fn"
        case .rightOption: return "右 Option"
        case .ctrlAltSpace: return "⌃⌥空格"
        case .custom(let k, let m): return HotkeyTarget.describe(keyCode: k, modifiers: m)
        }
    }

    // Storage: "fn", "ropt", "cas", or "k:<code>:<m1>,<m2>"
    var stored: String {
        switch self {
        case .fn: return "fn"; case .rightOption: return "ropt"; case .ctrlAltSpace: return "cas"
        case .custom(let k, let m): return "k:\(k):" + m.map(String.init).joined(separator: ",")
        }
    }
    init(stored: String?) {
        switch stored {
        case "fn": self = .fn
        case "ropt": self = .rightOption
        case let s? where s.hasPrefix("k:"):
            let p = s.split(separator: ":", omittingEmptySubsequences: false)
            if p.count == 3, let k = UInt16(p[1]) { self = .custom(keyCode: k, modifiers: p[2].split(separator: ",").compactMap { UInt16($0) }) }
            else { self = HotkeyTarget.defaultTarget }
        case "cas": self = .ctrlAltSpace
        default: self = HotkeyTarget.defaultTarget
        }
    }

    static let modifierFlag: [UInt16: CGEventFlags] = [
        UInt16(kVK_Control): .maskControl, UInt16(kVK_RightControl): .maskControl,
        UInt16(kVK_Option): .maskAlternate, UInt16(kVK_RightOption): .maskAlternate,
        UInt16(kVK_Command): .maskCommand, UInt16(kVK_RightCommand): .maskCommand,
        UInt16(kVK_Shift): .maskShift, UInt16(kVK_RightShift): .maskShift,
        UInt16(kVK_Function): .maskSecondaryFn,
    ]
    static func describe(keyCode: UInt16, modifiers: [UInt16]) -> String {
        let sym: [UInt16: String] = [59: "⌃", 62: "右⌃", 58: "⌥", 61: "右⌥", 55: "⌘", 54: "右⌘", 56: "⇧", 60: "右⇧", 63: "Fn"]
        let keys: [UInt16: String] = [49: "空格", 36: "回车", 48: "Tab", 53: "Esc", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
                                      98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15"]
        let main = keys[keyCode] ?? KeySynth.character(for: keyCode) ?? "键\(keyCode)"
        return modifiers.compactMap { sym[$0] }.joined() + main
    }

    /// (modifier keycodes in press order, main keycode or nil for a modifier-only shortcut)
    var parts: (mods: [UInt16], key: UInt16?) {
        switch self {
        case .fn: return ([UInt16(kVK_Function)], nil)
        case .rightOption: return ([UInt16(kVK_RightOption)], nil)
        case .ctrlAltSpace: return ([UInt16(kVK_Control), UInt16(kVK_Option)], UInt16(kVK_Space))
        case .custom(let k, let m): return (m, HotkeyTarget.modifierFlag[k] == nil ? k : nil)
        }
    }
}

enum KeySynth {
    /// Dry run: log instead of posting (testing without touching whatever app is in front).
    static var dryRun = false
    /// Posting keyboard events needs the Accessibility ("post event") permission.
    static func hasPermission() -> Bool { CGPreflightPostEventAccess() }
    @discardableResult static func requestPermission() -> Bool { CGRequestPostEventAccess() }

    static func character(for keyCode: UInt16) -> String? {
        let map: [UInt16: String] = [0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L",
                                     46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W",
                                     7: "X", 16: "Y", 6: "Z", 29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9"]
        return map[keyCode]
    }

    private static let source = CGEventSource(stateID: .hidSystemState)

    private static func post(_ e: CGEvent?) {
        guard let e = e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: HotkeyTarget.marker)
        e.post(tap: .cghidEventTap)
    }

    private static func flags(for mods: [UInt16]) -> CGEventFlags {
        var f = CGEventFlags()
        for m in mods {
            if let x = HotkeyTarget.modifierFlag[m] { f.insert(x) }
            if m == UInt16(kVK_RightOption) { f.insert(CGEventFlags(rawValue: 0x40)) }      // NX_DEVICERALTKEYMASK
            if m == UInt16(kVK_Option) { f.insert(CGEventFlags(rawValue: 0x20)) }           // NX_DEVICELALTKEYMASK
            if m == UInt16(kVK_Control) { f.insert(CGEventFlags(rawValue: 0x01)) }          // NX_DEVICELCTLKEYMASK
        }
        return f
    }

    /// Press (down = true) or release the shortcut. Modifiers go down first and come up last, like a person.
    static func send(_ t: HotkeyTarget, down: Bool) {
        let (mods, key) = t.parts
        if dryRun { log("（演练）\(down ? "按下" : "松开") \(t.label)：修饰键 \(mods) 主键 \(key.map(String.init) ?? "无")"); return }
        if down {
            for i in mods.indices {
                let e = CGEvent(keyboardEventSource: source, virtualKey: mods[i], keyDown: true)
                e?.type = .flagsChanged; e?.flags = flags(for: Array(mods[...i])); post(e)
            }
            if let k = key { let e = CGEvent(keyboardEventSource: source, virtualKey: k, keyDown: true); e?.flags = flags(for: mods); post(e) }
        } else {
            if let k = key { let e = CGEvent(keyboardEventSource: source, virtualKey: k, keyDown: false); e?.flags = flags(for: mods); post(e) }
            for i in mods.indices.reversed() {
                let e = CGEvent(keyboardEventSource: source, virtualKey: mods[i], keyDown: false)
                e?.type = .flagsChanged; e?.flags = flags(for: Array(mods[..<i])); post(e)
            }
        }
    }
}

/// Listen-only watcher for *real* keyboard input (synthetic events carrying our marker are ignored).
/// Used to release a held shortcut as soon as the owner touches the keyboard, and to record a custom combo.
final class RealKeyWatcher {
    var onKey: ((CGEventType, CGEvent) -> Void)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    var running: Bool { tap != nil }

    func start() -> Bool {
        guard tap == nil else { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: CGEventMask(mask), callback: { _, type, event, user in
            let w = Unmanaged<RealKeyWatcher>.fromOpaque(user!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let t = w.tap { CGEvent.tapEnable(tap: t, enable: true) } }
            else if event.getIntegerValueField(.eventSourceUserData) != HotkeyTarget.marker { w.onKey?(type, event) }
            return Unmanaged.passUnretained(event)
        }, userInfo: me) else { return false }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }
    func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil
    }
}

/// Small on-screen confirmation, like the volume HUD (non-activating, click-through, ~1 s).
final class FeedbackHUD {
    private var panel: NSPanel?
    private var label: NSTextField?
    private var hideWork: DispatchWorkItem?

    func show(_ text: String, sound: Bool) {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 180, height: 64), styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: true)
            p.level = .statusBar; p.isOpaque = false; p.backgroundColor = .clear; p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let v = NSVisualEffectView(frame: p.contentView!.bounds)
            v.material = .hudWindow; v.state = .active; v.wantsLayer = true; v.layer?.cornerRadius = 14; v.layer?.masksToBounds = true
            let l = NSTextField(labelWithString: "")
            l.font = .systemFont(ofSize: 20, weight: .semibold); l.alignment = .center; l.textColor = .labelColor
            l.frame = NSRect(x: 8, y: 18, width: 164, height: 28)
            v.addSubview(l); p.contentView = v
            panel = p; label = l
        }
        guard let p = panel, let l = label else { return }
        l.stringValue = text
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.midX - 90, y: f.minY + f.height * 0.18))
        }
        p.alphaValue = 1; p.orderFrontRegardless()
        if sound { NSSound(named: "Tink")?.play() }
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak p] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; p?.animator().alphaValue = 0 }, completionHandler: { p?.orderOut(nil) })
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: w)
    }
}

/// Main-thread controller for the ring long press.
final class RingHotkeyRelay {
    enum Mode: String { case hold, tap }
    var enabled = false
    var mode = Mode.tap
    var target = HotkeyTarget.defaultTarget
    var maxHold: Double = 60
    var sound = false
    private(set) var holding = false
    private var holdStarted = Date()
    private let hud = FeedbackHUD()
    private let watcher = RealKeyWatcher()
    private var timer: Timer?
    var onChange: (() -> Void)?
    /// Recording a custom combo: next real key (with modifiers) is captured.
    private var recording: ((HotkeyTarget) -> Void)?
    private var pressedModifiers: [UInt16] = []

    init() {
        watcher.onKey = { [weak self] type, event in self?.realKey(type, event) }
    }

    /// Ring pushed 61 00 00 (long press). Other keys are never passed here.
    func longPress(connected: Bool) {
        guard enabled, connected else { return }
        guard KeySynth.hasPermission() || KeySynth.dryRun else {
            hud.show("需要辅助功能权限", sound: false); log("戒指长按：没有“辅助功能”权限，不能替你按快捷键"); return
        }
        switch mode {
        case .tap:
            KeySynth.send(target, down: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [target] in KeySynth.send(target, down: false) }
            log("戒指长按 → 按一下 \(target.label)")
            hud.show("按一下 \(target.label)", sound: sound)
        case .hold:
            if holding { release(reason: "再次长按") } else { press() }
        }
    }

    private func press() {
        KeySynth.send(target, down: true)
        holding = true; holdStarted = Date()
        _ = watcher.start()                       // any real key now releases the shortcut
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self, self.holding else { return }
            if Date().timeIntervalSince(self.holdStarted) > self.maxHold { self.release(reason: "按住超过 \(Int(self.maxHold)) 秒") }
        }
        log("戒指长按 → 按住 \(target.label)")
        hud.show("开始", sound: sound)
        onChange?()
    }

    func release(reason: String) {
        guard holding else { return }
        KeySynth.send(target, down: false)
        holding = false
        timer?.invalidate(); timer = nil
        if recording == nil { watcher.stop() }
        log("松开 \(target.label)（\(reason)）")
        hud.show("结束", sound: sound)
        onChange?()
    }

    private func realKey(_ type: CGEventType, _ event: CGEvent) {
        if let done = recording {
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            if type == .flagsChanged {
                if HotkeyTarget.modifierFlag[code] != nil {
                    if pressedModifiers.contains(code) {
                        // Modifier released without a main key: a modifier-only shortcut (e.g. right Option alone).
                        let t: HotkeyTarget = pressedModifiers == [code] ? .custom(keyCode: code, modifiers: [code]) : .custom(keyCode: code, modifiers: pressedModifiers)
                        recording = nil; pressedModifiers = []; watcher.stop(); done(t)
                    } else { pressedModifiers.append(code) }
                }
            } else if type == .keyDown {
                let t = HotkeyTarget.custom(keyCode: code, modifiers: pressedModifiers)
                recording = nil; pressedModifiers = []; watcher.stop(); done(t)
            }
            return
        }
        if holding { release(reason: "你碰了键盘") }
    }

    func recordCombo(_ done: @escaping (HotkeyTarget) -> Void) -> Bool {
        pressedModifiers = []
        recording = done
        guard watcher.start() else { recording = nil; return false }
        hud.show("请按下组合键", sound: false)
        return true
    }
}

/// Self-test after Accessibility is granted: post a harmless combo (⌃⌥⇧F15) and a modifier-only right Option,
/// and check what a session-level event tap (where most global-hotkey monitors listen) receives.
/// Never posts Fn or the configured dictation shortcut.
final class KeySelfTest {
    static var current: KeySelfTest?          // keep alive while the tap callback may fire
    private var tap: CFMachPort?
    private var seen: [String] = []
    func run() {
        guard KeySynth.hasPermission() else { log("按键自检：没有“辅助功能”权限，发不出按键"); return }
        KeySelfTest.current = self
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: CGEventMask(mask),
                                callback: { _, type, e, user in
            let t = Unmanaged<KeySelfTest>.fromOpaque(user!).takeUnretainedValue()
            if e.getIntegerValueField(.eventSourceUserData) == HotkeyTarget.marker {
                let kind = type == .keyDown ? "down" : type == .keyUp ? "up" : "flags"
                t.seen.append("\(kind):\(e.getIntegerValueField(.keyboardEventKeycode)):0x\(String(e.flags.rawValue, radix: 16))")
            }
            return Unmanaged.passUnretained(e)
        }, userInfo: me)
        guard let tap = tap else { log("按键自检：建不了事件监听（输入监控权限？）"); return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        let f15 = HotkeyTarget.custom(keyCode: UInt16(kVK_F15), modifiers: [UInt16(kVK_Control), UInt16(kVK_Option), UInt16(kVK_Shift)])
        let ropt = HotkeyTarget.custom(keyCode: UInt16(kVK_RightOption), modifiers: [UInt16(kVK_RightOption)])
        let was = KeySynth.dryRun; KeySynth.dryRun = false
        KeySynth.send(f15, down: true); KeySynth.send(f15, down: false)
        KeySynth.send(ropt, down: true); KeySynth.send(ropt, down: false)
        KeySynth.dryRun = was
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap)
            KeySelfTest.current = nil
            log("按键自检：事件监听收到 \(seen.count) 个事件（应为 10 个：⌃⌥⇧ 三个按下、F15 按下松开、三个松开，右 Option 按下松开）：\(seen.joined(separator: " "))")
        }
    }
}
