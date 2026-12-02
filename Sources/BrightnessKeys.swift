import AppKit
import ApplicationServices
import CoreGraphics

// 明るさキー（F1／F2、fn+F1／F2）を、マウスカーソルがある画面に効かせる。
// カーソルが外部ディスプレイにあるときだけキーを横取りし、DDC/CI（VCP 0x10）で明るさを変える。
// 内蔵ディスプレイにあるときは何もせず、いつもどおり macOS に渡す。
// キーの横取り（CGEventTap）には「アクセシビリティ」の許可が要る。

final class BrightnessKeys {
    static let shared = BrightnessKeys()
    private var tap: CFMachPort?
    private var routes: [CGDirectDisplayID: ExternalDisplay] = [:]
    private var routeVersion = 0
    private var capturedKeys: Set<Int> = []
    private var pending: [CGDirectDisplayID: (regular: Int, fine: Int, frame: NSRect)] = [:]
    private var adjusting = false
    private let hud = BrightnessHUD()
    var wakeFromEco: (() -> Bool)?

    var trusted: Bool { AXIsProcessTrusted() }
    var active: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.refreshRoutes()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                                           object: nil, queue: .main) { [weak self] _ in
            self?.refreshRoutes()
        }
    }

    /// 許可がなければ、システム設定の許可のダイアログを出す。
    func start(prompt: Bool) {
        if !AXIsProcessTrusted() {
            if let tap {
                CFMachPortInvalidate(tap)
                self.tap = nil
                capturedKeys.removeAll()
                refreshRoutes()
            }
            if prompt {
                let opt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opt)
            }
            if prompt { log("brightness keys: アクセシビリティの許可がない") }
            return
        }
        if let tap {
            if !active { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        let mask = CGEventMask(1) << 14 // NX_SYSDEFINED
        let me = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: mask, callback: { _, type, event, ctx in
            guard let ctx else { return Unmanaged.passUnretained(event) }
            let k = Unmanaged<BrightnessKeys>.fromOpaque(ctx).takeUnretainedValue()
            return k.handle(type, event)
        }, userInfo: me)
        guard let tap else { log("brightness keys: tap を作れない"); return }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        refreshRoutes()
        log("brightness keys: started")
    }

    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard let ns = NSEvent(cgEvent: event), ns.type == .systemDefined, ns.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }
        let keyCode = (ns.data1 & 0xFFFF0000) >> 16
        let phase = (ns.data1 & 0xFF00) >> 8
        // NX_KEYTYPE_BRIGHTNESS_UP = 2, NX_KEYTYPE_BRIGHTNESS_DOWN = 3
        guard keyCode == 2 || keyCode == 3 else { return Unmanaged.passUnretained(event) }
        if phase == 0xB {
            return capturedKeys.remove(keyCode) != nil ? nil : Unmanaged.passUnretained(event)
        }
        guard phase == 0xA else { return Unmanaged.passUnretained(event) }
        if wakeFromEco?() == true {
            capturedKeys.insert(keyCode)
            return nil
        }
        guard let screen = Self.screenUnderCursor(), let display = routes[Self.displayID(screen)] else {
            return Unmanaged.passUnretained(event)
        }
        capturedKeys.insert(keyCode)
        let fine = ns.modifierFlags.contains(.option) && ns.modifierFlags.contains(.shift)
        adjust(up: keyCode == 2, fine: fine, display: display, screen: screen)
        return nil // 外部ディスプレイの分は macOS に渡さない（内蔵が変わらないように）
    }

    static func screenUnderCursor() -> NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) }
    }

    static func displayID(_ s: NSScreen) -> CGDirectDisplayID {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    static func isBuiltin(_ s: NSScreen) -> Bool { CGDisplayIsBuiltin(displayID(s)) != 0 }

    private func refreshRoutes() {
        routeVersion += 1
        let version = routeVersion
        routes.removeAll()
        pending.removeAll()
        guard tap != nil else { return }
        let ids = NSScreen.screens.filter { !Self.isBuiltin($0) }.map(Self.displayID).filter { $0 != 0 }
        let targets = Dictionary(uniqueKeysWithValues: ids.map { ($0, DisplayHardwareID(screen: $0)) })
        guard !targets.isEmpty else { return }
        ddcQueue.async {
            let supported = ExternalDisplay.match(targets).filter { ($0.value.read(0x10)?.max ?? 0) > 0 }
            DispatchQueue.main.async {
                if self.routeVersion == version { self.routes = supported }
            }
        }
    }

    private func adjust(up: Bool, fine: Bool, display: ExternalDisplay, screen: NSScreen) {
        let id = Self.displayID(screen)
        guard routes[id]?.entryID == display.entryID else { return }
        var change = pending[id] ?? (regular: 0, fine: 0, frame: screen.frame)
        if fine { change.fine += up ? 1 : -1 } else { change.regular += up ? 1 : -1 }
        pending[id] = change
        flushAdjustments()
    }

    private func flushAdjustments() {
        guard !adjusting, !pending.isEmpty else { return }
        adjusting = true
        let work = pending
        pending.removeAll()
        let targets = routes
        let version = routeVersion
        ddcQueue.async {
            for (id, change) in work {
                guard let display = targets[id], let value = display.read(0x10), value.max > 0 else {
                    log("brightness keys: read failed")
                    continue
                }
                let delta = change.regular * max(1, value.max / 16) + change.fine * max(1, value.max / 64)
                let next = min(value.max, max(0, value.current + delta))
                guard next == value.current || display.send(0x10, next) else { continue }
                log("brightness keys: \(value.current) -> \(next)")
                DispatchQueue.main.async {
                    if self.routeVersion == version {
                        self.hud.show(ratio: Double(next) / Double(value.max), on: change.frame)
                    }
                }
            }
            DispatchQueue.main.async {
                self.adjusting = false
                self.flushAdjustments()
            }
        }
    }
}

/// 外部ディスプレイの上に出す、明るさの小さな表示（macOS の表示に似せた）。
final class BrightnessHUD {
    private var panel: NSPanel?
    private var bar: NSView?
    private var hideWork: DispatchWorkItem?

    func show(ratio: Double, on frame: NSRect) {
        let size = NSSize(width: 220, height: 56)
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            let v = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            v.material = .hudWindow
            v.state = .active
            v.wantsLayer = true
            v.layer?.cornerRadius = 14
            let icon = NSImageView(frame: NSRect(x: 14, y: 18, width: 22, height: 22))
            icon.image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: "明るさ")
            icon.contentTintColor = .labelColor
            let track = NSView(frame: NSRect(x: 46, y: 25, width: 158, height: 6))
            track.wantsLayer = true
            track.layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
            track.layer?.cornerRadius = 3
            let fill = NSView(frame: NSRect(x: 0, y: 0, width: 0, height: 6))
            fill.wantsLayer = true
            fill.layer?.backgroundColor = NSColor.labelColor.cgColor
            fill.layer?.cornerRadius = 3
            track.addSubview(fill)
            v.addSubview(icon); v.addSubview(track)
            p.contentView = v
            panel = p
            bar = fill
        }
        bar?.frame.size.width = 158 * ratio
        panel?.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 120))
        panel?.alphaValue = 1
        panel?.orderFrontRegardless()
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }
}
