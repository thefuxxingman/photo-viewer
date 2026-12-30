import SwiftUI
import Photos
import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// 백업할 곳: FTP 서버와 그 안의 폴더 (비어 있으면 서버의 처음 폴더)
struct BackupTarget: Codable, Equatable {
    var server: UUID
    var folder = ""

    private static let key = "backupTarget"
    static func load() -> BackupTarget? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(BackupTarget.self, from: $0) }
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }

    func root(_ s: ServerConfig) -> Data { Self.path(s.rootPathData, folder.split(separator: "/").map(String.init), s) }

    static func path(_ base: Data, _ parts: [String], _ s: ServerConfig) -> Data {
        parts.reduce(base) { RemoteItem.childPath(parent: $0, nameBytes: FileOps.encode($1, sample: Data(), s.encoding)) }
    }
}

/// 백업 파일 이름 규칙: '찍은 날짜 시각 내용지문.확장자'.
/// 이름에 내용 지문(SHA-256 앞 12자리)이 있어서 앱을 다시 깔거나 사진을 불러온 뒤에도 같은 사진을 알아보고 두 번 올리지 않는다
enum BackupName {
    static let partSuffix = ".part"

    private static let fmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HHmmss"; return f
    }()

    static func make(date: Date?, hash: String, ext: String) -> String {
        "\(date.map { fmt.string(from: $0) } ?? "0000-00-00 000000") \(hash).\(ext)"
    }

    static func hash(_ name: String) -> String? {
        let base = (name as NSString).deletingPathExtension
        guard let h = base.split(separator: " ").last, h.count == 12, h.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return String(h)
    }

    static func date(_ name: String) -> Date? { fmt.date(from: String(name.prefix(17))) }

    /// 앨범·폴더 이름 → 윈도우에서 쓸 수 있는 폴더 이름
    static func folder(_ title: String) -> String {
        var s = title.precomposedStringWithCanonicalMapping
        let bad: [Character: Character] = ["/": "／", "\\": "＼", ":": "：", "*": "＊", "?": "？", "\"": "”", "<": "＜", ">": "＞", "|": "｜"]
        s = String(s.map { c in bad[c] ?? (c.unicodeScalars.contains { $0.value < 32 } ? " " : c) })
        s = s.trimmingCharacters(in: .whitespaces)
        while s.hasSuffix(".") || s.hasSuffix(" ") { s.removeLast() }
        if ["con", "prn", "aux", "nul"].contains(s.lowercased()) || s.range(of: "^(com|lpt)[0-9]$", options: [.regularExpression, .caseInsensitive]) != nil { s += "_" }
        return s.isEmpty ? "이름 없음" : String(s.prefix(120))
    }
}

/// 사진 → 백업 파일 이름. 한 번 지문을 낸 사진은 다시 읽지 않는다
final class BackupIndex: @unchecked Sendable {
    static let shared = BackupIndex()
    /// char: 사진 파일에 적힌 캐릭터 (nil = 아직 안 읽어 봄, 빈 글자 = 적혀 있지 않음)
    struct Entry: Codable { var name: String; var size: Int64; var live: String?; var char: String? }
    private let lock = NSLock()
    private var map: [String: Entry] = [:]
    private var dirty = 0

    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("backup-index.json")
    }

    private init() {
        if let d = try? Data(contentsOf: Self.url), let m = try? JSONDecoder().decode([String: Entry].self, from: d) { map = m }
    }

    subscript(_ id: String) -> Entry? { lock.withLock { map[id] } }

    func set(_ id: String, _ e: Entry) {
        let save: Bool = lock.withLock { map[id] = e; dirty += 1; return dirty >= 50 }
        if save { flush() }
    }

    func flush() {
        let m = lock.withLock { dirty = 0; return map }
        if let d = try? JSONEncoder().encode(m) { try? d.write(to: Self.url, options: .atomic) }
    }

    #if targetEnvironment(simulator)
    func clear() { lock.withLock { map = [:] }; flush() }
    #endif
    /// 지문 → 사진 (한꺼번에 찾을 때)
    func byHash() -> [String: [String]] {
        lock.withLock {
            var out: [String: [String]] = [:]
            for (id, e) in map { if let h = BackupName.hash(e.name) { out[h, default: []].append(id) } }
            return out
        }
    }
}

/// 백업본의 작은 그림 (이 기기에만 보관)
enum BackupThumbs {
    private static let mem = NSCache<NSString, UIImage>()
    private static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("backup-thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static func file(_ key: String) -> URL { dir.appendingPathComponent(key + ".jpg") }
    private static func key(_ name: String) -> String {
        BackupName.hash(name) ?? SHA256.hash(data: Data(name.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined() + "n"
    }

    static func cached(_ name: String) -> UIImage? {
        let k = key(name)
        if let m = mem.object(forKey: k as NSString) { return m }
        guard let d = try? Data(contentsOf: file(k)), let i = UIImage(data: d) else { return nil }
        mem.setObject(i, forKey: k as NSString)
        return i
    }

    static func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: file(key(name)).path) }

    @discardableResult
    static func make(_ url: URL, name: String) -> UIImage? {
        let px = 360
        var img: UIImage?
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 {
            let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                      kCGImageSourceThumbnailMaxPixelSize: px]
            img = CGImageSourceCreateThumbnailAtIndex(src, 0, o as CFDictionary).map { UIImage(cgImage: $0) }
        } else {
            img = FileThumbs.frame(AVURLAsset(url: url), at: nil, max: CGFloat(px))
        }
        guard let img, let j = img.jpegData(compressionQuality: 0.75) else { return nil }
        let k = key(name)
        try? j.write(to: file(k), options: .atomic)
        mem.setObject(img, forKey: k as NSString)
        return img
    }
}

/// 오래 걸리는 백업·받기 동안 화면을 꺼도 앱이 잠들지 않게 (소리 없는 소리를 틀어 둔다. 다른 앱 소리는 끊지 않음)
@MainActor
final class KeepAwake {
    static let shared = KeepAwake()
    nonisolated(unsafe) static private(set) var on = false
    private var count = 0
    private var player: AVAudioPlayer?

    func begin() {
        count += 1
        guard count == 1 else { return }
        Self.on = true
        UIApplication.shared.isIdleTimerDisabled = true
        let s = AVAudioSession.sharedInstance()
        if !PlayerEngine.shared.hasItem { try? s.setCategory(.playback, mode: .default, options: [.mixWithOthers]) }
        try? s.setActive(true)
        player = try? AVAudioPlayer(data: ClockPiP.silentWAV)
        player?.numberOfLoops = -1
        player?.play()
    }

    func end() {
        count = max(0, count - 1)
        guard count == 0, Self.on else { return }
        Self.on = false
        UIApplication.shared.isIdleTimerDisabled = false
        player?.stop(); player = nil
        AudioSettings.apply(muted: true)
    }
}

/// 멈춤 표시 (여러 스레드에서 본다)
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var stopped: Bool { lock.withLock { v } }
    func stop() { lock.withLock { v = true } }
}

struct BackupStopped: LocalizedError { var errorDescription: String? { "멈췄어요" } }

/// 앨범을 외장하드(FTP 서버)로 백업한다. 사진 앱의 폴더 구조 그대로, 아직 없는 사진만 원본 파일로 올린다.
/// 서버의 사진은 지우지 않는다. 예외는 옛 폴더를 합칠 때 끝까지 읽어 똑같다고 확인한 파일뿐 (FolderTidy)
@MainActor @Observable
final class BackupEngine {
    static let shared = BackupEngine()

    /// 백업할 앨범 하나와 서버에서의 폴더 길
    struct Job: Sendable {
        let id: String; let title: String; let path: [String]
        /// NAI 스튜디오의 프리셋 앨범: 캐릭터마다 폴더로 나눈다
        var byChar: Bool { path.count == 2 && path[0] == BackupName.folder(NAILabels.folderTitle) && !Self.flat }
        #if targetEnvironment(simulator)
        nonisolated(unsafe) static var flat = false     // 예전 방식으로 올려 보는 시험용
        #else
        static let flat = false
        #endif
    }
    enum Phase: Equatable { case idle, running, done, stopped, failed(String) }

    private(set) var phase: Phase = .idle
    private(set) var total = 0
    private(set) var checked = 0
    private(set) var uploaded = 0
    private(set) var moved = 0
    private(set) var bytes: Int64 = 0
    private(set) var current = ""
    private(set) var fails: [String] = []
    /// 폴더 이름을 바꾸거나 합친 일
    private(set) var notes: [String] = []
    /// 어느 앨범 것인지 물어볼 옛 폴더
    private(set) var asks: [OldFolder] = []
    @ObservationIgnored private var place: (root: Data, server: ServerConfig)?
    @ObservationIgnored private var flag = StopFlag()

    var isRunning: Bool { phase == .running }

    static func jobs(_ f: AlbumFolder, under: [String] = []) -> [Job] {
        let p = under + [BackupName.folder(f.title)]
        return f.albums.map { Job(id: $0.localIdentifier, title: $0.localizedTitle ?? "", path: p + [BackupName.folder($0.localizedTitle ?? "")]) }
            + f.folders.flatMap { jobs($0, under: p) }
    }

    static func job(_ a: PHAssetCollection, folders: [AlbumFolder]) -> Job {
        let t = a.localizedTitle ?? ""
        return Job(id: a.localIdentifier, title: t, path: folders.map { BackupName.folder($0.title) } + [BackupName.folder(t)])
    }

    func stop() { flag.stop() }
    func reset() { if !isRunning { phase = .idle } }

    /// - all: 아이폰의 모든 앨범 (제목이 바뀐 앨범의 옛 폴더를 찾을 때 쓴다)
    func start(_ jobs: [Job], all: [Job], target: BackupTarget, server: ServerConfig, captions: [String: String]) {
        guard !isRunning else { return }
        phase = .running; total = 0; checked = 0; uploaded = 0; moved = 0; bytes = 0; current = ""; fails = []; notes = []; asks = []
        place = (target.root(server), server)
        let flag = StopFlag()
        self.flag = flag
        KeepAwake.shared.begin()
        Task {
            defer { KeepAwake.shared.end(); BackupIndex.shared.flush() }
            do {
                try await run(jobs, all: all, root: target.root(server), server: server, captions: captions, flag: flag)
                phase = flag.stopped ? .stopped : .done
            } catch is BackupStopped { phase = .stopped
            } catch { phase = flag.stopped ? .stopped : .failed(error.localizedDescription) }
        }
    }

    /// 물어본 옛 폴더에 답하기
    func answer(_ q: OldFolder, merge: Bool) {
        guard !isRunning, let place else { return }
        asks.removeAll { $0.id == q.id }
        guard merge else { OldFolder.keep(q.id); return }
        phase = .running; current = "'\(q.path.last ?? "")' 폴더 합치는 중"
        let flag = StopFlag()
        self.flag = flag
        KeepAwake.shared.begin()
        Task {
            defer { KeepAwake.shared.end() }
            do {
                if let n = try await runBlocking({ try FolderTidy.relocate(q.dir, path: q.path, to: q.album, root: place.root, server: place.server, flag: flag) }) { notes.append(n) }
                phase = .done
            } catch {
                if !(error is BackupStopped) { fails.append("'\(q.path.last ?? "")' 폴더를 합치지 못했어요. \(error.localizedDescription)") }
                phase = flag.stopped ? .stopped : .done
            }
        }
    }

    // MARK: 실제 작업

    private func take(_ r: FolderTidy.Result) { notes += r.notes; fails += Set(r.failed.values).subtracting(fails).sorted() }

    /// 이름이 안 맞는 옛 폴더 찾아 정리하기. 백업 앞뒤로 두 번 본다 (앞: 다시 올리지 않게, 뒤: 새로 알아낸 사진으로)
    private func tidyOrphans(_ jobs: [Job], all: [Job], root: Data, server: ServerConfig, flag: StopFlag) async throws -> FolderTidy.Result {
        let parents = Set(jobs.map { FolderRecords.same(Array($0.path.dropLast())) })
        let near = all.filter { parents.contains(FolderRecords.same(Array($0.path.dropLast()))) }
        return try await runBlocking {
            var hashes: [String: Set<String>] = [:]
            for j in near {
                guard let c = PhotoLibrary.album(j.id) else { continue }
                var h: Set<String> = []
                PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, _ in
                    if let x = BackupIndex.shared[a.localIdentifier].flatMap({ BackupName.hash($0.name) }) { h.insert(x) }
                }
                hashes[j.id] = h
            }
            return try FolderTidy.orphans(jobs, all: all, hashes: hashes, root: root, server: server, flag: flag)
        }
    }

    private func run(_ jobs: [Job], all: [Job], root: Data, server: ServerConfig, captions: [String: String], flag: StopFlag) async throws {
        let labels = NAILabels.all
        let lists = await Task.detached { () -> [[PHAsset]] in
            jobs.map { j in
                guard let c = PhotoLibrary.album(j.id) else { return [] }
                let r = PHAsset.fetchAssets(in: c, options: nil)
                return (0..<r.count).map { r.object(at: $0) }
            }
        }.value
        total = lists.reduce(0) { $0 + $1.filter { labels[$0.localIdentifier] == nil }.count }
        // 폴더가 없으면 만들어 보고, 그래도 못 열면 권한 문제
        try await runBlocking {
            try FTPPool.shared.with(server, lane: .backup) { c in
                if (try? c.list(root)) == nil { try c.makeDir(root); _ = try c.list(root) }
            }
        }
        // 제목이 바뀐 앨범: 새 폴더를 만들기 전에 옛 폴더부터 옮긴다
        current = "폴더 이름 확인 중"
        let r = try await runBlocking { try FolderTidy.renames(all, root: root, server: server, flag: flag) }
        take(r)
        let before = try await tidyOrphans(jobs, all: all, root: root, server: server, flag: flag)
        take(before)
        // 옛 폴더를 못 옮긴 앨범은 새 폴더에 처음부터 다시 올리지 않고 이번에는 건너뛴다
        let skip = r.failed.merging(before.failed) { a, _ in a }
        for (j, assets) in zip(jobs, lists) where !assets.isEmpty {
            if flag.stopped { throw BackupStopped() }
            if skip[j.id] != nil { checked += assets.filter { labels[$0.localIdentifier] == nil }.count; continue }
            current = j.title
            try await album(j, assets, root: root, server: server, captions: captions, flag: flag)
        }
        current = "폴더 이름 확인 중"
        do {
            let after = try await tidyOrphans(jobs, all: all, root: root, server: server, flag: flag)
            take(after)
            asks = after.asks
        } catch let e as BackupStopped { throw e
        } catch { fails.append("사진은 다 확인했지만 옛 폴더를 살펴보지 못했어요. \(error.localizedDescription)") }
    }

    /// 서버에 있는 파일: 앨범 폴더 안의 어느 캐릭터 폴더에 있는지("" = 바로 아래)와 크기
    private struct Spot: Sendable { var folder: String; var name: String; var size: Int64 }

    private func album(_ j: Job, _ all: [PHAsset], root: Data, server: ServerConfig, captions: [String: String], flag: StopFlag) async throws {
        let dir = BackupTarget.path(root, j.path, server)
        let byChar = j.byChar
        // 서버에 이미 있는 파일
        let there = try await runBlocking { () -> [Spot] in
            try FTPPool.shared.with(server, lane: .backup) { c in
                for k in 1...j.path.count { try c.makeDir(BackupTarget.path(root, Array(j.path.prefix(k)), server)) }
                var out: [Spot] = []
                func read(_ d: Data, _ folder: String) throws {
                    for f in try c.list(d) {
                        if f.isDirectory {
                            if byChar && folder.isEmpty && f.name != LoudnessStore.remoteFolderName { try read(f.pathData, f.name) }
                        } else if f.name.hasSuffix(BackupName.partSuffix) {
                            try? c.delete(f.pathData)     // 지난번에 올리다 끊긴 조각은 치운다
                        } else { out.append(Spot(folder: folder, name: f.name, size: f.size ?? -1)) }
                    }
                }
                try read(dir, "")
                return out
            }
        }
        var rec = FolderRecords(server, root: root)
        if rec[j.id] != j.path { rec[j.id] = j.path }
        // 아이폰 앨범에서 이름표로 알 수 있는 캐릭터
        let labels = NAILabels.all
        var charOf: [String: String] = [:]
        if byChar { for g in NAILabels.groups(all.map(\.localIdentifier)) ?? [] where !g.char.isEmpty { for id in g.ids { charOf[id] = g.char } } }
        let known = charOf
        let assets = all.filter { labels[$0.localIdentifier] == nil }
        let shelf = Shelf(there)
        var next = 0
        var streak = 0            // 잇달아 실패한 수: 서버가 꺼졌으면 끝까지 헛돌지 않게
        try await withThrowingTaskGroup(of: Outcome.self) { g in
            func add() {
                guard next < assets.count, !flag.stopped else { return }
                let a = assets[next]; next += 1
                let char = known[a.localIdentifier]
                g.addTask { await Self.one(a, char: char, byChar: byChar, dir: dir, server: server, shelf: shelf, flag: flag) }
            }
            for _ in 0..<3 { add() }
            while let r = try await g.next() {
                switch r {
                case .same: checked += 1; streak = 0
                case .moved: checked += 1; moved += 1; streak = 0
                case .sent(let n): checked += 1; uploaded += 1; bytes += n; streak = 0
                case .stopped: break
                case .failed(let m):
                    checked += 1; streak += 1
                    if fails.count < 50 { fails.append(m) }
                    if streak >= 6 { flag.stop(); g.cancelAll(); throw FTPError("계속 실패해서 멈췄어요. \(m)") }
                }
                add()
            }
        }
        if flag.stopped { throw BackupStopped() }
        do {
            try await Self.writeInfo(assets, album: j.id, diamonds: Diamonds.shared.ids, chars: known, byChar: byChar, shelf: shelf, captions: captions, dir: dir, server: server)
            // 비게 된 캐릭터 폴더 치우기 (정말 비어 있을 때만)
            let empty = shelf.emptied()
            if byChar, !empty.isEmpty {
                try? await runBlocking {
                    try FTPPool.shared.with(server, lane: .backup) { c in
                        for f in empty where try c.dirExists(Self.sub(dir, f)) && c.list(Self.sub(dir, f)).isEmpty { _ = try c.send("CWD", root); try? c.removeDir(Self.sub(dir, f)) }
                    }
                }
            }
        } catch {
            fails.append("'\(j.title)' 앨범의 순서 기록을 저장하지 못했어요. 다시 백업하면 돼요. (\(error.localizedDescription))")
        }
    }

    private enum Outcome: Sendable { case same, moved, sent(Int64), failed(String), stopped }

    /// 서버 폴더에 있는 파일 목록 (올리면서 늘어난다)
    private final class Shelf: @unchecked Sendable {
        private let lock = NSLock()
        private var byName: [String: Spot] = [:]
        private var byHash: [String: String] = [:]
        private var dirs: Set<String> = [""]
        init(_ f: [Spot]) { for x in f { put(x); dirs.insert(x.folder) } }
        private static func key(_ n: String) -> String? { BackupName.hash(n).map { $0 + "." + (n as NSString).pathExtension.lowercased() } }
        private func put(_ x: Spot) { byName[x.name] = x; if let k = Self.key(x.name) { byHash[k] = x.name } }

        /// 같은 내용의 파일이 온전히 있으면 그 자리
        func find(_ name: String, size: Int64) -> Spot? {
            lock.withLock {
                guard let k = Self.key(name), let n = byHash[k], let x = byName[n] else { return nil }
                return x.size == size || x.size == -1 ? x : nil
            }
        }
        /// 사진이 모두 다른 폴더로 옮겨져 비게 된 캐릭터 폴더
        func emptied() -> [String] { lock.withLock { let used = Set(byName.values.map(\.folder)); return dirs.filter { !$0.isEmpty && !used.contains($0) } } }
        func spot(_ name: String) -> Spot? { lock.withLock { byName[name] } }
        func add(_ x: Spot) { lock.withLock { put(x) } }
        /// 내용이 똑같은 사진이 여러 장이면 서버의 파일은 하나다. 같은 파일은 한 번에 한 작업만 만지게 하고,
        /// 이번 백업에서 자리가 정해진 파일은 다시 옮기지 않는다
        private let cond = NSCondition()
        private var busy: Set<String> = [], settled: Set<String> = []
        func exclusive<T>(_ file: String, _ f: () throws -> T) rethrows -> T {
            let name = Self.key(file) ?? file
            cond.lock()
            while busy.contains(name) { cond.wait() }
            busy.insert(name)
            cond.unlock()
            defer { cond.lock(); busy.remove(name); cond.broadcast(); cond.unlock() }
            return try f()
        }
        func settle(_ name: String) { lock.withLock { _ = settled.insert(name) } }
        func isSettled(_ name: String) -> Bool { lock.withLock { settled.contains(name) } }

        private let dirLock = NSLock()
        /// 처음 쓰는 폴더면 만든다. 여러 장을 동시에 올려도, 폴더가 다 만들어진 뒤에야 다음 것이 지나간다
        func ensureDir(_ d: String, _ make: () throws -> Void) throws {
            try dirLock.withLock {
                guard !dirs.contains(d) else { return }
                try make()
                dirs.insert(d)
            }
        }
    }

    nonisolated private static func sub(_ dir: Data, _ folder: String) -> Data {
        folder.isEmpty ? dir : RemoteItem.childPath(parent: dir, nameBytes: Data(folder.utf8))
    }

    /// 다른 캐릭터 폴더에 있으면 서버 안에서 옮긴다 (다시 올리지 않음)
    /// 옮겼으면 true (똑같은 사진이 먼저 자리를 정했으면 그대로 둔다)
    @discardableResult
    nonisolated private static func move(_ x: Spot, to folder: String, dir: Data, server: ServerConfig, shelf: Shelf) async throws -> Bool {
        try await runBlocking {
            try shelf.exclusive(x.name) {
                let now = shelf.spot(x.name) ?? x
                if now.folder == folder || shelf.isSettled(x.name) { shelf.settle(x.name); return false }
                let from = RemoteItem.childPath(parent: sub(dir, now.folder), nameBytes: Data(x.name.utf8))
                let to = RemoteItem.childPath(parent: sub(dir, folder), nameBytes: Data(x.name.utf8))
                try FTPPool.shared.with(server, lane: .backup) { c in
                    try shelf.ensureDir(folder) { try c.makeDir(sub(dir, folder)) }
                    do { try c.rename(from, to: to) } catch {
                        // 옮긴 직후 답을 못 받고 끊겨서 다시 하는 경우: 이미 제자리에 있으면 된 것
                        guard !c.isBroken, let s = try c.size(to), s == now.size || now.size == -1 else { throw error }
                    }
                }
                shelf.add(Spot(folder: folder, name: x.name, size: now.size))
                shelf.settle(x.name)
                return true
            }
        }
    }

    /// - char: 이름표로 알아낸 캐릭터 (모르면 nil → 사진 파일에 적힌 것을 본다)
    nonisolated private static func one(_ a: PHAsset, char: String?, byChar: Bool, dir: Data, server: ServerConfig, shelf: Shelf, flag: StopFlag) async -> Outcome {
        if flag.stopped { return .stopped }
        let id = a.localIdentifier
        func folder(_ tag: String?) -> String { byChar ? (char ?? tag).flatMap { $0.isEmpty ? nil : BackupName.folder($0) } ?? "" : "" }
        do {
            if let e = BackupIndex.shared[id], !byChar || char != nil || e.char != nil, let x = shelf.find(e.name, size: e.size),
               e.live.map({ shelf.spot($0) != nil }) ?? true {
                let want = folder(e.char)
                if x.folder == want { shelf.settle(x.name); return .same }
                let did = try await move(x, to: want, dir: dir, server: server, shelf: shelf)
                if did, let l = e.live, let y = shelf.spot(l) { try await move(y, to: want, dir: dir, server: server, shelf: shelf) }
                return did ? .moved : .same
            }
            guard let main = PhotoLibrary.originalResource(a) else { return .failed("원본을 찾을 수 없는 사진이 있어요") }
            let f = try await export(main)
            defer { try? FileManager.default.removeItem(at: f.url) }
            var tag: String?
            if byChar { tag = (try? Data(contentsOf: f.url, options: .alwaysMapped)).flatMap(NAILabels.char(inPNG:)) ?? "" }
            let want = folder(tag)
            var final = BackupName.make(date: a.creationDate, hash: f.hash, ext: f.ext)
            var sent: Int64 = 0, didMove = false
            if let x = shelf.find(final, size: f.size) {
                final = x.name
                if x.folder != want { didMove = try await move(x, to: want, dir: dir, server: server, shelf: shelf) } else { shelf.settle(x.name) }
            } else {
                let r = try await upload(f.url, name: final, size: f.size, dir: dir, folder: want, shelf: shelf, server: server, flag: flag)
                final = r.name
                if r.sent { sent += f.size }
            }
            if !BackupThumbs.has(final) { BackupThumbs.make(f.url, name: final) }
            // 라이브 포토의 영상은 같은 이름에 .mov로
            var liveName: String?
            if let pair = PHAssetResource.assetResources(for: a).first(where: { $0.type == .pairedVideo }) {
                let v = try await export(pair)
                defer { try? FileManager.default.removeItem(at: v.url) }
                let n = (final as NSString).deletingPathExtension + "." + v.ext
                if let y = shelf.spot(n) {
                    if y.folder != want { try await move(y, to: want, dir: dir, server: server, shelf: shelf) }
                    liveName = n
                } else {
                    let r = try await upload(v.url, name: n, size: v.size, dir: dir, folder: want, shelf: shelf, server: server, flag: flag)
                    liveName = r.name
                    if r.sent { sent += v.size }
                }
            }
            BackupIndex.shared.set(id, .init(name: final, size: f.size, live: liveName, char: tag))
            return sent > 0 ? .sent(sent) : didMove ? .moved : .same
        } catch is BackupStopped { return .stopped
        } catch {
            let when = a.creationDate.map { $0.formatted(date: .abbreviated, time: .shortened) + " 사진: " } ?? ""
            return flag.stopped ? .stopped : .failed(when + error.localizedDescription)
        }
    }

    struct Exported: Sendable { let url: URL; let hash: String; let size: Int64; let ext: String }

    nonisolated static func fileExt(_ r: PHAssetResource) -> String {
        let own = (r.originalFilename as NSString).pathExtension.lowercased()
        return own.isEmpty ? (UTType(r.uniformTypeIdentifier)?.preferredFilenameExtension ?? "bin") : own
    }

    /// 원본 파일을 임시 폴더로 꺼내며 내용 지문을 낸다 (iCloud에만 있으면 받아 온다)
    nonisolated static func export(_ r: PHAssetResource) async throws -> Exported {
        let ext = fileExt(r)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bk-" + UUID().uuidString + "." + ext)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        let sink = Sink(h)
        let o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = true
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().requestData(for: r, options: o, dataReceivedHandler: { sink.write($0) }) { err in
                    if let e = err ?? sink.error { cont.resume(throwing: e) } else { cont.resume() }
                }
            }
            try h.close()
        } catch {
            try? h.close(); try? FileManager.default.removeItem(at: url)
            throw FTPError("원본을 읽지 못했어요: \(error.localizedDescription)")
        }
        return Exported(url: url, hash: sink.hash, size: sink.size, ext: ext)
    }

    private final class Sink: @unchecked Sendable {
        private let h: FileHandle
        private var sha = SHA256()
        private(set) var size: Int64 = 0
        private(set) var error: Error?
        init(_ h: FileHandle) { self.h = h }
        func write(_ d: Data) {
            guard error == nil else { return }
            do { try h.write(contentsOf: d); sha.update(data: d); size += Int64(d.count) } catch { self.error = error }
        }
        var hash: String { sha.finalize().prefix(6).map { String(format: "%02x", $0) }.joined() }
    }

    /// 임시 이름으로 올리고, 크기를 확인한 다음 제 이름으로 바꾼다 (끊겨도 반쪽 파일이 백업인 척하지 않게).
    /// 똑같은 사진이 그사이 올라가 있으면 올리지 않고 그 파일 이름을 돌려준다
    nonisolated private static func upload(_ url: URL, name: String, size: Int64, dir: Data, folder: String, shelf: Shelf,
                                           server: ServerConfig, flag: StopFlag) async throws -> (name: String, sent: Bool) {
        try await runBlocking { try shelf.exclusive(name) {
            if let x = shelf.find(name, size: size), shelf.isSettled(x.name) { return (x.name, false) }
            let data = size == 0 ? Data() : try Data(contentsOf: url, options: .alwaysMapped)
            let final = RemoteItem.childPath(parent: sub(dir, folder), nameBytes: Data(name.utf8))
            let part = final + Data(BackupName.partSuffix.utf8)
            try FTPPool.shared.with(server, lane: .backup) { c in
                if flag.stopped { throw BackupStopped() }
                try shelf.ensureDir(folder) { try c.makeDir(sub(dir, folder)) }
                do {
                    try c.store(part, data: data) { _ in !flag.stopped }
                } catch {
                    if !c.isBroken { try? c.delete(part) }
                    throw error
                }
                if let s = try c.size(part), s != size {
                    try? c.delete(part)
                    throw FTPError("올린 파일의 크기가 달라요 (\(name))")
                }
                do { try c.rename(part, to: final) } catch {
                    // 같은 이름이 이미 있으면(크기가 달라 다시 올린 경우) 새것으로 바꾼다
                    guard !c.isBroken else { throw error }
                    try c.delete(final)
                    try c.rename(part, to: final)
                }
            }
            shelf.add(Spot(folder: folder, name: name, size: size))
            shelf.settle(name)
            return (name, true)
        } }
    }

    // MARK: 앨범 정보 (불러올 때 날짜·메모·순서를 되살리려고)

    /// 순서 기록을 읽어서 고쳐 쓰는 동안 다른 작업이 끼어들지 않게
    nonisolated static let infoLock = NSLock()

    /// 순서 기록 고치기 (없으면 새로 만든다)
    nonisolated static func editInfo(_ dir: Data, server: ServerConfig, _ change: @escaping @Sendable (inout Info) -> Void) async throws {
        try await runBlocking {
            try infoLock.withLock {
                try FTPPool.shared.with(server, lane: .backup) { c in
                    guard try c.dirExists(dir) else { throw FTPError("폴더가 없어요") }
                    var i = try readInfoToUpdate(c, dir) ?? Info()
                    change(&i)
                    try putInfo(c, dir, i)
                }
            }
        }
    }

    struct Info: Codable, Sendable {
        struct Photo: Codable, Sendable {
            /// rating: 1~5, 6 = 💎
            var name: String; var date: Date?; var favorite: Bool?; var rating: Int?; var caption: String?
            var char: String?      // 캐릭터
            var folder: String?    // 들어 있는 캐릭터 폴더
            var size: Int64?
        }
        var v = 1
        /// 앨범에서의 순서 그대로
        var photos: [Photo] = []
        /// 캐릭터별로 나눈 앨범
        var byChar: Bool?
        /// 아이폰 앨범의 localIdentifier (제목이 바뀌어도 어느 앨범의 폴더인지 알게)
        var album: String?
    }

    nonisolated static func infoPath(_ dir: Data) -> (folder: Data, file: Data) {
        let f = RemoteItem.childPath(parent: dir, nameBytes: Data(LoudnessStore.remoteFolderName.utf8))
        return (f, RemoteItem.childPath(parent: f, nameBytes: Data("album.json".utf8)))
    }

    nonisolated private static func decodeInfo(_ d: Data) -> Info? {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(Info.self, from: d)
    }

    nonisolated static func readInfo(_ c: FTPConnection, _ dir: Data) -> Info? {
        let p = infoPath(dir).file
        // 없는 파일을 받으려 하면 데이터 연결만 열렸다 끊겨서 느리다 → 있는지부터 묻는다
        if (try? c.exists(p)) == false { return nil }
        return (try? c.download(p)).flatMap(decodeInfo)
    }

    /// 고쳐 쓰려고 읽을 때: 있는데 못 읽었으면 오류를 낸다 (못 읽은 채로 덮어써서 지운 사진들의 기록을 잃지 않게)
    nonisolated static func readInfoToUpdate(_ c: FTPConnection, _ dir: Data) throws -> Info? {
        let p = infoPath(dir)
        if try c.exists(p.file) == true {
            if let i = decodeInfo(try c.download(p.file)) { return i }
            // 내용이 깨져 있으면 옆에 남겨 두고 새로 쓴다
            let bad = RemoteItem.childPath(parent: p.folder, nameBytes: Data("album.old.json".utf8))
            if try c.exists(bad) == true { try c.delete(bad) }
            try c.rename(p.file, to: bad)
        }
        // 지난번에 이름을 바꾸기 직전에 끊겼으면 임시 파일이 온전한 기록이다
        let part = p.file + Data(BackupName.partSuffix.utf8)
        if try c.exists(part) == true { return decodeInfo(try c.download(part)) }
        return nil
    }

    nonisolated private static func writeInfo(_ assets: [PHAsset], album: String, diamonds: Set<String>, chars: [String: String], byChar: Bool, shelf: Shelf,
                                              captions: [String: String], dir: Data, server: ServerConfig) async throws {
        var once: Set<String> = []      // 내용이 똑같은 사진은 파일도 기록도 하나
        let mine = assets.compactMap { a -> Info.Photo? in
            let id = a.localIdentifier
            guard let e = BackupIndex.shared[id], once.insert(e.name).inserted else { return nil }
            var c: String?
            if byChar { c = chars[id] ?? e.char; if c?.isEmpty == true { c = nil } }
            return .init(name: e.name, date: a.creationDate, favorite: a.isFavorite ? true : nil,
                         rating: diamonds.contains(id) ? 6 : a.rating.rawValue > 0 ? Int(a.rating.rawValue) : nil, caption: captions[id],
                         char: c, folder: shelf.spot(e.name).map(\.folder), size: e.size)
        }
        let labelled = Set(assets.compactMap { chars[$0.localIdentifier] != nil ? BackupIndex.shared[$0.localIdentifier]?.name : nil })
        try await runBlocking { try infoLock.withLock {
            try FTPPool.shared.with(server, lane: .backup) { c in
                let old = try readInfoToUpdate(c, dir)
                let have = Set(mine.map(\.name))
                // 아이폰에서 지운 사진의 정보도 남긴다 (서버에서도 없어진 것은 뺀다)
                var before = (old?.photos ?? []).filter { have.contains($0.name) || shelf.spot($0.name) != nil }
                if byChar, old?.byChar == true { try followRenames(&before, mine: mine, labelled: labelled, c, dir, shelf) }
                var info = Info()
                if byChar, old?.byChar == true {
                    // 전에 정한 순서를 지키고, 새 사진은 그 캐릭터의 맨 뒤에
                    let now = Dictionary(mine.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
                    let known = Set(before.map(\.name))
                    info.photos = NAILabels.place(mine.filter { !known.contains($0.name) }, into: before.map { now[$0.name] ?? $0 }) { $0.char ?? "" }
                } else {
                    info.photos = NAILabels.place(before.filter { !have.contains($0.name) }, into: mine) { $0.char ?? "" }
                }
                info.byChar = byChar ? true : nil
                info.album = album
                try putInfo(c, dir, info)
            }
        } }
    }

    /// 아이폰에 남은 사진에서 캐릭터 이름이 바뀐 것을 알아내, 이미 지운 사진도 외장하드에서 새 이름 폴더로 옮긴다
    /// - labelled: 이름표로 캐릭터를 아는 사진 (사진 파일에 적힌 이름은 저장할 때 것이라 바뀌지 않는다)
    nonisolated private static func followRenames(_ before: inout [Info.Photo], mine: [Info.Photo], labelled: Set<String>, _ c: FTPConnection, _ dir: Data, _ shelf: Shelf) throws {
        let now = Dictionary(mine.map { ($0.name, $0.char ?? "") }, uniquingKeysWith: { a, _ in a })
        var seen: [String: Set<String>] = [:]
        for p in before { if labelled.contains(p.name), let x = p.char, let y = now[p.name], !y.isEmpty { seen[x, default: []].insert(y) } }
        // 그 이름의 사진이 모두 한 이름으로 바뀌었고, 옛 이름의 이름표도 없어졌을 때만
        CharRenames.learn(seen.compactMapValues { $0.count == 1 ? $0.first : nil }.filter { NAILabels.asset(for: $0.key) == nil && NAILabels.asset(for: $0.value) != nil })
        for i in before.indices where now[before[i].name] == nil {
            guard let x = before[i].char, case let y = CharRenames.now(x), y != x else { continue }
            let folder = BackupName.folder(y), base = (before[i].name as NSString).deletingPathExtension
            for n in [before[i].name, base + ".mov"] {
                guard let s = shelf.spot(n), s.folder != folder else { continue }
                let to = RemoteItem.childPath(parent: sub(dir, folder), nameBytes: Data(n.utf8))
                try shelf.ensureDir(folder) { try c.makeDir(sub(dir, folder)) }
                do { try c.rename(RemoteItem.childPath(parent: sub(dir, s.folder), nameBytes: Data(n.utf8)), to: to) } catch {
                    guard !c.isBroken, try c.size(to) == s.size else { throw error }
                }
                shelf.add(Spot(folder: folder, name: n, size: s.size))
            }
            before[i].char = y; before[i].folder = folder
        }
    }

    /// 순서 기록 쓰기: 임시 이름으로 올려 크기를 확인하고 바꾼다
    nonisolated static func putInfo(_ c: FTPConnection, _ dir: Data, _ info: Info) throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let p = infoPath(dir)
        try c.makeDir(p.folder)
        let d = try enc.encode(info)
        let part = p.file + Data(BackupName.partSuffix.utf8)
        try c.store(part, data: d)
        if let s = try c.size(part), s != Int64(d.count) { throw FTPError("순서 기록이 온전히 올라가지 않았어요") }
        if try c.exists(p.file) != false { try? c.delete(p.file) }
        try c.rename(part, to: p.file)
    }
}
