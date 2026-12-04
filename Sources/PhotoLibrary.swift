import Photos
import UIKit
import UniformTypeIdentifiers

enum Source: Hashable, Sendable {
    case all, favorites, videos, animated
    case album(String)
    case rated(Int)   // 0: 별점 있는 전체, 1~5: 해당 별점
}

enum MediaFilter: String, CaseIterable, Hashable, Sendable {
    case all, photo, video, screenshot, animated
    var title: String {
        switch self {
        case .all: "전체"
        case .photo: "사진"
        case .video: "동영상"
        case .screenshot: "스크린샷"
        case .animated: "움직이는 항목"
        }
    }
}

struct GridFilter: Hashable, Sendable {
    var media: MediaFilter = .all
    var unalbumed = false
    var rating = -1          // -1: 전체, 0: 별점 있음, 1~5: 해당 별점
    var isActive: Bool { media != .all || unalbumed || rating != -1 }
    var summary: String {
        var parts: [String] = []
        if media != .all { parts.append(media.title) }
        if rating == 0 { parts.append("별점 있음") } else if rating > 0 { parts.append("★\(rating)") }
        if unalbumed { parts.append("앨범 미포함") }
        return parts.joined(separator: " · ")
    }
}

/// 목록 스냅샷. 그리드는 위치(번호)가 아니라 항목 ID로 그려서, 목록이 바뀌어도 누른 썸네일과 열리는 항목이 어긋나지 않는다.
struct AssetList: @unchecked Sendable {
    private let fetch: PHFetchResult<PHAsset>?
    private let array: [PHAsset]
    let ids: [String]
    let indexOf: [String: Int]
    init(_ f: PHFetchResult<PHAsset>) {
        fetch = f; array = []
        var ids: [String] = []
        ids.reserveCapacity(f.count)
        f.enumerateObjects { a, _, _ in ids.append(a.localIdentifier) }
        self.ids = ids
        indexOf = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }
    init(_ a: [PHAsset]) {
        fetch = nil; array = a
        ids = a.map(\.localIdentifier)
        indexOf = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }
    static let empty = AssetList([PHAsset]())
    var count: Int { fetch?.count ?? array.count }
    subscript(i: Int) -> PHAsset { fetch?.object(at: i) ?? array[i] }
}

private final class Box: @unchecked Sendable { var id: String? }

private final class DataBox: @unchecked Sendable {
    let lock = NSRecursiveLock()
    var data = Data()
    var done = false
    var reqID: PHAssetResourceDataRequestID = 0
}

/// 분석 결과. 앱을 껐다 켜도 이어서 쓰도록 파일로 저장한다.
struct AnalysisStore: Codable {
    var token: Data?
    var webp: Set<String> = []
    var webpAnimated: [String: Bool] = [:]
    var captions: [String: String] = [:]
    var search: [String: String] = [:]
}

private struct ChangeSummary: @unchecked Sendable {
    var updated = Set<String>()
    var deleted = Set<String>()
    var collections = false
    var index = PhotoLibrary.Index()
    var token: PHPersistentChangeToken?
    var tooMany = false
}

@MainActor
final class PhotoLibrary: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var version = 0
    @Published private(set) var albums: [PHAssetCollection] = []
    @Published private(set) var indexing = false
    private(set) var animatedIDs: Set<String> = []
    private(set) var albumedIDs: Set<String> = []
    var captions: [String: String] { store.captions }

    /// 화면들이 보관함 변경 알림을 구독하지 않고도 쓸 수 있게 (불필요한 화면 재계산 방지)
    static private(set) weak var shared: PhotoLibrary?
    static let sharedImageManager = PHCachingImageManager()
    var imageManager: PHCachingImageManager { Self.sharedImageManager }
    private var store = AnalysisStore()
    private var smartAnimated: Set<String> = []
    private var started = false
    private var syncing = false
    private var syncDirty = false
    private var checking = false
    private var bumpPending = false
    private var savePending = false

    // MARK: lifecycle

    func start() {
        guard !started else { return }
        started = true
        Self.shared = self
        trashCount = trash.count
        store = Self.loadStore()
        albums = Self.fetchAlbums()
        rebuildAnimated()
        version += 1
        PHPhotoLibrary.shared().register(self)
        Task { await initialSync() }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.requestSync() }
    }

    private func initialSync() async {
        syncing = true
        smartAnimated = await Task.detached(priority: .userInitiated) { Self.computeAnimated() }.value
        rebuildAnimated()
        bump()
        if !(await applyPersistentChanges()) {
            await fullScan()
        }
        albumedIDs = await Task.detached(priority: .utility) { Self.computeAlbumed() }.value
        bump()
        syncing = false
        startHeaderChecks()
        if syncDirty { syncDirty = false; requestSync() }
    }

    /// 변경 알림이 와도 진행 중인 작업은 끊지 않는다. 끝난 뒤 바뀐 것만 다시 확인.
    private func requestSync() {
        if syncing { syncDirty = true; return }
        syncing = true
        Task {
            repeat {
                syncDirty = false
                try? await Task.sleep(for: .milliseconds(500))
                if !(await applyPersistentChanges()) { await fullScan() }
            } while syncDirty
            syncing = false
            startHeaderChecks()
        }
    }

    /// 처음 한 번: 보관함 전체의 메모와 파일 형식을 읽는다 (파일 자체는 열지 않음)
    private func fullScan() async {
        indexing = true
        let token = PHPhotoLibrary.shared().currentChangeToken
        let idx = await Task.detached(priority: .userInitiated) { Self.computeIndex(ids: nil) }.value
        store.captions = idx.captions
        store.search = idx.search
        store.webp = idx.webp
        store.webpAnimated = store.webpAnimated.filter { idx.webp.contains($0.key) }
        store.token = Self.archive(token)
        rebuildAnimated()
        scheduleSave()
        bump()
        indexing = false
    }

    /// 지난번 이후 바뀐 사진만 반영. 기록이 없거나 너무 많이 바뀌었으면 false
    private func applyPersistentChanges() async -> Bool {
        guard let data = store.token, let token = Self.unarchive(data) else { return false }
        let sum = await Task.detached(priority: .userInitiated) { () -> ChangeSummary? in
            Self.collectChanges(since: token)
        }.value
        guard let sum, !sum.tooMany else { return false }
        if let t = sum.token { store.token = Self.archive(t) }
        let touched = sum.updated.union(sum.deleted)
        if !touched.isEmpty {
            for id in touched {
                store.captions[id] = nil
                store.search[id] = nil
                store.webp.remove(id)
            }
            for id in sum.deleted { store.webpAnimated[id] = nil }
            store.captions.merge(sum.index.captions) { $1 }
            store.search.merge(sum.index.search) { $1 }
            store.webp.formUnion(sum.index.webp)
            smartAnimated = await Task.detached(priority: .userInitiated) { Self.computeAnimated() }.value
            rebuildAnimated()
            bump()
        }
        if sum.collections {
            albums = Self.fetchAlbums()
            albumedIDs = await Task.detached(priority: .utility) { Self.computeAlbumed() }.value
            bump()
        }
        scheduleSave()
        return true
    }

    nonisolated private static func collectChanges(since token: PHPersistentChangeToken) -> ChangeSummary? {
        guard let changes = try? PHPhotoLibrary.shared().fetchPersistentChanges(since: token) else { return nil }
        var sum = ChangeSummary()
        for change in changes {
            if let d = try? change.changeDetails(for: .asset) {
                sum.updated.formUnion(d.insertedLocalIdentifiers)
                sum.updated.formUnion(d.updatedLocalIdentifiers)
                sum.deleted.formUnion(d.deletedLocalIdentifiers)
            }
            if let d = try? change.changeDetails(for: .assetCollection),
               !(d.insertedLocalIdentifiers.isEmpty && d.updatedLocalIdentifiers.isEmpty && d.deletedLocalIdentifiers.isEmpty) {
                sum.collections = true
            }
            sum.token = change.changeToken
        }
        sum.updated.subtract(sum.deleted)
        if sum.updated.count > 3000 { sum.tooMany = true; return sum }
        if !sum.updated.isEmpty { sum.index = computeIndex(ids: Array(sum.updated)) }
        return sum
    }

    // MARK: animated WebP

    private func rebuildAnimated() {
        animatedIDs = smartAnimated.union(store.webp.filter { store.webpAnimated[$0] != false })
    }

    func isAnimated(_ asset: PHAsset) -> Bool {
        asset.playbackStyle == .imageAnimated || animatedIDs.contains(asset.localIdentifier)
    }

    /// 사용자가 직접 열어서 확인한 결과를 바로 저장 (백그라운드 확인은 이 항목을 건너뜀)
    func record(_ asset: PHAsset, animated: Bool) {
        guard Self.typeLabel(asset) == "WEBP" else { return }
        let id = asset.localIdentifier
        guard store.webpAnimated[id] != animated || (animated && !animatedIDs.contains(id)) else { return }
        if animated { store.webp.insert(id) }
        if store.webp.contains(id) { store.webpAnimated[id] = animated }
        rebuildAnimated()
        scheduleSave()
        bump()
    }

    /// 백그라운드: WebP 파일 앞부분만 읽어 정지 WebP를 걸러낸다. 결과는 조금씩 저장.
    private func startHeaderChecks() {
        guard !checking else { return }
        let pending = store.webp.filter { store.webpAnimated[$0] == nil }
        guard !pending.isEmpty else { return }
        checking = true
        Task {
            let ids = Array(pending)
            for start in stride(from: 0, to: ids.count, by: 12) {
                let chunk = ids[start..<min(start + 12, ids.count)].filter { store.webpAnimated[$0] == nil }
                if chunk.isEmpty { continue }
                let results = await Task.detached(priority: .utility) { () -> [String: Bool] in
                    var out: [String: Bool] = [:]
                    var assets: [PHAsset] = []
                    PHAsset.fetchAssets(withLocalIdentifiers: Array(chunk), options: nil)
                        .enumerateObjects { a, _, _ in assets.append(a) }
                    for a in assets { out[a.localIdentifier] = await Self.isAnimatedWebP(a) }
                    return out
                }.value
                for (id, v) in results where store.webpAnimated[id] == nil { store.webpAnimated[id] = v }
                rebuildAnimated()
                scheduleSave()
                bump()
            }
            checking = false
            if store.webp.contains(where: { store.webpAnimated[$0] == nil }) { startHeaderChecks() }
        }
    }

    // MARK: persistence & UI batching

    /// 화면 갱신은 몰아서 한 번에 (그리드 재계산 줄이기)
    private func bump() {
        guard !bumpPending else { return }
        bumpPending = true
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            version += 1
            bumpPending = false
        }
    }

    private func scheduleSave() {
        guard !savePending else { return }
        savePending = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            let snapshot = store
            savePending = false
            await Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: Self.storeURL, options: .atomic)
                }
            }.value
        }
    }

    nonisolated private static var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("analysis.json")
    }

    nonisolated private static func loadStore() -> AnalysisStore {
        guard let data = try? Data(contentsOf: storeURL),
              let s = try? JSONDecoder().decode(AnalysisStore.self, from: data) else { return AnalysisStore() }
        return s
    }

    nonisolated private static func archive(_ t: PHPersistentChangeToken) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: t, requiringSecureCoding: true)
    }

    nonisolated private static func unarchive(_ d: Data) -> PHPersistentChangeToken? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: d)
    }

    func searchIDs(_ query: String) -> Set<String> {
        let q = query.trimmingCharacters(in: .whitespaces)
        return Set(store.search.filter { $0.value.localizedStandardContains(q) }.keys)
    }

    // MARK: - Queries

    nonisolated static func animatedCollection() -> PHAssetCollection? {
        PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumAnimated, options: nil).firstObject
    }

    nonisolated static func fetchAlbums() -> [PHAssetCollection] {
        var out: [PHAssetCollection] = []
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            .enumerateObjects { c, _, _ in out.append(c) }
        return out
    }

    nonisolated static func computeAnimated() -> Set<String> {
        guard let c = animatedCollection() else { return [] }
        var s = Set<String>()
        PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, _ in s.insert(a.localIdentifier) }
        return s
    }

    nonisolated static func computeAlbumed() -> Set<String> {
        var s = Set<String>()
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { c, _, _ in
            PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, _ in s.insert(a.localIdentifier) }
        }
        return s
    }

    struct Index: Sendable {
        var captions: [String: String] = [:]
        var search: [String: String] = [:]
        var webp = Set<String>()
    }

    nonisolated static func computeIndex(ids: [String]?) -> Index {
        let o = PHFetchOptions()
        o.prefetchAssetExtendedMetadata = true
        var idx = Index()
        let utiSel = NSSelectorFromString("uniformTypeIdentifier")
        let result = ids.map { PHAsset.fetchAssets(withLocalIdentifiers: $0, options: o) } ?? PHAsset.fetchAssets(with: o)
        result.enumerateObjects { a, _, _ in
            let id = a.localIdentifier
            let m = a.extendedMetadata
            let cap = (m.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !cap.isEmpty { idx.captions[id] = cap }
            let text = ([cap] + m.keywords).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { idx.search[id] = text }
            if a.mediaType == .image {
                let uti = a.responds(to: utiSel) ? a.value(forKey: "uniformTypeIdentifier") as? String : nil
                let name = m.originalFilename?.lowercased() ?? ""
                if uti == "org.webmproject.webp" || name.hasSuffix(".webp") { idx.webp.insert(id) }
            }
        }
        return idx
    }

    nonisolated static func originalResource(_ asset: PHAsset) -> PHAssetResource? {
        let rs = PHAssetResource.assetResources(for: asset)
        return rs.first(where: { $0.type == .photo }) ?? rs.first(where: { $0.type == .video }) ?? rs.first
    }

    /// 원본 파일을 읽는다. headerOnly면 앞부분만 읽고 멈춘다.
    nonisolated static func originalData(_ asset: PHAsset, headerOnly: Bool = false) async -> Data? {
        guard let r = originalResource(asset) else { return nil }
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        let box = DataBox()
        return await withCheckedContinuation { cont in
            box.lock.lock()
            box.reqID = PHAssetResourceManager.default().requestData(for: r, options: opts, dataReceivedHandler: { chunk in
                box.lock.lock(); defer { box.lock.unlock() }
                guard !box.done else { return }
                box.data.append(chunk)
                if headerOnly && box.data.count >= 32 {
                    box.done = true
                    PHAssetResourceManager.default().cancelDataRequest(box.reqID)
                    cont.resume(returning: box.data)
                }
            }, completionHandler: { error in
                box.lock.lock(); defer { box.lock.unlock() }
                guard !box.done else { return }
                box.done = true
                cont.resume(returning: (error == nil || headerOnly) && !box.data.isEmpty ? box.data : nil)
            })
            box.lock.unlock()
        }
    }

    /// 썸네일·정보에 표시할 확장자 (사진 목록 정보에서 바로 읽음)
    static func typeLabel(_ asset: PHAsset) -> String {
        let id = asset.localIdentifier
        if let c = labelCache[id] { return c }
        let sel = NSSelectorFromString("uniformTypeIdentifier")
        let uti = asset.responds(to: sel) ? asset.value(forKey: "uniformTypeIdentifier") as? String : nil
        let label: String
        switch uti {
        case "org.webmproject.webp": label = "WEBP"
        case "com.compuserve.gif": label = "GIF"
        case "public.jpeg": label = "JPG"
        case "public.heic": label = "HEIC"
        case "public.png": label = "PNG"
        case "com.apple.quicktime-movie": label = "MOV"
        case "public.mpeg-4": label = "MP4"
        default:
            label = uti.flatMap { UTType($0)?.preferredFilenameExtension?.uppercased() }
                ?? (asset.mediaType == .video ? "VIDEO" : "IMG")
        }
        labelCache[id] = label
        return label
    }
    private static var labelCache: [String: String] = [:]

    nonisolated static func fileSize(_ asset: PHAsset) -> Int64? {
        guard let r = originalResource(asset) else { return nil }
        return (r.value(forKey: "fileSize") as? NSNumber)?.int64Value
    }

    /// 원본이 움직일 수 있는 형식(WebP·GIF·PNG)인지. 파일을 열지 않고 즉시 확인.
    nonisolated static func mayAnimate(_ asset: PHAsset) -> Bool {
        guard asset.mediaType == .image, let r = originalResource(asset) else { return false }
        let t = r.uniformTypeIdentifier
        return t == "org.webmproject.webp" || t == "com.compuserve.gif" || t == "public.png"
    }

    nonisolated static func isAnimatedWebP(_ asset: PHAsset) async -> Bool {
        guard let d = await originalData(asset, headerOnly: true) else { return false }
        let b = [UInt8](d.prefix(32))
        guard b.count >= 21,
              b[0...3] == [0x52, 0x49, 0x46, 0x46],   // RIFF
              b[8...11] == [0x57, 0x45, 0x42, 0x50],  // WEBP
              b[12...15] == [0x56, 0x50, 0x38, 0x58]  // VP8X
        else { return false }
        return b[20] & 0x02 != 0
    }

    nonisolated static func query(source: Source, filter: GridFilter, searchIDs: Set<String>?,
                                  albumedIDs: Set<String>?, animatedIDs: Set<String>) -> AssetList {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let image = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        let video = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        var preds: [NSPredicate] = []
        switch source {
        case .favorites: preds.append(NSPredicate(format: "favorite == YES"))
        case .videos: preds.append(video)
        case .animated: preds.append(image)
        default: break
        }
        switch filter.media {
        case .photo: preds.append(image)
        case .video: preds.append(video)
        case .screenshot:
            preds.append(NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoScreenshot.rawValue))
        default: break
        }
        if !preds.isEmpty { opts.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: preds) }

        let result: PHFetchResult<PHAsset>
        switch source {
        case .album(let id):
            guard let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
            else { return .empty }
            result = PHAsset.fetchAssets(in: c, options: opts)
        default:
            result = PHAsset.fetchAssets(with: opts)
        }

        let needAnimated = filter.media == .animated || source == .animated
        var ratingRule = filter.rating
        if case .rated(let r) = source { ratingRule = r }
        if !needAnimated && albumedIDs == nil && searchIDs == nil && ratingRule < 0 { return AssetList(result) }
        var out: [PHAsset] = []
        result.enumerateObjects { a, _, _ in
            let id = a.localIdentifier
            if ratingRule >= 0 {
                let r = a.rating.rawValue
                if ratingRule == 0 ? r == 0 : r != ratingRule { return }
            }
            if needAnimated && !animatedIDs.contains(id) { return }
            if let albumedIDs, albumedIDs.contains(id) { return }
            if let searchIDs, !searchIDs.contains(id) { return }
            out.append(a)
        }
        return AssetList(out)
    }

    // MARK: - Changes

    static func setFavorite(_ asset: PHAsset, _ value: Bool, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).isFavorite = value
        }) { ok, _ in
            DispatchQueue.main.async { completion(ok) }
        }
    }

    func setFavorite(ids: [String], _ value: Bool) async {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        try? await PHPhotoLibrary.shared().performChanges {
            assets.enumerateObjects { a, _, _ in PHAssetChangeRequest(for: a).isFavorite = value }
        }
    }

    func setRating(ids: [String], _ value: Int) async {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        let r = PHAsset.Rating(rawValue: value) ?? .unset
        try? await PHPhotoLibrary.shared().performChanges {
            assets.enumerateObjects { a, _, _ in PHAssetChangeRequest(for: a).rating = r }
        }
    }

    // MARK: 앱 전용 휴지통
    // 휴지통으로 보내면 사진 앱의 '가려짐' 상태로 바꾸고 언제 보냈는지 기록한다.
    // 가려진 항목은 일반 목록·앨범에 나오지 않는다. 복원하면 가려짐을 해제한다.
    // 완전 삭제하면 실제로 삭제되어 사진 앱 '최근 삭제된 항목'으로 넘어간다 (30일 보관).

    @Published private(set) var trashCount = 0
    private var trash: [String: Double] = (UserDefaults.standard.dictionary(forKey: "appTrash") as? [String: Double]) ?? [:]

    private func saveTrash() {
        UserDefaults.standard.set(trash, forKey: "appTrash")
        trashCount = trash.count
    }

    nonisolated private static func fetchIncludingHidden(_ ids: [String]) -> PHFetchResult<PHAsset> {
        let o = PHFetchOptions()
        o.includeHiddenAssets = true
        return PHAsset.fetchAssets(withLocalIdentifiers: ids, options: o)
    }

    func moveToTrash(ids: [String]) async -> Bool {
        let assets = Self.fetchIncludingHidden(ids)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                assets.enumerateObjects { a, _, _ in PHAssetChangeRequest(for: a).isHidden = true }
            }
        } catch { return false }
        let now = Date().timeIntervalSince1970
        for id in ids { trash[id] = now }
        saveTrash()
        return true
    }

    func restore(ids: [String]) async {
        let assets = Self.fetchIncludingHidden(ids)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                assets.enumerateObjects { a, _, _ in PHAssetChangeRequest(for: a).isHidden = false }
            }
        } catch { return }
        for id in ids { trash[id] = nil }
        saveTrash()
    }

    /// 실제 삭제 (iOS 확인 창이 뜬다)
    func deletePermanently(ids: [String]) async -> Bool {
        let assets = Self.fetchIncludingHidden(ids)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
        } catch { return false }
        for id in ids { trash[id] = nil }
        saveTrash()
        return true
    }

    /// 휴지통 목록 (최근에 버린 순). 사진 앱에서 지웠거나 가려짐을 푼 항목은 기록에서 정리한다.
    func trashList() async -> AssetList {
        let snapshot = trash
        let (list, alive) = await Task.detached(priority: .userInitiated) { () -> ([PHAsset], Set<String>) in
            var found: [PHAsset] = []
            Self.fetchIncludingHidden(Array(snapshot.keys)).enumerateObjects { a, _, _ in
                if a.isHidden { found.append(a) }
            }
            found.sort { (snapshot[$0.localIdentifier] ?? 0) > (snapshot[$1.localIdentifier] ?? 0) }
            return (found, Set(found.map(\.localIdentifier)))
        }.value
        if alive.count != trash.count {
            trash = trash.filter { alive.contains($0.key) }
            saveTrash()
        }
        return AssetList(list)
    }

    func trashedDate(_ id: String) -> Date? {
        trash[id].map { Date(timeIntervalSince1970: $0) }
    }

    func setCaption(_ asset: PHAsset, _ text: String) async -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest(for: asset).caption = t.isEmpty ? nil : t
            }
            return true
        } catch { return false }
    }

    func createAlbum(_ name: String) async -> PHAssetCollection? {
        let box = Box()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                box.id = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
                    .placeholderForCreatedAssetCollection.localIdentifier
            }
        } catch { return nil }
        guard let id = box.id else { return nil }
        return PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }

    func renameAlbum(_ album: PHAssetCollection, _ name: String) async {
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.title = name
        }
    }

    func deleteAlbum(_ album: PHAssetCollection) async {
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest.deleteAssetCollections([album] as NSArray)
        }
    }

    func add(ids: [String], to album: PHAssetCollection, moveFrom: PHAssetCollection?) async {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.addAssets(assets)
            if let moveFrom { PHAssetCollectionChangeRequest(for: moveFrom)?.removeAssets(assets) }
        }
    }

    func remove(ids: [String], from album: PHAssetCollection) async {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.removeAssets(assets)
        }
    }

    static func album(_ id: String) -> PHAssetCollection? {
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }
}
