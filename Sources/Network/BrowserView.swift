import SwiftUI

struct BrowserView: View {
    let target: BrowseTarget
    @Binding var showPlayer: Bool
    @Binding var stack: [BrowseTarget]
    @EnvironmentObject var engine: PlayerEngine

    @State private var items: [RemoteItem] = []
    @State private var loading = false
    @State private var error: String?
    /// 열 수 없는 형식도 목록에 흐리게 보여 준다 (메뉴에서 숨길 수 있음)
    @AppStorage("ftpHideOther") private var hideOther = false
    /// 영상·음악·자막(과 폴더)만 보기
    @AppStorage("ftpMediaOnly") private var mediaOnly = false
    @State private var opened: OpenedFile?
    @State private var cantOpen: RemoteItem?
    @State private var sortByDate = false
    @State private var search = ""
    @State private var unsupported: RemoteItem?

    private var shown: [RemoteItem] {
        var list = items.filter { $0.name != LoudnessStore.remoteFolderName }
        if hideOther { list = list.filter { $0.kind != .other } }
        if mediaOnly { list = list.filter { [.folder, .video, .audio, .subtitle].contains($0.kind) } }
        if !search.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(search) } }
        return list.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            if sortByDate, let da = a.modified, let db = b.modified, da != db { return da > db }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    var body: some View {
        List {
            if let error {
                VStack(alignment: .leading, spacing: 8) {
                    Label("불러오기 실패", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("다시 시도") { Task { await load() } }
                }
            }
            Section {
            ForEach(shown) { item in
                if item.isDirectory {
                    NavigationLink(value: BrowseTarget(server: target.server, pathData: item.pathData, title: item.name)) {
                        FileRow(item: item, isCurrent: false)
                    }
                } else {
                    Button { tap(item) } label: {
                        FileRow(item: item, isCurrent: engine.current == item)
                    }
                    .foregroundStyle(.primary)
                }
            }
            } header: {
                // 경로 표시줄: 목록 맨 위에 붙어 있고 스크롤해도 위에 고정
                pathBar.listRowInsets(EdgeInsets())
            }
        }
        .listStyle(.plain)
        .overlay { if loading && items.isEmpty { ProgressView() } }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic))
        .navigationTitle(target.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SidebarButton() }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Toggle("미디어/자막만 보기", isOn: $mediaOnly)
                    Toggle("열 수 없는 파일 숨기기", isOn: $hideOther)
                    Toggle("최신순 정렬", isOn: $sortByDate)
                    Button { Task { await load() } } label: { Label("새로고침", systemImage: "arrow.clockwise") }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
            }
        }
        .refreshable { await load() }
        .task { if items.isEmpty { await load() } }
        .fullScreenCover(item: $opened) { f in
            switch f.item.kind {
            case .image:
                RemoteImageViewer(items: f.siblings.filter { $0.kind == .image }, start: f.item, server: target.server)
            case .pdf:
                RemotePDFViewer(item: f.item, server: target.server)
            default:
                RemoteTextViewer(item: f.item, server: target.server)
            }
        }
        .alert("이 형식은 열 수 없어요", isPresented: Binding(get: { cantOpen != nil }, set: { if !$0 { cantOpen = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("\(cantOpen?.ext.uppercased() ?? "") 파일은 이 앱에서 보거나 재생할 수 없어요.")
        }
        .alert("이 형식은 아직 재생할 수 없어요", isPresented: Binding(get: { unsupported != nil }, set: { if !$0 { unsupported = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("\(unsupported?.ext.uppercased() ?? "") 파일은 기본 엔진(AVPlayer)이 지원하지 않습니다. MKV 등은 VLC 엔진을 붙이면 재생 가능해요.")
        }
    }

    /// 파일 탐색기처럼 지금 경로: 🏠 › 서버 › 폴더 › … (누르면 그 단계로 바로)
    private var pathBar: some View {
        let depth = stack.firstIndex(of: target).map { $0 + 1 } ?? stack.count
        let crumbs = Array(stack.prefix(depth))
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    Button { stack = [] } label: {
                        Image(systemName: "house.fill").frame(width: 40, height: 34).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                        Button {
                            if i < crumbs.count - 1 { stack = Array(stack.prefix(i + 1)) }
                        } label: {
                            Text(c.title).lineLimit(1)
                                .fontWeight(i == crumbs.count - 1 ? .semibold : .regular)
                                .foregroundStyle(i == crumbs.count - 1 ? Color.primary : Color.accentColor)
                                .padding(.horizontal, 4)
                                .frame(minHeight: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(i)
                    }
                }
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
            .background(.bar)
            .textCase(nil)
            .onAppear { proxy.scrollTo(crumbs.count - 1, anchor: .trailing) }
        }
    }

    private func tap(_ item: RemoteItem) {
        switch item.kind {
        case .video, .audio:
            guard item.isNativePlayable else { unsupported = item; return }
            if engine.current == item { showPlayer = true; return }
            engine.play(item, folder: items, server: target.server)
            let depth = stack.firstIndex(of: target).map { $0 + 1 } ?? stack.count
            FTPRouter.shared.playingStack = Array(stack.prefix(depth))
            showPlayer = true
        case .subtitle:
            // 재생 중인 항목에 자막 수동 적용
            if engine.current != nil { engine.loadSubtitle(item); showPlayer = true }
        case .image, .text, .pdf:
            opened = OpenedFile(item: item, siblings: shown)
        case .other:
            cantOpen = item
        default: break
        }
    }

    @MainActor private func load() async {
        loading = true
        defer { loading = false }
        let t = target
        do {
            let list = try await runBlocking { try FTPPool.shared.with(t.server) { try $0.list(t.pathData) } }
            items = list
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct FileRow: View {
    let item: RemoteItem
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(color)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color.yellow : Color.primary)
                    .lineLimit(2)
                if !item.isDirectory {
                    HStack(spacing: 6) {
                        Text(formatSize(item.size))
                        if item.kind == .video && !item.isNativePlayable { Text("· 미지원") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if isCurrent { Image(systemName: "speaker.wave.2.fill").foregroundStyle(.yellow).font(.caption) }
        }
        .padding(.vertical, 2)
        .opacity(item.kind == .other ? 0.4 : (item.kind == .video && !item.isNativePlayable) ? 0.5 : 1)
    }

    private var icon: String {
        switch item.kind {
        case .folder: return "folder.fill"
        case .video: return "film"
        case .audio: return "music.note"
        case .subtitle: return "captions.bubble"
        case .image: return item.ext == "gif" || item.ext == "webp" ? "photo.stack" : "photo"
        case .text: return "doc.text"
        case .pdf: return "doc.richtext"
        case .other: return "doc"
        }
    }

    private var color: Color {
        switch item.kind {
        case .folder: return .yellow
        case .video: return .blue
        case .audio: return .pink
        case .subtitle: return .green
        case .image: return .orange
        case .text: return .teal
        case .pdf: return .red
        case .other: return .gray
        }
    }
}


struct OpenedFile: Identifiable {
    let id = UUID()
    let item: RemoteItem
    let siblings: [RemoteItem]
}
