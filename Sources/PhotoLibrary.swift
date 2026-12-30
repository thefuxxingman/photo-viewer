import Photos
import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum Source: Hashable, Sendable {
    case all, favorites, videos, animated
    case album(String)
    case rated(Int)   // 0: 별점 있는 전체, 1~5: 해당 별점, 6: 💎
    indirect case inbox(Source)   // 정리함 (보관함·즐겨찾기·동영상·움직이는 항목 범위)

    /// 정리함이면 그 범위, 아니면 자기 자신
    var base: Source { if case .inbox(let b) = self { b } else { self } }
    var isInbox: Bool { if case .inbox = self { true } else { false } }
}

enum MediaFilter: String, CaseIterable, Hashable, Sendable, Codable {
    case photo, video, screenshot, animated
    var title: String {
        switch self {
        case .photo: "사진"
        case .video: "동영상"
        case .screenshot: "스크린샷"
        case .animated: "움직이는 항목"
        }
    }
}

/// 확장자 필터 항목 (썸네일 표시와 같은 색)
enum ExtFilter {
    static let all = ["GIF", "WEBP", "MOV", "MP4", "HEIC", "JPG", "PNG", "기타"]
    static let known: Set<String> = ["GIF", "WEBP", "MOV", "MP4", "HEIC", "JPG", "PNG"]
}

enum SortMode: String, CaseIterable, Hashable, Sendable, Codable {
    case newest, oldest, added, sizeDesc, sizeAsc, rating, similar, custom
    var title: String {
        switch self {
        case .newest: "최신순"
        case .added: "최근 저장순"
        case .oldest: "오래된순"
        case .sizeDesc: "용량 큰 순"
        case .sizeAsc: "용량 작은 순"
        case .rating: "별점 높은 순"
        case .similar: "비슷한 것끼리"
        case .custom: "사용자 설정"
        }
    }
    var hasDateSections: Bool { self == .newest || self == .oldest || self == .added }
}

/// 필터: 같은 종류 안에서는 "또는", 종류끼리는 "그리고"
struct GridFilter: Hashable, Sendable, Codable {
    var media: Set<MediaFilter> = []
    var exts: Set<String> = []
    var ratings: Set<Int> = []          // 0 = 별점 없음
    var favoritesOnly = false
    var unalbumed = false

    var isActive: Bool { !media.isEmpty || !exts.isEmpty || !ratings.isEmpty || favoritesOnly || unalbumed }

    /// 제목 아래 칩: (표시, 끄기)
    var chips: [(title: String, remove: (inout GridFilter) -> Void)] {
        var out: [(String, (inout GridFilter) -> Void)] = []
        for m in MediaFilter.allCases where media.contains(m) { out.append((m.title, { $0.media.remove(m) })) }
        for e in ExtFilter.all where exts.contains(e) { out.append((e, { $0.exts.remove(e) })) }
        for r in [6, 5, 4, 3, 2, 1, 0] where ratings.contains(r) {
            out.append((r == 0 ? "별점 없음" : r == 6 ? "💎" : "★\(r)", { $0.ratings.remove(r) }))
        }
        if favoritesOnly { out.append(("즐겨찾기만", { $0.favoritesOnly = false })) }
        if unalbumed { out.append(("앨범 미포함", { $0.unalbumed = false })) }
        return out
    }
}

/// 탭·앨범마다 따로 기억하는 필터와 정렬
struct ViewPrefs: Hashable, Sendable, Codable {
    var filter = GridFilter()
    var sort: SortMode = .newest
    var loose: Bool? = nil          // 비슷한 것끼리: 느슨하게 (기본은 거의 같음)
    var groupsOnly: Bool? = nil     // 비슷한 것끼리: 묶음만 보기
    var group: Bool? = nil          // 비슷한 것끼리 묶어 보기 (정렬과 함께)
    var flow: Bool? = nil           // 묶어 보기: 줄 구분 없이 이어서
    var grouping: Bool { group == true || sort == .similar }

    static func load(_ key: String, defaultSort: SortMode = .newest) -> ViewPrefs {
        guard let d = UserDefaults.standard.data(forKey: "prefs." + key),
              var p = try? JSONDecoder().decode(ViewPrefs.self, from: d) else { return ViewPrefs(sort: defaultSort) }
        // 예전 '비슷한 것끼리' 정렬 → 최신순 + 묶어 보기
        if p.sort == .similar { p.sort = .newest; p.group = true }
        return p
    }
    func save(_ key: String) {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: "prefs." + key) }
    }
}

struct GridSection: Identifiable, Hashable, Sendable, Codable {
    let id: String
    let title: String
    let start: Int
    let count: Int
}

/// 목록 스냅샷. 그리드는 위치(번호)가 아니라 항목 ID로 그려서, 목록이 바뀌어도 누른 썸네일과 열리는 항목이 어긋나지 않는다.
/// 번호 목록만 들고, 화면에 필요한 항목만 사진 앱에서 꺼내 온다 (근처 것을 한 번에)
final class AssetResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: PHAsset]
    init(_ known: [String: PHAsset] = [:]) { cache = known }
    func asset(_ i: Int, ids: [String]) -> PHAsset {
        let id = ids[i]
        lock.lock(); defer { lock.unlock() }
        if let a = cache[id] { return a }
        let lo = max(0, i - 60), hi = min(ids.count, i + 140)
        let want = ids[lo..<hi].filter { cache[$0] == nil }
        PHAsset.fetchAssets(withLocalIdentifiers: Array(want), options: nil).enumerateObjects { a, _, _ in
            self.cache[a.localIdentifier] = a
        }
        if let a = cache[id] { return a }
        // 방금 지워진 항목 (다음 갱신 때 목록에서 빠진다)
        let empty = PHAsset()
        cache[id] = empty
        return empty
    }
}

struct AssetList: @unchecked Sendable {
    private let fetch: PHFetchResult<PHAsset>?
    private let array: [PHAsset]
    private let resolver: AssetResolver?
    let ids: [String]
    let indexOf: [String: Int]
    init(_ f: PHFetchResult<PHAsset>) {
        fetch = f; array = []; resolver = nil
        var ids: [String] = []
        ids.reserveCapacity(f.count)
        f.enumerateObjects { a, _, _ in ids.append(a.localIdentifier) }
        self.ids = ids
        indexOf = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }
    init(_ a: [PHAsset]) {
        fetch = nil; array = a; resolver = nil
        ids = a.map(\.localIdentifier)
        indexOf = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }
    /// 번호 목록으로 (항목은 필요할 때 꺼냄)
    init(ids: [String], known: [String: PHAsset] = [:]) {
        fetch = nil; array = []
        resolver = AssetResolver(known)
        self.ids = ids
        indexOf = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
    }
    static let empty = AssetList([PHAsset]())
    var sections: [GridSection] = []
    /// 비슷한 것끼리 묶음: 항목 → 묶음 번호, 묶음 번호 → 크기·첫 항목
    var cluster: [String: Int] = [:]
    var clusterSize: [Int: Int] = [:]
    var clusterFirst: [Int: String] = [:]
    var count: Int { resolver != nil ? ids.count : (fetch?.count ?? array.count) }
    subscript(i: Int) -> PHAsset {
        if let resolver { return resolver.asset(i, ids: ids) }
        return fetch?.object(at: i) ?? array[i]
    }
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
    var sizes: [String: Int64]? = nil
    var hashes: [String: UInt64]? = nil   // (이전 방식, 쓰지 않음)
    var sim: [String: SimPrint]? = nil    // 비슷한 것끼리 지문 (썸네일)
    var simF: [String: SimPrint]? = nil   // 첫 프레임 지문 (썸네일과 다를 때만)
    var simFDone: Set<String>? = nil      // 첫 프레임까지 확인한 항목
}

private struct ChangeSummary: @unchecked Sendable {
    var updated = Set<String>()
    var deleted = Set<String>()
    var collections = false
    var index = PhotoLibrary.Index()
    var token: PHPersistentChangeToken?
    var tooMany = false
    var inserted = Set<String>()
}

/// 뒤에서 하는 작업의 진행 상황. PhotoLibrary와 따로 두어서, 진행률이 바뀔 때
/// 보관함을 보는 화면 전체(그리드 등)가 아니라 진행 표시만 다시 그려지게 한다
@Observable
final class LibraryActivity {
    static let shared = LibraryActivity()
    var indexProgress: Double?
    var hashProgress: Double?
    var sizingProgress: Double?
    var syncLabel: String?
    var hashDone = 0
    var hashTotal = 0
    var headerRemaining = 0

    var hasWork: Bool {
        indexProgress != nil || syncLabel != nil || hashTotal > 0 || headerRemaining > 0 || sizingProgress != nil
    }

    /// 작업이 생기거나 끝나면 위쪽 한 줄 표시 창을 띄우거나 거둔다
    @ObservationIgnored private static var pending = false
    static func changed() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { pending = false; MiniWindow.shared.update() }
    }
}

@MainActor
final class PhotoLibrary: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var version = 0
    @Published private(set) var albums: [PHAssetCollection] = []
    @Published private(set) var indexing = false
    @Published private(set) var tree = AlbumTree()
    /// 앨범 탭에 보일 앨범 (하위 앨범 제외)
    /// 사진 앱의 폴더 (NAI Studio 프리셋 등)
    @Published private(set) var folders: [AlbumFolder] = []
    private var foldered: Set<String> = []
    /// 하위 앨범도 아니고 폴더 안에 있지도 않은 앨범
    var topAlbums: [PHAssetCollection] {
        albums.filter { !tree.classified.contains($0.localIdentifier) && !foldered.contains($0.localIdentifier) }
    }
    /// 앨범 탭 첫 화면에 보일 것
    var topItems: [AlbumItem] { topAlbums.map(AlbumItem.album) + folders.map(AlbumItem.folder) }

    func folder(_ id: String) -> AlbumFolder? {
        for f in folders { if let x = f.find(id) { return x } }
        return nil
    }

    /// 앨범이 들어 있는 폴더들 (없으면 빈 배열)
    func folderPath(_ albumID: String) -> [AlbumFolder] {
        for f in folders { if let p = f.path(toAlbum: albumID) { return p } }
        return []
    }

    func backupRequest(folder f: AlbumFolder) -> BackupRequest {
        BackupRequest(title: f.title, jobs: BackupEngine.jobs(f, under: folderParents(f.id).map { BackupName.folder($0.title) }), all: allJobs)
    }
    func backupRequest(album a: PHAssetCollection) -> BackupRequest {
        BackupRequest(title: a.localizedTitle ?? "", jobs: [BackupEngine.job(a, folders: folderPath(a.localIdentifier))], all: allJobs)
    }
    /// 모든 앨범의 백업 자리 (제목이 바뀐 앨범의 옛 폴더를 찾을 때, 다른 앨범 것과 헷갈리지 않게)
    private var allJobs: [BackupEngine.Job] {
        folders.filter { $0.title != BoxCheckout.folderTitle }.flatMap { BackupEngine.jobs($0) } + albums.filter { !foldered.contains($0.localIdentifier) }.map { BackupEngine.job($0, folders: []) }
    }
    /// 이 폴더를 담은 위 폴더들
    private func folderParents(_ id: String) -> [AlbumFolder] {
        func walk(_ f: AlbumFolder) -> [AlbumFolder]? {
            if f.id == id { return [] }
            for c in f.folders { if let p = walk(c) { return [f] + p } }
            return nil
        }
        for f in folders { if let p = walk(f) { return p } }
        return []
    }

    /// '폴더 › 앨범 › 하위 앨범'
    func pathTitle(_ id: String) -> String {
        let p = tree.path(id)
        return (folderPath(p.first ?? id).map(\.title) + p.compactMap { Self.album($0)?.localizedTitle }).joined(separator: " › ")
    }

    func refreshAlbums() {
        let all = Self.fetchAlbums()
        albums = all
        tree = AlbumTree.build(albums: all)
        folders = AlbumFolder.topLevel(excluding: AlbumTree.findRoot()?.localIdentifier)
        let labels = folders.first { $0.labels != nil }?.labels
        foldered = Set(folders.flatMap(\.allAlbums).map(\.localIdentifier) + [labels?.localIdentifier].compactMap { $0 })
        if NAILabels.refresh(labels) { bump() }
        Inbox.shared.complete(NAILabels.all.keys)   // 이름표는 정리할 사진이 아니다
        refreshDiamonds()
    }

    /// 💎 항목 목록 다시 읽기
    func refreshDiamonds() {
        var s = Set<String>()
        if let id = tree.diamondID, let c = Self.album(id) {
            PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, _ in s.insert(a.localIdentifier) }
        }
        if s != Diamonds.shared.ids { Diamonds.shared.ids = s }
    }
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
    private var storeLoaded = false

    // MARK: lifecycle

    func start() {
        guard !started else { return }
        started = true
        Self.shared = self
        UserDefaults.standard.removeObject(forKey: "appTrash")   // 이전 앱 전용 휴지통 기록 정리 (항목은 다시 보임)
        Inbox.shared.load()
        refreshAlbums()
        Task.detached(priority: .background) { GridSnapshot.cleanup() }
        Task { await startIndex() }
        syncing = true          // 분석 기록을 읽기 전에 들어온 변경 알림은 읽은 뒤 처리
        version += 1            // 목록은 사진 앱에서 바로 읽으므로 기록을 기다리지 않고 먼저 그린다
        PHPhotoLibrary.shared().register(self)
        Task {
            // 분석 기록(메모·형식 등)은 커서 화면을 막지 않게 뒤에서 읽는다
            var s = await Task.detached(priority: .userInitiated) { Self.loadStore() }.value
            s.hashes = nil
            // 읽는 동안 직접 열어서 확인한 결과가 있으면 합친다
            s.webp.formUnion(store.webp)
            s.webpAnimated.merge(store.webpAnimated) { _, b in b }
            store = s
            storeLoaded = true
            rebuildAnimated()
            bump()
            Task.detached(priority: .utility) {
                let v = Similarity.loadVectors()
                await MainActor.run { self.vectors.merge(v) { a, _ in a }; self.vectorsLoaded = true; self.ensureHashes() }
            }
            await initialSync()
        }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            // 목록은 색인을 바로 갱신해서 다시 그린다 (색인이 아직 없으면 사진 앱에서 바로 읽음).
            // 메모·형식·정리함 같은 부가 정보는 그 뒤에 따로 맞춘다
            if self.metaIndex != nil { self.catchUpIndex() } else { self.quickBump() }
            self.requestSync()
        }
    }

    // MARK: 보관함 색인

    var indexProgress: Double? {
        get { LibraryActivity.shared.indexProgress }
        set { if LibraryActivity.shared.indexProgress != newValue { LibraryActivity.shared.indexProgress = newValue; LibraryActivity.changed() } }
    }
    private(set) var metaIndex: MetaIndex?
    private var indexBusy = false
    private var indexDirty = false
    private var indexSavePending = false

    /// 저장된 색인을 읽고 그 뒤 바뀐 것만 반영. 없으면 처음 한 번 만든다
    private func startIndex() async {
        if let idx = await Task.detached(priority: .userInitiated, operation: { MetaIndex.load() }).value {
            metaIndex = idx
            Task.detached(priority: .utility) { Self.primeLabels(idx) }
            version += 1
            catchUpIndex()
        } else {
            await rebuildIndex()
        }
    }

    private func rebuildIndex() async {
        indexBusy = true
        indexProgress = 0
        let idx = await Task.detached(priority: .userInitiated) {
            MetaIndex.build { done, total in
                Task { @MainActor in PhotoLibrary.shared?.indexProgress = Double(done) / Double(max(total, 1)) }
            }
        }.value
        var built = idx
        built.reindex()
        metaIndex = built
        indexProgress = nil
        indexBusy = false
        version += 1
        saveIndexSoon()
        catchUpIndex()   // 만드는 동안 바뀐 것
    }

    /// 사진 앱 변경을 색인에 반영 (번호만 가볍게 확인)
    private func catchUpIndex() {
        guard metaIndex != nil else { return }
        if indexBusy { indexDirty = true; return }
        indexBusy = true
        Task {
            repeat {
                indexDirty = false
                guard let cur = metaIndex else { break }
                let token = cur.token
                let c = await Task.detached(priority: .userInitiated) { MetaIndex.changes(since: token) }.value
                guard let c, !c.tooMany else {
                    indexBusy = false
                    await rebuildIndex()
                    return
                }
                if c.changed.isEmpty && c.deleted.isEmpty {
                    if let t = c.token, t != metaIndex?.token { metaIndex?.token = t; saveIndexSoon() }
                    continue
                }
                let next = await Task.detached(priority: .userInitiated) { () -> MetaIndex in
                    var n = cur
                    n.apply(c)
                    return n
                }.value
                metaIndex = next
                version += 1
                saveIndexSoon()
            } while indexDirty
            indexBusy = false
        }
    }

    private func saveIndexSoon() {
        guard !indexSavePending else { return }
        indexSavePending = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            indexSavePending = false
            guard let idx = metaIndex else { return }
            await Task.detached(priority: .utility) { idx.save() }.value
        }
    }

    nonisolated static func primeLabels(_ idx: MetaIndex) {
        labelLock.lock()
        for p in 0..<idx.count where labelCache[idx.ids[p]] == nil { labelCache[idx.ids[p]] = idx.label(at: p) }
        labelLock.unlock()
    }

    private var quickPending = false
    /// 사진 앱 변경 직후 짧게 모아서 한 번 갱신
    private func quickBump() {
        guard !quickPending else { return }
        quickPending = true
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            version += 1
            quickPending = false
        }
    }

    private func initialSync() async {
        syncing = true
        syncLabel = "보관함 확인 중"
        defer { syncLabel = nil }
        smartAnimated = await Task.detached(priority: .userInitiated) { Self.computeAnimated() }.value
        rebuildAnimated()
        bump()
        if !(await applyPersistentChanges()) {
            await fullScan()
        }
        let excl = tree.diamondID
        albumedIDs = await Task.detached(priority: .utility) { Self.computeAlbumed(excluding: excl) }.value
        Inbox.shared.albumsChanged(albumed: albumedIDs)
        await scanInboxFull()
        bump()
        syncing = false
        startHeaderChecks()
        ensureHashes()
        if syncDirty { syncDirty = false; requestSync() }
    }

    /// 변경 알림이 와도 진행 중인 작업은 끊지 않는다. 끝난 뒤 바뀐 것만 다시 확인.
    private func requestSync() {
        if syncing { syncDirty = true; return }
        syncing = true
        Task {
            repeat {
                syncDirty = false
                try? await Task.sleep(for: .milliseconds(200))
                if !(await applyPersistentChanges()) { await fullScan(); await scanInboxFull() }
            } while syncDirty
            syncing = false
            startHeaderChecks()
            ensureHashes()
        }
    }

    /// 처음 한 번: 보관함 전체의 메모와 파일 형식을 읽는다 (파일 자체는 열지 않음)
    private func fullScan() async {
        indexing = true
        let prevLabel = syncLabel
        syncLabel = "보관함 전체 다시 읽는 중 (메모·형식)"
        defer { syncLabel = prevLabel }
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
        let prevLabel = syncLabel
        if !sum.inserted.isEmpty { syncLabel = "새 항목 \(sum.inserted.count)개 반영 중" }
        else if !sum.updated.isEmpty || !sum.deleted.isEmpty { syncLabel = "변경 사항 반영 중" }
        defer { syncLabel = prevLabel }
        Inbox.shared.removeDeleted(sum.deleted)
        if !sum.inserted.isEmpty {
            await checkInbox(Array(sum.inserted))
            quickBump()
        }
        let touched = sum.updated.union(sum.deleted)
        if !touched.isEmpty {
            for id in touched {
                store.captions[id] = nil
                store.search[id] = nil
                store.webp.remove(id)
            }
            for id in sum.deleted { store.webpAnimated[id] = nil; store.sim?[id] = nil; store.simF?[id] = nil; store.simFDone?.remove(id); vectors[id] = nil; vectors[id + "#f"] = nil }
            if store.sizes != nil { for id in touched { store.sizes?[id] = nil } }
            store.captions.merge(sum.index.captions) { $1 }
            store.search.merge(sum.index.search) { $1 }
            store.webp.formUnion(sum.index.webp)
            smartAnimated = await Task.detached(priority: .userInitiated) { Self.computeAnimated() }.value
            rebuildAnimated()
            bump()
        }
        if sum.collections {
            refreshAlbums()
            let excl = tree.diamondID
        albumedIDs = await Task.detached(priority: .utility) { Self.computeAlbumed(excluding: excl) }.value
            Inbox.shared.albumsChanged(albumed: albumedIDs)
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
                sum.inserted.formUnion(d.insertedLocalIdentifiers)
                sum.updated.formUnion(d.updatedLocalIdentifiers)
                sum.deleted.formUnion(d.deletedLocalIdentifiers)
            }
            if let d = try? change.changeDetails(for: .assetCollection),
               !(d.insertedLocalIdentifiers.isEmpty && d.updatedLocalIdentifiers.isEmpty && d.deletedLocalIdentifiers.isEmpty) {
                sum.collections = true
            }
            // 폴더를 만들거나 앨범을 폴더로 옮긴 것
            if let d = try? change.changeDetails(for: .collectionList),
               !(d.insertedLocalIdentifiers.isEmpty && d.updatedLocalIdentifiers.isEmpty && d.deletedLocalIdentifiers.isEmpty) {
                sum.collections = true
            }
            sum.token = change.changeToken
        }
        sum.updated.subtract(sum.deleted)
        sum.inserted.subtract(sum.deleted)
        if sum.updated.count > 3000 { sum.tooMany = true; return sum }
        if !sum.updated.isEmpty { sum.index = computeIndex(ids: Array(sum.updated)) }
        return sum
    }

    // MARK: 정리함

    /// 켤 때 한 번: 기준 시각 뒤에 들어온 항목을 모두 찾고, 지워진 항목을 정리한다
    private func scanInboxFull() async {
        let inbox = Inbox.shared
        guard let baseline = inbox.baselineDate else { return }
        let known = inbox.knownIDs, albumed = albumedIDs
        let (existing, found) = await Task.detached(priority: .utility) { () -> (Set<String>, [(id: String, date: Date, albumed: Bool)]) in
            var existing = Set<String>()
            var found: [(id: String, date: Date, albumed: Bool)] = []
            PHAsset.fetchAssets(with: nil).enumerateObjects { a, _, _ in
                let id = a.localIdentifier
                existing.insert(id)
                guard !known.contains(id), let d = a.addedDate ?? a.creationDate, d > baseline else { return }
                found.append((id, d, albumed.contains(id)))
            }
            return (existing, found)
        }.value
        inbox.keepOnly(existing: existing)
        inbox.add(found)
    }

    /// 새로 들어온 항목만 확인
    private func checkInbox(_ ids: [String]) async {
        let inbox = Inbox.shared
        guard let baseline = inbox.baselineDate else { return }
        let known = inbox.knownIDs
        let found = await Task.detached(priority: .utility) { () -> [(id: String, date: Date, albumed: Bool)] in
            var out: [(id: String, date: Date, albumed: Bool)] = []
            PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in
                let id = a.localIdentifier
                guard !known.contains(id), let d = a.addedDate ?? a.creationDate, d > baseline else { return }
                let inAlbum = PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).count > 0
                out.append((id, d, inAlbum))
            }
            return out
        }.value
        inbox.add(found)
    }

    /// 정리함 항목 중 이 범위(동영상·움직이는 항목 등)에 드는 것
    nonisolated static func inboxScope(_ ids: Set<String>, base: Source, animatedIDs: Set<String>) -> [String] {
        guard !ids.isEmpty else { return [] }
        var out: [String] = []
        PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil).enumerateObjects { a, _, _ in
            switch base {
            case .favorites: if !a.isFavorite { return }
            case .videos: if a.mediaType != .video { return }
            case .animated: if !animatedIDs.contains(a.localIdentifier) && a.playbackStyle != .imageAnimated { return }
            default: break
            }
            out.append(a.localIdentifier)
        }
        return out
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
        headerRemaining = pending.count
        Task {
            defer { headerRemaining = 0 }
            let ids = Array(pending)
            for start in stride(from: 0, to: ids.count, by: 12) {
                headerRemaining = max(0, ids.count - start)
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
        guard storeLoaded, !savePending else { return }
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

    /// 앨범에 들어 있는 항목 (💎 앨범은 별점이라 빼고)
    nonisolated static func computeAlbumed(excluding: String?) -> Set<String> {
        var s = Set<String>()
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { c, _, _ in
            if c.localIdentifier == excluding { return }
            PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, _ in s.insert(a.localIdentifier) }
        }
        return s
    }

    private var diamondExcl: String? { tree.diamondID }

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
    nonisolated static func typeLabel(_ asset: PHAsset) -> String {
        let id = asset.localIdentifier
        labelLock.lock()
        let cached = labelCache[id]
        labelLock.unlock()
        if let cached { return cached }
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
        labelLock.lock()
        labelCache[id] = label
        labelLock.unlock()
        return label
    }
    nonisolated(unsafe) private static var labelCache: [String: String] = [:]
    nonisolated private static let labelLock = NSLock()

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

    nonisolated static func query(source: Source, prefs: ViewPrefs, searchIDs: Set<String>?,
                                  albumedIDs: Set<String>?, animatedIDs: Set<String>,
                                  sizes: [String: Int64], customOrder: [String]? = nil,
                                  inboxIDs: Set<String>? = nil, sim: [String: SimPrint] = [:], simF: [String: SimPrint] = [:],
                                  vectors: [String: [Float]] = [:], vision: Float = 0.55,
                                  limit: Int? = nil, diamonds: Set<String> = [], index: MetaIndex? = nil) -> AssetList {
        // 색인이 있으면 사진 앱에 묻지 않고 색인으로 바로 계산 (앨범은 앨범 자체 순서 때문에 사진 앱에서)
        if let index, limit == nil {
            if case .album = source {} else {
                let r = index.query(source: source, prefs: prefs, searchIDs: searchIDs, albumedIDs: albumedIDs,
                                    animatedIDs: animatedIDs, sizes: sizes, customOrder: customOrder,
                                    inboxIDs: inboxIDs, diamonds: diamonds)
                if prefs.grouping {
                    return similarCore(r.ids, aspect: { index.aspect(of: $0) }, known: [:], sim: sim, simF: simF,
                                       vectors: vectors, loose: prefs.loose == true, vision: vision,
                                       groupsOnly: prefs.groupsOnly == true, flow: prefs.flow == true)
                }
                var list = AssetList(ids: r.ids)
                if prefs.sort.hasDateSections && !r.dates.isEmpty {
                    list.sections = dateSections(dates: r.dates.map { Date(timeIntervalSinceReferenceDate: $0) })
                }
                return list
            }
        }
        let f = prefs.filter
        let base = source.base
        let sort = prefs.sort
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: sort == .oldest)]
        let image = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        let video = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        let screenshot = NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoScreenshot.rawValue)
        var preds: [NSPredicate] = []
        switch base {
        case .favorites: preds.append(NSPredicate(format: "favorite == YES"))
        case .videos: preds.append(video)
        case .animated: preds.append(image)
        default: break
        }
        if f.favoritesOnly { preds.append(NSPredicate(format: "favorite == YES")) }
        // 미디어 유형: '움직이는 항목'이 없으면 조건식으로, 있으면 아래에서 직접 확인
        let mediaInMemory = f.media.contains(.animated)
        if !f.media.isEmpty && !mediaInMemory {
            var ors: [NSPredicate] = []
            if f.media.contains(.photo) { ors.append(image) }
            if f.media.contains(.video) { ors.append(video) }
            if f.media.contains(.screenshot) { ors.append(screenshot) }
            preds.append(NSCompoundPredicate(orPredicateWithSubpredicates: ors))
        }
        if !preds.isEmpty { opts.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: preds) }
        if let limit { opts.fetchLimit = limit }

        let result: PHFetchResult<PHAsset>
        switch source {
        case .album(let id):
            guard let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
            else { return .empty }
            if sort == .custom { opts.sortDescriptors = nil }   // 앨범 자체 순서
            result = PHAsset.fetchAssets(in: c, options: opts)
        case .inbox:
            result = PHAsset.fetchAssets(withLocalIdentifiers: Array(inboxIDs ?? []), options: opts)
        default:
            result = PHAsset.fetchAssets(with: opts)
        }

        var ratingSet = f.ratings
        if case .rated(let r) = base { ratingSet = r == 0 ? [1, 2, 3, 4, 5, 6] : [r] }
        // 💎는 5점 위의 6점처럼
        func level(_ a: PHAsset) -> Int { diamonds.contains(a.localIdentifier) ? 6 : a.rating.rawValue }
        let needAnimatedOnly = base == .animated
        // 이름표는 사진으로 보이지 않는다. 앨범 순서로 볼 때만 자리를 알려고 남겨 두었다가 아래에서 뺀다
        let labels = NAILabels.all
        var keepLabels = false
        if case .album = source, sort == .custom, !prefs.grouping { keepLabels = true }
        var out: [PHAsset] = []
        out.reserveCapacity(result.count)
        result.enumerateObjects { a, _, _ in
            let id = a.localIdentifier
            if labels[id] != nil { if keepLabels { out.append(a) }; return }
            if needAnimatedOnly && !animatedIDs.contains(id) && a.playbackStyle != .imageAnimated { return }
            if mediaInMemory {
                var ok = false
                if f.media.contains(.animated) && animatedIDs.contains(id) { ok = true }
                if !ok && f.media.contains(.photo) && a.mediaType == .image { ok = true }
                if !ok && f.media.contains(.video) && a.mediaType == .video { ok = true }
                if !ok && f.media.contains(.screenshot) && a.mediaSubtypes.contains(.photoScreenshot) { ok = true }
                if !ok { return }
            }
            if !f.exts.isEmpty {
                let label = typeLabel(a)
                let key = ExtFilter.known.contains(label) ? label : "기타"
                if !f.exts.contains(key) { return }
            }
            if !ratingSet.isEmpty && !ratingSet.contains(level(a)) { return }
            if let albumedIDs, albumedIDs.contains(id) { return }
            if let searchIDs, !searchIDs.contains(id) { return }
            out.append(a)
        }

        switch sort {
        // 정렬 기준값은 항목마다 한 번만 읽는다 (비교할 때마다 읽으면 5만 장에서 수십만 번이 된다)
        case .sizeDesc, .sizeAsc:
            // 크기를 아직 모르는 항목은 뒤로
            let desc = sort == .sizeDesc
            let keys = out.map { sizes[$0.localIdentifier] ?? -1 }
            let order = out.indices.sorted { x, y in
                let a = keys[x], b = keys[y]
                if (a < 0) != (b < 0) { return b < 0 }
                if a != b { return desc ? a > b : a < b }
                return x < y
            }
            out = order.map { out[$0] }
        case .added:
            let keys = out.map { ($0.addedDate ?? $0.creationDate ?? .distantPast).timeIntervalSinceReferenceDate }
            let order = out.indices.sorted { keys[$0] != keys[$1] ? keys[$0] > keys[$1] : $0 < $1 }
            out = order.map { out[$0] }
        case .rating:
            let keys = out.map(level)
            let order = out.indices.sorted { keys[$0] != keys[$1] ? keys[$0] > keys[$1] : $0 < $1 }
            out = order.map { out[$0] }
        default: break
        }

        // 사용자 설정 순서 (앨범은 앨범 자체 순서를 이미 따름). 순서에 없는 새 항목은 맨 앞에 (레드닷으로 표시)
        var isCustomOrdered = false
        if sort == .custom, let customOrder, !customOrder.isEmpty {
            let rank = Dictionary(customOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            let fresh = out.filter { rank[$0.localIdentifier] == nil }
            let ordered = out.filter { rank[$0.localIdentifier] != nil }
                .sorted { rank[$0.localIdentifier]! < rank[$1.localIdentifier]! }
            out = fresh + ordered
            isCustomOrdered = true
        }

        // 비슷한 것끼리 묶어 보기: 정렬 순서를 따르되, 묶음은 그 안에서 가장 앞 항목 자리에 모아서
        if prefs.grouping {
            return similarList(out, sim: sim, simF: simF, vectors: vectors, loose: prefs.loose == true, vision: vision,
                               groupsOnly: prefs.groupsOnly == true, flow: prefs.flow == true)
        }
        if isCustomOrdered { return AssetList(out) }
        // 이름표가 있는 앨범: 캐릭터마다 제목 줄
        if keepLabels, let groups = NAILabels.groups(out.map(\.localIdentifier)) {
            let by = Dictionary(out.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
            var list = AssetList(groups.flatMap { $0.ids.compactMap { by[$0] } })
            var start = 0
            for g in groups {
                list.sections.append(GridSection(id: "char-" + g.char, title: "\(g.char.isEmpty ? NAILabels.none : g.char) · \(g.ids.count)장", start: start, count: g.ids.count))
                start += g.ids.count
            }
            return list
        }

        var list = AssetList(out)
        if sort.hasDateSections { list.sections = dateSections(out, byAdded: sort == .added) }
        return list
    }

    /// 날짜별 구분: 오늘 / 어제 / 12월 2일 화요일 / 2025년 11월 30일
    nonisolated static func dateSections(_ assets: [PHAsset], byAdded: Bool = false) -> [GridSection] {
        dateSections(dates: assets.map { (byAdded ? $0.addedDate ?? $0.creationDate : $0.creationDate) ?? .distantPast })
    }

    nonisolated static func dateSections(dates: [Date]) -> [GridSection] {
        let cal = Calendar.current
        let now = Date()
        let thisYear = cal.component(.year, from: now)
        let fmtYear = DateFormatter(); fmtYear.locale = Locale(identifier: "ko_KR"); fmtYear.dateFormat = "yyyy년 M월 d일"
        let fmtDay = DateFormatter(); fmtDay.locale = Locale(identifier: "ko_KR"); fmtDay.dateFormat = "M월 d일 EEEE"
        var out: [GridSection] = []
        var start = 0
        var currentKey: DateComponents?
        var currentDate: Date?
        func close(_ end: Int) {
            guard let k = currentKey, let d = currentDate, end > start else { return }
            let title: String
            if cal.isDateInToday(d) { title = "오늘" }
            else if cal.isDateInYesterday(d) { title = "어제" }
            else if k.year == thisYear { title = fmtDay.string(from: d) }
            else { title = fmtYear.string(from: d) }
            out.append(GridSection(id: "\(k.year ?? 0)-\(k.month ?? 0)-\(k.day ?? 0)-\(start)", title: title,
                                   start: start, count: end - start))
        }
        for (i, d) in dates.enumerated() {
            let k = cal.dateComponents([.year, .month, .day], from: d)
            if k != currentKey {
                close(i)
                start = i
                currentKey = k
                currentDate = d
            }
        }
        close(dates.count)
        return out
    }

    // MARK: 비슷한 것끼리

    /// 썸네일 지문이 가까운 것끼리 묶어서 앞에, 짝 없는 것은 뒤에 원래 순서대로
    nonisolated static func similarList(_ assets: [PHAsset], sim: [String: SimPrint], simF: [String: SimPrint],
                                        vectors: [String: [Float]],
                                        loose: Bool, vision: Float, groupsOnly: Bool, flow: Bool = false) -> AssetList {
        var known: [String: PHAsset] = [:]
        var aspects: [String: Double] = [:]
        for a in assets {
            known[a.localIdentifier] = a
            aspects[a.localIdentifier] = Double(max(a.pixelWidth, 1)) / Double(max(a.pixelHeight, 1))
        }
        return similarCore(assets.map(\.localIdentifier), aspect: { aspects[$0] ?? 1 }, known: known, sim: sim, simF: simF,
                           vectors: vectors, loose: loose, vision: vision, groupsOnly: groupsOnly, flow: flow)
    }

    /// 비슷한 것끼리 묶어 보기: 정렬 순서대로 지나가다가 묶음의 첫 항목을 만나면 묶음 전체를 그 자리에.
    /// 짝 없는 항목들은 다음 묶음이 나올 때까지 한 덩어리로
    nonisolated static func similarCore(_ ids: [String], aspect: (String) -> Double, known: [String: PHAsset],
                                        sim: [String: SimPrint], simF: [String: SimPrint], vectors: [String: [Float]],
                                        loose: Bool, vision: Float, groupsOnly: Bool, flow: Bool) -> AssetList {
        var items: [Similarity.Item] = []
        for (i, id) in ids.enumerated() {
            guard let p = sim[id] else { continue }
            let asp = aspect(id)
            var views = [Similarity.View(aspect: asp, print: p, vector: vectors[id])]
            if let f = simF[id] { views.append(Similarity.View(aspect: asp, print: f, vector: vectors[id + "#f"])) }
            items.append(Similarity.Item(index: i, views: views))
        }
        let multi = Similarity.groups(items, loose: loose, vision: vision).map { $0.sorted() }
        var groupOf: [Int: Int] = [:]
        for (g, m) in multi.enumerated() { for i in m { groupOf[i] = g } }
        var ordered: [String] = []
        var sections: [GridSection] = []
        var run: [Int] = []
        var emitted = Set<Int>()
        func flushRun() {
            guard !run.isEmpty else { return }
            if !groupsOnly {
                sections.append(GridSection(id: "run-" + ids[run[0]], title: "", start: ordered.count, count: run.count))
                ordered += run.map { ids[$0] }
            }
            run.removeAll()
        }
        for i in ids.indices {
            if let g = groupOf[i] {
                guard !emitted.contains(g) else { continue }
                emitted.insert(g)
                flushRun()
                let m = multi[g]
                sections.append(GridSection(id: "sim-" + ids[m[0]], title: "", start: ordered.count, count: m.count))
                ordered += m.map { ids[$0] }
            } else {
                run.append(i)
            }
        }
        flushRun()
        var list = AssetList(ids: ordered, known: known)
        // 줄 구분 모드: 묶음마다 새 줄에서 시작 / 이어서 모드: 구분 없이 쭉 (테두리로만 구분)
        list.sections = multi.isEmpty || flow ? [] : sections
        for (g, m) in multi.enumerated() {
            for i in m { list.cluster[ids[i]] = g }
            list.clusterSize[g] = m.count
            list.clusterFirst[g] = ids[m[0]]
        }
        return list
    }

    var hashProgress: Double? {
        get { LibraryActivity.shared.hashProgress }
        set { if LibraryActivity.shared.hashProgress != newValue { LibraryActivity.shared.hashProgress = newValue; LibraryActivity.changed() } }
    }
    private var hashing = false
    private(set) var vectors: [String: [Float]] = [:]
    private var vectorsLoaded = false
    var simPrints: [String: SimPrint] { store.sim ?? [:] }
    var simFirst: [String: SimPrint] { store.simF ?? [:] }

    /// 동영상·움직이는 항목의 첫 화면 지문 만들기 (처음 한 번, 이후 새 항목만)
    func ensureHashes() {
        guard !hashing, vectorsLoaded else { return }
        hashing = true
        Task {
            let thumbs = store.sim ?? [:]
            let firstDone = store.simFDone ?? []
            let known = thumbs.filter { firstDone.contains($0.key) }
            let animated = animatedIDs
            let missing = await Task.detached(priority: .utility) { () -> [String] in
                var ids: [String] = []
                let o = PHFetchOptions()
                o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                PHAsset.fetchAssets(with: .video, options: o).enumerateObjects { a, _, _ in
                    if known[a.localIdentifier] == nil { ids.append(a.localIdentifier) }
                }
                ids += animated.filter { known[$0] == nil }
                return ids
            }.value
            if !missing.isEmpty { hashProgress = 0 }
            hashTotal = missing.count
            hashDone = 0
            var done = 0
            var sinceSave = 0
            for start in stride(from: 0, to: missing.count, by: 32) {
                let chunk = Array(missing[start..<min(start + 32, missing.count)])
                let found = await Task.detached(priority: .utility) { Self.computeSim(chunk) }.value
                var m = store.sim ?? [:]
                var mf = store.simF ?? [:]
                var fd = store.simFDone ?? []
                for (id, r) in found {
                    m[id] = r.thumb
                    if let v = r.thumbVec { vectors[id] = v }
                    mf[id] = r.first
                    vectors[id + "#f"] = r.firstVec
                    fd.insert(id)
                }
                store.sim = m
                store.simF = mf
                store.simFDone = fd
                done += chunk.count
                sinceSave += chunk.count
                hashProgress = Double(done) / Double(missing.count)
                hashDone = done
                scheduleSave()
                if sinceSave >= 320 || done == missing.count {
                    sinceSave = 0
                    let snap = vectors
                    await Task.detached(priority: .utility) { Similarity.saveVectors(snap) }.value
                }
                bump()
            }
            hashProgress = nil
            hashTotal = 0
            hashing = false
        }
    }

    struct SimResult: Sendable {
        var thumb: SimPrint
        var thumbVec: [Float]?
        var first: SimPrint?
        var firstVec: [Float]?
    }

    nonisolated static func computeSim(_ ids: [String]) -> [String: SimResult] {
        var assets: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in assets.append(a) }
        let lock = NSLock()
        var out: [String: SimResult] = [:]
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        DispatchQueue.concurrentPerform(iterations: assets.count) { i in
            let a = assets[i]
            var img: UIImage?
            PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: 300, height: 300),
                                                  contentMode: .aspectFit, options: opts) { im, _ in img = im }
            guard let img, let t = Similarity.analyze(img) else { return }
            var r = SimResult(thumb: t.0, thumbVec: t.1)
            // 실제 첫 프레임: 썸네일과 다르면 따로 저장 (어느 쪽이든 맞으면 같은 묶음)
            if let first = firstFrame(a), let f = Similarity.analyze(first) {
                let same = Similarity.pDist(f.0, t.0) <= 12 && Similarity.cDist(f.0, t.0) <= 8
                if !same { r.first = f.0; r.firstVec = f.1 }
            }
            lock.lock(); out[a.localIdentifier] = r; lock.unlock()
        }
        return out
    }

    /// 영상·움짤의 진짜 첫 프레임 (사진 앱 썸네일은 다른 장면일 수 있다)
    nonisolated static func firstFrame(_ asset: PHAsset) -> UIImage? {
        if asset.mediaType == .video {
            let sem = DispatchSemaphore(value: 0)
            var av: AVAsset?
            let o = PHVideoRequestOptions()
            o.isNetworkAccessAllowed = true
            o.deliveryMode = .fastFormat
            PHImageManager.default().requestAVAsset(forVideo: asset, options: o) { a, _, _ in av = a; sem.signal() }
            _ = sem.wait(timeout: .now() + 20)
            guard let av else { return nil }
            let gen = AVAssetImageGenerator(asset: av)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 300, height: 300)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
            let sem2 = DispatchSemaphore(value: 0)
            var cg: CGImage?
            gen.generateCGImageAsynchronously(for: .zero) { c, _, _ in cg = c; sem2.signal() }
            _ = sem2.wait(timeout: .now() + 20)
            return cg.map { UIImage(cgImage: $0) }
        }
        // 움짤: 원본 파일의 0번 프레임
        guard let r = originalResource(asset) else { return nil }
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        let sem = DispatchSemaphore(value: 0)
        var data = Data()
        var ok = false
        PHAssetResourceManager.default().requestData(for: r, options: opts, dataReceivedHandler: { data.append($0) }) { err in
            ok = err == nil
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 30)
        guard ok, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let thumbOpts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                          kCGImageSourceThumbnailMaxPixelSize: 300,
                                          kCGImageSourceCreateThumbnailWithTransform: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: 사용자 설정 순서

    enum MovePosition: Sendable { case front, end, before(String) }

    private var orderCache: [String: [String]] = [:]

    nonisolated private static func orderURL(_ key: String) -> URL {
        let safe = key.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("order-\(safe).json")
    }

    func customOrder(_ key: String) -> [String]? {
        if let c = orderCache[key] { return c }
        guard let d = try? Data(contentsOf: Self.orderURL(key)),
              let ids = try? JSONDecoder().decode([String].self, from: d) else { return nil }
        orderCache[key] = ids
        return ids
    }

    func setCustomOrder(_ key: String, _ ids: [String]) {
        orderCache[key] = ids
        let url = Self.orderURL(key)
        Task.detached(priority: .utility) {
            if let d = try? JSONEncoder().encode(ids) { try? d.write(to: url, options: .atomic) }
        }
        version += 1
    }

    /// 순서 목록 안에서 옮기기
    nonisolated static func moved(_ order: [String], moving: [String], to pos: MovePosition) -> [String] {
        let m = Set(moving)
        let block = order.filter { m.contains($0) } + moving.filter { !order.contains($0) }
        var rest = order.filter { !m.contains($0) }
        let k: Int
        switch pos {
        case .front: k = 0
        case .end: k = rest.count
        case .before(let a): k = rest.firstIndex(of: a) ?? rest.count
        }
        rest.insert(contentsOf: block, at: k)
        return rest
    }

    /// 앨범 안 순서 바꾸기 (사진 앱 앨범 순서에도 반영)
    func moveInAlbum(_ albumID: String, moving: [String], to pos: MovePosition) async {
        guard let album = Self.album(albumID) else { return }
        let full = PHAsset.fetchAssets(in: album, options: nil)
        var ids: [String] = []
        full.enumerateObjects { a, _, _ in ids.append(a.localIdentifier) }
        let m = Set(moving)
        let idx = IndexSet(ids.indices.filter { m.contains(ids[$0]) })
        guard !idx.isEmpty else { return }
        let rest = ids.filter { !m.contains($0) }
        let k: Int
        switch pos {
        case .front: k = 0
        case .end: k = rest.count
        case .before(let a): k = rest.firstIndex(of: a) ?? rest.count
        }
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album, assets: full)?.moveAssets(at: idx, to: k)
        }
    }

    /// 앨범 순서를 통째로 지정 (사진 앱 앨범 순서에 반영). 필요한 만큼만 차례로 옮긴다
    func setAlbumOrder(_ albumID: String, _ target: [String]) async {
        guard let album = Self.album(albumID) else { return }
        let full = PHAsset.fetchAssets(in: album, options: nil)
        var current: [String] = []
        full.enumerateObjects { a, _, _ in current.append(a.localIdentifier) }
        let inAlbum = Set(current)
        let wanted = target.filter { inAlbum.contains($0) }
        var moves: [(Int, Int)] = []
        var cur = current
        for (i, id) in wanted.enumerated() where i < cur.count && cur[i] != id {
            guard let j = cur.firstIndex(of: id) else { continue }
            moves.append((j, i))
            cur.remove(at: j)
            cur.insert(id, at: i)
        }
        guard !moves.isEmpty else { return }
        try? await PHPhotoLibrary.shared().performChanges {
            guard let r = PHAssetCollectionChangeRequest(for: album, assets: full) else { return }
            for (from, to) in moves { r.moveAssets(at: IndexSet(integer: from), to: to) }
        }
    }

    // MARK: 용량 (용량 정렬을 처음 고를 때 한 번 읽어 저장)

    var sizingProgress: Double? {
        get { LibraryActivity.shared.sizingProgress }
        set { if LibraryActivity.shared.sizingProgress != newValue { LibraryActivity.shared.sizingProgress = newValue; LibraryActivity.changed() } }
    }
    /// 화면 아래 진행 표시용: 지금 하는 일
    var syncLabel: String? {
        get { LibraryActivity.shared.syncLabel }
        set { if LibraryActivity.shared.syncLabel != newValue { LibraryActivity.shared.syncLabel = newValue; LibraryActivity.changed() } }
    }
    var hashDone: Int {
        get { LibraryActivity.shared.hashDone }
        set { if LibraryActivity.shared.hashDone != newValue { LibraryActivity.shared.hashDone = newValue; LibraryActivity.changed() } }
    }
    var hashTotal: Int {
        get { LibraryActivity.shared.hashTotal }
        set { if LibraryActivity.shared.hashTotal != newValue { LibraryActivity.shared.hashTotal = newValue; LibraryActivity.changed() } }
    }
    var headerRemaining: Int {
        get { LibraryActivity.shared.headerRemaining }
        set { if LibraryActivity.shared.headerRemaining != newValue { LibraryActivity.shared.headerRemaining = newValue; LibraryActivity.changed() } }
    }
    private var sizing = false
    var sizes: [String: Int64] { store.sizes ?? [:] }

    func ensureSizes() {
        guard !sizing else { return }
        sizing = true
        Task {
            let known = store.sizes ?? [:]
            let missing = await Task.detached(priority: .utility) { () -> [String] in
                var ids: [String] = []
                PHAsset.fetchAssets(with: nil).enumerateObjects { a, _, _ in
                    if known[a.localIdentifier] == nil { ids.append(a.localIdentifier) }
                }
                return ids
            }.value
            if !missing.isEmpty { sizingProgress = 0 }
            var done = 0
            for start in stride(from: 0, to: missing.count, by: 400) {
                let chunk = Array(missing[start..<min(start + 400, missing.count)])
                let found = await Task.detached(priority: .utility) { () -> [String: Int64] in
                    var out: [String: Int64] = [:]
                    PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil).enumerateObjects { a, _, _ in
                        out[a.localIdentifier] = Self.fileSize(a) ?? 0
                    }
                    return out
                }.value
                var s = store.sizes ?? [:]
                s.merge(found) { $1 }
                store.sizes = s
                done += chunk.count
                sizingProgress = Double(done) / Double(missing.count)
                scheduleSave()
                bump()
            }
            sizingProgress = nil
            sizing = false
        }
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

    /// 별점 매기기. 6 = 💎 (사진 앱 별점은 5점 + 💎 앨범에 넣기). 6 미만이면 💎에서 뺀다
    func setRating(ids: [String], _ value: Int) async {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        let r = PHAsset.Rating(rawValue: min(value, 5)) ?? .unset
        var diamond: PHAssetCollection? = tree.diamondID.flatMap(Self.album)
        if value == 6 && diamond == nil { diamond = await ensureDiamondAlbum() }
        // 화면은 바로 반영
        if value == 6 { Diamonds.shared.ids.formUnion(ids) } else { Diamonds.shared.ids.subtract(ids) }
        try? await PHPhotoLibrary.shared().performChanges {
            assets.enumerateObjects { a, _, _ in PHAssetChangeRequest(for: a).rating = r }
            if let diamond {
                if value == 6 { PHAssetCollectionChangeRequest(for: diamond)?.addAssets(assets) }
                else { PHAssetCollectionChangeRequest(for: diamond)?.removeAssets(assets) }
            }
        }
    }

    private func ensureDiamondAlbum() async -> PHAssetCollection? {
        guard let root = await ensureRoot() else { return nil }
        let box = Box()
        try? await PHPhotoLibrary.shared().performChanges {
            let ph = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: AlbumTree.diamondTitle)
                .placeholderForCreatedAssetCollection
            box.id = ph.localIdentifier
            PHCollectionListChangeRequest(for: root)?.addChildCollections([ph] as NSArray)
        }
        refreshAlbums()
        return box.id.flatMap(Self.album)
    }

    // MARK: 삭제
    // 사진 앱과 같은 실제 삭제. iOS 확인 창이 한 번 뜨고, 사진 앱 '최근 삭제된 항목'으로 가서 30일간 복구 가능.
    func delete(ids: [String]) async -> Bool {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        guard assets.count > 0 else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
            Inbox.shared.removeDeleted(Set(ids))
            return true
        } catch { return false }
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

    /// 이름 변경 (하위 앨범을 담은 분류 폴더 이름도 같이)
    func renameAlbum(_ album: PHAssetCollection, _ name: String) async {
        let folder = tree.folderOf[album.localIdentifier].flatMap(AlbumTree.list)
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.title = name
            if let folder { PHCollectionListChangeRequest(for: folder)?.title = name }
        }
        refreshAlbums()
    }

    /// 앨범 삭제. 하위 앨범과 분류 폴더도 같이 지운다 (사진은 그대로)
    func deleteAlbum(_ album: PHAssetCollection) async {
        let id = album.localIdentifier
        let subtree = [id] + tree.descendants(id)
        let albumsToDelete = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: subtree, options: nil)
        let folderIDs = subtree.compactMap { tree.folderOf[$0] }
        let folders = PHCollectionList.fetchCollectionLists(withLocalIdentifiers: folderIDs, options: nil)
        // 부모의 분류 폴더가 비게 되면 그것도 정리
        var emptyParentFolder: PHCollectionList?
        if let p = tree.parent[id], (tree.children[p] ?? []).count <= 1, let fid = tree.folderOf[p] {
            emptyParentFolder = AlbumTree.list(fid)
        }
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest.deleteAssetCollections(albumsToDelete)
            if folders.count > 0 { PHCollectionListChangeRequest.deleteCollectionLists(folders) }
            if let emptyParentFolder { PHCollectionListChangeRequest.deleteCollectionLists([emptyParentFolder] as NSArray) }
        }
        refreshAlbums()
    }

    /// 앨범에 넣기. 하위 앨범에 넣으면 그 위 앨범들에도 같이 들어간다
    func add(ids: [String], to album: PHAssetCollection, moveFrom: PHAssetCollection?) async {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        let targetID = album.localIdentifier
        let ups = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: tree.ancestors(targetID), options: nil)
        // 위 앨범에서 그 하위 앨범으로 옮길 때는 위 앨범에서 빼지 않는다 (하위는 위의 일부)
        var removeFrom: [String] = []
        if let moveFrom, !tree.ancestors(targetID).contains(moveFrom.localIdentifier) {
            removeFrom = [moveFrom.localIdentifier] + tree.descendants(moveFrom.localIdentifier)
            removeFrom.removeAll { $0 == targetID || tree.ancestors(targetID).contains($0) }
        }
        let removes = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: removeFrom, options: nil)
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.addAssets(assets)
            ups.enumerateObjects { c, _, _ in PHAssetCollectionChangeRequest(for: c)?.addAssets(assets) }
            removes.enumerateObjects { c, _, _ in PHAssetCollectionChangeRequest(for: c)?.removeAssets(assets) }
        }
        Inbox.shared.complete(ids)   // 앨범에 넣으면 정리함에서 빠진다
        AlbumTree.noteRecent(targetID)
    }

    /// 앨범에서 빼기. 그 아래 하위 앨범들에서도 같이 빠진다
    func remove(ids: [String], from album: PHAssetCollection) async {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        let downs = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: tree.descendants(album.localIdentifier), options: nil)
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.removeAssets(assets)
            downs.enumerateObjects { c, _, _ in PHAssetCollectionChangeRequest(for: c)?.removeAssets(assets) }
        }
    }

    // MARK: 하위 앨범 (사진 앱의 'PhotoViewer 분류' 폴더 안에 실제 앨범으로 저장)

    /// parent 앨범 아래에 하위 앨범 만들기
    func createSubAlbum(_ name: String, under parent: PHAssetCollection) async -> PHAssetCollection? {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, let folder = await ensureChildFolder(for: parent) else { return nil }
        let box = Box()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let ph = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: n)
                    .placeholderForCreatedAssetCollection
                box.id = ph.localIdentifier
                PHCollectionListChangeRequest(for: folder)?.addChildCollections([ph] as NSArray)
            }
        } catch { return nil }
        refreshAlbums()
        return box.id.flatMap(Self.album)
    }

    /// 하위 앨범 순서 바꾸기 (사진 앱 폴더 안 순서에 저장)
    func reorderSubAlbums(of albumID: String, _ order: [String]) async {
        guard let fid = tree.folderOf[albumID], let folder = AlbumTree.list(fid) else { return }
        let r = PHCollection.fetchCollections(in: folder, options: nil)
        var cur = (0..<r.count).map { r.object(at: $0).localIdentifier }
        // 하위 앨범은 원하는 순서대로 앞에, 하위 폴더는 뒤에 그대로
        let wanted = order.filter { cur.contains($0) } + cur.filter { !order.contains($0) }
        var moves: [(Int, Int)] = []
        for (i, id) in wanted.enumerated() where cur[i] != id {
            guard let j = cur.firstIndex(of: id) else { continue }
            moves.append((j, i))
            cur.remove(at: j)
            cur.insert(id, at: i)
        }
        guard !moves.isEmpty else { return }
        try? await PHPhotoLibrary.shared().performChanges {
            guard let req = PHCollectionListChangeRequest(for: folder, childCollections: r) else { return }
            for (from, to) in moves { req.moveChildCollections(at: IndexSet(integer: from), to: to) }
        }
        refreshAlbums()
    }

    /// 분류 폴더(맨 위) 찾기/만들기
    private func ensureRoot() async -> PHCollectionList? {
        if let r = AlbumTree.findRoot() { return r }
        let box = Box()
        try? await PHPhotoLibrary.shared().performChanges {
            box.id = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: AlbumTree.rootTitle)
                .placeholderForCreatedCollectionList.localIdentifier
        }
        guard let id = box.id, let r = AlbumTree.list(id) else { return nil }
        UserDefaults.standard.set(id, forKey: AlbumTree.rootKey)
        return r
    }

    /// 이 앨범의 하위 앨범을 담는 폴더 찾기/만들기 (이름 = 앨범 이름)
    private func ensureChildFolder(for album: PHAssetCollection) async -> PHCollectionList? {
        let id = album.localIdentifier
        if let fid = tree.folderOf[id], let f = AlbumTree.list(fid) { return f }
        let container: PHCollectionList?
        if let p = tree.parent[id] {
            container = tree.folderOf[p].flatMap(AlbumTree.list)
        } else {
            container = await ensureRoot()
        }
        guard let container else { return nil }
        let box = Box()
        try? await PHPhotoLibrary.shared().performChanges {
            let ph = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: album.localizedTitle ?? "")
                .placeholderForCreatedCollectionList
            box.id = ph.localIdentifier
            PHCollectionListChangeRequest(for: container)?.addChildCollections([ph] as NSArray)
        }
        refreshAlbums()
        return box.id.flatMap(AlbumTree.list)
    }

    #if targetEnvironment(simulator)
    /// NAI 스튜디오가 만드는 것과 같은 모양의 폴더·앨범을 만든다 (시뮬레이터 화면 확인용)
    func demoFolder() async {
        guard !folders.contains(where: { $0.title == "NAI Studio 프리셋" }) else { return }
        let r = PHAsset.fetchAssets(with: .image, options: nil)
        let pics = (0..<min(r.count, 6)).map { r.object(at: $0) }
        _ = await createAlbum("NAI Studio")
        let box = Box()
        try? await PHPhotoLibrary.shared().performChanges {
            box.id = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: "NAI Studio 프리셋")
                .placeholderForCreatedCollectionList.localIdentifier
        }
        guard let f = box.id.flatMap(AlbumTree.list) else { return }
        for (i, t) in ["프리셋 A", "프리셋 B", "프리셋 없음"].enumerated() {
            try? await PHPhotoLibrary.shared().performChanges {
                let a = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: t)
                a.addAssets(pics.filter { p in (pics.firstIndex(of: p) ?? 0) % 3 == i } as NSArray)
                PHCollectionListChangeRequest(for: f)?.addChildCollections([a.placeholderForCreatedAssetCollection] as NSArray)
            }
        }
        refreshAlbums()
    }
    #endif

    nonisolated static func album(_ id: String) -> PHAssetCollection? {
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }
}


/// 앱을 켤 때 바로 보여줄 마지막 화면 (탭마다 앞쪽 600개). 전체 목록이 준비되면 바꿔 끼운다
struct GridSnapshot: Codable {
    var prefs: Data
    var ids: [String]
    var sections: [GridSection]
    var cluster: [String: Int]
    var clusterSize: [Int: Int]
    var clusterFirst: [Int: String]

    static let limit = 600

    /// 30일 넘게 안 쓴 화면 저장 파일 정리 (지운 앨범 등). 탭·앨범마다 파일 하나라 계속 늘지 않는다
    static func cleanup() {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        for f in files where f.lastPathComponent.hasPrefix("snap-") {
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if d < cutoff { try? fm.removeItem(at: f) }
        }
    }

    private static func url(_ key: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let safe = key.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return dir.appendingPathComponent("snap-\(safe).json")
    }

    static func save(_ list: AssetList, prefs: ViewPrefs, key: String) {
        guard let pd = try? JSONEncoder().encode(prefs) else { return }
        let ids = Array(list.ids.prefix(limit))
        let keep = Set(ids)
        let secs = list.sections.compactMap { s -> GridSection? in
            guard s.start < ids.count else { return nil }
            return GridSection(id: s.id, title: s.title, start: s.start, count: min(s.count, ids.count - s.start))
        }
        let cl = list.cluster.filter { keep.contains($0.key) }
        let snap = GridSnapshot(prefs: pd, ids: ids, sections: secs, cluster: cl,
                                clusterSize: list.clusterSize.filter { g in cl.values.contains(g.key) },
                                clusterFirst: list.clusterFirst.filter { g in cl.values.contains(g.key) })
        if let d = try? JSONEncoder().encode(snap) { try? d.write(to: url(key), options: .atomic) }
    }

    /// 저장된 화면을 사진 앱에서 다시 찾아 목록으로 (지워진 항목은 빼고)
    static func load(key: String, prefs: ViewPrefs) -> AssetList? {
        guard let d = try? Data(contentsOf: url(key)),
              let snap = try? JSONDecoder().decode(GridSnapshot.self, from: d),
              let pd = try? JSONEncoder().encode(prefs), pd == snap.prefs, !snap.ids.isEmpty else { return nil }
        var byID: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: snap.ids, options: nil).enumerateObjects { a, _, _ in
            byID[a.localIdentifier] = a
        }
        let assets = snap.ids.compactMap { byID[$0] }
        guard !assets.isEmpty else { return nil }
        var list = AssetList(assets)
        if assets.count == snap.ids.count {
            list.sections = snap.sections
            list.cluster = snap.cluster
            list.clusterSize = snap.clusterSize
            list.clusterFirst = snap.clusterFirst
        }
        return list
    }
}
