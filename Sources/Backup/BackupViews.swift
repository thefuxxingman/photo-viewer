import SwiftUI
import Photos
import LocalAuthentication

// MARK: - 백업 창

struct BackupRequest: Identifiable {
    let id = UUID()
    let title: String
    let jobs: [BackupEngine.Job]
    /// 아이폰의 모든 앨범 (제목이 바뀐 앨범의 옛 폴더를 찾을 때)
    let all: [BackupEngine.Job]
}

struct BackupSheet: View {
    let request: BackupRequest
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var target = BackupTarget.load()
    @State private var count: Int?
    private var engine: BackupEngine { .shared }

    private var server: ServerConfig? { servers.servers.first { $0.id == target?.server } }

    var body: some View {
        NavigationStack {
            Form {
                if engine.phase == .idle { setup } else { status }
            }
            .navigationTitle("외장하드에 백업")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(engine.isRunning ? "숨기기" : "닫기") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            engine.reset()
            if server == nil { target = servers.servers.first.map { BackupTarget(server: $0.id) } }
        }
        .task {
            let ids = request.jobs.map(\.id)
            // 이름표는 백업하지 않으므로 세지 않는다
            count = await Task.detached {
                let labels = NAILabels.all
                return ids.reduce(0) { n, id in
                    guard let a = PhotoLibrary.album(id) else { return n }
                    var k = 0
                    PHAsset.fetchAssets(in: a, options: nil).enumerateObjects { x, _, _ in if labels[x.localIdentifier] == nil { k += 1 } }
                    return n + k
                }
            }.value
        }
    }

    @ViewBuilder private var setup: some View {
        Section {
            LabeledContent(request.title) {
                Text((request.jobs.count > 1 ? "앨범 \(request.jobs.count)개 · " : "") + (count.map { "\($0)장" } ?? "세는 중"))
            }
        }
        if servers.servers.isEmpty {
            Section { Text("먼저 FTP 화면에서 백업할 서버를 추가해 주세요.").foregroundStyle(.secondary) }
        } else {
            Section {
                Picker("서버", selection: Binding(get: { target?.server ?? servers.servers[0].id }, set: { target = BackupTarget(server: $0, folder: target?.folder ?? "") })) {
                    ForEach(servers.servers) { Text($0.displayTitle).tag($0.id) }
                }
                TextField("서버 안의 폴더 (비우면 처음 폴더)", text: Binding(get: { target?.folder ?? "" }, set: { target?.folder = $0 }))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: { Text("백업할 곳") } footer: {
                Text("원본 파일을 앨범 모양 그대로 올리고, 이미 있는 사진은 건너뛰어요. 앨범 이름이 바뀌었으면 외장하드의 폴더도 맞춰요.")
            }
            Section {
                Button {
                    guard let target, let server else { return }
                    target.save()
                    engine.start(request.jobs, all: request.all, target: target, server: server, captions: library.captions)
                } label: { Text("백업 시작").bold().frame(maxWidth: .infinity) }
                .disabled(server == nil || count == 0)
            }
        }
    }

    @ViewBuilder private var status: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(headline).font(.headline)
                    Spacer()
                    Text("\(engine.checked) / \(engine.total)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                ProgressView(value: Double(engine.checked), total: Double(max(1, engine.total)))
                Text("새로 올림 \(engine.uploaded)장 · \(engine.bytes.formatted(.byteCount(style: .file)))")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                if engine.moved > 0 { Text("캐릭터 폴더로 옮김 \(engine.moved)장").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                if engine.isRunning, !engine.current.isEmpty { Text(engine.current).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                if case .failed(let m) = engine.phase { Text(m).font(.footnote).foregroundStyle(.red) }
            }
            .padding(.vertical, 4)
        } footer: {
            if engine.isRunning { Text("화면을 끄거나 다른 앱을 써도 계속돼요. 앱을 완전히 끄면 멈추지만, 다시 누르면 이어서 올려요.") }
        }
        if !engine.isRunning, let q = engine.asks.first {
            Section {
                Text("'\(q.path.last ?? "")' 폴더를 '\(q.album.title)' 앨범 폴더로 합칠까요?").font(.subheadline.weight(.semibold))
                Button("합치기") { engine.answer(q, merge: true) }
                Button("그대로 두기") { engine.answer(q, merge: false) }
            } header: { Text(engine.asks.count > 1 ? "확인이 필요한 옛 폴더 \(engine.asks.count)개" : "확인이 필요한 옛 폴더") } footer: {
                Text("이 폴더의 파일 \(q.total)개 중 \(q.same)개가 그 앨범에 있는 사진과 똑같아요. 합치면 똑같은 파일은 하나만 남고 나머지는 모두 옮겨져요.")
            }
        }
        if !engine.notes.isEmpty {
            Section("정리한 폴더") {
                ForEach(Array(engine.notes.enumerated()), id: \.offset) { Text($1).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        if !engine.fails.isEmpty {
            Section("올리지 못한 것 \(engine.fails.count)개") {
                ForEach(Array(engine.fails.prefix(10).enumerated()), id: \.offset) { Text($1).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        Section {
            if engine.isRunning {
                Button("멈추기", role: .destructive) { engine.stop() }.frame(maxWidth: .infinity)
            } else {
                Button { dismiss() } label: { Text("확인").bold().frame(maxWidth: .infinity) }
                if engine.phase == .done { NavigationLink("백업된 사진을 아이폰에서 지우기") { PurgeView(request: request) } }
            }
        }
    }

    private var headline: String {
        switch engine.phase {
        case .idle, .running: "백업 중"
        case .done: engine.fails.isEmpty ? (engine.uploaded + engine.moved + engine.notes.count == 0 ? "모두 백업돼 있어요" : "백업 완료") : "일부를 올리지 못했어요"
        case .stopped: "멈췄어요"
        case .failed: "백업 실패"
        }
    }
}

/// 백업 중이면 진행률을 보여 주는 버튼
struct BackupButton: View {
    let action: () -> Void
    private var engine: BackupEngine { .shared }
    var body: some View {
        Button(action: action) {
            if engine.isRunning {
                ProgressView(value: Double(engine.checked), total: Double(max(1, engine.total))).progressViewStyle(.circular)
            } else {
                Image(systemName: "externaldrive.badge.plus")
            }
        }
        .accessibilityLabel("외장하드에 백업")
    }
}

// MARK: - 백업함

/// 외장하드의 백업본을 보고, 골라서 공유(공유 앨범에 추가)하거나 갤러리로 불러온다
struct BackupBoxScreen: View {
    @State var route: [BoxRoute] = []
    @EnvironmentObject private var servers: ServerStore
    @Environment(\.dismiss) private var dismiss
    @State private var unlocked = false

    var body: some View {
        let t = BackupTarget.load()
        let s = servers.servers.first { $0.id == t?.server }
        NavigationStack(path: $route) {
            Group {
                if let t, let s {
                    if unlocked || !ServerLock.needsUnlock(s) {
                        BoxFolderView(server: s, dir: t.root(s), path: [])
                    } else {
                        ContentUnavailableView {
                            Label("잠긴 서버", systemImage: "lock.fill")
                        } actions: { Button("잠금 풀기") { unlock(s) } }
                        .onAppear { unlock(s) }
                    }
                } else {
                    ContentUnavailableView("아직 백업이 없어요", systemImage: "archivebox",
                                           description: Text("앨범이나 폴더를 꾹 눌러 '외장하드에 백업'을 해 보세요."))
                }
            }
            .navigationDestination(for: BoxRoute.self) { r in
                if let s { BoxFolderView(server: s, dir: r.dir, path: r.path) }
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { if t == nil || s == nil { Button("닫기") { dismiss() } } } }
        }
        // 뒤로 쓸어 첫 화면에 오면 바탕이 투명해져 뒤의 앨범 화면이 비치는 일이 있어, 바탕을 직접 칠한다
        .background(Color(.systemBackground).ignoresSafeArea())
        .presentationBackground(Color(.systemBackground))
        .environment(\.closeBox, { dismiss() })
        #if targetEnvironment(simulator)
        .task {
            // 안쪽 폴더 → 사진 보기 → 닫기 → 첫 화면까지 돌아와 보기
            guard ProcessInfo.processInfo.arguments.contains("demoBoxPop"), let t, let s else { return }
            let p = ["NAI Studio 프리셋"]
            try? await Task.sleep(for: .seconds(1))
            route = [BoxRoute(dir: BackupTarget.path(t.root(s), p, s), path: p)]
            try? await Task.sleep(for: .seconds(3))
            route = []
        }
        #endif
    }

    private func unlock(_ s: ServerConfig) {
        LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "\(s.displayTitle) 열기") { ok, _ in
            if ok { DispatchQueue.main.async { ServerLock.passed(s); unlocked = true } }
        }
    }
}

struct BoxRoute: Hashable { let dir: Data; let path: [String] }

private struct CloseBoxKey: EnvironmentKey { static let defaultValue: () -> Void = {} }
extension EnvironmentValues {
    var closeBox: () -> Void { get { self[CloseBoxKey.self] } set { self[CloseBoxKey.self] = newValue } }
}

/// 폴더 하나의 내용: 사진과, 라이브 포토의 짝 영상(목록에는 숨김)
struct BoxContents {
    struct Group: Identifiable { let title: String; var photos: [RemoteItem]; var id: String { title } }
    var folders: [RemoteItem] = []
    /// 캐릭터별 묶음 (나누지 않는 앨범은 제목 없는 묶음 하나)
    var groups: [Group] = []
    var live: [String: RemoteItem] = [:]
    var info: BackupEngine.Info?
    /// 파일 이름 → 캐릭터
    var chars: [String: String] = [:]
    var byChar: Bool { info?.byChar == true }
    var photos: [RemoteItem] { groups.flatMap(\.photos) }
    var isEmpty: Bool { folders.isEmpty && groups.isEmpty }

    init() {}

    /// - inner: 캐릭터 폴더 이름 → 그 안의 파일들
    init(_ all: [RemoteItem], info: BackupEngine.Info?, inner: [String: [RemoteItem]] = [:]) {
        self.info = info
        let grouped = info?.byChar == true
        let dirs = all.filter { $0.isDirectory && $0.name != LoudnessStore.remoteFolderName }
        if !grouped { folders = dirs.sorted { if ($0.name == BoxTrash.folder) != ($1.name == BoxTrash.folder) { return $1.name == BoxTrash.folder }; return $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
        let files = (all + inner.values.joined()).filter { !$0.isDirectory && ($0.kind == .image || $0.kind == .video) }
        let images = Set(files.filter { $0.kind == .image }.map(\.baseName))
        for f in files where f.kind == .video && images.contains(f.baseName) { live[f.baseName] = f }
        let shown = files.filter { live[$0.baseName] != $0 }
        guard !shown.isEmpty else { return }
        guard grouped, let info else {
            groups = [Group(title: "", photos: shown.sorted { $0.name > $1.name })]    // 최신이 위로 (이름이 날짜로 시작한다)
            return
        }
        // 앨범에서의 순서대로, 캐릭터마다 한 묶음
        let by = Dictionary(shown.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var order: [String] = [], out: [String: [RemoteItem]] = [:], used: Set<String> = []
        func add(_ c: String, _ i: RemoteItem) { if out[c] == nil { order.append(c) }; out[c, default: []].append(i); used.insert(i.name) }
        for p in info.photos { if let i = by[p.name], !used.contains(i.name) { chars[p.name] = p.char; add(p.char ?? "", i) } }
        // 기록에 없는 파일 (PC에서 직접 넣은 것 등): 들어 있는 폴더 이름으로
        for (d, list) in inner { for i in list where by[i.name] == i && !used.contains(i.name) { add(order.first { BackupName.folder($0) == d } ?? d, i) } }
        for i in shown.sorted(by: { $0.name < $1.name }) where !used.contains(i.name) { add("", i) }
        if let k = order.firstIndex(of: "") { order.append(order.remove(at: k)) }
        groups = order.map { Group(title: $0.isEmpty ? NAILabels.none : $0, photos: out[$0] ?? []) }
    }

    func without(_ ids: Set<Data>) -> BoxContents { keeping { !ids.contains($0.id) } }
    /// 순서와 묶음은 그대로 두고 맞는 것만 남긴다 (빈 묶음은 뺀다)
    func keeping(_ ok: (RemoteItem) -> Bool) -> BoxContents {
        var c = self
        c.groups = groups.compactMap { g in
            let p = g.photos.filter(ok)
            return p.isEmpty ? nil : Group(title: g.title, photos: p)
        }
        return c
    }

    /// 앨범 기록만으로 바로 만든다 (캐릭터 폴더를 하나씩 열어 보지 않아 빠르다)
    static func quick(_ dir: Data, server: ServerConfig, lane: FTPPool.Lane = .interactive) async throws -> (BoxContents, [RemoteItem]) {
        try await runBlocking {
            try FTPPool.shared.with(server, lane: lane) { c in
                let all = try c.list(dir)
                let info = BackupEngine.readInfo(c, dir)
                guard let info, info.byChar == true else { return (BoxContents(all, info: info), []) }
                let dirs = all.filter { $0.isDirectory && $0.name != LoudnessStore.remoteFolderName }
                let names = Set(dirs.map(\.name))
                var inner: [String: [RemoteItem]] = [:]
                for p in info.photos {
                    guard let f = p.folder, names.contains(f) else { continue }
                    let path = RemoteItem.childPath(parent: RemoteItem.childPath(parent: dir, nameBytes: Data(f.utf8)), nameBytes: Data(p.name.utf8))
                    inner[f, default: []].append(RemoteItem(name: p.name, pathData: path, isDirectory: false, size: p.size, modified: nil))
                }
                return (BoxContents(all, info: info, inner: inner), all)
            }
        }
    }

    /// 실제로 있는 파일로 확인해서 만든다
    static func load(_ dir: Data, server: ServerConfig) async throws -> BoxContents {
        let (q, all) = try await quick(dir, server: server)
        guard q.byChar else { return q }
        return try await q.verified(all, server: server)
    }

    func verified(_ all: [RemoteItem], server: ServerConfig) async throws -> BoxContents {
        let dirs = all.filter { $0.isDirectory && $0.name != LoudnessStore.remoteFolderName }
        var inner: [String: [RemoteItem]] = [:]
        try await withThrowingTaskGroup(of: (String, [RemoteItem]).self) { g in
            for d in dirs {
                g.addTask { (d.name, try await runBlocking { try FTPPool.shared.with(server, lane: .backup) { try $0.list(d.pathData) } }) }
            }
            for try await (n, l) in g { inner[n] = l.filter { !$0.isDirectory && !$0.name.hasSuffix(BackupName.partSuffix) } }
        }
        return BoxContents(all, info: info, inner: inner)
    }
}

private struct BoxFolderView: View {
    let server: ServerConfig
    let dir: Data
    let path: [String]
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.closeBox) private var close
    @State private var box = BoxContents()
    @State private var loading = true
    @State private var error: String?
    @State private var selecting = false
    @State private var selected: Set<Data> = []
    /// 이 기기에도 있는 사진: 내용 지문 → 아이폰 사진
    @State private var onPhone: [String: [String]] = [:]
    @State private var trashing: [RemoteItem]?
    @State private var filter = ViewPrefs()
    @State private var filterShown = false
    @State private var playing: Playing?
    @State private var folderPicks: Set<Data> = []
    @State private var asking: [BoxCheckout.Part]?      // 꺼내기 전에 물어볼 것
    @State private var giving = false
    private var co: BoxCheckout { .shared }
    /// 폴더만 있는 화면(프리셋 목록 등)에서는 폴더를 고른다
    private var picksFolders: Bool { box.photos.isEmpty && !box.folders.isEmpty }
    struct Playing: Identifiable { let id = UUID(); let media: [RunMedia] }
    /// 필터로 거른 내용. 캐릭터 구분과 순서는 그대로다
    private var shown: BoxContents {
        guard filter.filter.isActive else { return box }
        return box.keeping { BoxFilter.match($0, marks.mark(place, $0.name), filter.filter) }
    }
    /// 고른 것 중 움짤·동영상 (화면 순서대로)
    private var playable: [RemoteItem] {
        shown.photos.filter { selected.contains($0.id) && ($0.kind == .video ? $0.isNativePlayable : ["GIF", "WEBP"].contains(BoxFilter.label($0))) }
    }
    @State private var working = false
    private var place: BoxPlace { BoxPlace(server: server, dir: dir) }
    private var inTrash: Bool { path.first == BoxTrash.folder }
    private var marks: BoxMarks { .shared }
    @State private var viewing: RemoteItem?
    @State private var sharing: ShareFiles?
    @State private var notice: String?
    @State private var problem: String?
    private var fetch: BackupFetch { .shared }

    struct ShareFiles: Identifiable { let id = UUID(); let urls: [URL] }

    private func cell(_ p: RemoteItem) -> some View {
        BoxPhotoCell(item: p, server: server, mark: marks.mark(place, p.name), selected: selecting ? selected.contains(p.id) : nil,
                     onPhone: BackupName.hash(p.name).map { onPhone[$0] != nil } ?? false)
            .onTapGesture {
                if selecting { if selected.remove(p.id) == nil { selected.insert(p.id) } } else { viewing = p }
            }
            .contextMenu { if !selecting { menu([p]) } }
    }

    /// 한 장(길게 누르기)과 여러 장(고르고 더 보기)이 함께 쓰는 메뉴
    @ViewBuilder private func menu(_ items: [RemoteItem]) -> some View {
        if items.count == 1, !selecting { Button("선택", systemImage: "checkmark.circle") { selecting = true; selected = Set(items.map(\.id)) } }
        let fav = !items.isEmpty && items.allSatisfy { marks.mark(place, $0.name).favorite }
        Button(fav ? "즐겨찾기 해제" : "즐겨찾기에 추가", systemImage: fav ? "heart.slash" : "heart") { set(items, BoxEdit(favorite: !fav)) }
        Menu("별점", systemImage: "star") {
            Button("💎") { set(items, BoxEdit(rating: 6)) }
            ForEach([5, 4, 3, 2, 1], id: \.self) { n in Button(String(repeating: "★", count: n)) { set(items, BoxEdit(rating: n)) } }
            Button("별점 지우기", systemImage: "star.slash") { set(items, BoxEdit(rating: 0)) }
        }
        if !selecting {
            Button("꺼내기", systemImage: "tray.and.arrow.up") { Task { await take([.init(path: path, items: items, box: box)]) } }
            Button("공유", systemImage: "square.and.arrow.up") { Task { await share(items, box) } }
        }
        Button("원래 앨범으로 불러오기", systemImage: "square.and.arrow.down") { Task { await restore(items, box, dir: dir, path: path) } }
        if inTrash { Button("되돌리기", systemImage: "arrow.uturn.backward") { Task { await moveAway(items) } } }
        else { Button("휴지통으로 옮기기", systemImage: "trash", role: .destructive) { trashing = items } }
    }

    private func set(_ items: [RemoteItem], _ e: BoxEdit) { marks.set(items, in: place, e, phone: onPhone, library: library) }

    /// 캐릭터 제목 줄: 이름을 누르면 다른 캐릭터로 바로 가기, 오른쪽은 이 캐릭터 모두 선택
    private func header(_ g: BoxContents.Group, _ proxy: ScrollViewProxy) -> some View {
        let ids = Set(g.photos.map(\.id)), all = selecting && ids.isSubset(of: selected)
        return CharHeader(char: g.title, count: g.photos.count, images: { n in
            var out: [CGImage] = []
            for p in CharColors.spread(g.photos.filter { $0.kind == .image }, min(n, 9)) {
                if let c = await BoxThumbLoader.load(p, server: server)?.cgImage { out.append(c) }
            }
            return out
        }) {
            Button("\(g.title) 꺼내기 · \(g.photos.count)장", systemImage: "tray.and.arrow.up") { Task { await take([.init(path: path, items: g.photos, box: box)]) } }
            Divider()
            ForEach(shown.groups) { x in
                Button("\(x.title) · \(x.photos.count)장") { if let f = x.photos.first { withAnimation { proxy.scrollTo(f.id, anchor: .center) } } }
            }
        } trailing: {
            CharHeaderButton(title: all ? "해제" : "모두 선택") {
                selecting = true
                if all { selected.subtract(ids) } else { selected.formUnion(ids) }
            }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            if path.isEmpty, !co.out.isEmpty {
                HStack {
                    Label("꺼낸 사진 \(co.out.count)장", systemImage: "tray.and.arrow.up").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("다 썼어요") { giving = true }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.small)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 16))
                .padding([.horizontal, .top])
            }
            if let error {
                VStack(spacing: 10) {
                    Label("불러오기 실패", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                    Button("다시 시도") { Task { await load() } }
                }
                .padding(30)
            }
            if !box.folders.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 20) {
                    ForEach(box.folders) { f in
                        folderCell(f)
                            .buttonStyle(.plain)
                            .contextMenu {
                                if f.name != BoxTrash.folder { Button("모두 꺼내기", systemImage: "tray.and.arrow.up") { Task { await askTake([f]) } } }
                                Button("모두 공유", systemImage: "square.and.arrow.up") { Task { await whole(f) { await share($0.photos, $0) } } }
                                Button("모두 원래 앨범으로 불러오기", systemImage: "square.and.arrow.down") {
                                    Task { await whole(f) { await restore($0.photos, $0, dir: f.pathData, path: path + [f.name]) } }
                                }
                            }
                    }
                }
                .padding()
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2, pinnedViews: [.sectionHeaders]) {
                ForEach(shown.groups) { g in
                    Section {
                        ForEach(g.photos) { cell($0) }
                    } header: {
                        if !g.title.isEmpty { header(g, proxy) }
                    }
                }
            }
        }
        }
        .overlay {
            if loading { ProgressView() }
            else if error == nil && box.isEmpty { ContentUnavailableView("비어 있어요", systemImage: "archivebox") }
            else if !box.photos.isEmpty && shown.photos.isEmpty {
                ContentUnavailableView { Label("조건에 맞는 사진이 없어요", systemImage: "line.3.horizontal.decrease") } actions: { Button("필터 해제") { filter.filter = GridFilter() } }
            }
        }
        .overlay { if fetch.running, viewing == nil { progress } }
        .overlay { if working { ProgressView(asking == nil && picksFolders ? "살펴보는 중" : "옮기는 중").padding(24).background(.regularMaterial, in: .rect(cornerRadius: 20)) } }
        .overlay(alignment: .top) {
            let n = marks.waiting(place)
            if n > 0 {
                Text("외장하드에 연결되면 바꾼 내용 \(n)개를 저장할게요").font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8).glassEffect(.regular, in: .capsule).padding(.top, 6)
            }
        }
        .confirmationDialog("\(trashing?.count ?? 0)장을 외장하드의 휴지통으로 옮길까요?", isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } }), titleVisibility: .visible) {
            Button("휴지통으로 옮기기", role: .destructive) { if let t = trashing { Task { await moveAway(t) } } }
            Button("취소", role: .cancel) {}
        } message: {
            let n = (trashing ?? []).filter { BackupName.hash($0.name).map { onPhone[$0] != nil } ?? false }.count
            Text("지우지 않고 '휴지통' 폴더로 옮겨서 되돌릴 수 있어요." + (n > 0 ? " 이 중 \(n)장은 아이폰에도 있어서 다음 백업 때 다시 올라가요." : ""))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
        .containerBackground(Color(.systemBackground), for: .navigation)
        .navigationTitle(selecting ? (picksFolders ? "\(folderPicks.count)개 선택" : "\(selected.count)장 선택") : path.last.map(BoxTrash.title) ?? "백업함")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if path.isEmpty { ToolbarItem(placement: .cancellationAction) { Button("닫기") { close() } } }
            if picksFolders {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if selecting {
                        let ids = Set(box.folders.filter { $0.name != BoxTrash.folder }.map(\.id)), all = !ids.isEmpty && ids.isSubset(of: folderPicks)
                        Button(all ? "전체 해제" : "전체 선택") { folderPicks = all ? [] : ids }
                    }
                    Button(selecting ? "완료" : "선택") { selecting.toggle(); folderPicks = [] }
                }
            }
            if !box.photos.isEmpty {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if selecting {
                        let ids = Set(shown.photos.map(\.id)), all = !ids.isEmpty && ids.isSubset(of: selected)
                        Button(all ? "전체 해제" : "전체 선택") { selected = all ? [] : ids }
                    } else {
                        Button { filterShown = true } label: {
                            Image(systemName: filter.filter.isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                        }
                        .accessibilityLabel("필터")
                    }
                    Button(selecting ? "완료" : "선택") { selecting.toggle(); selected = [] }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { if selecting { if picksFolders { folderActions } else { actions } } }
        .sheet(isPresented: $giving) { GiveBackSheet(album: nil) }
        .confirmationDialog(askTitle, isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), titleVisibility: .visible) {
            Button("꺼내기") { if let a = asking { Task { await take(a) } } }
            Button("취소", role: .cancel) {}
        } message: { Text("사진 앱의 '꺼낸 사진' 폴더에 원본을 넣어요. 다 쓴 뒤 '다 썼어요'를 누르면 꺼낸 것만 정리돼요.") }
        .onChange(of: filter) { selected.formIntersection(shown.photos.map(\.id)) }
        .sheet(isPresented: $filterShown) {
            FilterPanel(prefs: $filter, resultCount: shown.photos.count, showUnalbumed: false, filterOnly: true, media: [.photo, .video, .animated]).environmentObject(library)
        }
        .fullScreenCover(item: $playing) { ContinuousPlayerView(media: $0.media) }
        .task {
            if box.isEmpty { await load() }
            #if targetEnvironment(simulator)
            let args = ProcessInfo.processInfo.arguments
            if args.contains("demoBoxPick") { selecting = true; selected = Set(box.photos.prefix(1).map(\.id)) }
            if args.contains("demoBoxFilter") { filter.filter.ratings = [4, 6]; selecting = true; selected = Set(box.photos.map(\.id)) }
            if args.contains("demoBoxView") || args.contains("demoBoxVideo") {
                viewing = args.contains("demoBoxVideo") ? box.photos.first { $0.kind == .video } : box.photos.first
            }
            #endif
        }
        .refreshable { await load() }
        .fullScreenCover(item: $viewing) { v in
            BoxViewer(items: shown.photos, start: v, place: place, phone: onPhone, chars: box.chars, inTrash: inTrash,
                      onRestore: { it in
                          do {
                              let r = try await co.take([.init(path: path, items: [it], box: box)], server: server, library: library)
                              await readMarks()
                              return r.added == 0 ? "이미 아이폰에 있어서 '꺼낸 사진' 앨범에만 넣었어요" : "'꺼낸 사진' 앨범에 넣었어요"
                          } catch { return error.localizedDescription }
                      },
                      onMove: { await transfer([$0]) })
                .environmentObject(library)
        }
        .sheet(item: $sharing) { ShareSheet(urls: $0.urls).presentationDetents([.medium, .large]) }
        .alert(notice ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) { Button("확인", role: .cancel) {} }
        .alert("오류", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) { Button("확인", role: .cancel) {} } message: { Text(problem ?? "") }
    }

    private var actions: some View {
        let items = box.photos.filter { selected.contains($0.id) }
        let play = playable
        return VStack(spacing: 10) {
            if !play.isEmpty {
                Button { playing = Playing(media: play.map { .remote($0, server) }) } label: {
                    Label("연속 재생 · \(play.count)개", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            HStack(spacing: 12) {
            // 다른 앱에 원본으로 첨부하려면 꺼내기가 맞다 (공유 앨범은 JPEG로 줄어든다)
            Button { Task { await take([.init(path: path, items: items, box: box)]) } } label: { Label("꺼내기", systemImage: "tray.and.arrow.up").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
            Button { Task { await share(items, box) } } label: { Label("공유", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
            Menu { menu(items) } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
                .buttonStyle(.bordered)
            }
        }
        .controlSize(.large)
        .disabled(items.isEmpty || fetch.running || working || co.running)
        .padding(.horizontal).padding(.vertical, 10)
        .background(.bar)
    }

    private var progress: some View {
        VStack(spacing: 12) {
            Text(co.current.isEmpty ? "외장하드에서 받는 중" : "'\(co.current)' 꺼내는 중").font(.headline).lineLimit(1)
            ProgressView(value: Double(fetch.done), total: Double(max(1, fetch.total))).frame(width: 200)
            Text("\(fetch.done) / \(fetch.total)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            Button("멈추기") { fetch.stop() }
        }
        .padding(24)
        .background(.regularMaterial, in: .rect(cornerRadius: 20))
        .shadow(radius: 12)
    }

    @ViewBuilder private func folderCell(_ f: RemoteItem) -> some View {
        if selecting {
            let on = folderPicks.contains(f.id), can = f.name != BoxTrash.folder
            Button { if can { if on { folderPicks.remove(f.id) } else { folderPicks.insert(f.id) } } } label: {
                BoxFolderCell(folder: f, server: server).opacity(can ? 1 : 0.4)
                    .overlay(alignment: .topTrailing) {
                        if can {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title2).symbolRenderingMode(.palette)
                                .foregroundStyle(.white, on ? Color.accentColor : .black.opacity(0.3)).padding(8)
                        }
                    }
            }
        } else {
            NavigationLink(value: BoxRoute(dir: f.pathData, path: path + [f.name])) { BoxFolderCell(folder: f, server: server) }
        }
    }

    private var folderActions: some View {
        Button { Task { await askTake(box.folders.filter { folderPicks.contains($0.id) }) } } label: {
            Label(folderPicks.isEmpty ? "꺼내기" : "\(folderPicks.count)개 꺼내기", systemImage: "tray.and.arrow.up").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .disabled(folderPicks.isEmpty || fetch.running || working || co.running)
        .padding(.horizontal).padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: 동작

    private var askTitle: String {
        let all = (asking ?? []).flatMap(\.items)
        return "\(all.count)장 · \(formatSize(all.reduce(Int64(0)) { $0 + ($1.size ?? 0) }))를 꺼낼까요?"
    }

    /// 폴더째 꺼내기: 몇 장이고 얼마나 큰지 먼저 보여 준다
    private func askTake(_ folders: [RemoteItem]) async {
        working = true
        defer { working = false }
        do {
            var parts: [BoxCheckout.Part] = []
            for f in folders { parts += try await BoxCheckout.parts(f.pathData, path: path + [f.name], server: server) }
            if parts.isEmpty { problem = "꺼낼 사진이 없어요" } else { asking = parts }
        } catch { problem = error.localizedDescription }
    }

    private func take(_ parts: [BoxCheckout.Part]) async {
        do {
            let r = try await co.take(parts, server: server, library: library)
            notice = "사진 앱의 '꺼낸 사진' 폴더에 넣었어요 (\(r.added + r.had)장)" + (r.had > 0 ? "\n\(r.had)장은 이미 아이폰에 있어서 앨범에만 넣었어요." : "")
            selecting = false; selected = []; folderPicks = []
            await readMarks()
        } catch is BackupStopped { if !co.out.isEmpty { notice = "멈췄어요. 이미 꺼낸 사진은 '다 썼어요'로 정리할 수 있어요." } } catch { problem = error.localizedDescription }
    }

    private func load() async {
        co.prune()
        loading = true; error = nil
        do {
            let (q, all) = try await BoxContents.quick(dir, server: server)
            box = q
            loading = q.byChar && q.isEmpty
            await readMarks()
            // 기록으로 먼저 보여 주고, 실제 파일 목록으로 다시 맞춘다
            if q.byChar { box = try await q.verified(all, server: server); await readMarks() }
        } catch { self.error = error.localizedDescription }
        loading = false
    }

    private func readMarks() async {
        onPhone = await Self.phoneIDs(box.photos)
        marks.load(place, box.info, names: box.photos.map(\.name), phone: onPhone, library: library)
    }

    /// 휴지통으로, 휴지통에서는 원래 폴더로. 실패하면 이유를 돌려준다
    private func transfer(_ items: [RemoteItem]) async -> String? {
        guard !path.isEmpty, !items.isEmpty else { return "이 폴더의 파일은 옮길 수 없어요" }
        // 바꾼 별점 등이 기록에 적힌 다음에 옮긴다
        guard await marks.settle(place) else { return "외장하드에 연결할 수 없어요" }
        guard let t = BackupTarget.load() else { return "백업 서버를 찾지 못했어요" }
        do {
            try await BoxTrash.transfer(items, live: box.live, from: path, to: inTrash ? Array(path.dropFirst()) : [BoxTrash.folder] + path, root: t.root(server), server: server)
            let gone = Set(items.map(\.id))
            box = box.without(gone)
            selected.subtract(gone)
            return nil
        } catch { return error.localizedDescription }
    }

    private func moveAway(_ items: [RemoteItem]) async {
        working = true
        let e = await transfer(items)
        working = false
        if let e { problem = e } else { selecting = false; selected = [] }
    }

    /// 이 기기에도 있는 사진
    private static func phoneIDs(_ items: [RemoteItem]) async -> [String: [String]] {
        await Task.detached {
            let by = BackupIndex.shared.byHash()
            var owner: [String: String] = [:]
            for it in items { if let h = BackupName.hash(it.name) { for id in by[h] ?? [] { owner[id] = h } } }
            var out: [String: [String]] = [:]
            PHAsset.fetchAssets(withLocalIdentifiers: Array(owner.keys), options: nil).enumerateObjects { a, _, _ in
                if let h = owner[a.localIdentifier] { out[h, default: []].append(a.localIdentifier) }
            }
            return out
        }.value
    }

    private func whole(_ f: RemoteItem, _ go: (BoxContents) async -> Void) async {
        do {
            let c = try await BoxContents.load(f.pathData, server: server)
            guard !c.photos.isEmpty else { problem = "이 폴더에는 사진이 바로 들어 있지 않아요. 안쪽 폴더를 골라 주세요."; return }
            await go(c)
        } catch { problem = error.localizedDescription }
    }

    private func share(_ items: [RemoteItem], _ c: BoxContents) async {
        do { sharing = ShareFiles(urls: try await fetch.files(items, server: server)) }
        catch is BackupStopped {} catch { problem = error.localizedDescription }
    }

    private func restore(_ items: [RemoteItem], _ c: BoxContents, dir: Data, path: [String]) async {
        do {
            let path = path.first == BoxTrash.folder ? Array(path.dropFirst()) : path
            let r = try await BackupRestore.run(items, live: c.live, info: c.info, chars: c.chars, path: path, server: server, library: library)
            notice = r.added == 0 ? "모두 이미 갤러리에 있어요" : "\(r.added)장을 '\(path.last ?? "")' 앨범에 넣었어요" + (r.had > 0 ? " (\(r.had)장은 이미 있었어요)" : "")
            selecting = false; selected = []
            await readMarks()
        } catch is BackupStopped {} catch { problem = error.localizedDescription }
    }
}

private struct BoxPhotoCell: View {
    let item: RemoteItem
    let server: ServerConfig
    let mark: BoxMark
    let selected: Bool?
    let onPhone: Bool
    @State private var image: UIImage?

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                let l = BoxFilter.label(item)
                Text(l).font(.system(size: 9, weight: .heavy, design: .rounded)).foregroundStyle(.white)
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .background(FilterPanel.color(for: l) ?? (item.kind == .video ? .blue : .black.opacity(0.45)), in: RoundedRectangle(cornerRadius: 4))
                    .padding(3)
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 4) {
                    if mark.favorite { Image(systemName: "heart.fill") }
                    if onPhone { Image(systemName: "iphone") }
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white).shadow(color: .black.opacity(0.8), radius: 2).padding(5)
            }
            .overlay(alignment: .topLeading) {
                if mark.rating > 0 {
                    Text(mark.rating == 6 ? "💎" : "★\(mark.rating)").font(.system(size: 10, weight: .heavy, design: .rounded))
                        .foregroundStyle(.yellow).shadow(color: .black.opacity(0.6), radius: 2).padding(5)
                }
            }
            .overlay {
                if let selected {
                    if selected { Color.accentColor.opacity(0.25) }
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3).symbolRenderingMode(.palette).foregroundStyle(.white, selected ? Color.accentColor : .black.opacity(0.3))
                        .padding(5).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            }
            .contentShape(Rectangle())
            .task(id: item.id) { image = BackupThumbs.cached(item.name); if image == nil { image = await BoxThumbLoader.load(item, server: server) } }
    }
}

private struct BoxFolderCell: View {
    let folder: RemoteItem
    let server: ServerConfig
    @State private var image: UIImage?
    @State private var note = " "

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Color(.secondarySystemBackground)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image { Image(uiImage: image).resizable().scaledToFill() }
                    else { Image(systemName: folder.name == BoxTrash.folder ? "trash" : "folder.fill").font(.largeTitle).foregroundStyle(folder.name == BoxTrash.folder ? Color.secondary : .yellow) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(BoxTrash.title(folder.name)).font(.subheadline.bold()).lineLimit(1)
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
        .task {
            guard note == " ", let (c, _) = try? await BoxContents.quick(folder.pathData, server: server, lane: .backup) else { return }
            let n = c.photos.count
            note = n == 0 ? "폴더 \(c.folders.count)개" : c.byChar ? "\(n)장 · 캐릭터 \(c.groups.count)" : "\(n)장"
            if let p = c.photos.first { image = await BoxThumbLoader.load(p, server: server) }
        }
    }
}

/// iOS 공유 창
struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: urls, applicationActivities: nil) }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}
