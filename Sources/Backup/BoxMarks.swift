import SwiftUI
import Photos

/// 백업함 사진의 별점(6 = 💎)·하트·메모
struct BoxMark: Equatable, Sendable { var rating = 0; var favorite = false; var caption = "" }

/// 아직 외장하드의 기록 파일에 못 적은 것 (nil = 안 바꿈)
struct BoxEdit: Codable, Equatable, Sendable {
    var rating: Int?; var favorite: Bool?; var caption: String?
    var folder: String?; var size: Int64?      // 기록에 없던 파일이면 새로 적을 때 쓴다
}

/// 외장하드의 앨범 폴더 하나
struct BoxPlace: Sendable {
    let server: ServerConfig, dir: Data
    var key: String { server.id.uuidString + "|" + dir.base64EncodedString() }
    /// 앨범 폴더 안의 캐릭터 폴더 이름 (바로 아래면 "")
    func folder(of it: RemoteItem) -> String { TextDecoding.decodeName(folderBytes(of: it), encoding: server.encoding) }
    func folderBytes(of it: RemoteItem) -> Data {
        guard it.pathData.count > dir.count, it.pathData.starts(with: dir) else { return Data() }
        let parts = it.pathData.dropFirst(dir.count).split(separator: UInt8(ascii: "/"))
        return parts.count > 1 ? Data(parts[0]) : Data()
    }
}

/// 별점·하트·메모를 외장하드의 기록(album.json)에 적는다. 같은 사진이 아이폰에도 있으면 그쪽도 함께 바꾼다.
/// 서버에 못 적은 것은 이 기기에 남겨 두었다가 다음에 그 폴더를 열 때 적는다
@MainActor @Observable
final class BoxMarks {
    static let shared = BoxMarks()
    private var marks: [String: BoxMark] = [:]
    private var pending: [String: [String: BoxEdit]] = [:]
    private(set) var failed: Set<String> = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

    private static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("box-edits.json")
    private init() {
        if let d = try? Data(contentsOf: Self.file), let p = try? JSONDecoder().decode([String: [String: BoxEdit]].self, from: d) { pending = p }
    }
    private func save() {
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(pending).write(to: Self.file, options: .atomic)
    }

    func mark(_ p: BoxPlace, _ name: String) -> BoxMark { marks[p.key + "|" + name] ?? BoxMark() }
    /// 연결이 안 돼 아직 못 적은 개수
    func waiting(_ p: BoxPlace) -> Int { failed.contains(p.key) ? pending[p.key]?.count ?? 0 : 0 }

    /// 폴더를 열 때: 기록 → 못 적은 것 → 아이폰에 있는 사진은 지금 아이폰의 값
    func load(_ p: BoxPlace, _ info: BackupEngine.Info?, names: [String], phone: [String: [String]], library: PhotoLibrary) {
        let wait = pending[p.key] ?? [:]
        var assets: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: phone.values.compactMap(\.first), options: nil).enumerateObjects { a, _, _ in assets[a.localIdentifier] = a }
        let by = Dictionary((info?.photos ?? []).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for n in names {
            var m = BoxMark()
            if let i = by[n] { m = BoxMark(rating: i.rating ?? 0, favorite: i.favorite ?? false, caption: i.caption ?? "") }
            if let e = wait[n] { Self.apply(e, &m) }
            else if let id = BackupName.hash(n).flatMap({ phone[$0]?.first }), let a = assets[id] {
                m = BoxMark(rating: Diamonds.shared.level(a), favorite: a.isFavorite, caption: library.captions[id] ?? m.caption)
            }
            if mark(p, n) != m { marks[p.key + "|" + n] = m }
        }
        if !wait.isEmpty { flush(p, after: 0) }
    }

    private static func apply(_ e: BoxEdit, _ m: inout BoxMark) {
        if let r = e.rating { m.rating = r }
        if let f = e.favorite { m.favorite = f }
        if let c = e.caption { m.caption = c }
    }

    func set(_ items: [RemoteItem], in p: BoxPlace, _ e: BoxEdit, phone: [String: [String]], library: PhotoLibrary) {
        for it in items {
            var m = mark(p, it.name); Self.apply(e, &m)
            marks[p.key + "|" + it.name] = m
            var q = pending[p.key]?[it.name] ?? BoxEdit()
            if let r = e.rating { q.rating = r }
            if let f = e.favorite { q.favorite = f }
            if let c = e.caption { q.caption = c }
            q.folder = p.folder(of: it); q.size = it.size
            pending[p.key, default: [:]][it.name] = q
        }
        save()
        flush(p, after: 0.8)
        let ids = items.compactMap { BackupName.hash($0.name) }.flatMap { phone[$0] ?? [] }
        guard !ids.isEmpty else { return }
        Task {
            if let r = e.rating { await library.setRating(ids: ids, r) }
            if let f = e.favorite { await library.setFavorite(ids: ids, f) }
            if let c = e.caption {
                var l: [PHAsset] = []
                PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in l.append(a) }
                for a in l { _ = await library.setCaption(a, c) }
            }
        }
    }

    /// 잇달아 매기면 모아서 한 번에 적는다
    private func flush(_ p: BoxPlace, after s: Double) {
        guard tasks[p.key] == nil else { return }
        tasks[p.key] = Task {
            if s > 0 { try? await Task.sleep(for: .seconds(s)) }
            let now = pending[p.key] ?? [:]
            var ok = true
            if !now.isEmpty {
                do {
                    try await BackupEngine.editInfo(p.dir, server: p.server) { Self.write(now, &$0) }
                    var rest = pending[p.key] ?? [:]
                    for (n, e) in now where rest[n] == e { rest[n] = nil }
                    pending[p.key] = rest.isEmpty ? nil : rest
                    save()
                } catch { ok = false }
            }
            tasks[p.key] = nil
            if ok {
                failed.remove(p.key)
                if pending[p.key] != nil { flush(p, after: 0.3) }
            } else { failed.insert(p.key) }
        }
    }

    nonisolated private static func write(_ edits: [String: BoxEdit], _ info: inout BackupEngine.Info) {
        var at = Dictionary(info.photos.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { a, _ in a })
        for (n, e) in edits.sorted(by: { $0.key < $1.key }) {
            if at[n] == nil {
                at[n] = info.photos.count
                info.photos.append(.init(name: n, date: BackupName.date(n), char: e.folder.flatMap { $0.isEmpty ? nil : $0 }, folder: e.folder, size: e.size))
            }
            let i = at[n]!
            if let r = e.rating { info.photos[i].rating = r > 0 ? r : nil }
            if let f = e.favorite { info.photos[i].favorite = f ? true : nil }
            if let c = e.caption { info.photos[i].caption = c.isEmpty ? nil : c }
        }
    }

    /// 다 적힐 때까지 기다린다 (시험용·옮기기 전). 못 적었으면 false
    func settle(_ p: BoxPlace) async -> Bool {
        if pending[p.key] != nil { flush(p, after: 0) }
        while let t = tasks[p.key] { await t.value }
        return pending[p.key] == nil
    }
}

/// 백업함의 필터
enum BoxFilter {
    static func match(_ it: RemoteItem, _ m: BoxMark, _ f: GridFilter) -> Bool {
        if f.favoritesOnly && !m.favorite { return false }
        if !f.ratings.isEmpty && !f.ratings.contains(m.rating) { return false }
        let l = label(it)
        if !f.exts.isEmpty && !f.exts.contains(ExtFilter.known.contains(l) ? l : "기타") { return false }
        if !f.media.isEmpty {
            let moving = l == "GIF" || l == "WEBP"
            let ok = (f.media.contains(.photo) && it.kind == .image) || (f.media.contains(.video) && it.kind == .video) || (f.media.contains(.animated) && moving)
            if !ok { return false }
        }
        return true
    }
    /// 사진 화면과 같은 확장자 이름
    static func label(_ it: RemoteItem) -> String {
        switch it.ext { case "jpeg": "JPG"; case "heif": "HEIC"; case "": "?"; default: it.ext.uppercased() }
    }
}

// MARK: - 휴지통

/// 외장하드의 사진을 지우지 않고 휴지통 폴더로 옮긴다. 안의 모양은 원래와 똑같아서 그대로 되돌릴 수 있다
enum BoxTrash {
    static let folder = "_휴지통"
    static func title(_ name: String) -> String { name == folder ? "휴지통" : name }

    /// 앨범 폴더 사이로 사진을 옮긴다 (기록도 함께). 중간에 끊겨 다시 해도 된다
    static func transfer(_ items: [RemoteItem], live: [String: RemoteItem], from: [String], to: [String], root: Data, server: ServerConfig) async throws {
        let src = BackupTarget.path(root, from, server), dst = BackupTarget.path(root, to, server)
        let place = BoxPlace(server: server, dir: src)
        let files = items + items.compactMap { live[$0.baseName] }
        try await runBlocking {
            try BackupEngine.infoLock.withLock {
                try FTPPool.shared.with(server, lane: .backup) { c in
                    for k in 1...to.count { try c.makeDir(BackupTarget.path(root, Array(to.prefix(k)), server)) }
                    var dirs: Set<Data> = [Data()]
                    for f in files {
                        let sub = place.folderBytes(of: f)
                        let d = sub.isEmpty ? dst : RemoteItem.childPath(parent: dst, nameBytes: sub)
                        if dirs.insert(sub).inserted { try c.makeDir(d) }
                        let t = RemoteItem.childPath(parent: d, nameBytes: Data(f.name.utf8))
                        if try c.exists(f.pathData) == false, try c.exists(t) == true { continue }     // 지난번에 이미 옮김
                        if try c.exists(t) == true {
                            // 그 자리에 같은 이름이 있으면, 끝까지 읽어 똑같을 때만 하나로
                            guard try FolderTidy.digest(c, t, StopFlag()) == FolderTidy.digest(c, f.pathData, StopFlag()) else {
                                throw FTPError("옮길 자리에 이름이 같은 다른 파일이 있어요: \(f.name)")
                            }
                            try c.delete(f.pathData)
                        } else { try c.rename(f.pathData, to: t) }
                    }
                    guard var a = try BackupEngine.readInfoToUpdate(c, src) else { return }
                    let names = Set(items.map(\.name))
                    var b = try BackupEngine.readInfoToUpdate(c, dst) ?? BackupEngine.Info(photos: [], byChar: a.byChar, album: a.album)
                    let have = Set(b.photos.map(\.name))
                    b.photos = NAILabels.place(a.photos.filter { names.contains($0.name) && !have.contains($0.name) }, into: b.photos) { $0.char ?? "" }
                    try BackupEngine.putInfo(c, dst, b)
                    a.photos.removeAll { names.contains($0.name) }
                    try BackupEngine.putInfo(c, src, a)
                    // 휴지통에서 다 꺼냈으면 빈 폴더 치우기
                    if from.first == folder {
                        for k in stride(from: from.count, to: 0, by: -1) {
                            guard try FolderTidy.sweep(c, BackupTarget.path(root, Array(from.prefix(k)), server), root: root) else { break }
                        }
                    }
                }
            }
        }
    }
}
