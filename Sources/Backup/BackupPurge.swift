import SwiftUI
import Photos
import CryptoKit
import Network

/// 백업된 사진을 아이폰에서 지운다. 외장하드의 파일을 처음부터 끝까지 다시 읽어 원본과 똑같은 것만 지울 수 있다
@MainActor @Observable
final class PurgeEngine {
    static let shared = PurgeEngine()
    enum Phase: Equatable { case idle, checking, ready, deleting, done(Int), failed(String) }
    struct Good: Sendable { let id: String; let size: Int64; let modified: Date? }
    /// 남기는 이유 (화면에 이 차례로 보여 준다)
    enum Why: String, CaseIterable, Sendable {
        case favorite = "즐겨찾기한 사진"
        case edited = "아이폰에서 편집한 사진"
        case extra = "연사·RAW처럼 백업에 다 담기지 않는 사진"
        case missing = "외장하드에 없는 사진"
        case different = "외장하드의 파일이 원본과 다른 사진"
        case record = "메모·별점이 아직 백업되지 않은 사진"
        case error = "확인하지 못한 사진"
    }

    private(set) var phase: Phase = .idle
    private(set) var total = 0
    private(set) var checked = 0
    private(set) var good: [Good] = []
    private(set) var kept: [Why: Int] = [:]
    private(set) var problem: String?
    @ObservationIgnored private var flag = StopFlag()
    var size: Int64 { good.reduce(0) { $0 + $1.size } }
    var busy: Bool { phase == .checking || phase == .deleting }

    func reset() { if !busy { phase = .idle; good = []; kept = [:]; problem = nil } }
    func stop() { flag.stop() }

    struct Work: Sendable { let job: BackupEngine.Job; let ids: [String] }

    func check(_ work: [Work], favorites: Bool, target: BackupTarget, server: ServerConfig) {
        guard !busy else { return }
        phase = .checking; good = []; kept = [:]; checked = 0; problem = nil
        // 여러 앨범에 든 사진은 한 번만 본다
        var seen: Set<String> = []
        let list = work.map { Work(job: $0.job, ids: $0.ids.filter { seen.insert($0).inserted }) }.filter { !$0.ids.isEmpty }
        total = seen.count
        let flag = StopFlag(); self.flag = flag
        let gems = Diamonds.shared.ids, root = target.root(server)
        KeepAwake.shared.begin()
        Task {
            defer { KeepAwake.shared.end() }
            do {
                for w in list {
                    let box = try await Self.open(w.job, root: root, server: server)
                    var next = 0, streak = 0
                    try await withThrowingTaskGroup(of: Result<Good, Bad>.self) { g in
                        func add() {
                            guard next < w.ids.count, !flag.stopped else { return }
                            let id = w.ids[next]; next += 1
                            g.addTask { await Self.one(id, box: box, favorites: favorites, gems: gems, server: server, flag: flag) }
                        }
                        for _ in 0..<3 { add() }
                        while let r = try await g.next() {
                            if flag.stopped { break }
                            checked += 1
                            switch r {
                            case .success(let x): good.append(x); streak = 0
                            case .failure(let b):
                                kept[b.why, default: 0] += 1
                                if b.why == .error { problem = b.text; streak += 1 } else { streak = 0 }
                                if streak >= 6 { flag.stop(); g.cancelAll(); throw FTPError("계속 확인하지 못해서 멈췄어요. \(b.text)") }
                            }
                            add()
                        }
                        if flag.stopped { g.cancelAll() }
                    }
                    if flag.stopped { throw BackupStopped() }
                }
                phase = .ready
            } catch is BackupStopped { good = []; phase = .idle
            } catch { good = []; phase = .failed(error.localizedDescription) }
        }
    }

    /// 확인한 사진을 지운다 (iOS 확인 창이 한 번 뜬다). 취소하면 다시 고를 수 있는 상태로
    func delete(_ library: PhotoLibrary) {
        guard phase == .ready, !good.isEmpty else { return }
        phase = .deleting
        Task {
            // 확인한 뒤에 바뀐 사진은 뺀다
            let want = Dictionary(good.map { ($0.id, $0.modified) }, uniquingKeysWith: { a, _ in a })
            var ids: [String] = []
            PHAsset.fetchAssets(withLocalIdentifiers: Array(want.keys), options: nil).enumerateObjects { a, _, _ in
                if let m = want[a.localIdentifier], m == a.modificationDate { ids.append(a.localIdentifier) }
            }
            let ok = !ids.isEmpty ? await library.delete(ids: ids) : false
            phase = ok ? .done(ids.count) : .ready
        }
    }

    // MARK: 확인

    struct Bad: Error { let why: Why; var text = "" }

    /// 서버의 앨범 폴더 하나: 내용 지문 → 파일, 이름 → 기록
    struct Box: Sendable { var files: [String: RemoteItem]; var info: [String: BackupEngine.Info.Photo] }

    nonisolated private static func key(_ name: String) -> String? {
        BackupName.hash(name).map { $0 + "." + (name as NSString).pathExtension.lowercased() }
    }

    nonisolated static func open(_ j: BackupEngine.Job, root: Data, server: ServerConfig) async throws -> Box {
        try await runBlocking {
            let dir = BackupTarget.path(root, FolderRecords(server, root: root)[j.id] ?? j.path, server)
            return try FTPPool.shared.with(server, lane: .backup) { c in
                guard try c.dirExists(dir) else { return Box(files: [:], info: [:]) }
                var files: [String: RemoteItem] = [:]
                for f in try c.list(dir) {
                    let list = !f.isDirectory ? [f] : f.name == LoudnessStore.remoteFolderName ? [] : try c.list(f.pathData).filter { !$0.isDirectory }
                    for x in list { if let k = key(x.name) { files[k] = x } }
                }
                let info = BackupEngine.readInfo(c, dir)?.photos ?? []
                return Box(files: files, info: Dictionary(info.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }))
            }
        }
    }

    nonisolated static func one(_ id: String, box: Box, favorites: Bool, gems: Set<String>, server: ServerConfig, flag: StopFlag) async -> Result<Good, Bad> {
        let o = PHFetchOptions()
        o.prefetchAssetExtendedMetadata = true
        guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: o).firstObject else { return .failure(Bad(why: .error, text: "사진을 찾을 수 없어요")) }
        if a.isFavorite && !favorites { return .failure(Bad(why: .favorite)) }
        let rs = PHAssetResource.assetResources(for: a)
        let edits: Set<PHAssetResourceType> = [.adjustmentData, .fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo, .adjustmentBasePhoto, .adjustmentBaseVideo, .adjustmentBasePairedVideo]
        if a.hasAdjustments || rs.contains(where: { edits.contains($0.type) }) { return .failure(Bad(why: .edited)) }
        guard a.sourceType == .typeUserLibrary, a.canPerform(.delete), a.burstIdentifier == nil, let main = PhotoLibrary.originalResource(a),
              rs.allSatisfy({ $0.type == .pairedVideo || $0.type == main.type }), rs.filter({ $0.type == main.type }).count == 1 else { return .failure(Bad(why: .extra)) }
        do {
            // 원본의 지문을 새로 낸다 (전에 적어 둔 것을 믿지 않는다)
            let (h, n) = try await digest(main)
            let short = h.prefix(6).map { String(format: "%02x", $0) }.joined()
            guard let f = box.files[short + "." + BackupEngine.fileExt(main)] else { return .failure(Bad(why: .missing)) }
            guard f.size == n else { return .failure(Bad(why: .different)) }
            // 지우면 사라지는 것들이 기록에 똑같이 있는지
            let cap = (a.extendedMetadata.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let r = box.info[f.name], (r.caption ?? "") == cap, (r.favorite ?? false) == a.isFavorite,
                  (r.rating ?? 0) == (gems.contains(id) ? 6 : max(0, Int(a.rating.rawValue))),
                  abs((r.date ?? .distantPast).timeIntervalSince(a.creationDate ?? .distantPast)) < 2 else { return .failure(Bad(why: .record)) }
            guard try await remote(f, server, flag) == h else { return .failure(Bad(why: .different)) }
            var size = n
            if let pair = rs.first(where: { $0.type == .pairedVideo }) {
                let (ph, pn) = try await digest(pair)
                guard let m = box.files[short + "." + BackupEngine.fileExt(pair)] else { return .failure(Bad(why: .missing)) }
                guard m.size == pn, try await remote(m, server, flag) == ph else { return .failure(Bad(why: .different)) }
                size += pn
            }
            return .success(Good(id: id, size: size, modified: a.modificationDate))
        } catch { return .failure(Bad(why: .error, text: error.localizedDescription)) }
    }

    nonisolated private static func remote(_ f: RemoteItem, _ server: ServerConfig, _ flag: StopFlag) async throws -> SHA256.Digest {
        try await runBlocking { try FTPPool.shared.with(server, lane: .backup) { try FolderTidy.digest($0, f.pathData, flag) } }
    }

    private final class Sum: @unchecked Sendable { var sha = SHA256(); var n: Int64 = 0 }

    nonisolated private static func digest(_ r: PHAssetResource) async throws -> (SHA256.Digest, Int64) {
        let o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = true
        let s = Sum()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().requestData(for: r, options: o, dataReceivedHandler: { s.sha.update(data: $0); s.n += Int64($0.count) }) { e in
                if let e { cont.resume(throwing: e) } else { cont.resume() }
            }
        }
        return (s.sha.finalize(), s.n)
    }
}

/// 백업된 사진 지우기 화면
struct PurgeView: View {
    let request: BackupRequest
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [Group] = []
    @State private var off: Set<String> = []
    @State private var favorites = false
    @State private var cellular = false
    @State private var confirming = false
    private var engine: PurgeEngine { .shared }

    /// 고를 수 있는 단위: 앨범이 여럿이면 앨범, 하나면 캐릭터
    struct Group: Identifiable { let id: String; let title: String; let work: PurgeEngine.Work }

    var body: some View {
        let t = BackupTarget.load(), s = servers.servers.first { $0.id == t?.server }
        Form {
            switch engine.phase {
            case .idle, .failed: setup(t, s)
            case .checking: checking
            case .ready, .deleting: ready
            case .done(let n): done(n)
            }
        }
        .navigationTitle("백업된 사진 지우기")
        .navigationBarTitleDisplayMode(.inline)
        .task { groups = await Self.load(request) }
        .task {
            let m = NWPathMonitor()
            for await p in m { cellular = p.isExpensive }
        }
        .onAppear { engine.reset() }
        .confirmationDialog("\(engine.good.count)장을 아이폰에서 지울까요?", isPresented: $confirming, titleVisibility: .visible) {
            Button("지우기", role: .destructive) { engine.delete(library) }
            Button("취소", role: .cancel) {}
        } message: { Text("이제 외장하드의 파일이 하나뿐인 원본이 돼요. 30일 동안은 '최근 삭제된 항목'에서 되돌릴 수 있어요.") }
    }

    @ViewBuilder private func setup(_ t: BackupTarget?, _ s: ServerConfig?) -> some View {
        if case .failed(let m) = engine.phase { Section { Text(m).font(.footnote).foregroundStyle(.red) } }
        if t == nil || s == nil {
            Section { Text("먼저 외장하드에 백업해 주세요.").foregroundStyle(.secondary) }
        } else {
            let on = groups.filter { !off.contains($0.id) }
            Section {
                Button { engine.check(on.map(\.work), favorites: favorites, target: t!, server: s!) } label: {
                    Text("외장하드와 맞춰 보기 · \(on.reduce(0) { $0 + $1.work.ids.count })장").bold().frame(maxWidth: .infinity)
                }
                .disabled(on.isEmpty)
                Toggle("즐겨찾기한 사진도 지우기", isOn: $favorites)
            } footer: {
                Text("먼저 외장하드의 파일을 끝까지 다시 읽어 원본과 똑같은지 확인해요. 바로 지우지 않아요." + (cellular ? "\n지금 모바일 데이터를 쓰고 있어요. 사진 용량만큼 데이터가 들어서 집 와이파이에서 하는 걸 추천해요." : ""))
            }
            Section(request.jobs.count > 1 ? "앨범" : "캐릭터") {
                ForEach(groups) { g in
                    Toggle(isOn: Binding(get: { !off.contains(g.id) }, set: { if $0 { off.remove(g.id) } else { off.insert(g.id) } })) {
                        LabeledContent(g.title) { Text("\(g.work.ids.count)장") }
                    }
                }
            }
        }
    }

    private var checking: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("맞춰 보는 중").font(.headline)
                    Spacer()
                    Text("\(engine.checked) / \(engine.total)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                ProgressView(value: Double(engine.checked), total: Double(max(1, engine.total)))
            }
            .padding(.vertical, 4)
            Button("멈추기", role: .destructive) { engine.stop() }.frame(maxWidth: .infinity)
        } footer: { Text("아직 아무것도 지우지 않았어요.") }
    }

    @ViewBuilder private var ready: some View {
        Section {
            LabeledContent("지울 수 있는 사진") { Text("\(engine.good.count)장 · \(engine.size.formatted(.byteCount(style: .file)))").bold() }
            Button(role: .destructive) { confirming = true } label: {
                if engine.phase == .deleting { ProgressView().frame(maxWidth: .infinity) } else { Text("아이폰에서 지우기").bold().frame(maxWidth: .infinity) }
            }
            .disabled(engine.good.isEmpty || engine.phase == .deleting)
        } footer: { Text("외장하드의 파일과 원본이 완전히 똑같은 사진이에요. 다른 앨범과 보관함에서도 사라지고, iCloud 사진을 쓰면 다른 기기에서도 지워져요.") }
        if !engine.kept.isEmpty {
            Section {
                ForEach(PurgeEngine.Why.allCases.filter { engine.kept[$0] != nil }, id: \.self) { w in LabeledContent(w.rawValue) { Text("\(engine.kept[w] ?? 0)장") } }
            } header: { Text("남기는 사진") } footer: {
                let again = [PurgeEngine.Why.missing, .record].contains { engine.kept[$0] != nil }
                Text((again ? "외장하드에 없거나 메모·별점이 안 적힌 사진은 백업을 한 번 더 한 뒤 다시 해 보세요. " : "") + (engine.problem ?? ""))
            }
        }
        Section { Button("다시 고르기") { engine.reset() }.disabled(engine.phase == .deleting) }
    }

    private func done(_ n: Int) -> some View {
        Section {
            Label("\(n)장을 지웠어요", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Button { dismiss() } label: { Text("확인").bold().frame(maxWidth: .infinity) }
        } footer: { Text("용량은 사진 앱의 '최근 삭제된 항목'까지 비워야 바로 늘어나요. 지운 사진은 백업함에서 계속 볼 수 있어요.") }
    }

    private static func load(_ r: BackupRequest) async -> [Group] {
        await Task.detached {
            let labels = NAILabels.all
            var out: [Group] = []
            for j in r.jobs {
                guard let a = PhotoLibrary.album(j.id) else { continue }
                let all = BackupRestore.assetIDs(a)
                if r.jobs.count == 1, let g = NAILabels.groups(all) {
                    out += g.map { Group(id: $0.char, title: $0.char.isEmpty ? NAILabels.none : $0.char, work: .init(job: j, ids: $0.ids)) }
                } else {
                    let ids = all.filter { labels[$0] == nil }
                    if !ids.isEmpty { out.append(Group(id: j.id, title: j.title, work: .init(job: j, ids: ids))) }
                }
            }
            return out
        }.value
    }
}

struct PurgeSheet: View {
    let request: BackupRequest
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            PurgeView(request: request)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// 캐릭터 이름이 바뀐 기록: 아이폰에서 이미 지운 사진도 외장하드에서 새 이름 폴더로 따라가게
enum CharRenames {
    private static let key = "charRenames"
    private static let lock = NSLock()
    static var all: [String: String] { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }

    /// 이름표가 있는 (지금 쓰는) 이름은 옛 이름이 아니다
    static func learn(_ found: [String: String]) {
        lock.withLock {
            var m = all
            for (x, y) in found where x != y { m[x] = y; if m[y] == x { m[y] = nil } }
            for x in m.keys where NAILabels.asset(for: x) != nil { m[x] = nil }
            if m != all { UserDefaults.standard.set(m, forKey: key) }
        }
    }

    static func now(_ x: String) -> String {
        let m = all
        var c = x, n = 0
        while NAILabels.asset(for: c) == nil, let y = m[c], n < 20 { c = y; n += 1 }
        return c
    }
}
