import Foundation
import IOKit
import CoreGraphics
import CryptoKit

// 外部ディスプレイの明るさを DDC/CI（VCP 0x10）で読み書きする。
// Apple シリコンの IOAVService（DCPAVServiceProxy, Location = External）から I2C アドレス 0x37 に送る。
// 電源モード（VCP 0xD6）は使わない：PA32QCV では休ませると Mac から外れ、DDC で起こせず、USB-C の給電も止まった（2026-12-02 実測）。

typealias IOAVServiceRef = CFTypeRef
@_silgen_name("IOAVServiceCreateWithService")
func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<IOAVServiceRef>?
@_silgen_name("IOAVServiceReadI2C")
func IOAVServiceReadI2C(_ service: IOAVServiceRef, _ chipAddress: UInt32, _ offset: UInt32, _ outputBuffer: UnsafeMutableRawPointer, _ outputBufferSize: UInt32) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C")
func IOAVServiceWriteI2C(_ service: IOAVServiceRef, _ chipAddress: UInt32, _ dataAddress: UInt32, _ inputBuffer: UnsafeMutableRawPointer, _ inputBufferSize: UInt32) -> IOReturn
@_silgen_name("IOAVServiceCopyEDID")
func IOAVServiceCopyEDID(_ service: IOAVServiceRef, _ edid: UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn

/// DDC/CI は 1 本の列で順に送る（同時に送ると I2C の応答が混ざる）。
let ddcQueue = DispatchQueue(label: "ddc")

struct DisplayHardwareID {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32

    init(screen id: CGDirectDisplayID) {
        vendor = CGDisplayVendorNumber(id)
        model = CGDisplayModelNumber(id)
        serial = CGDisplaySerialNumber(id)
    }

    init(edid: UnsafeBufferPointer<UInt8>) {
        vendor = UInt32(edid[8]) << 8 | UInt32(edid[9])
        model = UInt32(edid[10]) | UInt32(edid[11]) << 8
        serial = (12..<16).reduce(0) { $0 | UInt32(edid[$1]) << (8 * ($1 - 12)) }
    }

    var hasSerial: Bool { serial != 0 && serial != .max }

    func sameModel(as other: DisplayHardwareID) -> Bool {
        vendor != 0 && vendor == other.vendor && model == other.model
    }
}

struct ExternalDisplay {
    let entryID: UInt64
    let service: IOAVServiceRef
    let identity: String?
    let hardwareID: DisplayHardwareID?

    static func all() -> [ExternalDisplay] {
        var out: [ExternalDisplay] = []
        var it = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return out }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let loc = IORegistryEntryCreateCFProperty(s, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            guard loc == "External", let av = IOAVServiceCreateWithService(kCFAllocatorDefault, s)?.takeRetainedValue() else { continue }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(s, &id) == KERN_SUCCESS else { continue }
            let (identity, hardwareID) = identifiers(of: av)
            out.append(ExternalDisplay(entryID: id, service: av, identity: identity, hardwareID: hardwareID))
        }
        return out
    }

    /// 対応が一意な画面だけを返す。順番が変わっても別の画面へ送らない。
    static func match(_ screens: [CGDirectDisplayID: DisplayHardwareID]) -> [CGDirectDisplayID: ExternalDisplay] {
        let displays = all().filter { $0.hardwareID != nil }
        var result: [CGDirectDisplayID: ExternalDisplay] = [:]
        for (id, screen) in screens {
            let sameModel = displays.filter { $0.hardwareID.map(screen.sameModel) == true }
            let sameModelScreens = screens.values.filter(screen.sameModel)
            if screen.hasSerial {
                let exact = sameModel.filter { $0.hardwareID?.serial == screen.serial }
                if exact.count == 1, sameModelScreens.filter({ $0.serial == screen.serial }).count == 1 {
                    result[id] = exact.first
                    continue
                }
            }
            if sameModel.count == 1, sameModelScreens.count == 1,
               let display = sameModel.first, let hardware = display.hardwareID,
               !screen.hasSerial || !hardware.hasSerial {
                result[id] = display
            }
        }
        return result
    }

    private static func identifiers(of service: IOAVServiceRef) -> (String?, DisplayHardwareID?) {
        var edid: Unmanaged<CFData>?
        guard IOAVServiceCopyEDID(service, &edid) == KERN_SUCCESS, let edid else { return (nil, nil) }
        let data = edid.takeRetainedValue()
        guard CFDataGetLength(data) >= 128, let bytes = CFDataGetBytePtr(data) else { return (nil, nil) }
        let base = UnsafeBufferPointer(start: bytes, count: 128)
        let hardware = DisplayHardwareID(edid: base)
        let binarySerial = base[12..<16]
        let serial: Data
        if binarySerial.contains(where: { $0 != 0 }) && binarySerial.contains(where: { $0 != 255 }) {
            serial = Data(binarySerial)
        } else {
            guard let offset = stride(from: 54, to: 126, by: 18).first(where: {
                base[$0] == 0 && base[$0 + 1] == 0 && base[$0 + 3] == 0xff
            }) else { return (nil, hardware) }
            let value = base[(offset + 5)..<(offset + 18)].prefix { $0 != 0 && $0 != 10 }
            guard value.contains(where: { $0 != 32 && $0 != 48 && $0 != 255 }) else { return (nil, hardware) }
            serial = Data(value)
        }
        let digest = SHA256.hash(data: Data(base[8..<12]) + serial)
        return ("edid:" + digest.map { String(format: "%02x", $0) }.joined(), hardware)
    }

    func read(_ code: UInt8) -> (current: Int, max: Int)? {
        var req: [UInt8] = [0x82, 0x01, code, 0]
        req[3] = 0x6E ^ 0x51 ^ req[0] ^ req[1] ^ req[2]
        for _ in 0..<4 {
            _ = req.withUnsafeMutableBytes { IOAVServiceWriteI2C(service, 0x37, 0x51, $0.baseAddress!, 4) }
            usleep(50_000)
            var rep = [UInt8](repeating: 0, count: 12)
            let r = rep.withUnsafeMutableBytes { IOAVServiceReadI2C(service, 0x37, 0x51, $0.baseAddress!, 12) }
            if r == KERN_SUCCESS, rep[2] == 0x02, rep[3] == 0, rep[4] == code {
                return (Int(rep[8]) << 8 | Int(rep[9]), Int(rep[6]) << 8 | Int(rep[7]))
            }
            usleep(50_000)
        }
        return nil
    }

    /// 確かめずに 1 回だけ送る（スライダーやキーで動かしている間用）。
    @discardableResult
    func send(_ code: UInt8, _ value: Int) -> Bool {
        var p: [UInt8] = [0x84, 0x03, code, UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF), 0]
        p[5] = 0x6E ^ 0x51 ^ p[0] ^ p[1] ^ p[2] ^ p[3] ^ p[4]
        let result = p.withUnsafeMutableBytes { IOAVServiceWriteI2C(service, 0x37, 0x51, $0.baseAddress!, 6) }
        usleep(40_000)
        return result == KERN_SUCCESS
    }

    /// 書いたあと読み直して、値が入ったかを確かめる。
    func write(_ code: UInt8, _ value: Int) -> Bool {
        var p: [UInt8] = [0x84, 0x03, code, UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF), 0]
        p[5] = 0x6E ^ 0x51 ^ p[0] ^ p[1] ^ p[2] ^ p[3] ^ p[4]
        for _ in 0..<3 {
            _ = p.withUnsafeMutableBytes { IOAVServiceWriteI2C(service, 0x37, 0x51, $0.baseAddress!, 6) }
            usleep(100_000)
            if read(code)?.current == value { return true }
        }
        return false
    }
}

// macOS が直接調整できる画面の明るさは DisplayServices で読み書きする。
enum NativeBrightness {
    typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    static let getFn: Get? = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: Get.self) }
    static let setFn: Set? = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: Set.self) }

    static func get(_ id: CGDirectDisplayID) -> Float? {
        guard let getFn, setFn != nil else { return nil }
        var value: Float = 0
        guard getFn(id, &value) == 0, value.isFinite, (0...1).contains(value) else { return nil }
        return value
    }

    static func set(_ id: CGDirectDisplayID, _ value: Float) -> Bool {
        setFn?(id, value) == 0
    }
}

enum BuiltinBrightness {
    static func displayID() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &n) == .success else { return nil }
        return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 }
    }
    static func get() -> Float? {
        displayID().flatMap { NativeBrightness.get($0) }
    }
    static func set(_ v: Float) -> Bool {
        guard let id = displayID() else { return false }
        return NativeBrightness.set(id, v)
    }
}

/// 一覧とキーで同じ明るさを扱う。HDRでDDCの値が固定される画面はmacOSの輝度を優先する。
enum BrightnessControl {
    case ddc(ExternalDisplay)
    case native(CGDirectDisplayID)

    static func available(_ screens: [CGDirectDisplayID: DisplayHardwareID], hdr: Set<CGDirectDisplayID>)
        -> [CGDirectDisplayID: (control: BrightnessControl, value: (current: Int, max: Int))] {
        let matched = ExternalDisplay.match(screens)
        var result: [CGDirectDisplayID: (BrightnessControl, (current: Int, max: Int))] = [:]
        for id in screens.keys {
            var candidates: [BrightnessControl] = [.native(id)]
            if let display = matched[id] {
                candidates.insert(.ddc(display), at: hdr.contains(id) ? 1 : 0)
            }
            for control in candidates {
                if let value = control.read(), value.max > 0 {
                    result[id] = (control, value)
                    break
                }
            }
        }
        return result
    }

    func read() -> (current: Int, max: Int)? {
        switch self {
        case .ddc(let display): return display.read(0x10)
        case .native(let id): return NativeBrightness.get(id).map { (Int(($0 * 10_000).rounded()), 10_000) }
        }
    }

    @discardableResult
    func write(_ value: Int, verify: Bool) -> Bool {
        switch self {
        case .ddc(let display):
            return verify ? display.write(0x10, value) : display.send(0x10, value)
        case .native(let id):
            guard NativeBrightness.set(id, Float(value) / 10_000) else { return false }
            guard verify else { return true }
            return read().map { abs($0.current - value) <= 5 } ?? false
        }
    }

    func adjust(regular: Int, fine: Int) -> (current: Int, max: Int)? {
        guard let value = read(), value.max > 0 else { return nil }
        let delta = regular * max(1, value.max / 16) + fine * max(1, value.max / 64)
        let target = min(value.max, max(0, value.current + delta))
        guard target == value.current || write(target, verify: true) else { return nil }
        log("brightness keys: \(value.current) -> \(target)")
        return (target, value.max)
    }
}

/// 長く空撮を流したら外部ディスプレイの明るさを 0 にし、戻すときに元の値へ戻す。
/// 元の値はファイルに控え、途中で落ちても次の起動で戻す。
final class BacklightSaver {
    static let stateURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/PA32QCV Idle Video/saved-brightness.json")
    private let queue = ddcQueue
    /// ディスプレイの識別子 → 元の明るさ。queue の上だけで触る。
    private var saved: [String: Int] = [:]

    init() {
        if let d = try? Data(contentsOf: Self.stateURL),
           let m = try? JSONSerialization.jsonObject(with: d) as? [String: Int] {
            saved = m
        }
    }

    @discardableResult
    private func persist() -> Bool {
        do {
            if saved.isEmpty {
                if FileManager.default.fileExists(atPath: Self.stateURL.path) {
                    try FileManager.default.removeItem(at: Self.stateURL)
                }
            } else {
                let data = try JSONEncoder().encode(saved)
                let directory = Self.stateURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: Self.stateURL, options: .atomic)
            }
            return true
        } catch {
            log("brightness state: \(error.localizedDescription)")
            return false
        }
    }

    private static let builtinKey = "builtin"

    private func record(_ value: Int, for key: String) -> Bool {
        saved[key] = value
        if persist() { return true }
        saved[key] = nil
        return false
    }

    /// 明るさを 0 にする。すでに控えがある画面はそのまま（二重に控えない）。
    func dim() {
        queue.async {
            // 内蔵ディスプレイ（0〜1 を 1 万倍して控える）
            if self.saved[Self.builtinKey] == nil, let cur = BuiltinBrightness.get(), cur.isFinite, cur > 0, cur <= 1 {
                _ = self.record(max(1, Int((cur * 10000).rounded())), for: Self.builtinKey)
            }
            if let value = self.saved[Self.builtinKey] {
                let ok = BuiltinBrightness.set(0)
                log("dim: builtin \(value) -> 0 \(ok ? "ok" : "failed")")
            }
            let displays = ExternalDisplay.all()
            for d in displays {
                guard let key = d.identity, displays.filter({ $0.identity == key }).count == 1 else {
                    log("dim: display identity unavailable or ambiguous \(d.entryID)")
                    continue
                }
                if self.saved[key] == nil {
                    guard self.saved[String(d.entryID)] == nil else { continue }
                    guard let cur = d.read(0x10)?.current else { log("dim: read failed \(d.entryID)"); continue }
                    guard cur > 0, self.record(cur, for: key) else { continue }
                }
                let ok = d.write(0x10, 0)
                log("dim: \(d.entryID) \(self.saved[key] ?? -1) -> 0 \(ok ? "ok" : "failed")")
            }
        }
    }

    /// 控えた明るさに戻す。戻せなかった画面は控えを残し、次の restore で再び試す。
    func restore(completion: (() -> Void)? = nil) {
        queue.async {
            defer {
                if let completion { DispatchQueue.main.async { completion() } }
            }
            guard !self.saved.isEmpty else { return }
            let journal = self.saved
            let displays = ExternalDisplay.all()
            if let value = journal[Self.builtinKey], (1...10000).contains(value) {
                if BuiltinBrightness.set(Float(value) / 10000) {
                    self.saved[Self.builtinKey] = nil
                    log("restore: builtin -> \(value) ok")
                } else {
                    log("restore: builtin -> \(value) failed")
                }
            }
            for (key, value) in journal where key != Self.builtinKey && (1...65535).contains(value) {
                let matches = displays.filter { $0.identity == key || String($0.entryID) == key }
                guard matches.count == 1, let d = matches.first else { continue }
                if d.write(0x10, value) {
                    self.saved[key] = nil
                    log("restore: \(d.entryID) -> \(value) ok")
                } else {
                    log("restore: \(d.entryID) -> \(value) failed")
                }
            }
            if self.saved != journal && !self.persist() { self.saved = journal }
        }
    }
}
