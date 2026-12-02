import AppKit
import CoreGraphics

private final class BrightnessSlider: NSSlider {
    var trackingMouse = false
    var changedWhileTracking = false
    var trackingFinished: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        trackingMouse = true
        changedWhileTracking = false
        super.mouseDown(with: event)
        trackingMouse = false
        if changedWhileTracking { trackingFinished?() }
    }
}

// メニューを開くたびに明るさを取得する。DDC の読み書きは共有キューだけで行う。
final class BrightnessMenu: NSObject, NSMenuDelegate {
    private struct Row {
        let slider: BrightnessSlider
        let label: NSTextField
    }

    private struct Change {
        let display: ExternalDisplay
        let value: Int
        let verify: Bool
    }

    private var items: [NSMenuItem] = []
    private var rows: [CGDirectDisplayID: Row] = [:]
    private var displays: [CGDirectDisplayID: ExternalDisplay] = [:]
    private var refreshID = 0
    private var pending: [UInt64: Change] = [:]
    private var draining = false
    private let lock = NSLock()

    init(menu: NSMenu) {
        super.init()
        menu.delegate = self
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshID += 1
        let refresh = refreshID
        for item in items { menu.removeItem(item) }
        items.removeAll()
        rows.removeAll()
        displays.removeAll()
        var hardware: [CGDirectDisplayID: DisplayHardwareID] = [:]
        for screen in NSScreen.screens {
            let id = BrightnessKeys.displayID(screen)
            guard id != 0, !BrightnessKeys.isBuiltin(screen) else { continue }
            hardware[id] = DisplayHardwareID(screen: id)
            let title = NSMenuItem(title: "\(screen.localizedName) の明るさ", action: nil, keyEquivalent: "")
            title.isEnabled = false
            let item = NSMenuItem()
            item.view = makeRow(id: id, name: screen.localizedName)
            for entry in [title, item] {
                menu.insertItem(entry, at: items.count)
                items.append(entry)
            }
        }
        guard !hardware.isEmpty else { return }
        let separator = NSMenuItem.separator()
        menu.insertItem(separator, at: items.count)
        items.append(separator)

        let targets = hardware
        ddcQueue.async {
            let matched = ExternalDisplay.match(targets)
            let values = matched.compactMapValues { $0.read(0x10) }
            DispatchQueue.main.async {
                guard self.refreshID == refresh else { return }
                self.displays = matched
                for (id, row) in self.rows {
                    guard let value = values[id], value.max > 0 else {
                        row.label.stringValue = "—"
                        continue
                    }
                    row.slider.maxValue = Double(value.max)
                    row.slider.integerValue = min(value.current, value.max)
                    row.slider.isEnabled = true
                    self.updateLabel(row)
                }
            }
        }
    }

    private func makeRow(id: CGDirectDisplayID, name: String) -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 30))
        let icon = NSImageView(frame: NSRect(x: 16, y: 7, width: 16, height: 16))
        icon.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        let slider = BrightnessSlider(frame: NSRect(x: 38, y: 4, width: 176, height: 22))
        let label = NSTextField(labelWithString: "…")
        label.frame = NSRect(x: 218, y: 7, width: 36, height: 16)
        label.alignment = .right
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .secondaryLabelColor
        slider.tag = Int(id)
        slider.minValue = 0
        slider.isContinuous = true
        slider.isEnabled = false
        slider.setAccessibilityLabel("\(name) の明るさ")
        slider.target = self
        slider.action = #selector(changed(_:))
        slider.trackingFinished = { [weak self, weak slider] in
            if let slider { self?.submit(slider, verify: true) }
        }
        view.addSubview(icon)
        view.addSubview(slider)
        view.addSubview(label)
        rows[id] = Row(slider: slider, label: label)
        return view
    }

    @objc private func changed(_ slider: BrightnessSlider) {
        if slider.trackingMouse { slider.changedWhileTracking = true }
        submit(slider, verify: !slider.trackingMouse)
    }

    private func updateLabel(_ row: Row) {
        let slider = row.slider
        row.label.stringValue = "\(Int((slider.doubleValue / slider.maxValue * 100).rounded()))%"
    }

    private func submit(_ slider: BrightnessSlider, verify: Bool) {
        let id = CGDirectDisplayID(slider.tag)
        guard let row = rows[id], row.slider === slider, slider.isEnabled,
              let display = displays[id] else { return }
        updateLabel(row)
        let change = Change(display: display, value: Int(slider.doubleValue.rounded()), verify: verify)
        lock.lock()
        pending[display.entryID] = change
        let needsDrain = !draining
        draining = true
        lock.unlock()
        if needsDrain { ddcQueue.async { self.flush() } }
    }

    private func flush() {
        lock.lock()
        let changes = Array(pending.values)
        pending.removeAll()
        if changes.isEmpty { draining = false }
        lock.unlock()
        guard !changes.isEmpty else { return }
        for change in changes {
            if change.verify {
                let ok = change.display.write(0x10, change.value)
                log("brightness slider: \(change.value) \(ok ? "ok" : "failed")")
            } else {
                change.display.send(0x10, change.value)
            }
        }
        ddcQueue.async { self.flush() }
    }
}
