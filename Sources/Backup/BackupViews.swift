import SwiftUI
import Photos
import LocalAuthentication

// MARK: - 백업 창

struct BackupRequest: Identifiable {
    let id = UUID()
    let title: String
    let jobs: [BackupEngine.Job]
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
            count = await Task.detached { ids.reduce(0) { n, id in n + (PhotoLibrary.album(id).map { PHAsset.fetchAssets(in: $0, options: nil).count } ?? 0) } }.value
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
                Text("사진 앱의 폴더 모양 그대로 원본 파일을 올려요. 이미 있는 사진은 건너뛰고, 외장하드의 파일은 지우지 않아요.")
            }
            Section {
                Button {
                    guard let target, let server else { return }
                    target.save()
                    engine.start(request.jobs, target: target, server: server, captions: library.captions)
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
                if engine.isRunning, !engine.current.isEmpty { Text(engine.current).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                if case .failed(let m) = engine.phase { Text(m).font(.footnote).foregroundStyle(.red) }
            }
            .padding(.vertical, 4)
        } footer: {
            if engine.isRunning { Text("화면을 끄거나 다른 앱을 써도 계속돼요. 앱을 완전히 끄면 멈추지만, 다시 누르면 이어서 올려요.") }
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
            }
        }
    }

    private var headline: String {
        switch engine.phase {
        case .idle, .running: "백업 중"
        case .done: engine.fails.isEmpty ? (engine.uploaded == 0 ? "모두 백업돼 있어요" : "백업 완료") : "일부를 올리지 못했어요"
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
        .environment(\.closeBox, { dismiss() })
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
    var folders: [RemoteItem] = []
    var photos: [RemoteItem] = []
    var live: [String: RemoteItem] = [:]

    init(_ all: [RemoteItem] = []) {
        folders = all.filter { $0.isDirectory && $0.name != LoudnessStore.remoteFolderName }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let files = all.filter { !$0.isDirectory && ($0.kind == .image || $0.kind == .video) }
        let images = Set(files.filter { $0.kind == .image }.map(\.baseName))
        for f in files where f.kind == .video && images.contains(f.baseName) { live[f.baseName] = f }
        // 최신이 위로 (이름이 날짜로 시작한다)
        photos = files.filter { live[$0.baseName] != $0 }.sorted { $0.name > $1.name }
    }

    static func load(_ dir: Data, server: ServerConfig, lane: FTPPool.Lane = .interactive) async throws -> BoxContents {
        BoxContents(try await runBlocking { try FTPPool.shared.with(server, lane: lane) { try $0.list(dir) } })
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
    @State private var onPhone: Set<String> = []
    @State private var viewing: RemoteItem?
    @State private var sharing: ShareFiles?
    @State private var notice: String?
    @State private var problem: String?
    private var fetch: BackupFetch { .shared }

    struct ShareFiles: Identifiable { let id = UUID(); let urls: [URL] }

    var body: some View {
        ScrollView {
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
                        NavigationLink(value: BoxRoute(dir: f.pathData, path: path + [f.name])) { BoxFolderCell(folder: f, server: server) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("모두 공유", systemImage: "square.and.arrow.up") { Task { await whole(f) { await share($0.photos, $0) } } }
                                Button("모두 갤러리로 불러오기", systemImage: "square.and.arrow.down") {
                                    Task { await whole(f) { await restore($0.photos, $0, dir: f.pathData, path: path + [f.name]) } }
                                }
                            }
                    }
                }
                .padding()
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                ForEach(box.photos) { p in
                    BoxPhotoCell(item: p, server: server, selected: selecting ? selected.contains(p.id) : nil,
                                 onPhone: BackupName.hash(p.name).map { onPhone.contains($0) } ?? false)
                        .onTapGesture {
                            if selecting { if selected.remove(p.id) == nil { selected.insert(p.id) } }
                            else if p.kind == .image { viewing = p }
                        }
                        .onLongPressGesture { if !selecting { selecting = true; selected = [p.id] } }
                }
            }
        }
        .overlay {
            if loading { ProgressView() }
            else if error == nil && box.folders.isEmpty && box.photos.isEmpty { ContentUnavailableView("비어 있어요", systemImage: "archivebox") }
        }
        .overlay { if fetch.running { progress } }
        .navigationTitle(selecting ? "\(selected.count)장 선택" : path.last ?? "백업함")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if path.isEmpty { ToolbarItem(placement: .cancellationAction) { Button("닫기") { close() } } }
            if !box.photos.isEmpty {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if selecting {
                        let all = selected.count == box.photos.count
                        Button(all ? "전체 해제" : "전체 선택") { selected = all ? [] : Set(box.photos.map(\.id)) }
                    }
                    Button(selecting ? "완료" : "선택") { selecting.toggle(); selected = [] }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { if selecting { actions } }
        .task {
            if box.folders.isEmpty && box.photos.isEmpty { await load() }
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("demoBoxPick") { selecting = true; selected = Set(box.photos.prefix(1).map(\.id)) }
            #endif
        }
        .refreshable { await load() }
        .fullScreenCover(item: $viewing) { v in
            RemoteImageViewer(items: box.photos.filter { $0.kind == .image }, start: v, server: server)
        }
        .sheet(item: $sharing) { ShareSheet(urls: $0.urls).presentationDetents([.medium, .large]) }
        .alert(notice ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) { Button("확인", role: .cancel) {} }
        .alert("오류", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) { Button("확인", role: .cancel) {} } message: { Text(problem ?? "") }
    }

    private var actions: some View {
        let items = box.photos.filter { selected.contains($0.id) }
        return HStack(spacing: 12) {
            Button { Task { await share(items, box) } } label: { Label("공유", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
            Button { Task { await restore(items, box, dir: dir, path: path) } } label: { Label("갤러리로", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
        }
        .controlSize(.large)
        .disabled(items.isEmpty || fetch.running)
        .padding(.horizontal).padding(.vertical, 10)
        .background(.bar)
    }

    private var progress: some View {
        VStack(spacing: 12) {
            Text("외장하드에서 받는 중").font(.headline)
            ProgressView(value: Double(fetch.done), total: Double(max(1, fetch.total))).frame(width: 200)
            Text("\(fetch.done) / \(fetch.total)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            Button("멈추기") { fetch.stop() }
        }
        .padding(24)
        .background(.regularMaterial, in: .rect(cornerRadius: 20))
        .shadow(radius: 12)
    }

    // MARK: 동작

    private func load() async {
        loading = true; error = nil
        do {
            box = try await BoxContents.load(dir, server: server)
            onPhone = await Self.phoneHashes(box.photos)
        } catch { self.error = error.localizedDescription }
        loading = false
    }

    /// 이 기기에도 있는 사진의 지문
    private static func phoneHashes(_ items: [RemoteItem]) async -> Set<String> {
        await Task.detached {
            let by = BackupIndex.shared.byHash()
            var owner: [String: String] = [:]
            for it in items { if let h = BackupName.hash(it.name) { for id in by[h] ?? [] { owner[id] = h } } }
            var out: Set<String> = []
            PHAsset.fetchAssets(withLocalIdentifiers: Array(owner.keys), options: nil).enumerateObjects { a, _, _ in
                if let h = owner[a.localIdentifier] { out.insert(h) }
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
            let s = server
            let info = try? await runBlocking { try FTPPool.shared.with(s) { BackupEngine.readInfo($0, dir) } }
            let r = try await BackupRestore.run(items, live: c.live, info: info ?? nil, path: path, server: server, library: library)
            notice = r.added == 0 ? "모두 이미 갤러리에 있어요" : "\(r.added)장을 '\(path.last ?? "")' 앨범에 넣었어요" + (r.had > 0 ? " (\(r.had)장은 이미 있었어요)" : "")
            selecting = false; selected = []
            onPhone = await Self.phoneHashes(box.photos)
        } catch is BackupStopped {} catch { problem = error.localizedDescription }
    }
}

private struct BoxPhotoCell: View {
    let item: RemoteItem
    let server: ServerConfig
    let selected: Bool?
    let onPhone: Bool
    @State private var image: UIImage?

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 4) {
                    if item.kind == .video { Image(systemName: "video.fill") }
                    if onPhone { Image(systemName: "iphone") }
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white).shadow(color: .black.opacity(0.8), radius: 2).padding(5)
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
                    else { Image(systemName: "folder.fill").font(.largeTitle).foregroundStyle(.yellow) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(folder.name).font(.subheadline.bold()).lineLimit(1)
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
        .task {
            guard note == " ", let c = try? await BoxContents.load(folder.pathData, server: server, lane: .backup) else { return }
            note = c.photos.isEmpty ? "폴더 \(c.folders.count)개" : "\(c.photos.count)장"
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
