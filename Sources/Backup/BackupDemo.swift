#if targetEnvironment(simulator)
import SwiftUI
import Photos
import CryptoKit

/// 시뮬레이터에서 진짜 FTP 서버(같은 컴퓨터의 시험 서버)로 백업·받기·불러오기를 해 보고 결과를 적는다
@MainActor
enum BackupDemo {
    static func run(_ library: PhotoLibrary, _ servers: ServerStore) async {
        var out: [String] = []
        func check(_ n: String, _ ok: Bool, _ more: String = "") { out.append((ok ? "통과 " : "실패 ") + n + (more.isEmpty ? "" : " — " + more)); print("TEST", out.last!) }
        await library.demoFolder()
        library.refreshAlbums()
        for (port, tls) in [(2121, false), (2122, true)] {
            let tag = tls ? "FTPS" : "FTP"
            var s = ServerConfig(); s.title = "시험 \(tag)"; s.host = "127.0.0.1"; s.port = port; s.useFTPS = tls
            if let old = servers.servers.first(where: { $0.port == port }) { s = old } else { servers.upsert(s, password: "") }
            let t = BackupTarget(server: s.id, folder: "사진 백업")
            t.save()
            guard let f = library.folders.first(where: { $0.title == "NAI Studio 프리셋" }) else { check("시험 폴더", false); break }
            let jobs = library.backupRequest(folder: f).jobs
            let n = f.albums.reduce(0) { $0 + BackupRestore.assetIDs($1).count }
            func go() async -> BackupEngine {
                let e = BackupEngine.shared
                e.start(jobs, target: t, server: s, captions: library.captions)
                while e.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
                return e
            }
            BackupIndex.shared.clear()
            var e = await go()
            check("\(tag) 첫 백업", e.phase == .done && e.uploaded == n && e.fails.isEmpty && n > 0, "\(e.uploaded)/\(n)장 \(e.phase) \(e.fails.first ?? "")")
            e = await go()
            check("\(tag) 다시 하면 건너뜀", e.phase == .done && e.uploaded == 0 && e.checked == n)
            BackupIndex.shared.clear()
            e = await go()
            check("\(tag) 앱을 다시 깔아도 안 겹침", e.phase == .done && e.uploaded == 0 && e.checked == n)
            // 받기
            let path = jobs[0].path
            let dir = BackupTarget.path(t.root(s), path, s)
            do {
                let c = try await BoxContents.load(dir, server: s)
                let ids = BackupRestore.assetIDs(f.albums[0])
                check("\(tag) 백업함 목록", c.photos.count == ids.count, "\(c.photos.count)장")
                let urls = try await BackupFetch.shared.files(c.photos, server: s)
                var same = 0
                let origin = Set(await originals(ids))
                for u in urls { if let d = try? Data(contentsOf: u), origin.contains(digest(d)) { same += 1 } }
                check("\(tag) 받은 파일 = 원본", same == ids.count && same > 0, "\(same)/\(ids.count)")
                if !tls {
                    let info = try await runBlocking { try FTPPool.shared.with(s) { BackupEngine.readInfo($0, dir) } }
                    check("앨범 정보", info?.photos.count == ids.count)
                    let have = try await BackupRestore.run(c.photos, live: c.live, info: info, path: path, server: s, library: library)
                    check("이미 있으면 새로 안 만듦", have.added == 0 && have.had == ids.count)
                    BackupIndex.shared.clear()
                    let p2 = ["NAI Studio 프리셋", "불러온 앨범"]
                    let r = try await BackupRestore.run(c.photos, live: c.live, info: info, path: p2, server: s, library: library)
                    library.refreshAlbums()
                    let made = library.folders.first { $0.title == p2[0] }?.albums.first { $0.localizedTitle == p2[1] }
                    let mids = made.map(BackupRestore.assetIDs) ?? []
                    check("갤러리로 불러오기", r.added == ids.count && mids.count == ids.count, "\(r.added)장, 앨범에 \(mids.count)장")
                    let back = await originals(mids)
                    check("불러온 사진 = 원본", !back.isEmpty && back.allSatisfy(origin.contains))
                    let d0 = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil), d1 = PHAsset.fetchAssets(withLocalIdentifiers: mids, options: nil)
                    func dates(_ r: PHFetchResult<PHAsset>) -> [Int] { (0..<r.count).map { Int(r.object(at: $0).creationDate?.timeIntervalSince1970 ?? 0) }.sorted() }
                    check("찍은 날짜 유지", dates(d0) == dates(d1))
                }
            } catch { check("\(tag) 받기", false, error.localizedDescription) }
            // 큰 파일과 멈추기
            do {
                let big = Data((0..<(24 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 2654435761 >> 13) })
                let p = BackupTarget.path(t.root(s), ["큰 파일.bin"], s)
                let r = try await runBlocking { () -> (Bool, Bool, Double) in
                    try FTPPool.shared.with(s, lane: .backup) { c in
                        let t0 = Date()
                        try c.store(p, data: big)
                        let sec = Date().timeIntervalSince(t0)
                        let ok = try c.download(p, maxBytes: 40 << 20) == big
                        var stopped = false
                        do { try c.store(p, data: big) { $0 < 1 << 20 } } catch is BackupStopped { stopped = true }
                        let alive = !c.isBroken && c.noop()
                        try? c.delete(p)
                        return (ok, stopped && alive, sec)
                    }
                }
                check("\(tag) 24MB 올리고 받기", r.0, String(format: "%.1f초", r.2))
                check("\(tag) 올리다 멈춰도 연결 정상", r.1)
            } catch { check("\(tag) 큰 파일", false, error.localizedDescription) }
        }
        // 없는 서버
        var dead = ServerConfig(); dead.host = "127.0.0.1"; dead.port = 2199
        if let f = library.folders.first {
            BackupEngine.shared.start(library.backupRequest(folder: f).jobs, target: BackupTarget(server: dead.id), server: dead, captions: [:])
            while BackupEngine.shared.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            var failed = false
            if case .failed = BackupEngine.shared.phase { failed = true }
            check("서버가 꺼져 있으면 알려 줌", failed)
        }
        out.append("끝")
        let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? out.joined(separator: "\n").write(to: doc.appendingPathComponent("backup-test.txt"), atomically: true, encoding: .utf8)
    }

    private static func digest(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    private static func originals(_ ids: [String]) async -> [String] {
        let r = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var out: [String] = []
        for i in 0..<r.count {
            guard let res = PhotoLibrary.originalResource(r.object(at: i)), let e = try? await BackupEngine.export(res) else { continue }
            if let d = try? Data(contentsOf: e.url) { out.append(digest(d)) }
            try? FileManager.default.removeItem(at: e.url)
        }
        return out
    }
}
#endif
