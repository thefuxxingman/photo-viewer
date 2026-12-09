import Photos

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
