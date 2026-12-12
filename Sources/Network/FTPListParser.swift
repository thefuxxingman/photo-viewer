import Foundation

/// MLSD / LIST(유닉스·DOS 형식) 파서. 파일명은 원본 바이트로 보관.
enum FTPListParser {
    static func parse(_ raw: Data, mlsd: Bool, parent: Data, encoding: FTPEncoding) -> [RemoteItem] {
        var items: [RemoteItem] = []
        for lineBytes in splitLines([UInt8](raw)) where !lineBytes.isEmpty {
            let parsed = mlsd ? parseMLSD(lineBytes) : parseLIST(lineBytes)
            guard let p = parsed else { continue }
            let nameData = Data(p.name)
            let name = TextDecoding.decodeName(nameData, encoding: encoding)
            if name == "." || name == ".." || name.isEmpty { continue }
            items.append(RemoteItem(name: name,
                                    pathData: RemoteItem.childPath(parent: parent, nameBytes: nameData),
                                    isDirectory: p.isDir,
                                    size: p.isDir ? nil : p.size,
                                    modified: p.date))
        }
        return items
    }

    private struct Entry { var name: [UInt8]; var isDir: Bool; var size: Int64?; var date: Date? }

    private static func splitLines(_ b: [UInt8]) -> [[UInt8]] {
        var out: [[UInt8]] = []
        var cur: [UInt8] = []
        for c in b {
            if c == 0x0A {
                if cur.last == 0x0D { cur.removeLast() }
                out.append(cur); cur = []
            } else { cur.append(c) }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    // type=dir;size=123;modify=20240101120000; name
    private static func parseMLSD(_ line: [UInt8]) -> Entry? {
        guard let sp = line.firstIndex(of: 0x20) else { return nil }
        let facts = String(decoding: line[0..<sp], as: UTF8.self).lowercased()
        let name = Array(line[(sp + 1)...])
        var isDir = false, size: Int64?, date: Date?
        for f in facts.split(separator: ";") {
            let kv = f.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "type":
                if kv[1] == "cdir" || kv[1] == "pdir" { return nil }
                isDir = kv[1] == "dir"
            case "size", "sizd": size = Int64(kv[1])
            case "modify": date = mlsdDate.date(from: String(kv[1].prefix(14)))
            default: break
            }
        }
        return Entry(name: name, isDir: isDir, size: size, date: date)
    }

    private static let mlsdDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMddHHmmss"
        return f
    }()

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    private static func parseLIST(_ line: [UInt8]) -> Entry? {
        // 토큰과 시작 위치
        var tokens: [(start: Int, end: Int)] = []
        var i = 0
        while i < line.count {
            while i < line.count && (line[i] == 0x20 || line[i] == 0x09) { i += 1 }
            if i >= line.count { break }
            let s = i
            while i < line.count && line[i] != 0x20 && line[i] != 0x09 { i += 1 }
            tokens.append((s, i))
        }
        func tok(_ k: Int) -> String { String(decoding: line[tokens[k].start..<tokens[k].end], as: UTF8.self) }
        guard tokens.count >= 4 else { return nil }
        let first = tok(0)

        // DOS: 01-31-24  10:20AM  <DIR>  name
        if first.contains("-") && first.first?.isNumber == true && tokens.count >= 4 {
            let third = tok(2)
            let isDir = third.uppercased() == "<DIR>"
            let name = Array(line[tokens[3].start...])
            return Entry(name: name, isDir: isDir, size: isDir ? nil : Int64(third), date: nil)
        }

        // Unix: drwxr-xr-x 1 owner group 4096 Jan 01 12:00 name
        guard let perm = first.first, "dl-cbps".contains(perm) else { return nil }
        var monthIdx: Int?
        for k in 2..<tokens.count where k + 2 < tokens.count {
            if months.contains(tok(k).lowercased().prefix(3).description) && tok(k).count <= 4,
               Int64(tok(k - 1)) != nil {
                monthIdx = k; break
            }
        }
        guard let m = monthIdx, m + 3 < tokens.count else { return nil }
        var name = Array(line[tokens[m + 3].start...])
        var isDir = perm == "d"
        if perm == "l" {
            // "name -> target" 에서 이름만
            let arrow: [UInt8] = Array(" -> ".utf8)
            if let r = name.firstRange(of: arrow) { name = Array(name[..<r.lowerBound]) }
            // 확장자 없는 링크는 폴더로 취급
            isDir = !String(decoding: name, as: UTF8.self).contains(".")
        }
        return Entry(name: name, isDir: isDir, size: Int64(tok(m - 1)), date: nil)
    }
}
