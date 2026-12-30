#if targetEnvironment(simulator)
import SwiftUI
import Photos
import CryptoKit
import AVFoundation

/// 시뮬레이터에서 진짜 FTP 서버(같은 컴퓨터의 시험 서버)로 백업·받기·불러오기를 해 보고 결과를 적는다
@MainActor
enum BackupDemo {
    static func run(_ library: PhotoLibrary, _ servers: ServerStore) async {
        var out: [String] = []
        func check(_ n: String, _ ok: Bool, _ more: String = "") -> Void { out.append((ok ? "통과 " : "실패 ") + n + (more.isEmpty ? "" : " — " + more)); print("TEST", out.last!) }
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
                e.start(jobs, all: library.backupRequest(folder: library.folders[0]).all, target: t, server: s, captions: library.captions)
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
        await naiTest(library, servers) { check($0, $1, $2) }
        await folderTest(library, servers) { check($0, $1, $2) }
        await boxTest(library, servers) { check($0, $1, $2) }
        await purgeTest(library, servers) { check($0, $1, $2) }
        await checkoutTest(library, servers) { check($0, $1, $2) }
        // 없는 서버
        var dead = ServerConfig(); dead.host = "127.0.0.1"; dead.port = 2199
        if let f = library.folders.first {
            BackupEngine.shared.start(library.backupRequest(folder: f).jobs, all: library.backupRequest(folder: library.folders[0]).all, target: BackupTarget(server: dead.id), server: dead, captions: [:])
            while BackupEngine.shared.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            var failed = false
            if case .failed = BackupEngine.shared.phase { failed = true }
            check("서버가 꺼져 있으면 알려 줌", failed)
        }
        out.append("끝")
        let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? out.joined(separator: "\n").write(to: doc.appendingPathComponent("backup-test.txt"), atomically: true, encoding: .utf8)
    }

    // MARK: NAI 스튜디오 앨범 (이름표·캐릭터 순서)

    /// 시험용 PNG: 색과 NAI 스튜디오 표시(캐릭터)
    private static func png(_ hue: CGFloat, _ text: String, char: String?) -> Data {
        let r = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 400), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        let d = r.pngData { c in
            let n = Double(text.unicodeScalars.reduce(0) { $0 + Int($1.value) })
            UIColor(hue: (n * 0.37).truncatingRemainder(dividingBy: 1), saturation: 0.3, brightness: 0.95, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 300, height: 400))
            UIColor(hue: hue, saturation: 0.55, brightness: 0.9, alpha: 1).setFill(); c.cgContext.fillEllipse(in: CGRect(x: 50, y: 40, width: 200, height: 280))
            UIColor(red: 0.98, green: 0.87, blue: 0.8, alpha: 1).setFill(); c.cgContext.fillEllipse(in: CGRect(x: 90, y: 100, width: 120, height: 150))
            (text as NSString).draw(at: CGPoint(x: 30, y: 160), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 60), .foregroundColor: UIColor.white])
        }
        guard let char, let json = try? JSONEncoder().encode(["char": char, "preset": "시험"]) else { return d }
        var typed = Data("iTXtNAIStudio".utf8); typed.append(contentsOf: [0, 0, 0, 0, 0]); typed.append(json)
        var crc: UInt32 = 0xFFFFFFFF
        for b in typed { crc ^= UInt32(b); for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1 } }
        crc = ~crc
        func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
        var out = Data(d.dropLast(12))
        out.append(contentsOf: be(UInt32(typed.count - 4))); out.append(typed); out.append(contentsOf: be(crc)); out.append(d.suffix(12))
        return out
    }

    private static func card(_ n: String, _ r: Double, _ g: Double, _ b: Double) -> Data { NameCard.image(n, color: CardColor(r: r, g: g, b: b)).pngData()! }

    /// 이름표 모양 견본을 한 장에
    private static func cardSheet() {
        let names = ["캐릭터 1", "캐릭터 2", "캐릭터 없음", "미나", "하츠네 미쿠", "스즈미야하루히", "kasane teto", "アーニャ", "Saber", "긴 이름을 가진 캐릭터"]
        let cs = [CardColor(r: 150 / 255, g: 130 / 255, b: 1), CardColor(r: 60 / 255, g: 205 / 255, b: 160 / 255), .neutral]
        let f = UIGraphicsImageRendererFormat(); f.scale = 1
        let im = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 400), format: f).image { _ in
            for (i, n) in names.enumerated() { NameCard.image(n, color: cs[i % 3]).draw(in: CGRect(x: i % 5 * 200, y: i / 5 * 200, width: 196, height: 196)) }
        }
        try? im.pngData()?.write(to: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("cards.png"))
    }

    private final class IDs: @unchecked Sendable { var v: [String] = [] }

    private static func save(_ items: [(Data, String?, Date)]) async -> [String] {
        let box = IDs()
        try? await PHPhotoLibrary.shared().performChanges {
            for (d, name, date) in items {
                let q = PHAssetCreationRequest.forAsset(), o = PHAssetResourceCreationOptions()
                o.originalFilename = name
                q.addResource(with: .photo, data: d, options: o); q.creationDate = date
                if let p = q.placeholderForCreatedAsset { box.v.append(p.localIdentifier) }
            }
        }
        return box.v
    }

    private static func album(_ title: String, _ ids: [String], in folder: String) async -> PHAssetCollection? {
        let box = IDs()
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var by: [String: PHAsset] = [:]; assets.enumerateObjects { a, _, _ in by[a.localIdentifier] = a }
        try? await PHPhotoLibrary.shared().performChanges {
            let q = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            q.addAssets(ids.compactMap { by[$0] } as NSArray)
            box.v = [q.placeholderForCreatedAssetCollection.localIdentifier]
            if let f = AlbumTree.list(folder) { PHCollectionListChangeRequest(for: f)?.addChildCollections([q.placeholderForCreatedAssetCollection] as NSArray) }
        }
        return box.v.first.flatMap(PhotoLibrary.album)
    }

    static func naiTest(_ library: PhotoLibrary, _ servers: ServerStore, _ check: (String, Bool, String) -> Void) async {
        guard let f = library.folders.first(where: { $0.title == NAILabels.folderTitle }), let s = servers.servers.first(where: { $0.useFTPS }) else { check("NAI 준비", false, ""); return }
        let t0 = Date(timeIntervalSince1970: 1_798_000_000), old = Date(timeIntervalSince1970: 978_307_200)
        func at(_ k: Int) -> Date { t0.addingTimeInterval(Double(k) * 60) }
        let A = "미나", B = "하루/카", C = "소라"
        // 앨범 순서는 캐릭터별이고 날짜는 섞여 있다
        let ph = await save([(png(0.1, "A1", char: A), nil, at(5)), (png(0.12, "A2", char: A), nil, at(1)),
                             (png(0.5, "B1", char: B), nil, at(3)), (png(0.52, "B2", char: B), nil, at(7)), (png(0.54, "B3", char: B), nil, at(2)),
                             (png(0.8, "C1", char: nil), nil, at(4))])
        let lb = await save([(card(A, 0.95, 0.35, 0.6), "이름표 미나.png", old), (card(B, 0.2, 0.7, 0.98), "이름표 하루／카.png", old), (card(C, 0.65, 0.5, 0.98), "이름표 소라.png", old)])
        guard ph.count == 6, lb.count == 3 else { check("NAI 시험 사진", false, "\(ph.count) \(lb.count)"); return }
        _ = await album(NAILabels.albumTitle, lb, in: f.id)
        guard let al = await album("이름표 있는 프리셋", [lb[0], ph[0], ph[1], lb[1], ph[2], ph[3], ph[4], lb[2], ph[5]], in: f.id),
              let plain = await album("이름표 없는 프리셋", Array(ph[0..<5]), in: f.id) else { check("NAI 앨범", false, ""); return }
        library.refreshAlbums()
        check("이름표 알아보기", Set(NAILabels.all.values) == [A, "하루／카", C], NAILabels.all.values.sorted().joined(separator: ","))
        cardSheet()
        for (c, ids) in [(A, Array(ph[0..<2])), ("하루／카", Array(ph[2..<5]))] {
            await CharColors.shared.ensure(c, count: ids.count) { _ in await CharColors.thumbs(ids) }
        }
        func rgb(_ c: Color) -> [Int] { var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0; UIColor(c).getRed(&r, green: &g, blue: &b, alpha: nil); return [r, g, b].map { Int(($0 * 255).rounded()) } }
        func near(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 6 } }
        check("이름표 색을 그대로", near(rgb(CharColors.shared.color(A)), [242, 89, 153]) && near(rgb(CharColors.shared.color("하루／카")), [51, 179, 250]), "\(rgb(CharColors.shared.color(A))) \(rgb(CharColors.shared.color("하루／카")))")
        for (hue, name) in [(0.93, "분홍"), (0.57, "하늘"), (0.76, "보라"), (0.38, "초록"), (0.0, "빨강")] {
            let ims = (0..<9).compactMap { k in UIImage(data: png(hue, name + "\(k)", char: nil))?.cgImage }
            let c = CharacterColor.pick(ims)
            let u = UIColor(hue: hue, saturation: 0.55, brightness: 0.9, alpha: 1); var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0; u.getRed(&r, green: &g, blue: &b, alpha: nil)
            let want = CharacterColor.oklch(r, g, b).h, got = CharacterColor.oklch(c.r, c.g, c.b).h
            let d = abs((got - want + 540).truncatingRemainder(dividingBy: 360) - 180)
            check("분위기 색 \(name)", d < 14, "색상 차이 \(Int(d))°")
        }
        check("이름표 앨범 숨김", library.folders.first { $0.id == f.id }?.albums.contains { $0.localizedTitle == NAILabels.albumTitle } == false && !library.topAlbums.contains { $0.localizedTitle == NAILabels.albumTitle }, "")
        var pf = ViewPrefs(); pf.sort = .custom
        func q(_ src: Source, _ p: ViewPrefs, _ ix: MetaIndex? = nil) -> AssetList { PhotoLibrary.query(source: src, prefs: p, searchIDs: nil, albumedIDs: nil, animatedIDs: [], sizes: [:], index: ix) }
        let g = q(.album(al.localIdentifier), pf)
        check("앨범 화면 제목 줄", g.sections.map(\.title) == ["미나 · 2장", "하루／카 · 3장", "소라 · 1장"] && g.ids == ph, g.sections.map(\.title).joined(separator: ", "))
        pf.sort = .newest
        let n = q(.album(al.localIdentifier), pf), whole = q(.all, pf)
        check("다른 정렬·보관함에 이름표 없음", n.count == 6 && !whole.ids.contains { lb.contains($0) }, "")
        // 백업: 예전 방식(한 폴더)으로 올린 뒤 새 방식으로
        let t = BackupTarget(server: s.id, folder: "NAI 시험")
        func go(_ a: PHAssetCollection, flat: Bool = false) async -> BackupEngine {
            BackupEngine.Job.flat = flat
            let e = BackupEngine.shared
            e.start(library.backupRequest(album: a).jobs, all: library.backupRequest(folder: library.folders[0]).all, target: t, server: s, captions: [:])
            while e.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            BackupEngine.Job.flat = false
            return e
        }
        func names(_ c: BoxContents) -> [String] { c.groups.map { "\($0.title):\($0.photos.count)" } }
        func dir(_ a: PHAssetCollection) -> Data { BackupTarget.path(t.root(s), [BackupName.folder(NAILabels.folderTitle), BackupName.folder(a.localizedTitle ?? "")], s) }
        func order(_ c: BoxContents) -> [String] { c.photos.map { p in ph.first { BackupIndex.shared[$0]?.name == p.name } ?? "?" } }
        BackupIndex.shared.clear()
        for (a, tag) in [(al, "이름표"), (plain, "파일 표시")] {
            var e = await go(a, flat: true)
            let sent = e.uploaded
            e = await go(a)
            check("\(tag): 예전 백업을 캐릭터 폴더로 옮김", e.phase == .done && sent > 0 && e.uploaded == 0 && e.moved == sent, "올림 \(e.uploaded) 옮김 \(e.moved)/\(sent) \(e.fails.first ?? "")")
            e = await go(a)
            check("\(tag): 또 하면 그대로", e.phase == .done && e.uploaded + e.moved == 0, "")
        }
        do {
            let t2 = BackupTarget(server: s.id, folder: "NAI 처음부터")
            BackupIndex.shared.clear()
            BackupEngine.shared.start(library.backupRequest(album: al).jobs, all: library.backupRequest(folder: library.folders[0]).all, target: t2, server: s, captions: [:])
            while BackupEngine.shared.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            check("처음부터 캐릭터 폴더로 올리기", BackupEngine.shared.uploaded == 6 && BackupEngine.shared.fails.isEmpty, BackupEngine.shared.fails.first ?? "")
        }
        do {
            let c = try await BoxContents.load(dir(al), server: s)
            check("백업함 묶음과 순서", names(c) == ["미나:2", "하루／카:3", "소라:1"] && order(c) == ph && c.folders.isEmpty, names(c).joined(separator: ", "))
            let (k, _) = try await BoxContents.quick(dir(al), server: s)
            check("기록만으로도 같음", names(k) == names(c) && k.photos == c.photos || k.photos.map(\.pathData) == c.photos.map(\.pathData), "")
            let c2 = try await BoxContents.load(dir(plain), server: s)
            check("이름표 없어도 파일 표시로", names(c2) == ["미나:2", "하루／카:3"], names(c2).joined(separator: ", "))
            // 새 사진 + 아이폰에서 빠진 사진
            let extra = await save([(png(0.14, "A3", char: A), nil, at(9))])
            let now = PHAsset.fetchAssets(in: al, options: nil)
            try await PHPhotoLibrary.shared().performChanges {
                let r = PHAssetCollectionChangeRequest(for: al, assets: now)
                r?.insertAssets(PHAsset.fetchAssets(withLocalIdentifiers: extra, options: nil), at: IndexSet(integer: 3))
            }
            try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: al)?.removeAssets(PHAsset.fetchAssets(withLocalIdentifiers: [ph[1], ph[3]], options: nil)) }
            let e = await go(al)
            let c3 = try await BoxContents.load(dir(al), server: s)
            let want = [ph[0], ph[1], extra[0], ph[2], ph[3], ph[4], ph[5]].map { BackupIndex.shared[$0]?.name ?? "?" }
            check("새 사진은 캐릭터 맨 뒤, 지운 사진도 제자리", e.uploaded == 1 && c3.photos.map(\.name) == want, names(c3).joined(separator: ", "))
            // 순서 기록이 끊기거나 깨져도
            let ip = BackupEngine.infoPath(dir(al)), part = ip.file + Data(BackupName.partSuffix.utf8)
            try await runBlocking { try FTPPool.shared.with(s) { c in try c.rename(ip.file, to: part) } }
            _ = await go(al)
            let c4 = try await BoxContents.load(dir(al), server: s)
            let left = try await runBlocking { try FTPPool.shared.with(s) { c in try c.exists(part) } }
            check("기록을 쓰다 끊겨도 순서가 남음", c4.photos.map(\.name) == want && left == false, names(c4).joined(separator: ", "))
            try await runBlocking { try FTPPool.shared.with(s) { c in
                let keep = try c.download(ip.file)
                try c.store(ip.file, data: Data("{깨짐".utf8))
                try c.store(part, data: keep)
            } }
            let e5 = await go(al)
            let c5 = try await BoxContents.load(dir(al), server: s)
            check("깨진 기록은 따로 두고 새로 씀", e5.phase == .done && e5.fails.isEmpty && c5.photos.map(\.name) == want, e5.fails.first ?? names(c5).joined(separator: ", "))
            // 빠졌던 사진을 다시 불러오면 그 캐릭터 무리로
            let back = c3.photos.filter { $0.name == want[1] || $0.name == want[4] }
            _ = try await BackupRestore.run(back, live: c3.live, info: c3.info, chars: c3.chars, path: [NAILabels.folderTitle, "이름표 있는 프리셋"], server: s, library: library)
            pf.sort = .custom
            let g2 = q(.album(al.localIdentifier), pf)
            check("불러오면 캐릭터 자리로", g2.sections.map(\.title) == ["미나 · 3장", "하루／카 · 3장", "소라 · 1장"], g2.sections.map(\.title).joined(separator: ", "))
            // 새 앨범으로 불러오면 이름표도 함께
            BackupIndex.shared.clear()
            _ = try await BackupRestore.run(c3.photos, live: c3.live, info: c3.info, chars: c3.chars, path: [NAILabels.folderTitle, "불러온 프리셋"], server: s, library: library)
            library.refreshAlbums()
            let nb = library.folders.first { $0.id == f.id }?.albums.first { $0.localizedTitle == "불러온 프리셋" }
            let g3 = q(.album(nb?.localIdentifier ?? ""), pf)
            check("새 앨범으로 불러와도 나뉨", g3.sections.map(\.title) == ["미나 · 3장", "하루／카 · 3장", "소라 · 1장"], g3.sections.map(\.title).joined(separator: ", "))
            // 내용이 똑같은 사진이 여러 장, 서로 다른 캐릭터에도
            let same = png(0.3, "D", char: A)
            let d = await save([(same, nil, at(20)), (same, nil, at(21)), (same, nil, at(22)), (png(0.35, "E", char: B), nil, at(23)), (same, nil, at(24))])
            if let da = await album("똑같은 사진", [lb[0], d[0], d[1], d[2], lb[1], d[3], d[4]], in: f.id) {
                BackupIndex.shared.clear()
                library.refreshAlbums()
                var e = await go(da, flat: true)
                check("똑같은 사진은 한 번만 올림", e.phase == .done && e.fails.isEmpty && e.uploaded == 2, "\(e.uploaded)장 \(e.fails.first ?? "")")
                e = await go(da)
                check("똑같은 사진을 한꺼번에 옮겨도 실패 없음", e.fails.isEmpty && e.moved == 2 && e.uploaded == 0, "옮김 \(e.moved) \(e.fails.first ?? "")")
                e = await go(da)
                let bx = try await BoxContents.load(BackupTarget.path(t.root(s), [BackupName.folder(NAILabels.folderTitle), "똑같은 사진"], s), server: s)
                check("똑같은 사진은 백업함에도 한 번만", bx.photos.count == 2 && bx.info?.photos.count == 2, "\(bx.photos.count) \(bx.info?.photos.count ?? 0)")
                check("똑같은 사진 다시 하면", e.fails.isEmpty && e.uploaded == 0, "옮김 \(e.moved) \(e.fails.first ?? "")")
            }
            t.save()
        } catch { check("NAI 백업", false, error.localizedDescription) }
    }

    // MARK: 백업함의 별점·휴지통·동영상

    /// 2초짜리 시험용 동영상
    private static func movie() async -> Data? {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("demo.mp4")
        try? FileManager.default.removeItem(at: u)
        guard let w = try? AVAssetWriter(outputURL: u, fileType: .mp4) else { return nil }
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 480])
        let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 480])
        w.add(i); w.startWriting(); w.startSession(atSourceTime: .zero)
        for k in 0..<60 {
            while !i.isReadyForMoreMediaData { try? await Task.sleep(for: .milliseconds(5)) }
            var b: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 480, kCVPixelFormatType_32BGRA, nil, &b)
            guard let b else { return nil }
            CVPixelBufferLockBaseAddress(b, [])
            memset(CVPixelBufferGetBaseAddress(b), Int32(60 + k * 3), CVPixelBufferGetDataSize(b))
            CVPixelBufferUnlockBaseAddress(b, [])
            a.append(b, withPresentationTime: CMTime(value: CMTimeValue(k), timescale: 30))
        }
        i.markAsFinished()
        await w.finishWriting()
        return try? Data(contentsOf: u)
    }

    private static func boxTest(_ library: PhotoLibrary, _ servers: ServerStore, _ check: (String, Bool, String) -> Void) async {
        guard let s = servers.servers.first(where: { $0.useFTPS }), let t = BackupTarget.load(),
              let al = library.folders.first(where: { $0.title == NAILabels.folderTitle })?.albums.first(where: { $0.localizedTitle == "이름표 있는 프리셋" }) else { check("백업함 준비", false, ""); return }
        let root = t.root(s), path = [NAILabels.folderTitle, "이름표 있는 프리셋"], dir = BackupTarget.path(root, path, s)
        let place = BoxPlace(server: s, dir: dir), marks = BoxMarks.shared
        func ftp<T>(_ b: @escaping (FTPConnection) throws -> T) async throws -> T { try await runBlocking { try FTPPool.shared.with(s, b) } }
        func info() async -> BackupEngine.Info? { try? await ftp { BackupEngine.readInfo($0, dir) } }
        func entry(_ n: String) async -> BackupEngine.Info.Photo? { await info()?.photos.first { $0.name == n } }
        func go() async -> BackupEngine {
            library.refreshAlbums()
            let r = library.backupRequest(album: al), e = BackupEngine.shared
            e.start(r.jobs, all: r.all, target: t, server: s, captions: library.captions)
            while e.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            return e
        }
        do {
            _ = await go()
            // 외장하드에만 있는 사진과 동영상
            let d = png(0.6, "X", char: "미나"), only = BackupName.make(date: Date(timeIntervalSince1970: 1_798_200_000), hash: String(digest(d).prefix(12)), ext: "png")
            guard let mv = await movie() else { check("시험 동영상", false, ""); return }
            let clip = BackupName.make(date: Date(timeIntervalSince1970: 1_798_200_100), hash: String(digest(mv).prefix(12)), ext: "mp4")
            try await ftp { c in
                let p = RemoteItem.childPath(parent: dir, nameBytes: Data("미나".utf8))
                for (n, x) in [(only, d), (clip, mv)] { try c.store(RemoteItem.childPath(parent: p, nameBytes: Data(n.utf8)), data: x) }
            }
            var c = try await BoxContents.load(dir, server: s)
            guard let x = c.photos.first(where: { $0.name == only }), let v = c.photos.first(where: { $0.name == clip }) else { check("백업함에 보임", false, "\(c.photos.count)"); return }
            check("PC에서 넣은 파일도 캐릭터 폴더로 묶임", c.groups.first { $0.title == "미나" }?.photos.contains { $0.name == only } == true, "")
            // 별점·하트·메모
            marks.load(place, c.info, names: c.photos.map(\.name), phone: [:], library: library)
            marks.set([x], in: place, BoxEdit(rating: 3), phone: [:], library: library)
            marks.set([x], in: place, BoxEdit(rating: 6), phone: [:], library: library)
            marks.set([x], in: place, BoxEdit(favorite: true), phone: [:], library: library)
            marks.set([x], in: place, BoxEdit(caption: "메모 시험"), phone: [:], library: library)
            var ok = await marks.settle(place)
            var p = await entry(only)
            check("별점·하트·메모가 외장하드에 적힘", ok && p?.rating == 6 && p?.favorite == true && p?.caption == "메모 시험" && p?.char == "미나", "\(String(describing: p))")
            // 아이폰에도 있는 사진은 양쪽 다
            let ids = BackupRestore.assetIDs(al).filter { NAILabels.all[$0] == nil }
            let a = ids[0], b = ids[1]
            guard let an = BackupIndex.shared[a]?.name, let bn = BackupIndex.shared[b]?.name, let ai = c.photos.first(where: { $0.name == an }) else { check("아이폰 사진", false, ""); return }
            marks.set([ai], in: place, BoxEdit(rating: 4, favorite: true), phone: [BackupName.hash(an)!: [a]], library: library)
            ok = await marks.settle(place)
            try? await Task.sleep(for: .seconds(1))
            let pa = PHAsset.fetchAssets(withLocalIdentifiers: [a], options: nil).firstObject
            p = await entry(an)
            check("아이폰 사진도 함께 바뀜", ok && pa?.rating.rawValue == 4 && pa?.isFavorite == true && p?.rating == 4, "\(String(describing: pa?.rating.rawValue)) \(String(describing: p?.rating))")
            // 아이폰의 💎도 백업되고, 외장하드에만 있는 것의 별점은 남는다
            await library.setRating(ids: [b], 6)
            let e = await go()
            p = await entry(only)
            let pb = await entry(bn)
            check("💎 백업, 외장하드 별점 유지", e.fails.isEmpty && pb?.rating == 6 && p?.rating == 6 && p?.caption == "메모 시험", "\(String(describing: pb?.rating)) \(String(describing: p?.rating)) \(e.fails.first ?? "")")
            // 다시 읽으면 그대로 보임
            c = try await BoxContents.load(dir, server: s)
            marks.load(place, c.info, names: c.photos.map(\.name), phone: [:], library: library)
            check("필터", c.photos.filter { BoxFilter.match($0, marks.mark(place, $0.name), { var f = GridFilter(); f.ratings = [6]; return f }()) }.count == 2
                  && c.photos.filter { BoxFilter.match($0, marks.mark(place, $0.name), { var f = GridFilter(); f.media = [.video]; return f }()) }.map(\.name) == [clip], "")
            // 휴지통으로 옮겼다가 되돌리기
            let trash = [BoxTrash.folder] + path, tdir = BackupTarget.path(root, trash, s)
            try await BoxTrash.transfer([x], live: c.live, from: path, to: trash, root: root, server: s)
            var tc = try await BoxContents.load(tdir, server: s)
            c = try await BoxContents.load(dir, server: s)
            check("휴지통으로 옮김", tc.photos.map(\.name) == [only] && tc.groups.first?.title == "미나" && tc.info?.photos.first?.rating == 6 && !c.photos.contains { $0.name == only }, "\(tc.photos.count)")
            _ = await go()
            c = try await BoxContents.load(dir, server: s)
            check("백업해도 휴지통은 그대로", !c.photos.contains { $0.name == only }, "")
            try await BoxTrash.transfer(tc.photos, live: tc.live, from: trash, to: path, root: root, server: s)
            c = try await BoxContents.load(dir, server: s)
            p = await entry(only)
            let gone = try await ftp { try $0.dirExists(BackupTarget.path(root, [BoxTrash.folder], s)) }
            check("되돌리면 별점까지 그대로", c.photos.contains { $0.name == only } && p?.rating == 6 && p?.char == "미나" && !gone, "휴지통 남음 \(gone)")
            // 갤러리로 불러오면 💎도
            let r = try await BackupRestore.run([c.photos.first { $0.name == only }!], live: c.live, info: c.info, chars: c.chars, path: [NAILabels.folderTitle, "💎 시험"], server: s, library: library)
            library.refreshAlbums()
            let ra = library.folders.first { $0.title == NAILabels.folderTitle }?.albums.first { $0.localizedTitle == "💎 시험" }.map(BackupRestore.assetIDs)?.last
            check("불러오면 💎도 돌아옴", r.added == 1 && ra.map { Diamonds.shared.ids.contains($0) } == true, "")
            // 서버가 꺼져 있으면 기기에 남겨 둠
            var dead = ServerConfig(); dead.host = "127.0.0.1"; dead.port = 2199
            let dp = BoxPlace(server: dead, dir: dir)
            marks.set([x], in: dp, BoxEdit(rating: 2), phone: [:], library: library)
            for _ in 0..<150 where marks.waiting(dp) == 0 { try? await Task.sleep(for: .milliseconds(200)) }
            check("연결이 안 되면 남겨 둠", marks.waiting(dp) == 1 && marks.mark(dp, only).rating == 2, "")
            // 동영상
            let (u, whole) = try await BoxMedia.open(v, server: s)
            for (n, w) in [("받아서", whole), ("서버에서 바로", false)] {
                try LocalStreamServer.shared.ensureRunning()
                let m = VideoModel()
                m.setMuted(true)
                await m.load(url: w ? u : LocalStreamServer.shared.register(v, server: s), compose: w)
                m.play()
                for _ in 0..<50 where m.time < 0.3 { try? await Task.sleep(for: .milliseconds(100)) }
                check("동영상 재생 (\(n))", m.ready && m.time >= 0.3 && abs(m.duration - 2) < 0.1, String(format: "길이 %.2f 위치 %.2f", m.duration, m.time))
                m.pause(); m.closed()
            }
        } catch { check("백업함", false, error.localizedDescription) }
    }

    // MARK: 백업된 사진 지우기 (지워도 되는지 고르는 데까지)·캐릭터 이름 바꾸기

    private static func purgeTest(_ library: PhotoLibrary, _ servers: ServerStore, _ check: (String, Bool, String) -> Void) async {
        guard let s = servers.servers.first(where: { $0.useFTPS }), let t = BackupTarget.load(), let f = library.folders.first(where: { $0.title == NAILabels.folderTitle }),
              let al = f.albums.first(where: { $0.localizedTitle == "이름표 있는 프리셋" }) else { check("지우기 준비", false, ""); return }
        let root = t.root(s), path = [NAILabels.folderTitle, "이름표 있는 프리셋"], dir = BackupTarget.path(root, path, s)
        func ftp<T>(_ b: @escaping (FTPConnection) throws -> T) async throws -> T { try await runBlocking { try FTPPool.shared.with(s, b) } }
        func go() async -> BackupEngine {
            library.refreshAlbums()
            for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(20)) }
            let r = library.backupRequest(album: al), e = BackupEngine.shared
            var caps: [String: String] = [:]
            for (id, c) in PhotoLibrary.computeIndex(ids: BackupRestore.assetIDs(al)).captions { caps[id] = c }
            e.start(r.jobs, all: r.all, target: t, server: s, captions: caps)
            while e.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            return e
        }
        let e = PurgeEngine.shared
        func look(_ fav: Bool = false, _ sv: ServerConfig? = nil) async -> String {
            let r = library.backupRequest(album: al)
            let ids = BackupRestore.assetIDs(al).filter { NAILabels.all[$0] == nil }
            e.check([.init(job: r.jobs[0], ids: ids)], favorites: fav, target: t, server: sv ?? s)
            while e.busy { try? await Task.sleep(for: .milliseconds(50)) }
            return "\(e.phase) 지울 수 있음 \(e.good.count) 남김 \(e.kept.map { "\($0.key.rawValue) \($0.value)" }.sorted().joined(separator: ", ")) \(e.problem ?? "")"
        }
        do {
            _ = await go()
            let ids = BackupRestore.assetIDs(al).filter { NAILabels.all[$0] == nil }, n = ids.count
            var m = await look()
            check("지우기: 똑같은 것만, 즐겨찾기는 남김", e.phase == .ready && e.good.count == n - 1 && e.kept == [.favorite: 1] && e.size > 0, m)
            m = await look(true)
            check("지우기: 즐겨찾기도 고르면 전부", e.good.count == n && e.kept.isEmpty, m)
            // 외장하드 파일이 크기는 같고 내용만 다름
            guard let i = BackupIndex.shared[ids[1]] else { check("지우기 색인", false, ""); return }
            let box = try await PurgeEngine.open(library.backupRequest(album: al).jobs[0], root: root, server: s)
            guard let file = box.files.values.first(where: { $0.name == i.name }) else { check("지우기 파일", false, ""); return }
            let keep = try await ftp { try $0.download(file.pathData) }
            var broken = keep; broken[broken.count / 2] ^= 1
            let bad = broken
            try await ftp { try $0.store(file.pathData, data: bad) }
            m = await look(true)
            check("지우기: 1비트만 달라도 남김", e.good.count == n - 1 && !e.good.contains { $0.id == ids[1] } && e.kept == [.different: 1], m)
            try await ftp { try $0.delete(file.pathData) }
            m = await look(true)
            check("지우기: 외장하드에 없으면 남김", e.good.count == n - 1 && e.kept == [.missing: 1], m)
            try await ftp { try $0.store(file.pathData, data: keep) }
            // 메모를 바꾸고 아직 백업하지 않음
            if let a = PHAsset.fetchAssets(withLocalIdentifiers: [ids[2]], options: nil).firstObject { _ = await library.setCaption(a, "메인 프롬프트") }
            m = await look(true)
            check("지우기: 메모가 안 적혔으면 남김", e.good.count == n - 1 && e.kept == [.record: 1], m)
            _ = await go()
            m = await look(true)
            check("지우기: 백업하고 나면 지울 수 있음", e.good.count == n && e.kept.isEmpty, m)
            // 확인한 뒤에 바뀐 것은 빠진다 (실제 삭제는 iOS 확인 창이 있어 시험하지 않는다)
            var dead = ServerConfig(); dead.host = "127.0.0.1"; dead.port = 2199
            m = await look(true, dead)
            check("지우기: 연결이 안 되면 아무것도 안 고름", e.good.isEmpty && { if case .failed = e.phase { return true }; return false }(), m)
            e.reset()

            // 캐릭터 이름 바꾸기: 아이폰에 없는 사진도 따라간다
            let c0 = try await BoxContents.load(dir, server: s)
            let place = BoxPlace(server: s, dir: dir)
            guard let g = c0.groups.first(where: { $0.title == "미나" }), let old = NAILabels.asset(for: "미나") else { check("이름 바꾸기 준비", false, c0.groups.map(\.title).joined(separator: ",")); return }
            BoxMarks.shared.set(g.photos.filter { $0.kind == .video }, in: place, BoxEdit(favorite: true), phone: [:], library: library)
            _ = await BoxMarks.shared.settle(place)
            let mina = NAILabels.groups(BackupRestore.assetIDs(al))?.first { $0.char == "미나" }?.ids ?? []
            let new = await save([(card("유이", 0.4, 0.8, 0.4), "이름표 유이.png", Date(timeIntervalSince1970: 978_307_200))])
            guard let lab = library.folders.first(where: { $0.id == f.id })?.labels, let first = mina.first else { check("이름표 앨범", false, ""); return }
            let oldA = PHAsset.fetchAssets(withLocalIdentifiers: [old], options: nil), newA = PHAsset.fetchAssets(withLocalIdentifiers: new, options: nil)
            let outA = PHAsset.fetchAssets(withLocalIdentifiers: [first], options: nil)
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest(for: lab)?.addAssets(newA)
                PHAssetCollectionChangeRequest(for: al)?.insertAssets(newA, at: IndexSet(integer: 0))
            }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest(for: lab)?.removeAssets(oldA)
                let r = PHAssetCollectionChangeRequest(for: al); r?.removeAssets(oldA); r?.removeAssets(outA)     // 한 장은 아이폰 앨범에서 빠짐
            }
            let b = await go()
            let c1 = try await BoxContents.load(dir, server: s)
            let left = try await ftp { try $0.dirExists(RemoteItem.childPath(parent: dir, nameBytes: Data("미나".utf8))) }
            check("이름을 바꾸면 지운 사진도 새 폴더로", b.fails.isEmpty && c1.groups.first { $0.title == "유이" }?.photos.count == g.photos.count && !c1.groups.contains { $0.title == "미나" } && !left,
                  "\(c1.groups.map { "\($0.title):\($0.photos.count)" }.joined(separator: ", ")) 전 \(g.photos.count) 옛 폴더 \(left) \(b.fails.first ?? "")")
            // 필터: 캐릭터 순서는 그대로
            let two = c1.keeping { $0.kind == .image && $0.name != c1.groups[0].photos[0].name }
            check("필터해도 캐릭터 순서 그대로", two.groups.map(\.title) == c1.groups.map(\.title), "")
            // 연속 재생에 쓸 파일
            if let v = c1.photos.first(where: { $0.kind == .video }) {
                let av = await RunMedia.remote(v, s).avAsset()
                let run = av == nil ? nil : await RunBuilder.build(avAssets: [av!, av!], repeatToFill: false, useVideoComposition: nil)
                check("연속 재생 (외장하드 동영상 두 개)", run.map { abs($0.length - 4) < 0.2 } == true, "\(run?.length ?? 0)")
            }
        } catch { check("지우기", false, error.localizedDescription) }
    }

    // MARK: 꺼내기와 '다 썼어요'

    private static func checkoutTest(_ library: PhotoLibrary, _ servers: ServerStore, _ check: (String, Bool, String) -> Void) async {
        guard let s = servers.servers.first(where: { $0.useFTPS }), let t = BackupTarget.load() else { return }
        let root = t.root(s), path = [NAILabels.folderTitle, "꺼내기 시험"], dir = BackupTarget.path(root, path, s), co = BoxCheckout.shared
        func ftp<T>(_ b: @escaping (FTPConnection) throws -> T) async throws -> T { try await runBlocking { try FTPPool.shared.with(s, b) } }
        func album() -> PHAssetCollection? { library.folders.first { $0.title == BoxCheckout.folderTitle }?.albums.first { $0.localizedTitle == "꺼내기 시험" } }
        do {
            // 외장하드에만 있는 사진 넷 (유이 둘, 소라 둘)
            let pics = (0..<4).map { png(0.05 + 0.22 * Double($0), "K\($0)", char: nil) }
            let names = pics.enumerated().map { BackupName.make(date: Date(timeIntervalSince1970: 1_798_300_000 + Double($0.offset) * 60), hash: String(digest($0.element).prefix(12)), ext: "png") }
            let chars = ["유이", "유이", "소라", "소라"]
            try await ftp { c in
                for p in [path, path + ["유이"], path + ["소라"]] { try c.makeDir(BackupTarget.path(root, p, s)) }
                for k in 0..<4 { try c.store(BackupTarget.path(root, path + [chars[k], names[k]], s), data: pics[k]) }
                var i = BackupEngine.Info(); i.byChar = true
                i.photos = (0..<4).map { .init(name: names[$0], date: BackupName.date(names[$0]), rating: $0 == 0 ? 6 : nil, caption: "프롬프트 \($0)", char: chars[$0], folder: chars[$0], size: Int64(pics[$0].count)) }
                try BackupEngine.putInfo(c, dir, i)
            }
            var box = try await BoxContents.load(dir, server: s)
            for p in try await BoxCheckout.parts(BackupTarget.path(root, [NAILabels.folderTitle], s), path: [NAILabels.folderTitle], server: s) {
                let by = BackupIndex.shared.byHash(), hit = p.items.map { it in (BackupName.hash(it.name).flatMap { by[$0] } ?? []) }
                let first = hit.compactMap { PHAsset.fetchAssets(withLocalIdentifiers: $0, options: nil).firstObject?.localIdentifier }
                check("(참고) \(p.path.last ?? "")", true, "파일 \(p.items.count) 아이폰에 \(first.count) 서로 다른 것 \(Set(first).count)")
            }
            // 셋만 꺼낸다
            var r = try await co.take([.init(path: path, items: Array(box.photos.prefix(3)), box: box)], server: s, library: library)
            guard let al = album() else { check("꺼낸 앨범", false, library.folders.map(\.title).joined(separator: ",")); return }
            let ids = BackupRestore.assetIDs(al).filter { NAILabels.all[$0] == nil }
            let same = await originals(ids)
            let caps = PhotoLibrary.computeIndex(ids: ids).captions.count, gem = Diamonds.shared.ids.contains(ids[0]), bytes = Set(same) == Set(pics.prefix(3).map(digest))
            check("꺼내기: 원본 그대로, 메모·💎도", r.added == 3 && co.out.count == 3 && bytes && caps == 3 && gem, "\(r) 기록 \(co.out.count) 원본 \(bytes) 메모 \(caps) 💎 \(gem)")
            var pf = ViewPrefs(); pf.sort = .custom
            let g = PhotoLibrary.query(source: .album(al.localIdentifier), prefs: pf, searchIDs: nil, albumedIDs: nil, animatedIDs: [], sizes: [:], index: nil)
            check("꺼내기: 캐릭터 순서와 이름표", g.sections.map(\.title) == ["유이 · 2장", "소라 · 1장"], g.sections.map(\.title).joined(separator: ", "))
            // 프리셋 여러 개를 한꺼번에: 이미 아이폰에 있는 것은 새로 만들지 않는다
            let parts = try await BoxCheckout.parts(BackupTarget.path(root, [NAILabels.folderTitle], s), path: [NAILabels.folderTitle], server: s)
            let all = parts.flatMap(\.items).count
            r = try await co.take(parts.filter { $0.path.last != "꺼내기 시험" }, server: s, library: library)
            check("꺼내기: 모든 프리셋", parts.count >= 3 && r.added + r.had == all - 4 && !co.out.values.contains { $0.path.last == "이름표 있는 프리셋" && $0.name == BackupIndex.shared[ids[0]]?.name }, "프리셋 \(parts.count) 새로 \(r.added) 있던 것 \(r.had)")
            let kept = Set(co.out.keys)
            // 그사이 별점을 바꾸고 정리
            await library.setRating(ids: [ids[1]], 5)
            BoxCheckout.fakeDelete = true
            await co.giveBack(al.localIdentifier, library: library, servers: servers.servers)
            BoxCheckout.fakeDelete = false
            box = try await BoxContents.load(dir, server: s)
            check("다 썼어요: 바꾼 별점을 적고 그 앨범만 정리", co.step == .done(3) && box.info?.photos.first { $0.name == names[1] }?.rating == 5 && box.info?.photos.first { $0.name == names[0] }?.rating == 6
                  && Set(co.out.keys) == kept.subtracting(ids) && BackupRestore.assetIDs(al).isEmpty && box.photos.count == 4, "\(co.step) 남은 기록 \(co.out.count) 앨범 \(BackupRestore.assetIDs(al).count) \(PurgeEngine.shared.kept)")
            // 화면에서 볼 것 하나를 꺼내 둔다
            r = try await co.take([.init(path: path, items: Array(box.photos.suffix(1)), box: box)], server: s, library: library)
            check("꺼내기: 한 장", r.added == 1 && co.out.count == kept.count - 2, "\(co.out.count)")
        } catch { check("꺼내기", false, error.localizedDescription) }
    }

    // MARK: 앨범 제목이 바뀐 뒤의 서버 폴더

    private static func folderTest(_ library: PhotoLibrary, _ servers: ServerStore, _ check: (String, Bool, String) -> Void) async {
        guard let f = library.folders.first(where: { $0.title == NAILabels.folderTitle }), let s = servers.servers.first(where: { $0.useFTPS }) else { return }
        let t = BackupTarget(server: s.id, folder: "폴더 시험"), root = t.root(s), top = BackupName.folder(NAILabels.folderTitle)
        func at(_ k: Int) -> Date { Date(timeIntervalSince1970: 1_798_100_000 + Double(k) * 60) }
        func dir(_ n: String) -> Data { BackupTarget.path(root, [top, n], s) }
        func ftp<T>(_ b: @escaping (FTPConnection) throws -> T) async throws -> T { try await runBlocking { try FTPPool.shared.with(s, b) } }
        func has(_ n: String) async -> Bool { (try? await ftp { try $0.dirExists(dir(n)) }) ?? false }
        func rename(_ a: PHAssetCollection, _ n: String) async {
            try? await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a)?.title = n }
            library.refreshAlbums()
        }
        func go(_ a: [PHAssetCollection]) async -> BackupEngine {
            library.refreshAlbums()
            let r = a.compactMap { PhotoLibrary.album($0.localIdentifier) }.map { library.backupRequest(album: $0) }
            let e = BackupEngine.shared
            e.start(r.flatMap(\.jobs), all: r[0].all, target: t, server: s, captions: [:])
            while e.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            return e
        }
        func say(_ e: BackupEngine) -> String { "올림 \(e.uploaded) 옮김 \(e.moved) \(e.phase) \((e.notes + e.fails).joined(separator: " / "))" }
        func photos(_ n: String) async -> [String] { ((try? await BoxContents.load(dir(n), server: s))?.photos.map(\.name)) ?? [] }
        let ids = await save((0..<9).map { (png(0.1 * Double($0), "R\($0)", char: $0 % 2 == 0 ? "가" : "나"), nil, at($0)) })
        guard ids.count == 9, let a = await album("프리셋 11", [0, 2, 4, 1, 3].map { ids[$0] }, in: f.id), let b = await album("프리셋 12", [5, 6, 7, 8].map { ids[$0] }, in: f.id) else { check("폴더 시험 준비", false, ""); return }
        do {
            var e = await go([a, b])
            let want = await photos("프리셋 11"), wantB = await photos("프리셋 12")
            check("폴더 시험 첫 백업", e.uploaded == 9 && want.count == 5 && wantB.count == 4, say(e))
            // 1. 제목만 바뀜
            await rename(a, "수채화: 봄")
            e = await go([a])
            var now = await photos("수채화： 봄"), old = await has("프리셋 11")
            check("제목이 바뀌면 폴더 이름만 바꿈", e.uploaded + e.moved == 0 && e.fails.isEmpty && !old && now == want, say(e))
            e = await go([a, b])
            check("그다음엔 그대로", e.uploaded + e.moved + e.notes.count + e.asks.count == 0 && e.fails.isEmpty, say(e))
            // 2. 두 앨범이 제목을 서로 바꿈 (하나만 백업해도)
            await rename(a, "프리셋 12"); await rename(b, "수채화: 봄")
            e = await go([a])
            now = await photos("프리셋 12"); let nowB = await photos("수채화： 봄")
            check("제목을 서로 바꿔도 안 섞임", e.uploaded + e.moved == 0 && e.fails.isEmpty && now == want && nowB == wantB, say(e))
            // 3. 기록이 없던 옛 폴더 + 새 이름으로 이미 한 번 백업됨
            func forget(_ n: String) async throws {
                UserDefaults.standard.removeObject(forKey: "backupFolders")
                try await ftp { c in if var i = BackupEngine.readInfo(c, dir(n)) { i.album = nil; try BackupEngine.putInfo(c, dir(n), i) } }
            }
            let aside = BackupTarget.path(root, ["잠깐"], s)
            try await forget("프리셋 12")
            try await ftp { try $0.rename(dir("프리셋 12"), to: aside) }
            await rename(a, "새 이름")
            e = await go([a])
            check("(준비) 새 이름으로 다시 백업", e.uploaded == 5, say(e))
            UserDefaults.standard.removeObject(forKey: "backupFolders")
            let gone = png(0.77, "옛것", char: "가"), goneName = BackupName.make(date: at(50), hash: String(digest(gone).prefix(12)), ext: "png")
            try await ftp { c in
                try c.rename(aside, to: dir("프리셋 12"))
                let p = BackupTarget.path(root, [top, "프리셋 12", "가"], s)
                try c.store(RemoteItem.childPath(parent: p, nameBytes: Data(goneName.utf8)), data: gone)
                var i = BackupEngine.readInfo(c, dir("프리셋 12")) ?? .init()
                i.photos.append(.init(name: goneName, date: at(50), caption: "메모", char: "가", folder: "가", size: Int64(gone.count)))
                try BackupEngine.putInfo(c, dir("프리셋 12"), i)
            }
            e = await go([a])
            now = await photos("새 이름"); old = await has("프리셋 12")
            let info = try await ftp { BackupEngine.readInfo($0, dir("새 이름")) }
            check("기록 없는 옛 폴더를 찾아 합침", e.uploaded == 0 && e.fails.isEmpty && !old && now.count == 6 && Set(now) == Set(want + [goneName]) && info?.photos.first { $0.name == goneName }?.caption == "메모"
                  && info?.photos.map { $0.char ?? "" } == ["가", "가", "가", "가", "나", "나"], say(e))
            // 4. 이름은 같은데 내용이 다른 파일은 지우지 않는다
            try await forget("새 이름")
            try await ftp { c in
                try c.makeDir(dir("프리셋 11"))
                for n in want { _ = try? c.store(RemoteItem.childPath(parent: dir("프리셋 11"), nameBytes: Data(n.utf8)), data: Data("다른 내용".utf8)) }
            }
            e = await go([a])
            old = await has("프리셋 11"); now = await photos("새 이름")
            check("내용이 다르면 둘 다 남김", old && now.count == 6 && e.uploaded == 0, say(e))
            let still = try await ftp { try $0.list(dir("프리셋 11")).filter { !$0.isDirectory }.count }
            check("다른 내용의 파일 그대로", still == 5, "\(still)개")
            e = await go([a])
            check("남긴 폴더로 또 헛돌지 않음", e.notes.count + e.fails.count + e.asks.count == 0, say(e))
            try await ftp { c in for x in try c.list(dir("프리셋 11")) where !x.isDirectory { try c.delete(x.pathData) } }
            // 5. 확실하지 않으면 물어본다, 상관없는 폴더는 건드리지 않는다
            try await ftp { c in
                for n in ["애매한 폴더", "상관없는 폴더"] { try c.makeDir(dir(n)) }
                for k in 0..<3 {
                    let d = png(0.2, "Z\(k)", char: nil), n = BackupName.make(date: at(60 + k), hash: String(digest(d).prefix(12)), ext: "png")
                    for x in ["애매한 폴더", "상관없는 폴더"] { try c.store(RemoteItem.childPath(parent: dir(x), nameBytes: Data(n.utf8)), data: d) }
                }
                let one = try c.list(BackupTarget.path(root, [top, "새 이름", "나"], s))[0]
                try c.store(RemoteItem.childPath(parent: dir("애매한 폴더"), nameBytes: Data(one.name.utf8)), data: try c.download(one.pathData))
            }
            e = await go([a])
            let q = e.asks.first { $0.path.last == "애매한 폴더" }
            check("확실하지 않으면 물어봄", q?.album.id == a.localIdentifier && q?.total == 4 && q?.same == 1 && !e.asks.contains { $0.path.last == "상관없는 폴더" }, e.asks.map(\.id).joined(separator: ", "))
            if let q {
                e.answer(q, merge: true)
                while e.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
                now = await photos("새 이름"); old = await has("애매한 폴더")
                let other = await has("상관없는 폴더")
                check("합치기를 고르면 합침", !old && other && now.count == 9 && e.fails.isEmpty, say(e))
            }
            // 그대로 두기
            try await ftp { c in
                try c.makeDir(dir("둘 폴더"))
                for x in (try c.list(BackupTarget.path(root, [top, "새 이름", "나"], s)) ).prefix(1) + (try c.list(BackupTarget.path(root, [top, "새 이름", "가"], s))).prefix(1) {
                    try c.store(RemoteItem.childPath(parent: dir("둘 폴더"), nameBytes: Data(x.name.utf8)), data: try c.download(x.pathData))
                }
            }
            e = await go([a])
            if let q = e.asks.first(where: { $0.path.last == "둘 폴더" }) { e.answer(q, merge: false) } else { check("작은 폴더도 물어봄", false, say(e)) }
            e = await go([a, b])
            old = await has("둘 폴더")
            check("그대로 두기를 고르면 다시 안 물어봄", old && e.asks.isEmpty && e.notes.isEmpty, e.asks.map(\.id).joined(separator: ", ") + say(e))
        } catch { check("폴더 시험", false, error.localizedDescription) }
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
