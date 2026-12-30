import Photos

/// 사진 앱에서 직접(또는 다른 앱이) 만든 폴더. 안의 폴더·앨범을 사진 앱 순서 그대로 담는다
struct AlbumFolder: Identifiable {
    let id: String
    let title: String
    var folders: [AlbumFolder] = []
    var albums: [PHAssetCollection] = []
    /// NAI 스튜디오의 이름표 앨범 (화면과 백업에는 나오지 않음)
    var labels: PHAssetCollection?

    /// 하위 폴더 것까지 모든 앨범
    var allAlbums: [PHAssetCollection] { albums + folders.flatMap(\.allAlbums) }

    /// 맨 위 폴더들 (앱이 하위 앨범을 담는 'PhotoViewer 분류'는 빼고)
    static func topLevel(excluding root: String?) -> [AlbumFolder] {
        let r = PHCollectionList.fetchTopLevelUserCollections(with: nil)
        return (0..<r.count).compactMap { r.object(at: $0) as? PHCollectionList }
            .filter { $0.localIdentifier != root }
            .map { read($0, depth: 0) }
    }

    private static func read(_ l: PHCollectionList, depth: Int) -> AlbumFolder {
        var f = AlbumFolder(id: l.localIdentifier, title: l.localizedTitle ?? "")
        guard depth < 8 else { return f }
        let r = PHCollection.fetchCollections(in: l, options: nil)
        for i in 0..<r.count {
            if let a = r.object(at: i) as? PHAssetCollection {
                if f.title == NAILabels.folderTitle && a.localizedTitle == NAILabels.albumTitle { f.labels = a } else { f.albums.append(a) }
            }
            else if let s = r.object(at: i) as? PHCollectionList { f.folders.append(read(s, depth: depth + 1)) }
        }
        return f
    }

    func find(_ id: String) -> AlbumFolder? {
        if self.id == id { return self }
        for f in folders { if let x = f.find(id) { return x } }
        return nil
    }

    /// 이 앨범이 들어 있는 폴더까지의 길
    func path(toAlbum id: String) -> [AlbumFolder]? {
        if albums.contains(where: { $0.localIdentifier == id }) { return [self] }
        for f in folders { if let p = f.path(toAlbum: id) { return [self] + p } }
        return nil
    }
}

/// 앨범 탭의 한 칸: 앨범 또는 폴더
enum AlbumItem: Identifiable {
    case album(PHAssetCollection), folder(AlbumFolder)
    var id: String { switch self { case .album(let a): a.localIdentifier; case .folder(let f): f.id } }
    var title: String { switch self { case .album(let a): a.localizedTitle ?? ""; case .folder(let f): f.title } }
}

/// 앨범 안의 앨범 (하위 앨범).
/// 사진 앱에는 앨범 안에 앨범을 넣을 수 없어서, 하위 앨범은 사진 앱의 'PhotoViewer 분류' 폴더 안에 일반 앨범으로 만든다.
///   PhotoViewer 분류/
///     동영상/            ← '동영상' 앨범의 하위 앨범을 담는 폴더 (이름 = 앨범 이름)
///       애니메이션        ← 하위 앨범
///       애니메이션/       ← '애니메이션'의 하위 앨범을 담는 폴더
///         장면1
/// 구조를 사진 보관함에 그대로 저장하므로 앱을 다시 설치해도 복원된다.
struct AlbumTree {
    static let rootTitle = "PhotoViewer 분류"
    static let rootKey = "classRootID"

    var children: [String: [PHAssetCollection]] = [:]   // 앨범 → 하위 앨범
    var parent: [String: String] = [:]                    // 하위 앨범 → 위 앨범
    var folderOf: [String: String] = [:]                  // 앨범 → 하위 앨범을 담은 폴더
    var classified: Set<String> = []                      // 분류 폴더 안의 앨범 전부
    var diamondID: String?                                 // 💎 (별점 5점 위) 앨범
    static let diamondTitle = "💎"

    func ancestors(_ id: String) -> [String] {
        var out: [String] = []
        var cur = parent[id]
        while let c = cur, !out.contains(c) { out.append(c); cur = parent[c] }
        return out
    }

    func descendants(_ id: String) -> [String] {
        var out: [String] = []
        var stack = (children[id] ?? []).map(\.localIdentifier)
        while let c = stack.popLast() {
            guard !out.contains(c) else { continue }
            out.append(c)
            stack += (children[c] ?? []).map(\.localIdentifier)
        }
        return out
    }

    /// 맨 위 앨범부터 이 앨범까지
    func path(_ id: String) -> [String] { ancestors(id).reversed() + [id] }

    static func list(_ id: String) -> PHCollectionList? {
        PHCollectionList.fetchCollectionLists(withLocalIdentifiers: [id], options: nil).firstObject
    }

    static func findRoot() -> PHCollectionList? {
        if let id = UserDefaults.standard.string(forKey: rootKey), let r = list(id) { return r }
        var found: PHCollectionList?
        PHCollectionList.fetchTopLevelUserCollections(with: nil).enumerateObjects { c, _, stop in
            if let l = c as? PHCollectionList, l.localizedTitle == rootTitle { found = l; stop.pointee = true }
        }
        if let found { UserDefaults.standard.set(found.localIdentifier, forKey: rootKey) }
        return found
    }

    static func build(albums: [PHAssetCollection]) -> AlbumTree {
        var t = AlbumTree()
        guard let root = findRoot() else { return t }
        collectAlbums(in: root, into: &t.classified)
        t.diamondID = items(root).first { ($0 as? PHAssetCollection)?.localizedTitle == diamondTitle }?.localIdentifier
        let top = albums.filter { !t.classified.contains($0.localIdentifier) }
        walk(container: root, nodes: top, tree: &t, depth: 0)
        return t
    }

    private static func items(_ list: PHCollectionList) -> [PHCollection] {
        let r = PHCollection.fetchCollections(in: list, options: nil)
        return (0..<r.count).map { r.object(at: $0) }
    }

    private static func collectAlbums(in list: PHCollectionList, into set: inout Set<String>) {
        for c in items(list) {
            if let a = c as? PHAssetCollection { set.insert(a.localIdentifier) }
            else if let l = c as? PHCollectionList { collectAlbums(in: l, into: &set) }
        }
    }

    private static func walk(container: PHCollectionList, nodes: [PHAssetCollection], tree t: inout AlbumTree, depth: Int) {
        guard depth < 12 else { return }
        var folders: [String: PHCollectionList] = [:]
        for c in items(container) {
            if let l = c as? PHCollectionList, let title = l.localizedTitle, folders[title] == nil { folders[title] = l }
        }
        for node in nodes {
            guard let title = node.localizedTitle, let f = folders[title] else { continue }
            let kids = items(f).compactMap { $0 as? PHAssetCollection }
            let id = node.localIdentifier
            t.folderOf[id] = f.localIdentifier
            t.children[id] = kids
            for k in kids { t.parent[k.localIdentifier] = id }
            walk(container: f, nodes: kids, tree: &t, depth: depth + 1)
        }
    }

    // MARK: 최근 보낸 앨범

    static func recent() -> [String] { UserDefaults.standard.stringArray(forKey: "recentAlbums") ?? [] }

    static func noteRecent(_ id: String) {
        var r = recent().filter { $0 != id }
        r.insert(id, at: 0)
        UserDefaults.standard.set(Array(r.prefix(5)), forKey: "recentAlbums")
    }
}
