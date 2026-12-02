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

struct ExternalDisplay {
    let entryID: UInt64
    let service: IOAVServiceRef
    let identity: String?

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
            out.append(ExternalDisplay(entryID: id, service: av, identity: identity(of: av)))
        }
        return out
    }

    private static func identity(of service: IOAVServiceRef) -> String? {
        var edid: Unmanaged<CFData>?
        guard IOAVServiceCopyEDID(service, &edid) == KERN_SUCCESS, let edid else { return nil }
        let data = edid.takeRetainedValue()
        guard CFDataGetLength(data) >= 128, let bytes = CFDataGetBytePtr(data) else { return nil }
        let base = UnsafeBufferPointer(start: bytes, count: 128)
        let binarySerial = base[12..<16]
        let serial: Data
        if binarySerial.contains(where: { $0 != 0 }) && binarySerial.contains(where: { $0 != 255 }) {
            serial = Data(binarySerial)
        } else {
            guard let offset = stride(from: 54, to: 126, by: 18).first(where: {
                base[$0] == 0 && base[$0 + 1] == 0 && base[$0 + 3] == 0xff
            }) else { return nil }
            let value = base[(offset + 5)..<(offset + 18)].prefix { $0 != 0 && $0 != 10 }
            guard value.contains(where: { $0 != 32 && $0 != 48 && $0 != 255 }) else { return nil }
            serial = Data(value)
        }
        let digest = SHA256.hash(data: Data(base[8..<12]) + serial)
        return "edid:" + digest.map { String(format: "%02x", $0) }.joined()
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

// 内蔵ディスプレイ（MacBook）の明るさは DisplayServices（非公開フレームワーク）で読み書きする。
enum BuiltinBrightness {
    typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    static let getFn: Get? = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: Get.self) }
    static let setFn: Set? = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: Set.self) }

    static func displayID() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &n) == .success else { return nil }
        return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 }
    }
    static func get() -> Float? {
        guard let id = displayID(), let f = getFn else { return nil }
        var v: Float = 0
        return f(id, &v) == 0 ? v : nil
    }
    static func set(_ v: Float) -> Bool {
        guard let id = displayID(), let f = setFn else { return false }
        return f(id, v) == 0
    }
}

/// 長く空撮を流したら外部ディスプレイの明るさを 0 にし、戻すときに元の値へ戻す。
/// 元の値はファイルに控え、途中で落ちても次の起動で戻す。
final class BacklightSaver {
    static let stateURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/PA32QCV Idle Video/saved-brightness.json")
    private let queue = DispatchQueue(label: "ddc")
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
