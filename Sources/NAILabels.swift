import Photos

/// NAI 스튜디오가 프리셋 앨범에 끼워 두는 '캐릭터 이름표' 사진.
/// 사진 앱에서는 구분용 사진으로 보이고, 이 앱에서는 사진으로 보이지 않고 제목 줄이 된다.
///
/// 약속 (NAI 스튜디오와 같아야 함):
/// - 'NAI Studio 프리셋' 폴더 안 '이름표' 앨범에 이름표가 모두 들어 있다
/// - 파일 이름은 '이름표 <캐릭터>.png'
/// - 프리셋 앨범에서 그 캐릭터의 첫 사진 바로 앞에 놓인다
enum NAILabels {
    static let folderTitle = "NAI Studio 프리셋"
    static let albumTitle = "이름표"
    /// 이름표로 캐릭터를 나눠 보는 앨범들이 든 폴더인지
    static func grouped(_ folder: String?) -> Bool { folder == folderTitle || folder == BoxCheckout.folderTitle }
    static let filePrefix = "이름표 "
    static let none = "미분류"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var map: [String: String] = load() { didSet { byChar = flip(map) } }
    nonisolated(unsafe) private static var byChar: [String: String] = flip(load())
    private static func flip(_ m: [String: String]) -> [String: String] { Dictionary(m.map { ($1, $0) }, uniquingKeysWith: min) }
    private static let key = "naiLabels"

    private static func load() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    /// 이름표 사진 → 캐릭터
    static var all: [String: String] { lock.withLock { map } }
    static func asset(for char: String) -> String? { lock.withLock { byChar[char] } }

    /// 파일·폴더 이름으로 쓸 수 있게 다듬은 캐릭터 이름 (이름표, 사진 속 표시, 백업 폴더가 모두 같은 글자가 되게)
    static func clean(_ c: String) -> String {
        let t = c.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return "" }
        // 약속: 60글자까지만 (파일 이름 길이 한도 때문에 NAI 스튜디오도 같은 데서 자른다)
        var n = String(BackupName.folder(t).prefix(60))
        while n.hasSuffix(" ") || n.hasSuffix(".") { n.removeLast() }
        return n
    }

    /// 이름표 앨범을 다시 읽는다. 바뀌었으면 true
    static func refresh(_ album: PHAssetCollection?) -> Bool {
        var new: [String: String] = [:]
        let old = all
        if let album {
            PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { a, _, _ in
                let id = a.localIdentifier
                if let c = old[id] { new[id] = c; return }
                guard let f = PHAssetResource.assetResources(for: a).first?.originalFilename else { return }
                var n = (f as NSString).deletingPathExtension.precomposedStringWithCanonicalMapping
                if n.hasPrefix(filePrefix) { n.removeFirst(filePrefix.count) }
                new[id] = clean(n)
            }
        }
        guard new != old else { return false }
        lock.withLock { map = new }
        UserDefaults.standard.set(new, forKey: key)
        return true
    }

    /// 앨범 순서대로 놓인 항목들을 이름표로 나눈다 (이름표는 빼고). 같은 캐릭터가 떨어져 있으면 한데 모은다
    static func groups(_ ids: [String]) -> [(char: String, ids: [String])]? {
        let m = all
        guard ids.contains(where: { m[$0] != nil }) else { return nil }
        var order: [String] = [], out: [String: [String]] = [:]
        var cur = ""
        for id in ids {
            if let c = m[id] { cur = c; continue }
            if out[cur] == nil { order.append(cur) }
            out[cur, default: []].append(id)
        }
        return order.map { ($0, out[$0] ?? []) }
    }

    /// NAI 스튜디오가 PNG에 적어 둔 표시(iTXt 'NAIStudio')에서 캐릭터 이름
    static func char(inPNG d: Data) -> String? {
        struct Tag: Decodable { var char: String? }
        let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard d.count > 20, d.prefix(8).elementsEqual(sig) else { return nil }
        return d.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> String? in
            var p = 8
            let key = Array("NAIStudio".utf8)
            while p + 12 <= b.count {
                let n = Int(b[p]) << 24 | Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])
                let body = p + 8
                guard body + n + 4 <= b.count else { return nil }
                if b[p + 4] == 0x69, b[p + 5] == 0x54, b[p + 6] == 0x58, b[p + 7] == 0x74, n > key.count + 5,   // iTXt
                   b[body..<(body + key.count)].elementsEqual(key), b[body + key.count] == 0, b[body + key.count + 1] == 0 {
                    // 이름 0 압축여부 압축방식 언어 0 번역이름 0 내용
                    var q = body + key.count + 3
                    let end = body + n
                    for _ in 0..<2 { while q < end && b[q] != 0 { q += 1 }; q += 1 }
                    guard q < end, let t = try? JSONDecoder().decode(Tag.self, from: Data(b[q..<end])) else { return nil }
                    return t.char.map(clean)
                }
                p = body + n + 4
            }
            return nil
        }
    }

    /// 새 항목을 같은 캐릭터 무리의 맨 뒤에 끼워 넣는다 (처음 보는 캐릭터면 맨 뒤). NAI 스튜디오와 같은 규칙
    static func place<T>(_ new: [T], into old: [T], char: (T) -> String) -> [T] {
        var out = old
        for n in new {
            let c = char(n)
            if let i = out.lastIndex(where: { char($0) == c }) { out.insert(n, at: i + 1) } else { out.append(n) }
        }
        return out
    }
}
