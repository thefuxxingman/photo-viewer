#if targetEnvironment(simulator)
import SwiftUI
import Photos
import CryptoKit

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
        await naiTest(library, servers) { check($0, $1, $2) }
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
            e.start(library.backupRequest(album: a).jobs, target: t, server: s, captions: [:])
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
            BackupEngine.shared.start(library.backupRequest(album: al).jobs, target: t2, server: s, captions: [:])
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
                check("똑같은 사진 다시 하면", e.fails.isEmpty && e.uploaded == 0, "옮김 \(e.moved) \(e.fails.first ?? "")")
            }
            t.save()
        } catch { check("NAI 백업", false, error.localizedDescription) }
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
