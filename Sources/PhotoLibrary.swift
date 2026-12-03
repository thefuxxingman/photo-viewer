import Photos
import UIKit

enum Source: Hashable, Sendable {
    case all, favorites, videos, animated
    case album(String)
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
    var isActive: Bool { media != .all || unalbumed }
    var summary: String {
        var parts: [String] = []
        if media != .all { parts.append(media.title) }
        if unalbumed { parts.append("앨범 미포함") }
        return parts.joined(separator: " · ")
    }
}

struct AssetList: @unchecked Sendable {
    private let fetch: PHFetchResult<PHAsset>?
    private let array: [PHAsset]
    init(_ f: PHFetchResult<PHAsset>) { fetch = f; array = [] }
    init(_ a: [PHAsset]) { fetch = nil; array = a }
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

@MainActor
final class PhotoLibrary: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var version = 0
    @Published private(set) var albums: [PHAssetCollection] = []
    private(set) var animatedIDs: Set<String> = []
    private(set) var albumedIDs: Set<String> = []
    private(set) var captions: [String: String] = [:]
    private var searchText: [String: String] = [:]

    @Published private(set) var indexing = false
    let imageManager = PHCachingImageManager()
    private var started = false
    private var refreshing = false
    private var dirty = false

    func start() {
        guard !started else { return }
        started = true
        PHPhotoLibrary.shared().register(self)
        albums = Self.fetchAlbums()
        rebuildAnimated()
        requestRefresh()
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.requestRefresh() }
    }

    /// 진행 중인 분석은 끊지 않고 끝난 뒤 한 번 더 돈다 (iCloud 동기화처럼 변경 알림이 계속 와도 결과가 반영되도록)
    private func requestRefresh() {
        if refreshing { dirty = true; return }
        refreshing = true
        indexing = true
        Task {
            repeat {
                dirty = false
                await runRefresh()
                if dirty { try? await Task.sleep(for: .seconds(1)) }
            } while dirty
            refreshing = false
            indexing = false
        }
    }

    private func runRefresh() async {
        albums = Self.fetchAlbums()
        smartAnimated = await Task.detached(priority: .userInitiated) { Self.computeAnimated() }.value
        rebuildAnimated()
        version += 1

        let idx = await Task.detached(priority: .userInitiated) { Self.computeIndex() }.value
        captions = idx.captions
        searchText = idx.search
        webpCandidates = idx.webp
        version += 1

        await checkWebP()

        albumedIDs = await Task.detached(priority: .utility) { Self.computeAlbumed() }.value
        version += 1
    }

    private var smartAnimated: Set<String> = []
    private var webpCandidates: [String] = []
    private var webpKnown: [String: Bool] =
        (UserDefaults.standard.dictionary(forKey: "animatedWebP") as? [String: Bool]) ?? [:]

    private func rebuildAnimated() {
        animatedIDs = smartAnimated.union(webpKnown.compactMap { $0.value ? $0.key : nil })
    }

    func isAnimated(_ asset: PHAsset) -> Bool {
        asset.playbackStyle == .imageAnimated || animatedIDs.contains(asset.localIdentifier)
    }

    /// 사진 앱은 움직이는 WebP를 정지 사진으로 취급하므로 파일 헤더를 직접 읽어 판별 (결과는 저장해 재사용)
    private func checkWebP() async {
        let unknown = webpCandidates.filter { webpKnown[$0] == nil }
        guard !unknown.isEmpty else { return }
        let found = await Task.detached(priority: .utility) { () -> [String: Bool] in
            var assets: [PHAsset] = []
            PHAsset.fetchAssets(withLocalIdentifiers: unknown, options: nil).enumerateObjects { a, _, _ in assets.append(a) }
            var out: [String: Bool] = [:]
            await withTaskGroup(of: (String, Bool).self) { group in
                var it = assets.makeIterator()
                for _ in 0..<4 {
                    guard let a = it.next() else { break }
                    group.addTask { (a.localIdentifier, await Self.isAnimatedWebP(a)) }
                }
                while let (id, anim) = await group.next() {
                    out[id] = anim
                    if let a = it.next() {
                        group.addTask { (a.localIdentifier, await Self.isAnimatedWebP(a)) }
                    }
                }
            }
            return out
        }.value
        webpKnown.merge(found) { $1 }
        UserDefaults.standard.set(webpKnown, forKey: "animatedWebP")
        rebuildAnimated()
        version += 1
    }

    func searchIDs(_ query: String) -> Set<String> {
        let q = query.trimmingCharacters(in: .whitespaces)
        return Set(searchText.filter { $0.value.localizedStandardContains(q) }.keys)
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
        var webp: [String] = []
    }

    nonisolated static func computeIndex() -> Index {
        let o = PHFetchOptions()
        o.prefetchAssetExtendedMetadata = true
        o.predicate = nil
        var idx = Index()
        let utiSel = NSSelectorFromString("uniformTypeIdentifier")
        PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in
            let id = a.localIdentifier
            let m = a.extendedMetadata
            let cap = (m.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !cap.isEmpty { idx.captions[id] = cap }
            let text = ([cap] + m.keywords).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { idx.search[id] = text }
            if a.mediaType == .image {
                let uti = a.responds(to: utiSel) ? a.value(forKey: "uniformTypeIdentifier") as? String : nil
                let name = m.originalFilename?.lowercased() ?? ""
                if uti == "org.webmproject.webp" || name.hasSuffix(".webp") { idx.webp.append(id) }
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
        if !needAnimated && albumedIDs == nil && searchIDs == nil { return AssetList(result) }
        var out: [PHAsset] = []
        result.enumerateObjects { a, _, _ in
            let id = a.localIdentifier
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
