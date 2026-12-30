import Photos

/// 보관함 색인: 항목마다 정렬·필터에 쓰는 정보를 앱에 저장해 둔다.
/// 사진 앱에 5만 번 묻지 않고 이 색인만으로 목록을 바로 계산한다. 바뀐 항목만 갱신.
struct MetaIndex: Codable, Sendable {
    static let flagVideo: UInt8 = 1, flagScreenshot: UInt8 = 2, flagFavorite: UInt8 = 4
    static let flagAnimStyle: UInt8 = 8, flagImage: UInt8 = 16

    var ids: [String] = []
    var created: [Double] = []      // 찍은 날짜 (기준 시각 이후 초)
    var added: [Double] = []        // 보관함에 들어온 날짜
    var flags: [UInt8] = []
    var rating: [UInt8] = []
    var ext: [UInt8] = []           // labels 표의 번호
    var aspect: [Float] = []        // 가로/세로
    var labels: [String] = []
    var token: Data?                // 이 색인이 반영한 마지막 변경 시점
    var format = 1

    private(set) var pos: [String: Int] = [:]
    private var labelPos: [String: UInt8] = [:]

    enum CodingKeys: String, CodingKey {
        case ids, created, added, flags, rating, ext, aspect, labels, token, format
    }

    var count: Int { ids.count }

    mutating func reindex() {
        pos = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        labelPos = Dictionary(labels.enumerated().map { ($1, UInt8($0)) }, uniquingKeysWith: { a, _ in a })
    }

    func label(at p: Int) -> String { labels.indices.contains(Int(ext[p])) ? labels[Int(ext[p])] : "IMG" }

    private mutating func code(_ l: String) -> UInt8 {
        if let c = labelPos[l] { return c }
        guard labels.count < 255 else { return 0 }
        labels.append(l)
        let c = UInt8(labels.count - 1)
        labelPos[l] = c
        return c
    }

    /// 항목 하나 넣기/고치기
    mutating func upsert(_ a: PHAsset) {
        var f: UInt8 = 0
        if a.mediaType == .video { f |= Self.flagVideo }
        if a.mediaType == .image { f |= Self.flagImage }
        if a.mediaSubtypes.contains(.photoScreenshot) { f |= Self.flagScreenshot }
        if a.isFavorite { f |= Self.flagFavorite }
        if a.playbackStyle == .imageAnimated { f |= Self.flagAnimStyle }
        let c = (a.creationDate ?? .distantPast).timeIntervalSinceReferenceDate
        let ad = (a.addedDate ?? a.creationDate ?? .distantPast).timeIntervalSinceReferenceDate
        let r = UInt8(max(0, min(5, a.rating.rawValue)))
        let e = code(PhotoLibrary.typeLabel(a))
        let asp = Float(Double(max(a.pixelWidth, 1)) / Double(max(a.pixelHeight, 1)))
        let id = a.localIdentifier
        if let p = pos[id] {
            created[p] = c; added[p] = ad; flags[p] = f; rating[p] = r; ext[p] = e; aspect[p] = asp
        } else {
            pos[id] = ids.count
            ids.append(id); created.append(c); added.append(ad); flags.append(f)
            rating.append(r); ext.append(e); aspect.append(asp)
        }
    }

    /// 항목 빼기 (맨 뒤 항목을 그 자리로 옮겨서 빠르게)
    mutating func remove(_ id: String) {
        guard let p = pos[id] else { return }
        let last = ids.count - 1
        if p != last {
            ids[p] = ids[last]; created[p] = created[last]; added[p] = added[last]
            flags[p] = flags[last]; rating[p] = rating[last]; ext[p] = ext[last]; aspect[p] = aspect[last]
            pos[ids[p]] = p
        }
        ids.removeLast(); created.removeLast(); added.removeLast()
        flags.removeLast(); rating.removeLast(); ext.removeLast(); aspect.removeLast()
        pos[id] = nil
    }

    // MARK: 만들기 · 갱신

    /// 처음 한 번 보관함 전체로 만들기
    static func build(progress: @escaping @Sendable (Int, Int) -> Void) -> MetaIndex {
        var idx = MetaIndex()
        let token = PHPhotoLibrary.shared().currentChangeToken
        let all = PHAsset.fetchAssets(with: nil)
        let n = all.count
        idx.ids.reserveCapacity(n)
        var i = 0
        all.enumerateObjects { a, _, _ in
            idx.upsert(a)
            i += 1
            if i % 500 == 0 { progress(i, n) }
        }
        idx.token = archive(token)
        return idx
    }

    struct Changes: Sendable {
        var changed: Set<String> = []
        var deleted: Set<String> = []
        var token: Data?
        var tooMany = false
    }

    /// 마지막으로 반영한 뒤 바뀐 항목 (가볍게: 번호만)
    static func changes(since data: Data?) -> Changes? {
        guard let data, let token = unarchive(data),
              let list = try? PHPhotoLibrary.shared().fetchPersistentChanges(since: token) else { return nil }
        var c = Changes()
        for ch in list {
            if let d = try? ch.changeDetails(for: .asset) {
                c.changed.formUnion(d.insertedLocalIdentifiers)
                c.changed.formUnion(d.updatedLocalIdentifiers)
                c.deleted.formUnion(d.deletedLocalIdentifiers)
            }
            c.token = archive(ch.changeToken)
            if c.changed.count + c.deleted.count > 20000 { c.tooMany = true; break }
        }
        c.changed.subtract(c.deleted)
        return c
    }

    /// 바뀐 항목만 반영
    mutating func apply(_ c: Changes) {
        for id in c.deleted { remove(id) }
        if !c.changed.isEmpty {
            let found = PHAsset.fetchAssets(withLocalIdentifiers: Array(c.changed), options: nil)
            var list: [PHAsset] = []
            found.enumerateObjects { a, _, _ in list.append(a) }
            var seen = Set<String>()
            for a in list { seen.insert(a.localIdentifier); upsert(a) }
            // 숨김 처리 등으로 더 이상 안 보이는 항목
            for id in c.changed where !seen.contains(id) { remove(id) }
        }
        if let t = c.token { token = t }
    }

    // MARK: 저장

    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("meta-index.plist")
    }

    static func load() -> MetaIndex? {
        guard let d = try? Data(contentsOf: url),
              var idx = try? PropertyListDecoder().decode(MetaIndex.self, from: d),
              idx.format == 1, idx.ids.count == idx.created.count, idx.ids.count == idx.aspect.count else { return nil }
        idx.reindex()
        return idx
    }

    func save() {
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        if let d = try? enc.encode(self) { try? d.write(to: Self.url, options: .atomic) }
    }

    static func archive(_ t: PHPersistentChangeToken) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: t, requiringSecureCoding: true)
    }
    static func unarchive(_ d: Data) -> PHPersistentChangeToken? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: d)
    }

    // MARK: 목록 계산

    /// 색인만으로 목록 순서를 계산 (사진 앱에 묻지 않음)
    func query(source: Source, prefs: ViewPrefs, searchIDs: Set<String>?, albumedIDs: Set<String>?,
               animatedIDs: Set<String>, sizes: [String: Int64], customOrder: [String]?,
               inboxIDs: Set<String>?, diamonds: Set<String>) -> (ids: [String], dates: [Double]) {
        let f = prefs.filter
        let base = source.base
        let sort = prefs.sort
        var ratingSet = f.ratings
        if case .rated(let r) = base { ratingSet = r == 0 ? [1, 2, 3, 4, 5, 6] : [r] }
        let extKeys: [Bool]? = f.exts.isEmpty ? nil : labels.map { l in
            f.exts.contains(ExtFilter.known.contains(l) ? l : "기타")
        }
        func level(_ p: Int) -> Int { diamonds.contains(ids[p]) ? 6 : Int(rating[p]) }

        var sel: [Int] = []
        sel.reserveCapacity(ids.count)
        // NAI 스튜디오 이름표는 사진으로 치지 않는다
        let labelled = Set(NAILabels.all.keys.compactMap { pos[$0] })
        for p in 0..<ids.count {
            if labelled.contains(p) { continue }
            let fl = flags[p]
            let id = ids[p]
            if let inboxIDs, !inboxIDs.contains(id) { continue }
            switch base {
            case .favorites: if fl & Self.flagFavorite == 0 { continue }
            case .videos: if fl & Self.flagVideo == 0 { continue }
            case .animated:
                if fl & Self.flagImage == 0 { continue }
                if fl & Self.flagAnimStyle == 0 && !animatedIDs.contains(id) { continue }
            default: break
            }
            if f.favoritesOnly && fl & Self.flagFavorite == 0 { continue }
            if !f.media.isEmpty {
                var ok = false
                if f.media.contains(.animated) && (animatedIDs.contains(id) || fl & Self.flagAnimStyle != 0) { ok = true }
                if !ok && f.media.contains(.photo) && fl & Self.flagImage != 0 { ok = true }
                if !ok && f.media.contains(.video) && fl & Self.flagVideo != 0 { ok = true }
                if !ok && f.media.contains(.screenshot) && fl & Self.flagScreenshot != 0 { ok = true }
                if !ok { continue }
            }
            if let extKeys, !(extKeys.indices.contains(Int(ext[p])) && extKeys[Int(ext[p])]) { continue }
            if !ratingSet.isEmpty && !ratingSet.contains(level(p)) { continue }
            if let albumedIDs, albumedIDs.contains(id) { continue }
            if let searchIDs, !searchIDs.contains(id) { continue }
            sel.append(p)
        }

        // 기본: 찍은 날짜 최신순 (같으면 번호순으로 고정)
        let newestFirst: (Int, Int) -> Bool = { a, b in
            created[a] != created[b] ? created[a] > created[b] : a < b
        }
        switch sort {
        case .oldest:
            sel.sort { created[$0] != created[$1] ? created[$0] < created[$1] : $0 < $1 }
        case .added:
            sel.sort { added[$0] != added[$1] ? added[$0] > added[$1] : newestFirst($0, $1) }
        case .rating:
            let keys = Dictionary(uniqueKeysWithValues: sel.map { ($0, level($0)) })
            sel.sort { keys[$0]! != keys[$1]! ? keys[$0]! > keys[$1]! : newestFirst($0, $1) }
        case .sizeDesc, .sizeAsc:
            let desc = sort == .sizeDesc
            let keys = Dictionary(uniqueKeysWithValues: sel.map { ($0, sizes[ids[$0]] ?? -1) })
            sel.sort {
                let a = keys[$0]!, b = keys[$1]!
                if (a < 0) != (b < 0) { return b < 0 }
                if a != b { return desc ? a > b : a < b }
                return newestFirst($0, $1)
            }
        default:
            sel.sort(by: newestFirst)
        }

        var outIDs = sel.map { ids[$0] }
        var dates = sel.map { sort == .added ? added[$0] : created[$0] }
        if sort == .custom, let customOrder, !customOrder.isEmpty {
            let rank = Dictionary(customOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            let fresh = outIDs.filter { rank[$0] == nil }
            let ordered = outIDs.filter { rank[$0] != nil }.sorted { rank[$0]! < rank[$1]! }
            outIDs = fresh + ordered
            dates = []
        }
        return (outIDs, dates)
    }

    func aspect(of id: String) -> Double {
        guard let p = pos[id] else { return 1 }
        return Double(aspect[p])
    }
}
