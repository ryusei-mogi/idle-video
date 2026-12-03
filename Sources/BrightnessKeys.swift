import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

// 明るさ専用キーと、fn フラグ付きで届く F1／F2 をカーソル下の画面に効かせる。
// カーソルが調整できる外部ディスプレイにあるときだけ、キーを受け取る。
// 内蔵ディスプレイにあるときは何もせず、いつもどおり macOS に渡す。
// キーの横取り（CGEventTap）には「アクセシビリティ」の許可が要る。

final class BrightnessKeys {
    static let shared = BrightnessKeys()
    private var tap: CFMachPort?
    private var routes: [CGDirectDisplayID: BrightnessControl] = [:]
    private var routeVersion = 0
    private var capturedKeys: Set<Int> = []
    private var capturedFunctionKeys: Set<Int64> = []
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
                capturedFunctionKeys.removeAll()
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
            if routes.isEmpty { refreshRoutes() }
            return
        }
        let mask = (CGEventMask(1) << 14) // NX_SYSDEFINED
            | (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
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
            capturedKeys.removeAll()
            capturedFunctionKeys.removeAll()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if type == .keyDown || type == .keyUp {
            return handleFunctionKey(type, event)
        }
        guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.type == .systemDefined,
              ns.subtype.rawValue == 8 else { return Unmanaged.passUnretained(event) }
        let code = (ns.data1 & 0xFFFF0000) >> 16
        let phase = (ns.data1 & 0xFF00) >> 8
        // NX_KEYTYPE_BRIGHTNESS_UP = 2, NX_KEYTYPE_BRIGHTNESS_DOWN = 3
        guard code == 2 || code == 3 else { return Unmanaged.passUnretained(event) }
        if phase == 0xB {
            return capturedKeys.remove(code) != nil ? nil : Unmanaged.passUnretained(event)
        }
        guard phase == 0xA else { return Unmanaged.passUnretained(event) }
        let fine = ns.modifierFlags.contains(.option) && ns.modifierFlags.contains(.shift)
        guard adjustFromKey(up: code == 2, fine: fine) else { return Unmanaged.passUnretained(event) }
        capturedKeys.insert(code)
        return nil // 外部ディスプレイの分は macOS に渡さない（内蔵が変わらないように）
    }

    private func handleFunctionKey(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let passthrough = Unmanaged.passUnretained(event)
        guard code == Int64(kVK_F1) || code == Int64(kVK_F2) else { return passthrough }
        if type == .keyUp { return capturedFunctionKeys.remove(code) != nil ? nil : passthrough }

        let repeatKey = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if repeatKey, !capturedFunctionKeys.contains(code) { return passthrough }
        let modifiers = event.flags.intersection([.maskAlternate, .maskShift, .maskCommand, .maskControl])
        let fine = modifiers == [.maskAlternate, .maskShift]
        guard event.flags.contains(.maskSecondaryFn), modifiers.isEmpty || fine,
              adjustFromKey(up: code == Int64(kVK_F2), fine: fine) else {
            return repeatKey ? nil : passthrough
        }
        capturedFunctionKeys.insert(code)
        return nil
    }

    private func adjustFromKey(up: Bool, fine: Bool) -> Bool {
        guard let screen = Self.screenUnderCursor(), routes[Self.displayID(screen)] != nil else { return false }
        if wakeFromEco?() != true { adjust(up: up, fine: fine, screen: screen) }
        return true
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
        let screens = NSScreen.screens.filter { !Self.isBuiltin($0) && Self.displayID($0) != 0 }
        let targets = Dictionary(uniqueKeysWithValues: screens.map {
            let id = Self.displayID($0)
            return (id, DisplayHardwareID(screen: id))
        })
        let hdr = Set(screens.filter { $0.maximumExtendedDynamicRangeColorComponentValue > 1 }.map(Self.displayID))
        guard !targets.isEmpty else { return }
        ddcQueue.async {
            let supported = BrightnessControl.available(targets, hdr: hdr).mapValues(\.control)
            DispatchQueue.main.async {
                if self.routeVersion == version { self.routes = supported }
            }
        }
    }

    private func adjust(up: Bool, fine: Bool, screen: NSScreen) {
        let id = Self.displayID(screen)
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
                guard let control = targets[id] else { continue }
                var route = control
                var value = route.adjust(regular: change.regular, fine: change.fine)
                if value == nil, case .ddc = control {
                    route = .native(id)
                    value = route.adjust(regular: change.regular, fine: change.fine)
                }
                let finalRoute = route, adjusted = value
                DispatchQueue.main.async {
                    guard self.routeVersion == version else { return }
                    if let adjusted {
                        self.routes[id] = finalRoute
                        self.hud.show(ratio: Double(adjusted.current) / Double(adjusted.max), on: change.frame)
                    } else {
                        self.routes[id] = nil
                        log("brightness keys: screen did not accept brightness changes")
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
