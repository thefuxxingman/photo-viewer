import SwiftUI
import Photos
import CryptoKit

/// 앨범마다 서버의 어느 폴더에 백업했는지 (앨범 제목은 바뀌어도 localIdentifier는 그대로다)
struct FolderRecords {
    private static let key = "backupFolders"
    private let prefix: String
    private var map: [String: [String]]

    init(_ server: ServerConfig, root: Data) {
        prefix = server.id.uuidString + "|" + root.base64EncodedString() + "|"
        map = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
    }
    subscript(_ album: String) -> [String]? {
        get { map[prefix + album] }
        set { map[prefix + album] = newValue; UserDefaults.standard.set(map, forKey: Self.key) }
    }

    /// 견주기용. 윈도우는 폴더 이름의 대소문자를 가리지 않는다
    static func same(_ p: [String]) -> String { p.map { $0.precomposedStringWithCanonicalMapping.lowercased() }.joined(separator: "/") }
}

/// 어느 앨범 것인지 확실하지 않은 옛 폴더
struct OldFolder: Identifiable, Sendable {
    let path: [String]
    let dir: Data
    let album: BackupEngine.Job
    let total: Int, same: Int
    var id: String { Self.key(path, album.id) }

    private static let key = "backupKeepFolders"
    static var kept: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
    static func key(_ path: [String], _ album: String) -> String { FolderRecords.same(path) + "|" + album }
    static func keep(_ id: String) { UserDefaults.standard.set(Array(kept.union([id])), forKey: key) }
}

/// 앨범 제목이 바뀌면 서버의 옛 폴더를 새 이름으로 바꾸거나, 새 폴더와 합친다 (다시 올리지 않게)
enum FolderTidy {
    typealias Job = BackupEngine.Job
    struct Result { var notes: [String] = []; var failed: [String: String] = [:]; var asks: [OldFolder] = [] }

    private static func with<T>(_ s: ServerConfig, _ f: (FTPConnection) throws -> T) throws -> T { try FTPPool.shared.with(s, lane: .backup, f) }

    // MARK: 기록으로 찾기

    /// 기억해 둔 폴더와 지금 제목이 다른 앨범들의 폴더를 옮긴다
    static func renames(_ all: [Job], root: Data, server: ServerConfig, flag: StopFlag) throws -> Result {
        let same = FolderRecords.same
        var rec = FolderRecords(server, root: root), out = Result()
        var pending = all.filter { j in rec[j.id].map { same($0) != same(j.path) } ?? false }
        while !pending.isEmpty {
            var progressed = false
            for a in pending {
                if flag.stopped { throw BackupStopped() }
                guard let old = rec[a.id] else { continue }
                let o = same(old), w = same(a.path)
                let others = all.filter { $0.id != a.id }
                // 다른 앨범도 함께 쓰는 폴더(제목이 같은 앨범, 안에 다른 앨범 폴더가 있는 경우)는 건드리지 않고 새 폴더로 시작한다
                let shared = w.hasPrefix(o + "/") || others.contains { b in
                    let r = rec[b.id].map(same)
                    return r == o || r?.hasPrefix(o + "/") == true || same(b.path).hasPrefix(o + "/")
                }
                if shared { rec[a.id] = a.path; pending.removeAll { $0.id == a.id }; progressed = true; continue }
                // 새 이름 자리에 아직 다른 앨범의 폴더가 있으면 그것부터 (이름을 서로 바꾼 경우)
                if let b = others.first(where: { b in rec[b.id].map(same) == w && same(b.path) != w }) {
                    if let m = out.failed[b.id] { out.failed[a.id] = m; pending.removeAll { $0.id == a.id }; progressed = true }
                    continue
                }
                do {
                    let from = BackupTarget.path(root, old, server)
                    if let n = try relocate(from, path: old, to: a, root: root, server: server, flag: flag) { out.notes.append(n) }
                    rec[a.id] = a.path
                } catch let e as BackupStopped { throw e
                } catch { out.failed[a.id] = "'\(old.last ?? "")' 폴더를 '\(a.title)'(으)로 바꾸지 못했어요. \(error.localizedDescription)" }
                pending.removeAll { $0.id == a.id }; progressed = true
            }
            // 서로 맞물려 있으면 하나를 잠깐 다른 이름으로 비켜 둔다 (기록도 함께 바꿔서, 여기서 끊겨도 다음에 이어진다)
            if !progressed, let a = pending.first, let old = rec[a.id] {
                let temp = Array(a.path.dropLast()) + ["\(a.path.last ?? "") 옮기는 중 \(UUID().uuidString.prefix(6))"]
                try with(server) { c in
                    try parents(c, temp, root, server)
                    let f = BackupTarget.path(root, old, server), t = BackupTarget.path(root, temp, server)
                    guard try c.dirExists(f) else { return }
                    _ = try c.send("CWD", root)
                    try c.rename(f, to: t)
                }
                rec[a.id] = temp
            }
        }
        // 비켜 주지 못한 폴더에 다른 앨범이 섞여 들어가지 않게
        for (id, m) in out.failed { if let r = rec[id].map(same) { for j in all where same(j.path) == r { out.failed[j.id] = m } } }
        return out
    }

    private static func parents(_ c: FTPConnection, _ path: [String], _ root: Data, _ server: ServerConfig) throws {
        for k in 1..<max(1, path.count) where k < path.count { try c.makeDir(BackupTarget.path(root, Array(path.prefix(k)), server)) }
    }

    // MARK: 기록이 없는 옛 폴더

    /// 지금 어느 앨범과도 이름이 안 맞는 폴더를 찾아, 확실하면 그 앨범 폴더로 바꾸거나 합치고 아니면 물어볼 거리로 남긴다
    /// - hashes: 앨범 → 그 앨범 사진들의 내용 지문
    static func orphans(_ jobs: [Job], all: [Job], hashes: [String: Set<String>], root: Data, server: ServerConfig, flag: StopFlag) throws -> Result {
        let same = FolderRecords.same
        let rec = FolderRecords(server, root: root)
        var out = Result()
        var claimed: Set<String> = []
        for p in all.flatMap({ [$0.path, rec[$0.id] ?? []] }) where !p.isEmpty { for k in 1...p.count { claimed.insert(same(Array(p.prefix(k)))) } }
        let kept = OldFolder.kept
        // 서버의 맨 위에는 다른 용도의 폴더가 있을 수 있어서, 사진 앱 폴더 안만 본다
        var seen: Set<String> = []
        for parent in jobs.map({ Array($0.path.dropLast()) }) where !parent.isEmpty && seen.insert(same(parent)).inserted {
            let dir = BackupTarget.path(root, parent, server)
            let olds = try with(server) { c in try c.dirExists(dir) ? c.list(dir) : [] }
                .filter { $0.isDirectory && $0.name != LoudnessStore.remoteFolderName && !claimed.contains(same(parent + [$0.name])) }
            let near = all.filter { same(Array($0.path.dropLast())) == same(parent) }
            for f in olds {
                if flag.stopped { throw BackupStopped() }
                let (info, files) = try with(server) { c in (BackupEngine.readInfo(c, f.pathData), try read(c, f.pathData).files) }
                var to = info?.album.flatMap { id in near.first { $0.id == id } }
                if to == nil {
                    let h = Set(files.filter { ($0.name as NSString).pathExtension.lowercased() != "mov" }.compactMap { BackupName.hash($0.name) })
                    let rank = near.map { ($0, h.intersection(hashes[$0.id] ?? []).count) }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
                    guard let best = rank.first else { continue }
                    let second = rank.count > 1 ? rank[1].1 : 0
                    if h.count >= 3, best.1 * 10 >= h.count * 8, second * 5 <= best.1 { to = best.0 } else {
                        let q = OldFolder(path: parent + [f.name], dir: f.pathData, album: best.0, total: h.count, same: best.1)
                        if !kept.contains(q.id) { out.asks.append(q) }
                    }
                }
                guard let to, !kept.contains(OldFolder.key(parent + [f.name], to.id)) else { continue }
                do {
                    if let n = try relocate(f.pathData, path: parent + [f.name], to: to, root: root, server: server, flag: flag) { out.notes.append(n) }
                } catch let e as BackupStopped { throw e
                } catch { out.failed[to.id] = "'\(f.name)' 폴더를 '\(to.title)' 폴더로 합치지 못했어요. \(error.localizedDescription)" }
            }
        }
        return out
    }

    // MARK: 이름 바꾸기·합치기

    /// 폴더를 앨범의 자리로. 자리가 비어 있으면 이름만 바꾸고, 이미 있으면 합친다. 한 일을 글로 돌려준다.
    /// 중간에 끊겨 처음부터 다시 해도 되게, 할 때마다 서버의 목록을 새로 본다
    static func relocate(_ from: Data, path: [String], to job: Job, root: Data, server: ServerConfig, flag: StopFlag) throws -> String? {
        let to = BackupTarget.path(root, job.path, server), title = job.path.last ?? "", name = path.last ?? ""
        let what = name == title ? "'\(title)' 폴더를 옮김" : "'\(name)' → '\(title)'"
        guard from != to else { return nil }
        return try BackupEngine.infoLock.withLock { try with(server) { c in
            guard try c.dirExists(from) else { return nil }
            if try !c.dirExists(to) {
                try parents(c, job.path, root, server)
                _ = try c.send("CWD", root)
                do { try c.rename(from, to: to); return what + " (이름만 바꿈)" } catch { if c.isBroken { throw error } }
                try c.makeDir(to)       // 통째로 못 바꾸면 하나씩 옮긴다
            }
            let r = try merge(c, from, to, job: job, root: root, flag: flag)
            if !r.removed { OldFolder.keep(OldFolder.key(path, job.id)) }      // 다음부터는 같은 폴더로 또 헛돌지 않게
            return what + " (합침" + (r.dup > 0 ? ", 똑같은 파일 \(r.dup)개는 하나만 남김" : "") + ")"
                + (r.removed ? "" : ". 옛 폴더에 남은 파일이 있어서 폴더는 그대로 뒀어요")
        } }
    }

    private struct File { var folder: String; var name: String; var size: Int64?; var path: Data }

    /// 폴더 안의 파일들 (캐릭터 폴더까지 한 단계)
    private static func read(_ c: FTPConnection, _ dir: Data) throws -> (files: [File], dirs: [RemoteItem]) {
        var files: [File] = [], dirs: [RemoteItem] = []
        for f in try c.list(dir) {
            guard f.isDirectory else { files.append(File(folder: "", name: f.name, size: f.size, path: f.pathData)); continue }
            if f.name == LoudnessStore.remoteFolderName { continue }
            dirs.append(f)
            for g in try c.list(f.pathData) where !g.isDirectory { files.append(File(folder: f.name, name: g.name, size: g.size, path: g.pathData)) }
        }
        return (files, dirs)
    }

    static func digest(_ c: FTPConnection, _ path: Data, _ flag: StopFlag) throws -> SHA256.Digest {
        var sha = SHA256()
        guard try c.retrieve(path, offset: 0, handler: { sha.update(bufferPointer: UnsafeRawBufferPointer($0)); return !flag.stopped }) else { throw BackupStopped() }
        return sha.finalize()
    }

    private static func merge(_ c: FTPConnection, _ from: Data, _ to: Data, job: Job, root: Data, flag: StopFlag) throws -> (dup: Int, removed: Bool) {
        func hashKey(_ n: String) -> String? { BackupName.hash(n).map { $0 + "." + (n as NSString).pathExtension.lowercased() } }
        let src = try read(c, from), dst = try read(c, to)
        var byName: [String: File] = [:], byHash: [String: File] = [:]
        func put(_ f: File) { byName[f.name.lowercased()] = f; if let k = hashKey(f.name) { byHash[k] = f } }
        dst.files.filter { !$0.name.hasSuffix(BackupName.partSuffix) }.forEach(put)
        var dirs = Set(dst.dirs.map { $0.name.lowercased() })
        var dup = 0, left = 0
        for f in src.files {
            if flag.stopped { throw BackupStopped() }
            if f.name.hasSuffix(BackupName.partSuffix), BackupName.hash(String(f.name.dropLast(BackupName.partSuffix.count))) != nil {
                try c.delete(f.path); continue      // 올리다 끊긴 조각
            }
            let named = byName[f.name.lowercased()]
            if let t = hashKey(f.name).flatMap({ byHash[$0] }) ?? named, t.size == f.size {
                // 지우기 전에 두 파일을 끝까지 읽어서 정말 똑같은지 본다
                if try digest(c, t.path, flag) == digest(c, f.path, flag) { try c.delete(f.path); dup += 1; continue }
            }
            if named != nil { left += 1; continue }     // 이름은 같은데 내용이 다르면 둘 다 그대로
            let sub = f.folder.isEmpty ? to : RemoteItem.childPath(parent: to, nameBytes: Data(f.folder.utf8))
            if !f.folder.isEmpty, dirs.insert(f.folder.lowercased()).inserted { try c.makeDir(sub) }
            var g = f
            g.path = RemoteItem.childPath(parent: sub, nameBytes: Data(f.name.utf8))
            do { try c.rename(f.path, to: g.path) } catch {
                if c.isBroken { throw error }
                left += 1; continue
            }
            put(g)
        }
        // 순서 기록도 합친다: 새 폴더의 순서를 지키고, 옛 폴더에만 있던 것은 그 캐릭터의 맨 뒤에
        let old = try BackupEngine.readInfoToUpdate(c, from)
        if var add = old?.photos {
            var info = try BackupEngine.readInfoToUpdate(c, to) ?? BackupEngine.Info()
            let names = Set(info.photos.map(\.name)), keys = Set(info.photos.compactMap { hashKey($0.name) })
            add = add.compactMap { p in
                guard !names.contains(p.name), hashKey(p.name).map({ !keys.contains($0) }) ?? true, let f = byName[p.name.lowercased()] else { return nil }
                var q = p; q.folder = f.folder; return q
            }
            info.photos = NAILabels.place(add, into: info.photos) { $0.char ?? "" }
            info.byChar = info.byChar ?? old?.byChar
            info.album = job.id
            try BackupEngine.putInfo(c, to, info)
        }
        guard left == 0 else { return (dup, false) }
        return (dup, try sweep(c, from, root: root))
    }

    /// 사진이 하나도 안 남은 폴더 치우기. 기록 파일 말고 다른 것이 남아 있으면 건드리지 않고 false
    static func sweep(_ c: FTPConnection, _ from: Data, root: Data) throws -> Bool {
        guard try c.dirExists(from) else { return true }
        let left = try read(c, from)
        guard left.files.isEmpty else { return false }
        for d in left.dirs where try !c.list(d.pathData).isEmpty { return false }
        let meta = BackupEngine.infoPath(from)
        if try c.dirExists(meta.folder) {
            for f in try c.list(meta.folder) where !f.isDirectory && ["album.json", "album.old.json", "album.json" + BackupName.partSuffix].contains(f.name) { try c.delete(f.pathData) }
        }
        func drop(_ d: Data) throws -> Bool {
            guard try c.dirExists(d) else { return true }
            guard try c.list(d).isEmpty else { return false }
            _ = try c.send("CWD", root)
            do { try c.removeDir(d); return true } catch { if c.isBroken { throw error }; return false }
        }
        for d in left.dirs.map(\.pathData) + [meta.folder] { _ = try drop(d) }
        return try drop(from)
    }
}
