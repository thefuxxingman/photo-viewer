import SwiftUI
import Photos

/// 외장하드의 원본을 사진 앱의 '꺼낸 사진' 폴더로 잠깐 꺼내고(다른 앱에 첨부하려고), 다 쓰면 꺼낸 것만 정리한다
@MainActor @Observable
final class BoxCheckout {
    static let shared = BoxCheckout()
    static let folderTitle = "꺼낸 사진"

    /// 꺼내면서 새로 만든 사진이 외장하드의 어느 것인지. 원래 아이폰에 있던 사진은 여기 적지 않아서 정리할 때 지워지지 않는다
    struct Out: Codable { var server: UUID; var path: [String]; var album: String?; var name: String }
    private(set) var out: [String: Out]
    private(set) var running = false
    /// 여러 프리셋을 꺼낼 때 지금 꺼내는 것
    private(set) var current = ""
    private static let key = "boxCheckout"

    private init() { out = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Out].self, from: $0) } ?? [:] }
    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(out), forKey: Self.key) }

    /// 사진 앱에서 직접 지운 것은 잊는다
    func prune() {
        guard !out.isEmpty else { return }
        var live: Set<String> = []
        PHAsset.fetchAssets(withLocalIdentifiers: Array(out.keys), options: nil).enumerateObjects { a, _, _ in live.insert(a.localIdentifier) }
        guard live.count != out.count else { return }
        out = out.filter { live.contains($0.key) }
        save()
    }

    // MARK: 꺼내기

    struct Part { let path: [String]; let items: [RemoteItem]; let box: BoxContents }

    /// 폴더 안의 사진을 모두 (안쪽 폴더까지)
    static func parts(_ dir: Data, path: [String], server: ServerConfig, depth: Int = 0) async throws -> [Part] {
        let c = try await BoxContents.load(dir, server: server)
        var r: [Part] = c.photos.isEmpty ? [] : [Part(path: path, items: c.photos, box: c)]
        guard depth < 6 else { return r }
        for f in c.folders where f.name != BoxTrash.folder { r += try await parts(f.pathData, path: path + [f.name], server: server, depth: depth + 1) }
        return r
    }

    /// 새로 꺼낸 수와, 이미 아이폰에 있어서 앨범에만 넣은 수
    func take(_ parts: [Part], server: ServerConfig, library: PhotoLibrary) async throws -> (added: Int, had: Int) {
        guard !running else { throw FTPError("이미 꺼내는 중이에요") }
        let sizes = parts.map { $0.items.reduce(Int64(0)) { $0 + ($1.size ?? 0) } }
        let need = sizes.reduce(0, +) + (sizes.max() ?? 0) + 300 << 20     // 받아 두는 임시 파일까지
        if let free = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free > 0, free < need {
            throw FTPError("아이폰에 빈 공간이 부족해요 (\(need.formatted(.byteCount(style: .file))) 필요)")
        }
        running = true
        defer { running = false; current = ""; save() }
        var added = 0, had = 0
        for p in parts where !p.items.isEmpty {
            current = parts.count > 1 ? p.path.last ?? "" : ""
            let r = try await BackupRestore.run(p.items, live: p.box.live, info: p.box.info, chars: p.box.chars, path: [Self.folderTitle, p.path.last ?? "백업"],
                                                server: server, library: library) { ids, items in
                for (id, it) in zip(ids, items) { self.out[id] = Out(server: server.id, path: p.path, album: p.path.first == BoxTrash.folder ? nil : p.box.info?.album, name: it.name) }
                Inbox.shared.ignore(ids)
                self.save()
            }
            added += r.added; had += r.had
        }
        library.refreshAlbums()
        return (added, had)
    }

    // MARK: 다 썼어요

    enum Step: Equatable { case idle, sync, check, ask, done(Int), nothing, cancelled, failed(String) }
    private(set) var step: Step = .idle

    /// 꺼낸 사진 정리: 그사이 바꾼 별점·메모를 외장하드에 적고, 똑같은 파일이 있는지 끝까지 읽어 확인한 뒤 꺼낸 것만 지운다
    /// - album: 그 앨범에 든 것만 (nil = 모두)
    func giveBack(_ album: String?, library: PhotoLibrary, servers: [ServerConfig]) async {
        guard step != .sync, step != .check, step != .ask, !running else { return }
        prune()
        var ids = Set(out.keys)
        if let a = album.flatMap(PhotoLibrary.album) { ids.formIntersection(BackupRestore.assetIDs(a)) }
        guard let t = BackupTarget.load(), let s = servers.first(where: { $0.id == t.server }) else { step = .failed("백업 서버를 찾지 못했어요"); return }
        let mine = ids.filter { out[$0]?.server == s.id }
        guard !mine.isEmpty else { step = ids.isEmpty ? .nothing : .failed("다른 서버에서 꺼낸 사진이에요. 백업할 서버를 그 서버로 바꾼 뒤 다시 해 주세요."); if ids.isEmpty { await tidy(album, library) }; return }
        step = .sync
        let root = t.root(s), gems = Diamonds.shared.ids
        var groups: [String: [String]] = [:]
        for id in mine { if let o = out[id] { groups[(o.album ?? "-") + "|" + o.path.joined(separator: "/"), default: []].append(id) } }
        var work: [PurgeEngine.Work] = []
        do {
            for (_, g) in groups {
                guard let o = out[g[0]] else { continue }
                let j = BackupEngine.Job(id: o.album ?? "-", title: o.path.last ?? "", path: o.path)
                work.append(.init(job: j, ids: g))
                try await Self.sync(g.compactMap { id in out[id].map { (id, $0.name) } }, dir: BackupTarget.path(root, FolderRecords(s, root: root)[j.id] ?? j.path, s), gems: gems, server: s)
            }
        } catch { step = .failed("외장하드에 연결하지 못했어요. PC가 켜져 있을 때 다시 눌러 주세요. (\(error.localizedDescription))"); return }
        step = .check
        let e = PurgeEngine.shared
        e.reset()
        e.check(work, favorites: true, target: t, server: s)
        while e.busy { try? await Task.sleep(for: .milliseconds(100)) }
        if case .failed(let m) = e.phase { step = .failed(m); return }
        guard e.phase == .ready else { step = .cancelled; return }
        guard !e.good.isEmpty else { step = .done(0); return }
        step = .ask
        let gone = e.good.map(\.id)
        #if targetEnvironment(simulator)
        let ok = Self.fakeDelete ? true : await library.delete(ids: gone)
        #else
        let ok = await library.delete(ids: gone)
        #endif
        guard ok else { step = .cancelled; return }
        for id in gone { out[id] = nil }
        save()
        await tidy(album, library)
        step = .done(gone.count)
    }

    #if targetEnvironment(simulator)
    static var fakeDelete = false      // 시험: iOS 확인 창 없이 지운 셈 친다
    #endif

    func reset() { if step != .sync, step != .check, step != .ask { step = .idle } }

    /// 꺼낸 앨범에 남은 이름표와, 원래 아이폰에 있던 사진을 앨범에서만 뺀다 (사진은 지우지 않는다)
    private func tidy(_ album: String?, _ library: PhotoLibrary) async {
        library.refreshAlbums()
        for a in library.folders.first(where: { $0.title == Self.folderTitle })?.allAlbums ?? [] where album == nil || a.localIdentifier == album {
            let left = PHAsset.fetchAssets(in: a, options: nil)
            guard left.count > 0, !BackupRestore.assetIDs(a).contains(where: { out[$0] != nil }) else { continue }
            try? await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a)?.removeAssets(left) }
        }
        library.refreshAlbums()
    }

    /// 아이폰에서 바꾼 별점·하트·메모를 외장하드의 기록에 적는다
    nonisolated static func sync(_ list: [(id: String, name: String)], dir: Data, gems: Set<String>, server: ServerConfig) async throws {
        let names = Dictionary(list.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let o = PHFetchOptions(); o.prefetchAssetExtendedMetadata = true
        var now: [String: BoxMark] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: list.map(\.id), options: o).enumerateObjects { a, _, _ in
            guard let n = names[a.localIdentifier] else { return }
            now[n] = BoxMark(rating: gems.contains(a.localIdentifier) ? 6 : max(0, Int(a.rating.rawValue)), favorite: a.isFavorite,
                             caption: (a.extendedMetadata.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let marks = now
        let info = try await runBlocking { try FTPPool.shared.with(server, lane: .backup) { c -> BackupEngine.Info? in
            guard try c.dirExists(dir) else { return nil }
            return BackupEngine.readInfo(c, dir)
        } }
        let differs = info?.photos.contains { p in marks[p.name].map { $0 != BoxMark(rating: p.rating ?? 0, favorite: p.favorite ?? false, caption: p.caption ?? "") } ?? false }
        guard differs == true else { return }
        try await BackupEngine.editInfo(dir, server: server) { i in
            for k in i.photos.indices {
                guard let m = marks[i.photos[k].name] else { continue }
                i.photos[k].rating = m.rating > 0 ? m.rating : nil
                i.photos[k].favorite = m.favorite ? true : nil
                i.photos[k].caption = m.caption.isEmpty ? nil : m.caption
            }
        }
    }
}

/// '다 썼어요' 화면: 열면 바로 확인을 시작하고, iOS 확인 창 한 번이면 끝난다
struct GiveBackSheet: View {
    let album: String?
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var servers: ServerStore
    @Environment(\.dismiss) private var dismiss
    private var co: BoxCheckout { .shared }
    private var engine: PurgeEngine { .shared }

    var body: some View {
        NavigationStack {
            Form {
                switch co.step {
                case .idle, .sync: line("바꾼 별점과 메모를 외장하드에 적는 중")
                case .check:
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack { Text("외장하드와 맞춰 보는 중").font(.headline); Spacer(); Text("\(engine.checked) / \(engine.total)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                            ProgressView(value: Double(engine.checked), total: Double(max(1, engine.total)))
                        }
                        .padding(.vertical, 4)
                        Button("멈추기", role: .destructive) { engine.stop() }.frame(maxWidth: .infinity)
                    }
                case .ask: line("iOS 확인 창에서 삭제를 눌러 주세요")
                case .nothing: end("꺼낸 사진이 없어요", "")
                case .cancelled: end("정리하지 않았어요", "꺼낸 사진은 그대로 있어요.", again: true)
                case .failed(let m): end("정리하지 못했어요", m, again: true)
                case .done(let n):
                    end(n > 0 ? "\(n)장을 정리했어요" : "정리할 수 있는 사진이 없어요", n > 0 ? "지운 사진은 30일 동안 '최근 삭제된 항목'에 있어요." : "")
                    if !engine.kept.isEmpty {
                        Section("남긴 사진") { ForEach(PurgeEngine.Why.allCases.filter { engine.kept[$0] != nil }, id: \.self) { w in LabeledContent(w.rawValue) { Text("\(engine.kept[w] ?? 0)장") } } }
                    }
                }
            }
            .navigationTitle("꺼낸 사진 정리")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() } } }
        }
        .presentationDetents([.medium])
        .task { co.reset(); await co.giveBack(album, library: library, servers: servers.servers) }
        .onDisappear { co.reset() }
    }

    private func line(_ s: String) -> some View { Section { HStack(spacing: 12) { ProgressView(); Text(s) } } }

    private func end(_ title: String, _ more: String, again: Bool = false) -> some View {
        Section {
            Text(title).font(.headline)
            if again { Button("다시 하기") { Task { co.reset(); await co.giveBack(album, library: library, servers: servers.servers) } } }
            Button { dismiss() } label: { Text("확인").bold().frame(maxWidth: .infinity) }
        } footer: { Text(more) }
    }
}
