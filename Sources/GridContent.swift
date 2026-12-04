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
    let prefs: ViewPrefs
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
    @State private var prefs = ViewPrefs()
    @State private var prefsLoaded = false
    @State private var showPanel = false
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
    @State private var pickerIDs: [String]?

    private let spacing: CGFloat = 2
    private var cols: Int { max(3, Int(width / 100)) }
    private var pitch: CGFloat { (width - spacing * CGFloat(cols - 1)) / CGFloat(cols) + spacing }

    private var isAlbum: Bool { if case .album = source { true } else { false } }
    private var isRated: Bool { if case .rated = source { true } else { false } }
    private var showsMediaFilter: Bool { source != .videos && source != .animated }

    /// 탭·앨범마다 따로 기억하는 설정의 이름 (검색 화면은 기억 안 함)
    private var prefsKey: String? {
        if searchMode { return nil }
        switch source {
        case .all: return "all"
        case .favorites: return "favorites"
        case .videos: return "videos"
        case .animated: return "animated"
        case .album(let id): return "album:" + id
        case .rated: return "rated"
        }
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: cols),
                      spacing: spacing, pinnedViews: [.sectionHeaders]) {
                if assets.sections.isEmpty {
                    cells(assets.ids[...])
                } else {
                    ForEach(assets.sections) { sec in
                        Section {
                            cells(assets.ids[sec.start..<(sec.start + sec.count)])
                        } header: {
                            HStack {
                                Text(sec.title)
                                    .font(.subheadline.weight(.bold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .glassEffect(.regular, in: .capsule)
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .gesture(SelectPan(enabled: sel.selecting,
                               onBegan: dragBegan, onChanged: dragChanged, onEnded: { drag = nil }))
        }
        .environment(sel)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !sel.selecting && !searchMode && (prefs.filter.isActive || prefs.sort != .newest) {
                activeChips
            }
        }
        .sheet(isPresented: $showPanel) {
            FilterPanel(prefs: $prefs, resultCount: assets.count,
                        showMedia: showsMediaFilter, showRating: !isRated,
                        showUnalbumed: !isAlbum, showFavorites: source != .favorites,
                        allowCustom: isAlbum)
        }
        .overlay(alignment: .bottom) {
            if sel.selecting, !playableSelection.isEmpty {
                Button { startPlaylist() } label: {
                    Label("연속 재생 · \(playableSelection.count)개", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
                .padding(.bottom, 10)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: playableSelection.isEmpty)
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
        .task(id: ReloadKey(version: library.version, prefs: prefs, query: query)) {
            if !prefsLoaded {
                if let k = prefsKey { prefs = ViewPrefs.load(k) }
                prefsLoaded = true
                return
            }
            await reload()
        }
        .onChange(of: prefs) { _, p in
            if let k = prefsKey { p.save(k) }
            if p.sort == .sizeDesc || p.sort == .sizeAsc { library.ensureSizes() }
        }
        .onChange(of: viewer.session == nil) { _, closed in
            if closed && pendingReload { pendingReload = false; Task { await reload() } }
        }
        .confirmationDialog("선택한 \(sel.ids.count)개 항목", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("이 앨범에서만 제거") { removeFromAlbum(Array(sel.ids)) }
            Button("삭제", role: .destructive) { deleteItems(Array(sel.ids)) }
            Button("취소", role: .cancel) {}
        } message: {
            Text("앨범에서만 빼면 사진은 보관함에 남아요. 삭제하면 사진 앱의 '최근 삭제된 항목'으로 가고 30일간 복구할 수 있어요.")
        }
        .fullScreenCover(item: $playlist) { pl in
            ContinuousPlayerView(assets: pl.assets)
        }
        .sheet(item: $picker) { mode in
            AlbumPicker(title: mode == .move ? "이동할 앨범" : "추가할 앨범",
                        excluding: currentAlbumID) { album in
                let single = pickerIDs != nil
                let ids = pickerIDs ?? Array(sel.ids)
                pickerIDs = nil
                let from = mode == .move ? currentAlbumID.flatMap(PhotoLibrary.album) : nil
                Task {
                    await library.add(ids: ids, to: album, moveFrom: from)
                    if !single { endSelection() }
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
        var t = "\(assets.count)개"
        if let p = library.sizingProgress, prefs.sort == .sizeDesc || prefs.sort == .sizeAsc {
            t += " · 용량 읽는 중 \(Int(p * 100))%"
        } else if library.indexing && (source == .animated || prefs.filter.media.contains(.animated)
                                         || prefs.filter.unalbumed || searchMode) {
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
                // 누르면 패널, 길게 누르면 바로 해제
                Menu {
                    Button("필터 모두 해제", systemImage: "xmark.circle") { prefs.filter = GridFilter() }
                        .disabled(!prefs.filter.isActive)
                    Button("정렬 기본값(최신순)", systemImage: "arrow.uturn.backward") { prefs.sort = .newest }
                        .disabled(prefs.sort == .newest)
                } label: {
                    Image(systemName: prefs.filter.isActive || prefs.sort != .newest
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease")
                } primaryAction: {
                    showPanel = true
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
                        sel.set(Set(assets.ids), addingInOrder: assets.ids)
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
                Button {
                    if isAlbum { confirmDelete = true } else { deleteItems(Array(sel.ids)) }
                } label: { Image(systemName: "trash") }
                    .disabled(sel.ids.isEmpty)
                if isAlbum {
                    Menu {
                        Button("다른 앨범으로 이동", systemImage: "arrow.right.square") { picker = .move }
                        Button("다른 앨범에도 추가", systemImage: "plus.square.on.square") { picker = .add }
                        Button("이 앨범에서 제거", systemImage: "minus.circle", role: .destructive) { removeFromAlbum(Array(sel.ids)) }
                    } label: { Image(systemName: "rectangle.stack") }
                        .disabled(sel.ids.isEmpty)
                } else {
                    Button { picker = .add } label: { Image(systemName: "rectangle.stack.badge.plus") }
                        .disabled(sel.ids.isEmpty)
                }
            }
        }
    }

    private func cells(_ ids: ArraySlice<String>) -> some View {
        ForEach(ids, id: \.self) { id in
            if let i = assets.indexOf[id] {
                let asset = assets[i]
                Thumbnail(asset: asset, inGrid: true)
                    .contentShape(Rectangle())
                    .onTapGesture { tap(id) }
                    .contextMenu {
                        quickActions(asset)
                    } preview: {
                        AssetPreview(asset: asset)
                    }
            }
        }
    }

    /// 제목 아래: 지금 걸린 정렬·필터 칩. 칩의 ✕로 하나씩 끄기
    private var activeChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if prefs.sort != .newest {
                    Button { showPanel = true } label: {
                        Label(prefs.sort.title, systemImage: "arrow.up.arrow.down")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                ForEach(Array(prefs.filter.chips.enumerated()), id: \.offset) { _, chip in
                    Button {
                        chip.remove(&prefs.filter)
                    } label: {
                        HStack(spacing: 4) {
                            Text(chip.title)
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FilterPanel.color(for: chip.title) == nil ? Color.primary : Color.white)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(FilterPanel.color(for: chip.title).map { .regular.tint($0).interactive() }
                                 ?? .regular.interactive(), in: .capsule)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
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

    /// 선택한 것 중 동영상·움짤만, 선택한 순서대로
    private var playableSelection: [PHAsset] {
        guard !sel.ids.isEmpty else { return [] }
        return sel.order.compactMap { assets.indexOf[$0] }.compactMap { i -> PHAsset? in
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

    /// 실제 삭제 (iOS 확인 창 → 사진 앱 '최근 삭제된 항목')
    private func deleteItems(_ ids: [String]) {
        Task { if await library.delete(ids: ids) { endSelection() } }
    }

    private func removeFromAlbum(_ ids: [String]) {
        guard let album = currentAlbumID.flatMap(PhotoLibrary.album) else { return }
        Task { await library.remove(ids: ids, from: album); endSelection() }
    }

    /// 길게 눌렀을 때 메뉴
    @ViewBuilder
    private func quickActions(_ asset: PHAsset) -> some View {
        let id = asset.localIdentifier
        Button("선택", systemImage: "checkmark.circle") {
            sel.selecting = true
            sel.ids.insert(id)
        }
        Button(asset.isFavorite ? "즐겨찾기 해제" : "즐겨찾기", systemImage: asset.isFavorite ? "heart.slash" : "heart") {
            Task { await library.setFavorite(ids: [id], !asset.isFavorite) }
        }
        Menu {
            ForEach((1...5).reversed(), id: \.self) { n in
                Button(String(repeating: "★", count: n)) { Task { await library.setRating(ids: [id], n) } }
            }
            Button("별점 지우기", systemImage: "star.slash") { Task { await library.setRating(ids: [id], 0) } }
        } label: {
            Label("별점", systemImage: "star")
        }
        Button("앨범에 추가", systemImage: "rectangle.stack.badge.plus") {
            pickerIDs = [id]
            picker = .add
        }
        if isAlbum {
            Button("이 앨범에서 제거", systemImage: "minus.circle") { removeFromAlbum([id]) }
        }
        Divider()
        Button("삭제", systemImage: "trash", role: .destructive) { deleteItems([id]) }
    }

    /// 화면 좌표의 칸 찾기 (날짜 구분이 있어도 실제 칸 위치로 판단)
    private func index(at p: CGPoint) -> Int? {
        for (id, r) in viewer.frames where r.contains(p) {
            if let i = assets.indexOf[id] { return i }
        }
        return nil
    }

    private func dragBegan(_ start: CGPoint) {
        guard let s = index(at: start) else { drag = DragSelect(active: false); return }
        drag = DragSelect(active: true, start: s,
                          adding: !sel.ids.contains(assets.ids[s]), base: sel.ids)
    }

    private func dragChanged(_ p: CGPoint) {
        guard let d = drag, d.active, let cur = index(at: p) else { return }
        var s = d.base
        // 끄는 방향대로 번호가 붙도록 시작점에서 현재 위치 쪽으로
        let range = d.start <= cur ? Array(d.start...cur) : Array((cur...d.start).reversed())
        let path = range.map { assets.ids[$0] }
        for id in path { if d.adding { s.insert(id) } else { s.remove(id) } }
        if s != sel.ids { sel.set(s, addingInOrder: path) }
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
        let albumed: Set<String>? = prefs.filter.unalbumed && !isAlbum ? library.albumedIDs : nil
        let src = source, p = prefs
        let sizes = (p.sort == .sizeDesc || p.sort == .sizeAsc) ? library.sizes : [:]
        let result = await Task.detached(priority: .userInitiated) {
            PhotoLibrary.query(source: src, prefs: p, searchIDs: searchIDs, albumedIDs: albumed,
                               animatedIDs: animated, sizes: sizes)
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
    var showsBadges = true
    @Environment(ViewerController.self) private var viewer
    @Environment(SelectionModel.self) private var selection: SelectionModel?

    private var selected: Bool? {
        guard inGrid, let selection, selection.selecting else { return nil }
        return selection.ids.contains(asset.localIdentifier)
    }
    private var selectionNumber: Int? {
        guard selected == true else { return nil }
        return selection?.rank[asset.localIdentifier]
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
            .overlay(alignment: .bottomTrailing) { if showsBadges { typeBadge } }
            .overlay(alignment: .bottomLeading) {
                if showsBadges && asset.isFavorite { badge(Text(Image(systemName: "heart.fill"))) }
            }
            .overlay(alignment: .topLeading) {
                let r = asset.rating.rawValue
                if showsBadges && r > 0 && selected == nil {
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
                    if selected, let n = selectionNumber {
                        Text("\(n)")
                            .font(.system(size: n >= 100 ? 10 : 13, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .frame(minWidth: 24, minHeight: 24)
                            .padding(.horizontal, n >= 10 ? 3 : 0)
                            .background(Color.accentColor, in: Capsule())
                            .overlay(Capsule().stroke(.white, lineWidth: 1.5))
                            .shadow(radius: 2)
                            .padding(5)
                    } else {
                        Image(systemName: "circle")
                            .font(.title3)
                            .foregroundStyle(.white)
                            .shadow(radius: 2)
                            .padding(5)
                    }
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

/// 선택 모드의 가로 끌기 선택. 가로로 시작한 끌기만 잡고, 세로 끌기는 스크롤로 넘긴다.
struct SelectPan: UIGestureRecognizerRepresentable {
    var enabled: Bool
    var onBegan: (CGPoint) -> Void
    var onChanged: (CGPoint) -> Void
    var onEnded: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var enabled = false
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard enabled, let p = g as? UIPanGestureRecognizer else { return false }
            let v = p.velocity(in: p.view)
            return abs(v.x) > abs(v.y) * 1.2
        }
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && other.view is UIScrollView
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let g = UIPanGestureRecognizer()
        g.delegate = context.coordinator
        return g
    }

    func updateUIGestureRecognizer(_ g: UIPanGestureRecognizer, context: Context) {
        context.coordinator.enabled = enabled
    }

    func handleUIGestureRecognizerAction(_ g: UIPanGestureRecognizer, context: Context) {
        let loc = g.location(in: nil)   // 창 좌표 = SwiftUI .global
        switch g.state {
        case .began:
            let t = g.translation(in: nil)
            onBegan(CGPoint(x: loc.x - t.x, y: loc.y - t.y))
            onChanged(loc)
        case .changed:
            onChanged(loc)
        case .ended, .cancelled, .failed:
            onEnded()
        default:
            break
        }
    }
}
