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

@MainActor
final class PhotoLibrary: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var version = 0
    @Published private(set) var albums: [PHAssetCollection] = []
    private(set) var animatedIDs: Set<String> = []
    private(set) var albumedIDs: Set<String> = []
    private(set) var captions: [String: String] = [:]
    private var searchText: [String: String] = [:]

    let imageManager = PHCachingImageManager()
    private var started = false
    private var refreshTask: Task<Void, Never>?

    func start() {
        guard !started else { return }
        started = true
        PHPhotoLibrary.shared().register(self)
        scheduleRefresh(delay: 0)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.scheduleRefresh(delay: 300) }
    }

    private func scheduleRefresh(delay: Int) {
        refreshTask?.cancel()
        refreshTask = Task {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard !Task.isCancelled else { return }
            let r = await Task.detached(priority: .userInitiated) {
                (Self.computeAnimated(), Self.computeAlbumed(), Self.computeCaptions())
            }.value
            guard !Task.isCancelled else { return }
            animatedIDs = r.0
            albumedIDs = r.1
            captions = r.2.0
            searchText = r.2.1
            albums = Self.fetchAlbums()
            version += 1
        }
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

    nonisolated static func computeCaptions() -> ([String: String], [String: String]) {
        let o = PHFetchOptions()
        o.prefetchAssetExtendedMetadata = true
        var caps = [String: String](), search = [String: String]()
        PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in
            let m = a.extendedMetadata
            let cap = (m.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !cap.isEmpty { caps[a.localIdentifier] = cap }
            let text = ([cap] + m.keywords).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { search[a.localIdentifier] = text }
        }
        return (caps, search)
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
        case .animated:
            guard let c = animatedCollection() else { return .empty }
            result = PHAsset.fetchAssets(in: c, options: opts)
        case .album(let id):
            guard let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
            else { return .empty }
            result = PHAsset.fetchAssets(in: c, options: opts)
        default:
            result = PHAsset.fetchAssets(with: opts)
        }

        let needAnimated = filter.media == .animated && source != .animated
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
