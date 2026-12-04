import SwiftUI
import Photos

struct SelectedIndex: Identifiable { let id: Int }

struct Playlist: Identifiable {
    let id = UUID()
    let assets: [PHAsset]
}

enum PickerMode: String, Identifiable {
    case add, move
    var id: String { rawValue }
}

private struct ReloadKey: Equatable {
    let version: Int
    let filter: GridFilter
    let query: String
}

private struct DragSelect {
    var active: Bool
    var start = 0
    var adding = true
    var base = Set<String>()
}

struct GridContent: View {
    let title: String
    let source: Source
    var searchMode = false

    @EnvironmentObject private var library: PhotoLibrary
    @Environment(ViewerController.self) private var viewer
    @State private var filter = GridFilter()
    @State private var assets = AssetList.empty
    @State private var loaded = false
    @State private var query = ""
    @State private var searchShown = false
    @State private var sel = SelectionModel()
    @State private var picker: PickerMode?
    @State private var width: CGFloat = 390
    @State private var drag: DragSelect?
    @State private var pendingReload = false
    @State private var confirmDelete = false
    @State private var playlist: Playlist?

    private let spacing: CGFloat = 2
    private var cols: Int { max(3, Int(width / 100)) }
    private var pitch: CGFloat { (width - spacing * CGFloat(cols - 1)) / CGFloat(cols) + spacing }

    private var isAlbum: Bool { if case .album = source { true } else { false } }
    private var isRated: Bool { if case .rated = source { true } else { false } }
    private var showsMediaFilter: Bool { source != .videos && source != .animated }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: cols), spacing: spacing) {
                ForEach(assets.ids, id: \.self) { id in
                    if let i = assets.indexOf[id] {
                        Thumbnail(asset: assets[i], inGrid: true)
                            .contentShape(Rectangle())
                            .onTapGesture { tap(id) }
                    }
                }
            }
            .simultaneousGesture(dragSelect, including: sel.selecting ? .all : .subviews)
        }
        .environment(sel)
        .scrollDisabled(drag?.active == true)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .overlay {
            if searchMode && query.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView("메모 검색", systemImage: "magnifyingglass",
                                       description: Text("사진·동영상에 적은 메모로 찾아요."))
            } else if loaded && assets.count == 0 {
                ContentUnavailableView(searchMode ? "검색 결과 없음" : "항목 없음", systemImage: "photo")
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .toolbar(sel.selecting ? .hidden : .visible, for: .tabBar)
        .modifier(SearchModifier(enabled: searchMode, text: $query, shown: $searchShown))
        .onAppear { if searchMode { searchShown = true } }
        .onChange(of: sel.selecting) { _, v in viewer.selectionActive = v }
        .onDisappear { if sel.selecting { viewer.selectionActive = false } }
        .task(id: ReloadKey(version: library.version, filter: filter, query: query)) { await reload() }
        .onChange(of: viewer.session == nil) { _, closed in
            if closed && pendingReload { pendingReload = false; Task { await reload() } }
        }
        .confirmationDialog(isAlbum ? "선택한 \(sel.ids.count)개 항목" : "선택한 \(sel.ids.count)개 항목을 휴지통으로 보낼까요?",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            if isAlbum {
                Button("이 앨범에서만 제거") { removeFromAlbum() }
            }
            Button("휴지통으로 이동", role: .destructive) { trashSelected() }
            Button("취소", role: .cancel) {}
        } message: {
            Text(isAlbum ? "앨범에서만 빼면 사진은 보관함에 남아요. 휴지통으로 보내면 이 앱 목록에서 빠지고, 앨범 탭의 휴지통에서 복원하거나 완전히 삭제할 수 있어요."
                         : "이 앱 목록에서 빠지고, 앨범 탭의 휴지통에서 복원하거나 완전히 삭제할 수 있어요. 완전히 삭제하기 전까지 사진 앱에는 그대로 있어요.")
        }
        .fullScreenCover(item: $playlist) { pl in
            ContinuousPlayerView(assets: pl.assets)
        }
        .sheet(item: $picker) { mode in
            AlbumPicker(title: mode == .move ? "이동할 앨범" : "추가할 앨범",
                        excluding: currentAlbumID) { album in
                let ids = Array(sel.ids)
                let from = mode == .move ? currentAlbumID.flatMap(PhotoLibrary.album) : nil
                Task {
                    await library.add(ids: ids, to: album, moveFrom: from)
                    endSelection()
                }
            }
        }
    }

    private var currentAlbumID: String? {
        if case .album(let id) = source { id } else { nil }
    }

    private var subtitle: String {
        if sel.selecting { return "\(sel.ids.count)개 선택됨" }
        if searchMode && query.isEmpty { return "" }
        let f = filter.summary
        var t = f.isEmpty ? "\(assets.count)개" : "\(assets.count)개 · \(f)"
        if library.indexing && (source == .animated || filter.media == .animated || filter.unalbumed || searchMode) {
            t += " · 분석 중…"
        }
        return t
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if !searchMode && !isAlbum && !sel.selecting {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink {
                    GridContent(title: "검색", source: .all, searchMode: true)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if sel.selecting {
                Button("완료") { endSelection() }
            } else {
                Menu {
                    if showsMediaFilter {
                        Picker("미디어 유형", selection: $filter.media) {
                            ForEach(MediaFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                    if !isRated {
                        Picker("별점", selection: $filter.rating) {
                            Text("별점 전체").tag(-1)
                            Text("별점 있음").tag(0)
                            ForEach((1...5).reversed(), id: \.self) { Text(String(repeating: "★", count: $0)).tag($0) }
                        }
                    }
                    if !isAlbum {
                        Toggle("앨범에 포함되지 않음", isOn: $filter.unalbumed)
                    }
                    if filter.isActive {
                        Button("필터 해제", role: .destructive) { filter = GridFilter() }
                    }
                } label: {
                    Image(systemName: filter.isActive
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease")
                }
                Button("선택") { sel.selecting = true }
            }
        }
        if sel.selecting {
            ToolbarItemGroup(placement: .bottomBar) {
                Button(sel.ids.count == assets.count && assets.count > 0 ? "전체 해제" : "전체 선택") {
                    if sel.ids.count == assets.count {
                        sel.ids.removeAll()
                    } else {
                        sel.ids = Set((0..<assets.count).map { assets[$0].localIdentifier })
                    }
                }
                Spacer()
                Menu {
                    Button("즐겨찾기에 추가", systemImage: "heart") { favorite(true) }
                    Button("즐겨찾기 해제", systemImage: "heart.slash") { favorite(false) }
                } label: { Image(systemName: "heart") }
                    .disabled(sel.ids.isEmpty)
                Menu {
                    ForEach((1...5).reversed(), id: \.self) { n in
                        Button(String(repeating: "★", count: n)) { rate(n) }
                    }
                    Button("별점 지우기", systemImage: "star.slash") { rate(0) }
                } label: { Image(systemName: "star") }
                    .disabled(sel.ids.isEmpty)
                Button { startPlaylist() } label: { Image(systemName: "play.rectangle.on.rectangle") }
                    .disabled(playableSelection.isEmpty)
                Button { confirmDelete = true } label: { Image(systemName: "trash") }
                    .disabled(sel.ids.isEmpty)
                if isAlbum {
                    Menu {
                        Button("다른 앨범으로 이동", systemImage: "arrow.right.square") { picker = .move }
                        Button("다른 앨범에도 추가", systemImage: "plus.square.on.square") { picker = .add }
                        Button("이 앨범에서 제거", systemImage: "minus.circle", role: .destructive) { removeFromAlbum() }
                    } label: { Image(systemName: "rectangle.stack") }
                        .disabled(sel.ids.isEmpty)
                } else {
                    Button { picker = .add } label: { Image(systemName: "rectangle.stack.badge.plus") }
                        .disabled(sel.ids.isEmpty)
                }
            }
        }
    }

    private func tap(_ id: String) {
        guard let i = assets.indexOf[id] else { return }
        if sel.selecting {
            if sel.ids.contains(id) { sel.ids.remove(id) } else { sel.ids.insert(id) }
        } else {
            viewer.open(assets, at: i)
        }
    }

    private func endSelection() {
        sel.selecting = false
        sel.ids.removeAll()
    }

    private func favorite(_ value: Bool) {
        let ids = Array(sel.ids)
        Task { await library.setFavorite(ids: ids, value); endSelection() }
    }

    /// 선택한 것 중 동영상·움짤만, 그리드 순서대로
    private var playableSelection: [PHAsset] {
        guard !sel.ids.isEmpty else { return [] }
        return assets.ids.compactMap { id -> PHAsset? in
            guard sel.ids.contains(id), let i = assets.indexOf[id] else { return nil }
            let a = assets[i]
            return a.mediaType == .video || library.isAnimated(a) ? a : nil
        }
    }

    private func startPlaylist() {
        let list = playableSelection
        guard !list.isEmpty else { return }
        playlist = Playlist(assets: list)
    }

    private func rate(_ n: Int) {
        let ids = Array(sel.ids)
        Task { await library.setRating(ids: ids, n); endSelection() }
    }

    private func trashSelected() {
        let ids = Array(sel.ids)
        Task { _ = await library.moveToTrash(ids: ids); endSelection() }
    }

    private func removeFromAlbum() {
        guard let album = currentAlbumID.flatMap(PhotoLibrary.album) else { return }
        let ids = Array(sel.ids)
        Task { await library.remove(ids: ids, from: album); endSelection() }
    }

    private func index(at p: CGPoint) -> Int? {
        guard p.y >= 0, p.x >= 0 else { return nil }
        let col = min(cols - 1, Int(p.x / pitch))
        let i = Int(p.y / pitch) * cols + col
        return i < assets.count ? i : nil
    }

    private var dragSelect: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { v in
                if drag == nil {
                    let t = v.translation
                    if abs(t.width) > abs(t.height), let s = index(at: v.startLocation) {
                        drag = DragSelect(active: true, start: s,
                                          adding: !sel.ids.contains(assets[s].localIdentifier),
                                          base: sel.ids)
                    } else {
                        drag = DragSelect(active: false)
                    }
                }
                guard let d = drag, d.active, let cur = index(at: v.location) else { return }
                var s = d.base
                for i in min(d.start, cur)...max(d.start, cur) {
                    let id = assets[i].localIdentifier
                    if d.adding { s.insert(id) } else { s.remove(id) }
                }
                if s != sel.ids { sel.ids = s }
            }
            .onEnded { _ in drag = nil }
    }

    private func reload() async {
        // 보기 화면이 열려 있으면 뒤의 그리드는 다시 계산하지 않고 닫힐 때 한 번에 반영 (재생 끊김 방지)
        if viewer.session != nil && loaded { pendingReload = true; return }
        let q = query.trimmingCharacters(in: .whitespaces)
        if searchMode && q.isEmpty { assets = .empty; loaded = true; return }
        if !q.isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
        }
        let searchIDs: Set<String>? = q.isEmpty ? nil : library.searchIDs(q)
        let animated = library.animatedIDs
        let albumed: Set<String>? = filter.unalbumed && !isAlbum ? library.albumedIDs : nil
        let src = source, f = filter
        let trashed = library.trashIDs
        let result = await Task.detached(priority: .userInitiated) {
            PhotoLibrary.query(source: src, filter: f, searchIDs: searchIDs, albumedIDs: albumed,
                               animatedIDs: animated, excluded: trashed)
        }.value
        if Task.isCancelled { return }
        assets = result
        loaded = true
    }
}

private struct SearchModifier: ViewModifier {
    let enabled: Bool
    @Binding var text: String
    @Binding var shown: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $text, isPresented: $shown, prompt: "메모 검색")
        } else {
            content
        }
    }
}

struct Thumbnail: View {
    let asset: PHAsset
    var inGrid = false
    @Environment(ViewerController.self) private var viewer
    @Environment(SelectionModel.self) private var selection: SelectionModel?

    private var selected: Bool? {
        guard inGrid, let selection, selection.selecting else { return nil }
        return selection.ids.contains(asset.localIdentifier)
    }
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) { typeBadge }
            .overlay(alignment: .bottomLeading) {
                if asset.isFavorite { badge(Text(Image(systemName: "heart.fill"))) }
            }
            .overlay(alignment: .topLeading) {
                let r = asset.rating.rawValue
                if r > 0 && selected == nil {
                    Text("★\(r)")
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                        .foregroundStyle(.yellow)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .padding(4)
                }
            }
            .overlay {
                if selected == true { Color.white.opacity(0.25) }
            }
            .overlay(alignment: .topTrailing) {
                if let selected {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, selected ? Color.accentColor : .clear)
                        .shadow(radius: 2)
                        .padding(5)
                }
            }
            .opacity(inGrid && viewer.hiddenID == asset.localIdentifier ? 0 : 1)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                if inGrid { viewer.frames[asset.localIdentifier] = rect }
            }
            .onAppear(perform: load)
            .onDisappear {
                if let requestID { PhotoLibrary.sharedImageManager.cancelImageRequest(requestID) }
                if inGrid { viewer.frames[asset.localIdentifier] = nil }
            }
    }

    /// 확장자 표시: GIF 빨강 · WEBP 핫핑크 · 동영상 파랑 · 그 외 무채색
    @ViewBuilder private var typeBadge: some View {
        let label = PhotoLibrary.typeLabel(asset)
        let color: Color = switch label {
        case "GIF": .red
        case "WEBP": Color(red: 1.0, green: 0.18, blue: 0.62)
        default: asset.mediaType == .video ? .blue : Color.black.opacity(0.45)
        }
        HStack(spacing: 3) {
            Text(label)
            if asset.mediaType == .video {
                Text(Duration.seconds(asset.duration).formatted(.time(pattern: .minuteSecond)))
                    .fontWeight(.medium)
            }
        }
        .font(.system(size: 9, weight: .heavy, design: .rounded))
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(color, in: RoundedRectangle(cornerRadius: 4))
        .padding(3)
    }

    private func badge(_ text: Text) -> some View {
        text.font(.caption2.bold())
            .foregroundStyle(.white)
            .shadow(radius: 2)
            .padding(4)
    }

    private func load() {
        guard image == nil else { return }
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        requestID = PhotoLibrary.sharedImageManager.requestImage(
            for: asset,
            targetSize: CGSize(width: 300, height: 300),
            contentMode: .aspectFill,
            options: options
        ) { img, _ in
            if let img {
                image = img
                viewer.images.setObject(img, forKey: asset.localIdentifier as NSString)
            }
        }
    }
}

/// 즐겨찾기 탭: 즐겨찾기와 별점별 보기를 위쪽 글래스 전환으로 오간다
struct FavoritesScreen: View {
    @State private var mode = 0       // 0: 즐겨찾기, 1: 별점
    @State private var stars = 0      // 0: 별점 있는 전체, 1~5
    @Namespace private var ns

    var body: some View {
        GridContent(title: mode == 0 ? "즐겨찾기" : "별점",
                    source: mode == 0 ? .favorites : .rated(stars))
            .id("\(mode)-\(stars)")
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 8) {
                    GlassEffectContainer {
                        HStack(spacing: 0) {
                            segment("즐겨찾기", systemImage: "heart.fill", value: 0)
                            segment("별점", systemImage: "star.fill", value: 1)
                        }
                        .padding(4)
                        .glassEffect(.regular, in: .capsule)
                    }
                    if mode == 1 {
                        ScrollView(.horizontal) {
                            HStack(spacing: 8) {
                                chip("전체", 0)
                                ForEach((1...5).reversed(), id: \.self) { chip("★\($0)", $0) }
                            }
                            .padding(.horizontal, 2)
                            .padding(.vertical, 2)
                        }
                        .scrollIndicators(.hidden)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
            }
    }

    private func segment(_ title: String, systemImage: String, value: Int) -> some View {
        let on = mode == value
        return Button {
            withAnimation(.spring(duration: 0.3)) { mode = value }
        } label: {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(on ? Color.white : Color.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background {
                    if on {
                        Capsule().fill(Color.accentColor).matchedGeometryEffect(id: "seg", in: ns)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func chip(_ title: String, _ value: Int) -> some View {
        let on = stars == value
        return Button(title) { stars = value }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(on ? Color.white : Color.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .glassEffect(on ? .regular.tint(.accentColor) : .regular, in: .capsule)
            .buttonStyle(.plain)
    }
}
