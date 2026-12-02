import Foundation

/// Apple 純正の空撮（風景・街並み・水中）の一覧を読み、重ならない順でシャッフルして返す。
struct Aerial: Equatable {
    let id: String
    let label: String
    let category: String
    let remoteURL: URL

    /// Mac に取得済みならそのファイル、なければ Apple の配信元。
    var playURL: URL {
        let local = AerialLibrary.videosDir.appendingPathComponent("\(id).mov")
        return FileManager.default.fileExists(atPath: local.path) ? local : remoteURL
    }
}

final class AerialLibrary {
    static let baseDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.wallpaper/aerials")
    static let videosDir = baseDir.appendingPathComponent("videos")
    static let manifest = baseDir.appendingPathComponent("manifest/entries.json")

    /// 予備の映像「ゴールデンゲートの日没」
    static let fallbackID = "4207734D-74FE-4F92-B5E1-6EC8DEE24A15"

    static let categories: [String: String] = [
        "A33A55D9-EDEA-4596-A850-6C10B54FBBB5": "landscape",
        "5EF41171-4862-4F93-800C-AD86CE5E6891": "cityscape",
        "8BE8B524-6EAE-43F5-A3E8-01DCFA1BCD4B": "underwater",
    ]

    let all: [Aerial]
    let fallback: Aerial?
    private var bag: [Aerial] = []
    /// 4K 未満・短すぎる・読めないと分かった映像。以後は選ばない。
    var excluded: Set<String> = []
    private var last: Aerial?

    init() throws {
        let data = try Data(contentsOf: Self.manifest)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let assets = root["assets"] as? [[String: Any]] else {
            throw NSError(domain: "AerialLibrary", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "entries.json の形式が想定と違う"])
        }
        var list: [Aerial] = []
        var fb: Aerial?
        for a in assets {
            guard let id = a["id"] as? String,
                  let urlStr = a["url-4K-SDR-240FPS"] as? String,
                  let url = URL(string: urlStr) else { continue }
            let label = a["accessibilityLabel"] as? String ?? id
            let cats = a["categories"] as? [String] ?? []
            if id == Self.fallbackID {
                fb = Aerial(id: id, label: label, category: "fallback", remoteURL: url)
            }
            guard (a["includeInShuffle"] as? Bool) == true,
                  let cat = cats.compactMap({ Self.categories[$0] }).first else { continue }
            list.append(Aerial(id: id, label: label, category: cat, remoteURL: url))
        }
        all = list
        fallback = fb
    }

    /// 全部を一巡するまで同じ映像を出さない。一巡の境目でも同じ映像を続けない。
    func next() -> Aerial? {
        if all.allSatisfy({ excluded.contains($0.id) }) { return nil }
        while let a = draw() {
            if !excluded.contains(a.id) {
                last = a
                return a
            }
        }
        return nil
    }

    private func draw() -> Aerial? {
        if bag.isEmpty {
            bag = all.filter { !excluded.contains($0.id) }.shuffled()
            if bag.count > 1, let l = last, bag.first == l {
                bag.swapAt(0, Int.random(in: 1..<bag.count))
            }
        }
        guard !bag.isEmpty else { return nil }
        return bag.removeFirst()
    }
}
