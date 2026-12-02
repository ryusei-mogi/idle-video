import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreGraphics

// 操作がない時間が続いたら、すべての画面（--screen で絞れる）を覆うウインドウで Apple 純正の空撮を流す。
// macOS のスクリーンセーバーではないので、パスワード要求（ロック）は起こさない。
// 入力があれば閉じる。手動ロック中・ディスプレイのスリープ中は出さず、解除・復帰後に待ち時間を取り直す。
// 1 本終わるごとに次の映像へ切り替え、再生中に次を先読みする。
// 手動再生：メニューバーの山のアイコン →「今すぐ再生」、Option + S、SIGUSR1。
// 今すぐ節電：メニュー「今すぐ節電」、Option + E、SIGUSR2。真っ黒にして外部・内蔵ディスプレイの明るさを 0 にする。
// ログはディスクに保存しない（対話端末から起動したとき・--verbose のときだけ標準エラーに出す）。

let interactive = isatty(STDERR_FILENO) == 1 || CommandLine.arguments.contains("--verbose")

func log(_ s: String) {
    guard interactive else { return }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    FileHandle.standardError.write(Data("\(f.string(from: Date())) \(s)\n".utf8))
}

struct Options {
    var idleSeconds: Double = 300
    var preloadSeconds: Double = 5
    /// 空ならすべての画面を覆う。指定すると、画面名にこの文字を含む画面だけを覆う。
    var screenName = ""
    var selftest = false
    /// 試験用：表示中、この秒数ごとに次の映像へ進める（0 は使わない）
    var advanceAfter: Double = 0
    /// 節電：空撮をこの秒数流したら、映像を止めて真っ黒にし、外部ディスプレイの明るさを 0 にする（0 は使わない）
    var darkAfter: Double = 1800

    init(_ args: [String]) {
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--idle": i += 1; idleSeconds = Double(args[i]) ?? idleSeconds
            case "--screen": i += 1; screenName = args[i]
            case "--selftest": selftest = true
            case "--advance-after": i += 1; advanceAfter = Double(args[i]) ?? 0
            case "--dark-after":
                if i + 1 < args.count, let seconds = Double(args[i + 1]), seconds.isFinite, seconds >= 0 {
                    darkAfter = seconds
                    i += 1
                }
            default: break
            }
            i += 1
        }
    }
}

func hidIdleTime(eventType: CGEventType = CGEventType(rawValue: UInt32.max)!) -> Double {
    min(CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: eventType),
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: eventType))
}

func screenIsLocked() -> Bool {
    guard let d = CGSessionCopyCurrentDictionary() as? [String: Any],
          d["kCGSSessionOnConsoleKey"] as? Bool == true else { return true }
    return (d["CGSSessionScreenIsLocked"] as? Bool) == true
}

final class VideoView: NSView {
    let playerLayer = AVPlayerLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.frame = bounds
        playerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(playerLayer)
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class Controller: NSObject {
    let opts: Options
    let library: AerialLibrary
    /// 再生中に次の映像を先読みして、切り替えで黒くならないようにする。
    let player = AVQueuePlayer()
    var windows: [NSWindow] = []
    var aerials: [ObjectIdentifier: Aerial] = [:]
    var statusObs: [ObjectIdentifier: NSKeyValueObservation] = [:]
    var currentObs: NSKeyValueObservation?
    var rateObs: NSKeyValueObservation?
    var metadataTask: Task<Void, Never>?
    var metadataCandidate: Aerial?
    var playingLogged = false
    var current: Aerial? { player.currentItem.flatMap { aerials[ObjectIdentifier($0)] } }
    var ready = false
    var preparing = false
    var loadStarted = Date()
    var showing = false
    var shownAt = Date()
    var showRequested = false      // 用意できしだい出す（自動・手動とも）
    var manual = false
    var displaysAsleep = false
    var wasLocked = false
    /// 解除・復帰した時刻。待ち時間はここからも数える。
    var baseline = Date()
    var missingScreenLogged = false
    var lastAdvance = Date()
    /// 表示中に再生が止まった（読み込み待ちの）時刻
    var stalledSince: Date?
    /// 最初の 1 本を読み込み始めた時刻（先読みが古くなったら読み直す）
    var warmedAt = Date()
    /// 節電中（映像を止め、明るさを 0 にした）
    var darkSince: Date?
    var dark: Bool { darkSince != nil }
    var quitting = false
    let backlight = BacklightSaver()
    var lastRestoreTry = Date.distantPast
    static let minWidth: CGFloat = 3840, minHeight: CGFloat = 2160, minDuration = 30.0
    static let wakeEvents: [CGEventType] = [
        .keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel
    ]

    init(opts: Options, library: AerialLibrary) {
        self.opts = opts
        self.library = library
        super.init()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.actionAtItemEnd = .advance
        currentObs = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.currentChanged() }
        }
        rateObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self = self, self.showing, !self.playingLogged, p.timeControlStatus == .playing else { return }
                self.playingLogged = true
                log(String(format: "playing: %.3fs after show", Date().timeIntervalSince(self.shownAt)))
            }
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.displaysAsleep = true
            self?.hide(reason: "display sleep")
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.displaysAsleep = false
            self?.baseline = Date()
        }
    }

    /// 自動再生に使う「操作がない時間」。解除・復帰からの経過時間を超えない。
    func idle() -> Double { min(hidIdleTime(), Date().timeIntervalSince(baseline)) }

    func targetScreens() -> [NSScreen] {
        opts.screenName.isEmpty ? NSScreen.screens
            : NSScreen.screens.filter { $0.localizedName.contains(opts.screenName) }
    }

    /// 映像を列の最後に足す。読めなければ予備の映像に差し替える。
    func enqueue(_ a: Aerial) {
        guard metadataTask == nil else { return }
        let asset = AVURLAsset(url: a.playURL)
        metadataCandidate = a
        metadataTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let duration = try await asset.load(.duration).seconds
                let track = try await asset.loadTracks(withMediaType: .video).first
                let naturalSize = try await track?.load(.naturalSize) ?? .zero
                let transform = try await track?.load(.preferredTransform) ?? .identity
                guard !Task.isCancelled else { return }
                self.metadataTask = nil
                self.metadataCandidate = nil
                let size = CGRect(origin: .zero, size: naturalSize).applying(transform).standardized.size
                guard size.width >= Self.minWidth, size.height >= Self.minHeight, duration >= Self.minDuration else {
                    log(String(format: "skip: %@ %.0fx%.0f %.1fs（4K 未満か短すぎる）", a.label, size.width, size.height, duration))
                    self.library.excluded.insert(a.id)
                    if let next = self.library.next() { self.enqueue(next) }
                    return
                }
                self.insert(a, asset: asset)
            } catch {
                guard !Task.isCancelled else { return }
                self.metadataTask = nil
                self.metadataCandidate = nil
                log("failed: \(a.label) \(error.localizedDescription)")
                if a.id == AerialLibrary.fallbackID { self.library.excluded.insert(a.id) }
                self.enqueueFallback(after: a)
            }
        }
    }

    func insert(_ a: Aerial, asset: AVURLAsset) {
        let item = AVPlayerItem(asset: asset)
        let key = ObjectIdentifier(item)
        aerials[key] = a
        statusObs[key] = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async { self?.statusChanged(item) }
        }
        let wasEmpty = player.currentItem == nil
        player.insert(item, after: nil)
        if showing, wasEmpty { player.play() }
    }

    func clearQueue() {
        metadataTask?.cancel()
        metadataTask = nil
        metadataCandidate = nil
        player.removeAllItems()
        aerials.removeAll()
        statusObs.removeAll()
    }

    func enqueueFallback(after failed: Aerial?) {
        if let fb = localFallback, failed?.id != fb.id {
            log("fallback: \(fb.label)")
            enqueue(fb)
        } else if let next = library.next() {
            enqueue(next)
        }
    }

    var localFallback: Aerial? {
        guard let fb = library.fallback, fb.playURL.isFileURL,
              !library.excluded.contains(fb.id) else { return nil }
        return fb
    }

    func forget(_ item: AVPlayerItem) {
        let key = ObjectIdentifier(item)
        aerials[key] = nil
        statusObs[key] = nil
    }

    func statusChanged(_ item: AVPlayerItem) {
        guard let a = aerials[ObjectIdentifier(item)] else { return }
        switch item.status {
        case .readyToPlay:
            let size = item.presentationSize
            let dur = item.duration.seconds
            if size.width < Self.minWidth || size.height < Self.minHeight || !(dur >= Self.minDuration) {
                log(String(format: "skip: %@ %.0fx%.0f %.1fs（4K 未満か短すぎる）", a.label, size.width, size.height, dur))
                library.excluded.insert(a.id)
                let wasCurrent = item === player.currentItem
                player.remove(item)
                forget(item)
                if let n = library.next() { enqueue(n) }
                if wasCurrent { loadStarted = Date() }
                return
            }
            log(String(format: "ready: %@ [%@] %@ %.0fx%.0f %.0fs", a.label, a.category, a.playURL.isFileURL ? "local" : "remote", size.width, size.height, dur))
            if item === player.currentItem {
                ready = true
                preparing = false
                // 表示前なら、最初のコマまで溜めておき、出した瞬間に動き出すようにする
                if !showing, player.rate == 0 {
                    let t0 = Date()
                    player.preroll(atRate: 1) { ok in
                        log(String(format: "preroll: %@ %.3fs", ok ? "ok" : "ng", Date().timeIntervalSince(t0)))
                    }
                }
                showIfRequested()
            }
        case .failed:
            log("failed: \(a.label) \(item.error?.localizedDescription ?? "")")
            replaceWithFallback(item)
        default: break
        }
    }

    /// 読めなかった映像を「ゴールデンゲートの日没」に差し替える。予備も読めなければ次の映像へ。
    func replaceWithFallback(_ item: AVPlayerItem) {
        let failed = aerials[ObjectIdentifier(item)]
        let wasCurrent = item === player.currentItem
        player.remove(item)
        forget(item)
        if let failed, failed.id == AerialLibrary.fallbackID { library.excluded.insert(failed.id) }
        enqueueFallback(after: failed)
        if wasCurrent { loadStarted = Date() }
    }

    /// 1 本終わって次へ進んだら、さらに次を先読みする。
    func currentChanged() {
        // 列から外れた映像の監視をやめる
        let live = Set(player.items().map { ObjectIdentifier($0) })
        for k in aerials.keys where !live.contains(k) { aerials[k] = nil; statusObs[k] = nil }
        guard let item = player.currentItem else {
            ready = false
            if showing && !dark { startFirst() }
            return
        }
        ready = item.status == .readyToPlay
        if showing {
            log("next: \(current?.label ?? "-")")
            if player.items().count < 2, let n = library.next() { enqueue(n) }
        }
    }

    /// 最初の 1 本を読み込む（自動再生の少し前、手動再生のとき）。
    func startFirst() {
        guard metadataTask == nil else { return }
        guard let a = library.next() ?? localFallback else { return }
        ready = false
        preparing = true
        loadStarted = Date()
        warmedAt = Date()
        enqueue(a)
    }

    func request(manual: Bool) {
        guard !showing, !quitting else { return }
        if displaysAsleep || screenIsLocked() { return }
        self.manual = manual
        showRequested = true
        if player.currentItem == nil { startFirst() }
        // 手動再生は、用意ができていなくてもすぐ画面を覆い、用意でき次第流す
        if manual { showRequested = true; showNow() } else { showIfRequested() }
    }

    func showIfRequested() {
        guard showRequested, ready, !showing else { return }
        showNow()
    }

    func showNow(playVideo: Bool = true) {
        guard !showing, !displaysAsleep, !screenIsLocked() else { return }
        let screens = targetScreens()
        guard !screens.isEmpty else {
            if !missingScreenLogged { log("screen not found: \(opts.screenName)"); missingScreenLogged = true }
            showRequested = false
            return
        }
        missingScreenLogged = false
        show(on: screens, playVideo: playVideo)
    }

    /// 1 つのプレーヤーを全部の画面のウインドウで共有し、同じ映像を流す。
    func show(on screens: [NSScreen], playVideo: Bool) {
        for screen in screens {
        let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        w.backgroundColor = .black
        w.isOpaque = true
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        w.ignoresMouseEvents = true
        let v = VideoView(frame: NSRect(origin: .zero, size: screen.frame.size))
        if playVideo { v.playerLayer.player = player }
        w.contentView = v
        w.setFrame(screen.frame, display: true)
        w.orderFrontRegardless()
        windows.append(w)
        }
        showing = true
        showRequested = false
        shownAt = Date()
        lastAdvance = Date()
        stalledSince = nil
        playingLogged = false
        if playVideo {
            player.play()
            // 再生中に次の映像を先読みする
            if player.items().count < 2, let n = library.next() { enqueue(n) }
            log(String(format: "show(%@): idle=%.3fs screens=%d %@", manual ? "manual" : "auto", hidIdleTime(), windows.count, current?.label ?? "-"))
        }
    }

    func hide(reason: String) {
        showRequested = false
        guard showing else { return }
        showing = false
        player.pause()
        clearQueue()
        ready = false
        preparing = false
        for w in windows { w.orderOut(nil); w.contentView = nil }
        windows.removeAll()
        log("hide: \(reason)")
        if dark {
            darkSince = nil
            backlight.restore()
        }
        // 次の手動再生・自動再生ですぐ出せるよう、最初の 1 本を読んでおく
        if !displaysAsleep && !screenIsLocked() { startFirst() }
    }

    @objc func tick() {
        guard !quitting else { return }
        let locked = screenIsLocked()
        if wasLocked && !locked { baseline = Date() }
        wasLocked = locked

        // 最初の 1 本が 20 秒で読めなければ予備へ
        if !dark, preparing, !ready, Date().timeIntervalSince(loadStarted) > 20 {
            let stalled = current ?? metadataCandidate
            log("timeout: \(stalled?.label ?? "metadata")")
            clearQueue()
            if let stalled, stalled.id == AerialLibrary.fallbackID { library.excluded.insert(stalled.id) }
            loadStarted = Date()
            enqueueFallback(after: stalled)
        }

        if showing {
            if locked { hide(reason: "locked"); return }
            if targetScreens().count != windows.count { hide(reason: "screens changed"); return }
            if let darkSince {
                // ショートカットを離す操作を除き、暗転したあとの入力ですぐ閉じる。
                let idle = Self.wakeEvents.lazy.map { hidIdleTime(eventType: $0) }.min() ?? .infinity
                if idle < Date().timeIntervalSince(darkSince) {
                    hide(reason: String(format: "input (idle=%.2fs)", idle))
                }
                return
            }
            // 表示したあとの入力で閉じる。手動再生はキーを離す分の 1 秒を待つ。
            let grace = manual ? 1.0 : 0.3
            let sinceShow = Date().timeIntervalSince(shownAt)
            let h = hidIdleTime()
            if sinceShow > grace, h < sinceShow - grace { hide(reason: String(format: "input (idle=%.2fs)", h)) }
            else if opts.darkAfter > 0, sinceShow >= opts.darkAfter { goDark() }
            else if stalledTooLong() { skipStalled() }
            else if opts.advanceAfter > 0, Date().timeIntervalSince(lastAdvance) > opts.advanceAfter {
                lastAdvance = Date()
                player.advanceToNextItem()
            }
            return
        }
        if displaysAsleep || locked {
            showRequested = false
            return
        }
        // 戻しきれなかった明るさ（スリープ中に閉じた、前回落ちた）を 10 秒ごとに戻し直す
        if Date().timeIntervalSince(lastRestoreTry) > 10 {
            lastRestoreTry = Date()
            backlight.restore()
        }

        let i = idle()
        // 最初の 1 本はいつも読んでおく（⌥S ですぐ出すため）。30 分たったら読み直す。
        if player.currentItem == nil {
            startFirst()
        } else if Date().timeIntervalSince(warmedAt) > 1800, !showRequested, i < opts.idleSeconds - opts.preloadSeconds {
            log("rewarm")
            clearQueue()
            startFirst()
        }
        if i >= opts.idleSeconds, !showRequested {
            request(manual: false)
        } else if showRequested, !manual, i < opts.idleSeconds {
            showRequested = false   // 用意を待つ間に操作された
        }
    }

    /// 節電：映像を止めて真っ黒にし、外部ディスプレイの明るさを 0 にする。画面はつないだままなので USB-C の給電も続く。
    func goDark() {
        darkSince = Date()
        player.pause()
        clearQueue()
        preparing = false
        ready = false
        for window in windows {
            (window.contentView as? VideoView)?.playerLayer.player = nil
        }
        backlight.dim()
        log(String(format: "dark: after %.0fs", Date().timeIntervalSince(shownAt)))
    }

    /// 表示中に 3 秒以上止まっている（読み込み待ちで 1 コマ目のまま）か。
    func stalledTooLong() -> Bool {
        let waiting = !preparing && player.timeControlStatus != .playing
        if !waiting { stalledSince = nil; return false }
        if stalledSince == nil { stalledSince = Date() }
        return Date().timeIntervalSince(stalledSince!) > 3
    }

    /// 止まった映像を飛ばす。次が用意できていれば次へ、なければ保存済みの予備へ。
    func skipStalled() {
        stalledSince = nil
        log("stall: \(current?.label ?? "-")")
        let items = player.items()
        if items.count >= 2, items[1].status == .readyToPlay {
            player.advanceToNextItem()
        } else {
            let stalled = current
            clearQueue()
            ready = false
            preparing = true
            loadStarted = Date()
            enqueueFallback(after: stalled)
        }
        player.play()
    }

    // MARK: 手動再生

    /// すぐに節電に入る（真っ黒＋明るさ 0）。触ったら元に戻る。
    @objc func ecoNow() {
        log("eco request")
        guard !dark, !quitting, !displaysAsleep, !screenIsLocked() else { return }
        if !showing {
            manual = true
            showNow(playVideo: false)
            guard showing else { return }
        }
        goDark()
    }

    @objc func playNow() {
        log("manual request")
        request(manual: true)
    }

    @objc func quit() {
        guard !quitting else { return }
        quitting = true
        backlight.restore { NSApp.terminate(nil) }
    }
}

// MARK: - Option + S（今すぐ再生）・Option + E（今すぐ節電、Eco の E）
// Carbon のホットキー。アクセシビリティの許可は要らない。登録している間、ほかのアプリでこのキー（ß・´）は入力されない。

var hotKeyRefs: [EventHotKeyRef?] = [nil, nil]
func registerHotKeys(_ controller: Controller) {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let ctx = Unmanaged.passUnretained(controller).toOpaque()
    InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
        var hk = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
        guard status == noErr, hk.signature == OSType(0x50413332), (hk.id == 1 || hk.id == 2), let ctx else {
            return OSStatus(eventNotHandledErr)
        }
        let c = Unmanaged<Controller>.fromOpaque(ctx).takeUnretainedValue()
        let isEco = hk.id == 2
        DispatchQueue.main.async { if isEco { c.ecoNow() } else { c.playNow() } }
        return noErr
    }, 1, &spec, ctx, nil)
    for (n, key, name) in [(UInt32(1), kVK_ANSI_S, "Option+S"), (UInt32(2), kVK_ANSI_E, "Option+E")] {
        let id = EventHotKeyID(signature: OSType(0x50413332), id: n) // 'PA32'
        let st = RegisterEventHotKey(UInt32(key), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &hotKeyRefs[Int(n) - 1])
        log("hotkey \(name): \(st == noErr ? "registered" : "failed \(st)")")
    }
}

// MARK: - self test

func selftest(_ lib: AerialLibrary) -> Int32 {
    func out(_ s: String) { print(s); fflush(stdout) }
    var counts: [String: Int] = [:]
    for a in lib.all { counts[a.category, default: 0] += 1 }
    out("catalog: \(lib.all.count) \(counts.sorted { $0.key < $1.key })")
    out("fallback: \(lib.fallback?.label ?? "なし") local=\(lib.fallback.map { $0.playURL.isFileURL } ?? false)")
    let n = lib.all.count
    var prev: Aerial?
    var ok = true
    for cycle in 0..<20 {
        var seen = Set<String>()
        for i in 0..<n {
            guard let a = lib.next() else { ok = false; break }
            if a == prev { out("NG: 連続 cycle=\(cycle) i=\(i) \(a.label)"); ok = false }
            seen.insert(a.id)
            prev = a
        }
        if seen.count != n { out("NG: cycle=\(cycle) 一巡で \(seen.count)/\(n)"); ok = false }
    }
    out("shuffle 20 巡: \(ok ? "OK" : "NG")")
    if let remote = lib.all.first(where: { !$0.playURL.isFileURL }) {
        let item = AVPlayerItem(url: remote.playURL)
        let p = AVPlayer(playerItem: item)
        p.isMuted = true
        let end = Date().addingTimeInterval(30)
        while item.status == .unknown, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
        out("remote load \(remote.label): \(item.status == .readyToPlay ? "readyToPlay" : "status=\(item.status.rawValue) \(item.error?.localizedDescription ?? "timeout")")")
        if item.status != .readyToPlay { ok = false }
    }
    return ok ? 0 : 1
}

// MARK: - main

let opts = Options(CommandLine.arguments)
let library: AerialLibrary
do { library = try AerialLibrary() } catch {
    log("manifest を読めない: \(error.localizedDescription)")
    exit(1)
}
if opts.selftest { exit(selftest(library)) }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = Controller(opts: opts, library: library)

// メニューバーの山のアイコン →「今すぐ再生」
let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
if let icon = NSImage(systemSymbolName: "mountain.2.fill", accessibilityDescription: "空撮") {
    icon.isTemplate = true
    statusItem.button?.image = icon
} else {
    statusItem.button?.title = "空撮"
}
statusItem.button?.toolTip = "空撮"
let menu = NSMenu()
menu.autoenablesItems = false
let brightnessMenu = BrightnessMenu(menu: menu)
let playItem = NSMenuItem(title: "今すぐ再生", action: #selector(Controller.playNow), keyEquivalent: "s")
playItem.keyEquivalentModifierMask = [.option]
playItem.target = controller
menu.addItem(playItem)
let ecoItem = NSMenuItem(title: "今すぐ節電", action: #selector(Controller.ecoNow), keyEquivalent: "e")
ecoItem.keyEquivalentModifierMask = [.option]
ecoItem.target = controller
menu.addItem(ecoItem)
menu.addItem(.separator())
// 明るさキーの許可がないときだけ出す
final class KeyPermission: NSObject {
    @objc func open() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}
let keyPermission = KeyPermission()
let permItem = NSMenuItem(title: "明るさキーを外部ディスプレイにも効かせる（許可が要る）…", action: #selector(KeyPermission.open), keyEquivalent: "")
permItem.target = keyPermission
menu.addItem(permItem)
let permissionSeparator = NSMenuItem.separator()
menu.addItem(permissionSeparator)
let quitItem = NSMenuItem(title: "終了（次のログインで再び起動）", action: #selector(Controller.quit), keyEquivalent: "")
quitItem.target = controller
menu.addItem(quitItem)
statusItem.menu = menu

registerHotKeys(controller)

// 明るさキー：許可があれば始める。なければ一度だけ許可のダイアログを出し、許可されたら 5 秒以内に始める
BrightnessKeys.shared.wakeFromEco = { [weak controller] in
    guard let controller, controller.dark else { return false }
    controller.hide(reason: "brightness key")
    return true
}
BrightnessKeys.shared.start(prompt: true)
func updateKeyPermissionItem() {
    let keys = BrightnessKeys.shared
    permItem.isHidden = keys.active
    permissionSeparator.isHidden = keys.active
    permItem.title = keys.trusted
        ? "明るさキーのアクセシビリティ設定を開く…"
        : "明るさキーを外部ディスプレイにも効かせる（許可が要る）…"
}
updateKeyPermissionItem()
let keyTimer = Timer(timeInterval: 5, repeats: true) { _ in
    BrightnessKeys.shared.start(prompt: false)
    updateKeyPermissionItem()
}
RunLoop.main.add(keyTimer, forMode: .common)

// launchctl kill SIGUSR1 gui/$(id -u)/local.workos.pa32qcv-idle-video
signal(SIGUSR1, SIG_IGN)
let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
usr1.setEventHandler { controller.playNow() }
usr1.resume()
// launchctl kill SIGUSR2 gui/$(id -u)/local.workos.pa32qcv-idle-video（今すぐ節電）
signal(SIGUSR2, SIG_IGN)
let usr2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
usr2.setEventHandler { controller.ecoNow() }
usr2.resume()

log("start: idle=\(opts.idleSeconds)s screen=\(opts.screenName.isEmpty ? "all" : opts.screenName) catalog=\(library.all.count)")
let timer = Timer(timeInterval: 0.25, target: controller, selector: #selector(Controller.tick), userInfo: nil, repeats: true)
RunLoop.main.add(timer, forMode: .common)
app.run()
