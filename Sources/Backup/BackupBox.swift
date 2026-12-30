import SwiftUI
import Photos
import CryptoKit

// MARK: - 백업본 받기

/// 백업본을 외장하드에서 받아 온다 (공유·갤러리로 불러오기 공용)
@MainActor @Observable
final class BackupFetch {
    static let shared = BackupFetch()
    private(set) var running = false
    private(set) var done = 0
    private(set) var total = 0
    @ObservationIgnored private var flag = StopFlag()

    func stop() { flag.stop() }

    private static let outDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("backup-out", isDirectory: true)

    /// 지난번에 받아 둔 파일 치우기. 공유는 넘긴 뒤에도 잠깐 읽을 수 있어서 한 시간 지난 것만
    nonisolated static func cleanup(_ dir: URL) {
        let fm = FileManager.default
        for u in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            let d = (try? u.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if Date().timeIntervalSince(d) > 3600 { try? fm.removeItem(at: u) }
        }
    }

    /// 받은 파일들 (차례 그대로). 이름의 내용 지문과 맞는지 확인한다
    func files(_ items: [RemoteItem], server: ServerConfig) async throws -> [URL] {
        guard !running else { throw FTPError("이미 받는 중이에요") }
        running = true; done = 0; total = items.count
        let flag = StopFlag()
        self.flag = flag
        KeepAwake.shared.begin()
        defer { running = false; KeepAwake.shared.end() }
        Self.cleanup(Self.outDir)
        let dir = Self.outDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var next = 0
        return try await withThrowingTaskGroup(of: (Int, URL).self) { g in
            func add() {
                guard next < items.count, !flag.stopped else { return }
                let i = next; next += 1
                let it = items[i]
                g.addTask { (i, try await Self.one(it, to: dir, server: server, flag: flag)) }
            }
            for _ in 0..<3 { add() }
            var out = [URL?](repeating: nil, count: items.count)
            do {
                while let (i, u) = try await g.next() { out[i] = u; done += 1; add() }
            } catch { flag.stop(); throw error }
            if flag.stopped { throw BackupStopped() }
            return out.compactMap { $0 }
        }
    }

    nonisolated static func one(_ it: RemoteItem, to dir: URL, server: ServerConfig, flag: StopFlag) async throws -> URL {
        try await runBlocking {
            let url = dir.appendingPathComponent(it.name)
            try FTPPool.shared.with(server, lane: .backup) { c in
                if flag.stopped { throw BackupStopped() }
                FileManager.default.createFile(atPath: url.path, contents: nil)
                let h = try FileHandle(forWritingTo: url)
                defer { try? h.close() }
                var sha = SHA256()
                var bad: Error?
                let ok = try c.retrieve(it.pathData, offset: 0) { chunk in
                    let d = Data(buffer: chunk)
                    sha.update(data: d)
                    do { try h.write(contentsOf: d) } catch { bad = error; return false }
                    return !flag.stopped
                }
                if let bad { throw bad }
                if !ok { throw BackupStopped() }
                // 라이브 포토의 짝 영상은 사진의 지문을 이름으로 쓰므로 확인하지 않는다
                if let want = BackupName.hash(it.name), it.kind == .image || it.ext != "mov" {
                    let got = sha.finalize().prefix(6).map { String(format: "%02x", $0) }.joined()
                    if got != want { throw FTPError("외장하드의 파일이 처음 백업한 것과 달라요: \(it.name)") }
                }
            }
            return url
        }
    }
}

/// 백업함 썸네일을 받아 만드는 줄 (화면에 보이는 것만, 한 번에 세 개)
enum BoxThumbLoader {
    private static let queue: OperationQueue = {
        let q = OperationQueue(); q.maxConcurrentOperationCount = 3; q.qualityOfService = .userInitiated; return q
    }()

    static func load(_ it: RemoteItem, server: ServerConfig) async -> UIImage? {
        if let c = BackupThumbs.cached(it.name) { return c }
        let want = FileThumbs.Want()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
                queue.addOperation {
                    guard want.on else { cont.resume(returning: nil); return }
                    // 동영상은 통째로 받지 않고 앞부분 한 장면만
                    guard it.kind == .image, (it.size ?? 0) < 60 << 20 else {
                        cont.resume(returning: it.kind == .video ? FileThumbs.make(server, it) : nil); return
                    }
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("th-" + UUID().uuidString + "." + it.ext)
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    var data = Data()
                    _ = try? FTPPool.shared.with(server, lane: .backup) { c in
                        data.removeAll()
                        return try c.retrieve(it.pathData, offset: 0) { data.append($0.baseAddress!, count: $0.count); return want.on }
                    }
                    guard want.on, !data.isEmpty, (try? data.write(to: tmp)) != nil else { cont.resume(returning: nil); return }
                    cont.resume(returning: BackupThumbs.make(tmp, name: it.name))
                }
            }
        } onCancel: { want.on = false }
    }
}

// MARK: - 갤러리로 불러오기

enum BackupRestore {
    private final class Made: @unchecked Sendable { var ids: [String] = [] }

    /// 받은 파일을 원래 앨범으로 넣는다. 이미 이 기기에 있는 사진은 새로 만들지 않고 앨범에만 넣는다
    /// - path: 백업에서의 폴더 길 (마지막이 앨범)
    @MainActor
    static func run(_ items: [RemoteItem], live: [String: RemoteItem], info: BackupEngine.Info?, chars: [String: String] = [:], path: [String],
                    server: ServerConfig, library: PhotoLibrary, onMade: (([String], [RemoteItem]) -> Void)? = nil) async throws -> (added: Int, had: Int) {
        guard let album = try await album(path, library: library) else { throw FTPError("앨범을 만들지 못했어요") }
        // 이 기기에 이미 있는 것
        let byHash = BackupIndex.shared.byHash()
        var have: [String] = [], need: [RemoteItem] = []
        for it in items {
            let ids = BackupName.hash(it.name).flatMap { byHash[$0] } ?? []
            if let a = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).firstObject { have.append(a.localIdentifier) } else { need.append(it) }
        }
        if !have.isEmpty {
            try await put(have.map { ($0, BackupIndex.shared[$0].flatMap { chars[$0.name] }) }, into: album)
        }
        guard !need.isEmpty else { return (0, have.count) }
        let extra = need.compactMap { live[$0.baseName] }
        let urls = try await BackupFetch.shared.files(need + extra, server: server)
        defer { if let d = urls.first?.deletingLastPathComponent() { try? FileManager.default.removeItem(at: d) } }
        let pairs = Dictionary(urls.dropFirst(need.count).map { ($0.deletingPathExtension().lastPathComponent, $0) }, uniquingKeysWith: { a, _ in a })
        let meta = Dictionary((info?.photos ?? []).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var added = 0
        for start in stride(from: 0, to: need.count, by: 20) {
            let part = Array(start..<min(start + 20, need.count))
            let made = Made()
            try await PHPhotoLibrary.shared().performChanges {
                var holders: [PHObjectPlaceholder] = []
                for i in part {
                    let it = need[i], u = urls[i], m = meta[it.name]
                    let req = PHAssetCreationRequest.forAsset()
                    let o = PHAssetResourceCreationOptions()
                    o.originalFilename = it.name
                    req.addResource(with: it.kind == .video ? .video : .photo, fileURL: u, options: o)
                    if let v = pairs[it.baseName] { req.addResource(with: .pairedVideo, fileURL: v, options: nil) }
                    if let d = m?.date ?? BackupName.date(it.name) { req.creationDate = d }
                    if m?.favorite == true { req.isFavorite = true }
                    if let r = m?.rating, let v = PHAsset.Rating(rawValue: min(r, 5)) { req.rating = v }
                    if let c = m?.caption { req.caption = c }
                    if let h = req.placeholderForCreatedAsset { holders.append(h); made.ids.append(h.localIdentifier) }
                }
                if chars.isEmpty { PHAssetCollectionChangeRequest(for: album)?.addAssets(holders as NSArray) }
            }
            onMade?(made.ids, part.map { need[$0] })
            if !chars.isEmpty { try await put(zip(made.ids, part).map { ($0, chars[need[$1].name]) }, into: album) }
            for (k, i) in part.enumerated() where k < made.ids.count {
                BackupIndex.shared.set(made.ids[k], .init(name: need[i].name, size: need[i].size ?? -1, live: live[need[i].baseName]?.name))
            }
            let gems = part.enumerated().filter { $0.offset < made.ids.count && meta[need[$0.element].name]?.rating == 6 }.map { made.ids[$0.offset] }
            if !gems.isEmpty { await library.setRating(ids: gems, 6) }
            added += part.count
        }
        BackupIndex.shared.flush()
        return (added, have.count)
    }

    /// 앨범에 넣기. 캐릭터를 알면 그 캐릭터 무리의 맨 뒤에 끼워 넣는다 (이름표가 있으면 이름표를 기준으로)
    private static func put(_ items: [(id: String, char: String?)], into album: PHAssetCollection) async throws {
        let fetch = PHAsset.fetchAssets(in: album, options: nil)
        let old = (0..<fetch.count).map { fetch.object(at: $0).localIdentifier }
        let have = Set(old)
        // 내용이 같은 파일이 둘이면 아이폰의 같은 사진 하나를 가리킬 수 있다 → 한 번만
        var once: Set<String> = []
        let new = items.filter { !have.contains($0.id) && once.insert($0.id).inserted }
        guard !new.isEmpty else { return }
        let labels = NAILabels.all
        var key: [String: String] = [:]
        // 지금 앨범에 있는 것들의 캐릭터: 이름표로, 없으면 백업 기록으로
        var cur: String?
        for id in old {
            if let c = labels[id] { cur = c }
            key[id] = labels[id] ?? cur ?? BackupIndex.shared[id]?.char ?? "?"
        }
        var add: [String] = []
        for x in new {
            let c = x.char ?? ""
            // 이 앨범에 처음 들어오는 캐릭터면 이름표도 함께
            if !c.isEmpty, !key.values.contains(c), let l = NAILabels.asset(for: c), !have.contains(l) { key[l] = c; add.append(l) }
            key[x.id] = c
            add.append(x.id)
        }
        var byID: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: add, options: nil).enumerateObjects { a, _, _ in byID[a.localIdentifier] = a }
        // 그사이 없어진 사진은 건너뛴다 (자리 번호가 어긋나지 않게 넣기 전에 뺀다)
        let want = Set(byID.keys)
        guard !want.isEmpty else { throw FTPError("앨범에 넣을 사진을 찾지 못했어요") }
        #if targetEnvironment(simulator)
        if want.count != add.count { print("TEST put: 넣을 것 \(add.count) 찾은 것 \(want.count) 이름표 \(add.filter { labels[$0] != nil && byID[$0] == nil }.count)") }
        #endif
        let list = NAILabels.place(add.filter { byID[$0] != nil }, into: old) { key[$0] ?? "?" }
        let pairs = list.enumerated().filter { want.contains($0.element) }.compactMap { p in byID[p.element].map { (p.offset, $0) } }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album, assets: fetch)?.insertAssets(pairs.map(\.1) as NSArray, at: IndexSet(pairs.map(\.0)))
        }
    }

    static func assetIDs(_ album: PHAssetCollection) -> [String] {
        let r = PHAsset.fetchAssets(in: album, options: nil)
        return (0..<r.count).map { r.object(at: $0).localIdentifier }
    }

    /// 백업의 폴더 길과 같은 앨범 (없으면 폴더째 만든다). 백업 폴더 이름은 윈도우에 맞게 바뀌었을 수 있어서 같은 규칙으로 견준다
    @MainActor
    private static func album(_ path: [String], library: PhotoLibrary) async throws -> PHAssetCollection? {
        guard let last = path.last else { return nil }
        library.refreshAlbums()
        var folder: AlbumFolder?
        var parentID: String?
        for name in path.dropLast() {
            let options = parentID == nil ? library.folders : (folder?.folders ?? [])
            if let f = options.first(where: { BackupName.folder($0.title) == name }) { folder = f; parentID = f.id; continue }
            // 여기부터는 새로 만든다
            folder = AlbumFolder(id: "", title: name)
            let up = parentID.flatMap(AlbumTree.list), made = Made()
            try await PHPhotoLibrary.shared().performChanges {
                let ph = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: name).placeholderForCreatedCollectionList
                made.ids = [ph.localIdentifier]
                if let up { PHCollectionListChangeRequest(for: up)?.addChildCollections([ph] as NSArray) }
            }
            parentID = made.ids.first
        }
        let options = path.count == 1 ? library.topAlbums : (folder?.albums ?? [])
        if let a = options.first(where: { BackupName.folder($0.localizedTitle ?? "") == last }) { return a }
        let up = parentID.flatMap(AlbumTree.list), made = Made()
        try await PHPhotoLibrary.shared().performChanges {
            let ph = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: last).placeholderForCreatedAssetCollection
            made.ids = [ph.localIdentifier]
            if let up { PHCollectionListChangeRequest(for: up)?.addChildCollections([ph] as NSArray) }
        }
        library.refreshAlbums()
        return made.ids.first.flatMap(PhotoLibrary.album)
    }
}
