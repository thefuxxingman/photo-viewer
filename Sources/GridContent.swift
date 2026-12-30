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
    let inbox: Int
    let prefs: ViewPrefs
    let query: String
    let sub: Set<String>
    let vision: Double
    let diamonds: Int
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
    @State private var dragIDs: [String]?      // 끌어서 옮기는 중인 항목들
    @State private var liveIDs: [String]?      // 끄는 동안 보이는 순서
    @State private var pendingDragID: String?
    @State private var lastTarget: String?
    @State private var lastReorder: (time: Date, point: CGPoint)?
    @State private var lastPoint: CGPoint = .zero
    @State private var gridFrame: CGRect = .zero
    @State private var metrics = ScrollMetrics()
    @State private var scrollPos = ScrollPosition(edge: .top)
    @State private var autoScroll: Task<Void, Never>?
    @State private var zoneFrames: [Int: CGRect] = [:]   // 0: 맨 앞, 1: 취소, 2: 맨 뒤
    @State private var originSlots: [Int] = []           // 끌기 전 원래 자리(칸 번호) → 파란 테두리
    @State private var dragStartOffset: CGFloat?           // 취소 시 되돌릴 스크롤 위치 (날짜 구분이 사라졌을 때)
    @State private var contentFrame: CGRect = .zero      // 그리드 내용 전체의 화면 위치 (스크롤 따라 이동)
    @State private var headerH: CGFloat = 40
    @State private var lastDragEvent = Date()
    @State private var exitCheck: Task<Void, Never>?
    @State private var customNotice: SortMode?    // 사용자 설정으로 바뀌기 전 정렬 (되돌리기용)
    @State private var hoverZone: Int?
    @State private var confirmDelete = false
    @State private var playlist: Playlist?
    @State private var pickerIDs: [String]?
    @State private var inboxScoped: [String] = []        // 이 탭 범위의 정리함 항목
    @State private var doneNotice: (ids: [String: Date], count: Int)?   // 완료 되돌리기
    @State private var doneNoticeID = UUID()
    // 하위 앨범 (분류 칩)
    @State private var subSel = Set<String>()            // 고른 하위 앨범 ("unc" = 미분류)
    @State private var subCounts: [String: Int] = [:]
    @State private var subTotal = 0
    @State private var showNewSub = false
    @State private var subName = ""
    @State private var openChild: AlbumRoute?
    @State private var renamingSub: PHAssetCollection?
    @State private var deletingSub: PHAssetCollection?
    @State private var subOrder: [String]?                // 칩 순서를 끌어서 바꾸는 중 (화면용)
    @State private var draggingSub: String?
    @State private var chipFrames: [String: CGRect] = [:]
    @State private var chipDragX: CGFloat = 0
    @State private var chipMoved = false
    @State private var selPoint: CGPoint = .zero
    @State private var selBandEntry: CGFloat?
    @State private var selArmed = false
    @State private var fromSnapshot = false
    @State private var selScroll: Task<Void, Never>?
    @AppStorage(Similarity.visionKey) private var simVision = Similarity.defaultVision
    @State private var chipGrab: CGFloat = 0
    @State private var chipGrabSet = false
    @State private var chipActions: PHAssetCollection?

    private let spacing: CGFloat = 2
    private var cols: Int { max(3, Int(width / 100)) }
    private var pitch: CGFloat { (width - spacing * CGFloat(cols - 1)) / CGFloat(cols) + spacing }

    private var isAlbum: Bool { if case .album = source { true } else { false } }
    private var isRated: Bool { if case .rated = source { true } else { false } }
    private var showsMediaFilter: Bool { source != .videos && source != .animated }

    /// 탭·앨범마다 따로 기억하는 설정의 이름 (검색 화면은 기억 안 함)
    private var prefsKey: String? {
        if searchMode { return nil }
        return Self.key(source)
    }

    private static func key(_ s: Source) -> String {
        switch s {
        case .all: "all"
        case .favorites: "favorites"
        case .videos: "videos"
        case .animated: "animated"
        case .album(let id): "album:" + id
        case .rated: "rated"
        case .inbox(let b): "inbox:" + key(b)
        }
    }

    private var isInbox: Bool { source.isInbox }
    private var defaultSort: SortMode { isInbox ? .added : hasLabels ? .custom : .newest }
    /// NAI 스튜디오 이름표가 있는 앨범: 처음부터 캐릭터별로 (앨범 순서로) 본다
    private var hasLabels: Bool {
        guard case .album(let id) = source, !NAILabels.all.isEmpty else { return false }
        return library.folderPath(id).last?.title == NAILabels.folderTitle
    }
    private var charSections: [GridSection] { assets.sections.filter { $0.id.hasPrefix("char-") } }

    /// 캐릭터 제목 줄로 바로 가기 (칸 크기가 모두 같아 위치를 계산할 수 있다)
    private func jump(to sec: GridSection) {
        var y: CGFloat = 0
        for s in assets.sections {
            if s.id == sec.id { break }
            y += headerH + spacing + CGFloat((s.count + cols - 1) / cols) * pitch
        }
        withAnimation(.snappy(duration: 0.35)) { setContentOffset(y - metrics.insetTop) }
    }
    /// 이 탭에 정리함 입구를 보여줄지 (보관함 · 즐겨찾기 · 동영상 · 움직이는 항목)
    private var hasInboxEntry: Bool {
        guard !searchMode else { return false }
        switch source {
        case .all, .favorites, .videos, .animated: return true
        default: return false
        }
    }
    private var inbox: Inbox { Inbox.shared }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: cols),
                      spacing: spacing, pinnedViews: [.sectionHeaders]) {
                if liveIDs != nil || assets.sections.isEmpty {
                    cells((liveIDs ?? assets.ids)[...])
                } else {
                    ForEach(assets.sections) { sec in
                        Section {
                            cells(assets.ids[sec.start..<(sec.start + sec.count)])
                        } header: {
                            if !sec.title.isEmpty {
                                HStack {
                                    if sec.id.hasPrefix("char-") {
                                        // 제목을 누르면 다른 캐릭터로 바로 가기
                                        Menu {
                                            ForEach(charSections) { s in Button(s.title) { jump(to: s) } }
                                        } label: {
                                            HStack(spacing: 5) {
                                                Text(sec.title)
                                                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                                            }
                                            .font(.subheadline.weight(.bold)).foregroundStyle(Color.primary)
                                            .padding(.horizontal, 12).padding(.vertical, 6)
                                        }
                                        .glassEffect(.regular.interactive(), in: .capsule)
                                    } else {
                                        Text(sec.title)
                                            .font(.subheadline.weight(.bold))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .glassEffect(.regular, in: .capsule)
                                    }
                                    Spacer()
                                    if (sec.id.hasPrefix("sim-") && sec.id != "sim-rest") || (sec.id.hasPrefix("char-") && sel.selecting) {
                                        // 묶음 한 번에 선택
                                        Button("선택") {
                                            let ids = Array(assets.ids[sec.start..<(sec.start + sec.count)])
                                            sel.selecting = true
                                            sel.set(sel.ids.union(ids), addingInOrder: ids)
                                        }
                                        .font(.subheadline.weight(.semibold))
                                        .buttonStyle(.glass)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if $0 > 0 { headerH = $0 } }
                            }
                        }
                    }
                }
            }
            .gesture(SelectPan(enabled: sel.selecting,
                               onBegan: dragBegan, onChanged: dragChanged,
                               onEnded: {
                                   drag = nil; selScroll?.cancel(); selScroll = nil
                                   selArmed = false; selBandEntry = nil
                               }))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { contentFrame = $0 }
            // 끄는 동안 손가락 위치를 계속 받는다 (이동으로 표시)
            .onDrop(of: [.text], delegate: GridDrop(onUpdate: gridDragMoved, onExit: gridDragExited,
                                                    onPerform: finishDrag))
        }
        .scrollPosition($scrollPos)
        .onScrollGeometryChange(for: ScrollMetrics.self) { g in
            ScrollMetrics(offsetY: g.contentOffset.y, insetTop: g.contentInsets.top, insetBottom: g.contentInsets.bottom,
                          contentH: g.contentSize.height, containerH: g.containerSize.height)
        } action: { _, m in metrics = m }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { gridFrame = $0 }
        .onDragSessionUpdated { handleDrag($0) }
        .environment(sel)
        .overlay(alignment: .bottom) {
            if dragIDs != nil { dropZonesBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .animation(.spring(duration: 0.3), value: dragIDs == nil)
        .overlay(alignment: .bottom) {
            if let before = customNotice {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("사용자 설정 정렬로 바뀌었어요").font(.subheadline.weight(.semibold))
                        if before.hasDateSections {
                            Text("직접 옮긴 순서라 날짜 구분은 숨겨져요").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Button("되돌리기") {
                        prefs.sort = before
                        withAnimation { customNotice = nil }
                    }
                    .font(.subheadline.weight(.bold))
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            if let n = doneNotice {
                HStack(spacing: 12) {
                    Label("완료 · \(n.count)개", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                    Button("되돌리기") {
                        inbox.restore(n.ids)
                        withAnimation { doneNotice = nil }
                    }
                    .font(.subheadline.weight(.bold))
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if isAlbum && !searchMode { subAlbumBar }
                if sel.selecting { selectionBar }
                if !sel.selecting && (hasInboxEntry || isInbox) { inboxBar }
                if !sel.selecting && !searchMode && (prefs.filter.isActive || prefs.sort != defaultSort || prefs.grouping) {
                    activeChips
                }
            }
        }
        .sheet(isPresented: $showPanel) {
            FilterPanel(prefs: $prefs, resultCount: assets.count,
                        showMedia: showsMediaFilter, showRating: !isRated,
                        showUnalbumed: !isAlbum, showFavorites: source != .favorites,
                        allowCustom: isAlbum)
        }
        .overlay(alignment: .bottom) {
            if sel.selecting, dragIDs == nil, !playableSelection.isEmpty {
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
                if isInbox && !prefs.filter.isActive {
                    ContentUnavailableView("모두 정리했어요", systemImage: "tray",
                                           description: Text("새로 들어온 항목이 여기에 모여요."))
                } else {
                    ContentUnavailableView(searchMode ? "검색 결과 없음" : "항목 없음", systemImage: "photo")
                }
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .toolbar(sel.selecting || dragIDs != nil ? .hidden : .automatic, for: .tabBar)
        .modifier(SearchModifier(enabled: searchMode, text: $query, shown: $searchShown))
        .onAppear { if searchMode { searchShown = true } }
        .onChange(of: sel.selecting) { _, v in viewer.selectionActive = v }
        .onDisappear { if sel.selecting { viewer.selectionActive = false } }
        .task(id: ReloadKey(version: library.version, inbox: inbox.revision, prefs: prefs, query: query, sub: subSel, vision: simVision, diamonds: Diamonds.shared.ids.hashValue)) {
            if !prefsLoaded {
                prefsLoaded = true
                if let k = prefsKey {
                    let saved = ViewPrefs.load(k, defaultSort: defaultSort)
                    if saved != prefs { prefs = saved; return }   // 바뀌면 이 작업이 새 설정으로 다시 실행됨
                }
            }
            await reload()
        }
        .onChange(of: prefs) { _, p in
            if let k = prefsKey { p.save(k) }
            if p.sort == .sizeDesc || p.sort == .sizeAsc { library.ensureSizes() }
            if p.grouping { library.ensureHashes() }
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
        .navigationDestination(item: $openChild) { r in
            GridContent(title: r.title, source: .album(r.id))
        }
        .alert("새 하위 앨범", isPresented: $showNewSub) {
            TextField("이름", text: $subName)
            Button("만들기") {
                let n = subName
                guard let parent = currentAlbumID.flatMap(PhotoLibrary.album) else { return }
                Task { _ = await library.createSubAlbum(n, under: parent) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("이 앨범 안에서 다시 나눠 볼 분류를 만들어요.")
        }
        .alert("이름 변경", isPresented: Binding(get: { renamingSub != nil }, set: { if !$0 { renamingSub = nil } })) {
            TextField("이름", text: $subName)
            Button("변경") {
                if let a = renamingSub { let n = subName; Task { await library.renameAlbum(a, n) } }
            }
            Button("취소", role: .cancel) {}
        }
        .confirmationDialog("'\(deletingSub?.localizedTitle ?? "")' 하위 앨범 삭제",
                            isPresented: Binding(get: { deletingSub != nil }, set: { if !$0 { deletingSub = nil } }),
                            titleVisibility: .visible) {
            Button("하위 앨범 삭제", role: .destructive) {
                if let a = deletingSub {
                    subSel.remove(a.localIdentifier)
                    Task { await library.deleteAlbum(a) }
                }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("분류만 없어지고 사진은 이 앨범과 보관함에 그대로 남아요. 그 안의 하위 앨범도 같이 없어져요.")
        }
        .confirmationDialog(chipActions?.localizedTitle ?? "",
                            isPresented: Binding(get: { chipActions != nil }, set: { if !$0 { chipActions = nil } }),
                            titleVisibility: .visible) {
            if let k = chipActions {
                Button("열기") { openChild = AlbumRoute(id: k.localIdentifier, title: k.localizedTitle ?? "") }
                Button("이름 변경") { subName = k.localizedTitle ?? ""; renamingSub = k }
                Button("하위 앨범 삭제", role: .destructive) { deletingSub = k }
                Button("취소", role: .cancel) {}
            }
        } message: {
            Text("꾹 누른 채 옆으로 끌면 순서를 바꿀 수 있어요.")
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
        if !loaded { return assets.count > 0 ? "지난 화면 표시 중 · 전체 불러오는 중…" : "불러오는 중…" }
        var t = "\(assets.count)개"
        // 정렬·묶기를 켠 경우에만 진행률을 읽는다 (안 켰으면 진행률이 바뀌어도 이 화면은 다시 그려지지 않게)
        if prefs.grouping, let p = library.hashProgress {
            t += " · 비슷한 항목 찾는 중 \(Int(p * 100))%"
        } else if prefs.sort == .sizeDesc || prefs.sort == .sizeAsc, let p = library.sizingProgress {
            t += " · 용량 읽는 중 \(Int(p * 100))%"
        } else if library.indexing && (source == .animated || prefs.filter.media.contains(.animated)
                                         || prefs.filter.unalbumed || searchMode) {
            t += " · 분석 중…"
        }
        return t
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if !searchMode && !sel.selecting {
            ToolbarItem(placement: .topBarLeading) { SidebarButton() }
            ToolbarItem(placement: .topBarLeading) { SectionJumpButton(to: .ftp) }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if sel.selecting {
                Button(isInbox ? "취소" : "완료") { endSelection() }
            } else {
                if !searchMode && !isAlbum {
                    NavigationLink {
                        GridContent(title: "검색", source: .all, searchMode: true)
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                }
                // 누르면 패널, 길게 누르면 바로 해제
                Menu {
                    Button("필터 모두 해제", systemImage: "xmark.circle") { prefs.filter = GridFilter() }
                        .disabled(!prefs.filter.isActive)
                    Button("정렬 기본값(\(defaultSort.title))", systemImage: "arrow.uturn.backward") { prefs.sort = defaultSort }
                        .disabled(prefs.sort == defaultSort)
                } label: {
                    Image(systemName: prefs.filter.isActive || prefs.sort != defaultSort || prefs.grouping
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease")
                } primaryAction: {
                    showPanel = true
                }
                Button("선택") { sel.selecting = true }
            }
        }
    }

    private func cells(_ ids: ArraySlice<String>) -> some View {
        // 원래 자리에 지금 와 있는 칸들 (사진이 바뀌어도 자리는 그대로)
        let originIDs: Set<String> = liveIDs.map { l in Set(originSlots.compactMap { l.indices.contains($0) ? l[$0] : nil }) } ?? []
        let start = ids.startIndex, end = ids.endIndex
        let showClusters = liveIDs == nil && !assets.cluster.isEmpty
        return ForEach(ids, id: \.self) { id in
            if let i = assets.indexOf[id] {
                let asset = assets[i]
                Thumbnail(asset: asset, inGrid: true)
                    .modifier(ClusterCard(info: showClusters ? clusterInfo(i, start: start, end: end) : nil,
                                          spacing: spacing,
                                          selecting: sel.selecting,
                                          onSelectAll: { selectCluster(of: id) }))
                    .opacity(dragIDs?.contains(id) == true ? 0.45 : 1)
                    .overlay {
                        if dragIDs?.contains(id) == true {
                            // 놓이게 될 자리
                            Rectangle().strokeBorder(Color.red, lineWidth: 3)
                        } else if originIDs.contains(id) {
                            // 원래 있던 자리 (다른 사진이 채워져도 자리 표시는 그대로)
                            Rectangle().strokeBorder(Color.blue, style: StrokeStyle(lineWidth: 3, dash: [7, 4]))
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { tap(id) }
                    .contextMenu {
                        quickActions(asset)
                    } preview: {
                        let others = groupCount(for: id) - 1
                        AssetPreview(asset: asset)
                            .overlay(alignment: .topTrailing) {
                                if others > 0 {
                                    Text("외 \(others)개")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 10).padding(.vertical, 5)
                                        .background(Color.accentColor, in: .capsule)
                                        .padding(8)
                                }
                            }
                    }
                    .modifier(ReorderModifier(enabled: !searchMode, id: id, asset: asset,
                                              count: movingIDs(for: id).count,
                                              stack: stackAssets(for: id),
                                              stackImages: dragImages(for: id),
                                              cellSize: (width - spacing * CGFloat(cols - 1)) / CGFloat(cols),
                                              onLift: { pendingDragID = id },
                                              onMove: { cellDragMoved(id, $0) },
                                              onDrop: finishDrag))
            }
        }
    }

    /// 제목 아래: 지금 걸린 정렬·필터 칩. 칩의 ✕로 하나씩 끄기
    private var activeChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if prefs.sort != defaultSort {
                    Button { showPanel = true } label: {
                        Label(prefs.sort.title, systemImage: "arrow.up.arrow.down")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                if prefs.grouping {
                    Button { prefs.group = nil } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.on.square")
                            Text(prefs.loose == true ? "비슷한 것끼리" : "거의 같은 것끼리")
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        }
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
            viewer.open(assets, at: i, inbox: isInbox)
        }
    }

    private func endSelection() {
        sel.selecting = false
        sel.ids.removeAll()
    }

    /// 앨범 위쪽: 경로 + 분류 칩 [전체] [하위 앨범들] [미분류] [+]
    @ViewBuilder
    private var subAlbumBar: some View {
        if let albumID = currentAlbumID {
            let kids = library.tree.children[albumID] ?? []
            let path = library.tree.path(albumID)
            VStack(alignment: .leading, spacing: 4) {
                if path.count > 1 {
                    Text(path.compactMap { PhotoLibrary.album($0)?.localizedTitle }.joined(separator: " › "))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal)
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        if !kids.isEmpty {
                            subChip("전체", count: subTotal, on: subSel.isEmpty) { subSel = [] }
                            ForEach(orderedKids(kids), id: \.localIdentifier) { k in
                                let id = k.localIdentifier
                                subChip(k.localizedTitle ?? "", count: subCounts[id], on: subSel.contains(id),
                                        hasKids: !(library.tree.children[id] ?? []).isEmpty,
                                        onOpen: { openChild = AlbumRoute(id: id, title: k.localizedTitle ?? "") }) {
                                    if subSel.contains(id) { subSel.remove(id) } else { subSel.insert(id) }
                                }
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("chips")) } action: { chipFrames[id] = $0 }
                                .scaleEffect(draggingSub == id ? 1.12 : 1)
                                .shadow(color: .black.opacity(draggingSub == id ? 0.25 : 0), radius: 6, y: 2)
                                .offset(x: draggingSub == id ? chipDragX - chipGrab - (chipFrames[id]?.midX ?? chipDragX) : 0)
                                .zIndex(draggingSub == id ? 1 : 0)
                                // 끄는 칩은 자리가 바뀌어도 애니메이션 없이 손가락 밑에 그대로 (튕겨 나가지 않게)
                                .transaction { t in if draggingSub == id { t.animation = nil } }
                                // 꾹 누른 채 움직이면 순서 바꾸기, 움직이지 않고 떼면 메뉴
                                .highPriorityGesture(
                                    LongPressGesture(minimumDuration: 0.35)
                                        .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("chips")))
                                        .onChanged { v in
                                            guard case .second(true, let d) = v else { return }
                                            if draggingSub == nil {
                                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                                subOrder = kids.map(\.localIdentifier)
                                                chipMoved = false
                                                chipDragX = chipFrames[id]?.midX ?? 0
                                                chipGrab = 0
                                                chipGrabSet = false
                                                draggingSub = id
                                            }
                                            if let d {
                                                if !chipGrabSet {
                                                    // 잡은 위치를 기억해서 칩이 손가락 쪽으로 튀지 않게
                                                    chipGrab = d.startLocation.x - (chipFrames[id]?.midX ?? d.startLocation.x)
                                                    chipGrabSet = true
                                                }
                                                if abs(d.translation.width) > 8 { chipMoved = true }
                                                chipDragX = d.location.x
                                                if chipMoved { reorderChip(id, at: d.location.x - chipGrab) }
                                            }
                                        }
                                        .onEnded { _ in
                                            if chipMoved {
                                                commitSubOrder(albumID)
                                            } else {
                                                withAnimation(.snappy(duration: 0.15)) { draggingSub = nil }
                                                subOrder = nil
                                                chipActions = k
                                            }
                                        }
                                )
                            }
                            subChip("미분류", count: subCounts["unc"], on: subSel.contains("unc")) {
                                if subSel.contains("unc") { subSel.remove("unc") } else { subSel.insert("unc") }
                            }
                        }
                        Button { subName = ""; showNewSub = true } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus")
                                if kids.isEmpty { Text("하위 앨범") }
                            }
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10).padding(.vertical, 7)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 4)
                    .coordinateSpace(.named("chips"))
                }
                .scrollIndicators(.hidden)
                .scrollDisabled(draggingSub != nil)
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private var recentSection: some View {
        let recents = recentTargets
        if !recents.isEmpty {
            Section("최근 넣은 곳에 바로 넣기") {
                ForEach(recents, id: \.localIdentifier) { a in
                    Button(pathTitle(a.localIdentifier), systemImage: "clock.arrow.circlepath") { addSelection(to: a) }
                }
            }
        }
    }

    /// 묶음 카드 모양: 같은 묶음인 이웃 쪽은 배경을 이어 붙인다
    private func clusterInfo(_ i: Int, start: Int, end: Int) -> ClusterCard.Info? {
        let ids = assets.ids
        guard let g = assets.cluster[ids[i]] else { return nil }
        let col = (i - start) % cols
        func same(_ j: Int) -> Bool { j >= start && j < end && assets.cluster[ids[j]] == g }
        let n = assets.clusterSize[g] ?? 0
        // 개수 배지: 상자 첫 줄의 오른쪽 끝 칸
        var badgeAt = -1
        if let f = assets.clusterFirst[g], let fi = assets.indexOf[f] {
            let fcol = (fi - start) % cols
            badgeAt = min(fi + (cols - fcol) - 1, fi + n - 1)
        }
        return ClusterCard.Info(
            tint: g % 2,
            left: col > 0 && same(i - 1),
            right: col < cols - 1 && same(i + 1),
            top: same(i - cols),
            bottom: same(i + cols),
            badge: i == badgeAt ? n : nil,
            selectBadge: assets.clusterFirst[g] == ids[i] ? n : nil)
    }

    private func clusterIDs(of id: String) -> [String] {
        guard let g = assets.cluster[id] else { return [] }
        return assets.ids.filter { assets.cluster[$0] == g }
    }

    private func selectCluster(of id: String) {
        let ids = clusterIDs(of: id)
        guard !ids.isEmpty else { return }
        sel.selecting = true
        if ids.allSatisfy(sel.ids.contains) {
            sel.ids.subtract(ids)
        } else {
            sel.set(sel.ids.union(ids), addingInOrder: ids)
        }
    }

    /// 지금 칩으로 고른 하위 앨범들
    private var pickedSubs: [PHAssetCollection] {
        guard let id = currentAlbumID else { return [] }
        return (library.tree.children[id] ?? []).filter { subSel.contains($0.localIdentifier) }
    }

    /// 분류 칩. 골라진 칩에는 오른쪽에 '›'가 붙고, 그걸 누르면 그 하위 앨범으로 들어간다
    private func subChip(_ title: String, count: Int?, on: Bool, hasKids: Bool = false,
                         onOpen: (() -> Void)? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 4) {
                    Text(title)
                    if let count { Text("\(count)").monospacedDigit().opacity(0.7) }
                    if hasKids { Image(systemName: "square.stack").font(.system(size: 9, weight: .bold)).opacity(0.7) }
                }
                .padding(.leading, 11).padding(.trailing, on && onOpen != nil ? 6 : 11).padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if on, let onOpen {
                Rectangle().fill(.white.opacity(0.45)).frame(width: 1, height: 14)
                Button(action: onOpen) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .heavy))
                        .padding(.leading, 7).padding(.trailing, 10).padding(.vertical, 7)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(on ? Color.white : Color.primary)
        .glassEffect(on ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: .capsule)
        .animation(.snappy(duration: 0.2), value: on)
    }

    private func orderedKids(_ kids: [PHAssetCollection]) -> [PHAssetCollection] {
        guard let subOrder else { return kids }
        let rank = Dictionary(subOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return kids.sorted { (rank[$0.localIdentifier] ?? .max) < (rank[$1.localIdentifier] ?? .max) }
    }

    /// 끄는 칩이 다른 칩 위로 오면 그 자리로
    /// 손가락이 옆 칩의 가운데를 넘어가면 자리를 바꾼다 (바꾼 뒤엔 그 칩이 반대편에 있어서 되돌아가지 않음)
    private func reorderChip(_ d: String, at x: CGFloat) {
        guard var order = subOrder, let from = order.firstIndex(of: d) else { return }
        for (k, other) in order.enumerated() where other != d {
            guard let f = chipFrames[other], x >= f.minX, x <= f.maxX else { continue }
            if (k > from && x > f.midX) || (k < from && x < f.midX) {
                order.remove(at: from)
                order.insert(d, at: k)
                withAnimation(.snappy(duration: 0.2)) { subOrder = order }
                UISelectionFeedbackGenerator().selectionChanged()
            }
            return
        }
    }

    /// 놓으면 사진 앱 폴더 순서에도 저장
    private func commitSubOrder(_ albumID: String) {
        guard draggingSub != nil else { return }
        let order = subOrder
        withAnimation(.snappy(duration: 0.2)) { draggingSub = nil }
        guard let order else { return }
        Task {
            await library.reorderSubAlbums(of: albumID, order)
            subOrder = nil
        }
    }

    /// 앨범 버튼 메뉴: 최근 보낸 곳 (경로 표시)
    private var recentTargets: [PHAssetCollection] {
        Array(AlbumTree.recent().filter { $0 != currentAlbumID }.prefix(5).compactMap(PhotoLibrary.album))
    }

    private func pathTitle(_ id: String) -> String { library.pathTitle(id) }

    private func addSelection(to album: PHAssetCollection) {
        let ids = Array(sel.ids)
        Task { await library.add(ids: ids, to: album, moveFrom: nil); endSelection() }
    }

    /// 선택 모드: 제목 오른쪽 아래에 처분 메뉴 (선택 → 전체 선택 → 처분이 위쪽에서 한 번에)
    private var selectionBar: some View {
        let none = sel.ids.isEmpty
        let all = sel.ids.count == assets.count && assets.count > 0
        return HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button(all ? "전체 해제" : "전체 선택") {
                if all { sel.ids.removeAll() } else { sel.set(Set(assets.ids), addingInOrder: assets.ids) }
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.glass)
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    Menu {
                        Button("즐겨찾기에 추가", systemImage: "heart") { favorite(true) }
                        Button("즐겨찾기 해제", systemImage: "heart.slash") { favorite(false) }
                    } label: { barIcon("heart") }
                    Menu {
                        Button("💎") { rate(6) }
                        ForEach((1...5).reversed(), id: \.self) { n in
                            Button(String(repeating: "★", count: n)) { rate(n) }
                        }
                        Button("별점 지우기", systemImage: "star.slash") { rate(0) }
                    } label: { barIcon("star") }
                    if isAlbum {
                        Menu {
                            recentSection
                            Button("다른 앨범에 추가", systemImage: "plus.square.on.square") { picker = .add }
                            Button("다른 앨범으로 옮기기", systemImage: "arrow.right.square") { picker = .move }
                            ForEach(pickedSubs, id: \.localIdentifier) { k in
                                Button("'\(k.localizedTitle ?? "")'에서 빼기", systemImage: "minus.square") {
                                    let ids = Array(sel.ids)
                                    Task { await library.remove(ids: ids, from: k); endSelection() }
                                }
                            }
                            Button("이 앨범에서 제거", systemImage: "minus.circle", role: .destructive) { removeFromAlbum(Array(sel.ids)) }
                        } label: { barIcon("rectangle.stack") }
                    } else {
                        Menu {
                            recentSection
                            Button("앨범에 추가", systemImage: "plus.square.on.square") { picker = .add }
                        } label: { barIcon("rectangle.stack.badge.plus") }
                    }
                    Button {
                        if isAlbum { confirmDelete = true } else { deleteItems(Array(sel.ids)) }
                    } label: { barIcon("trash", tint: .red) }
                }
            }
            .disabled(none)
            .opacity(none ? 0.5 : 1)
            if isInbox {
                Button { completeItems(Array(sel.ids)) } label: {
                    Label("완료", systemImage: "checkmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(.green).interactive(), in: .capsule)
                .disabled(none)
                .opacity(none ? 0.5 : 1)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    private func barIcon(_ name: String, tint: Color = .primary) -> some View {
        Image(systemName: name)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 38, height: 38)
            .glassEffect(.regular.interactive(), in: .circle)
    }

    /// 정리함 '완료' 처분: 사진은 그대로, 정리함에서만 뺀다 (5초 동안 되돌리기)
    private func completeItems(_ ids: [String]) {
        let saved = inbox.snapshot(ids)
        guard !saved.isEmpty else { return }
        inbox.complete(ids)
        endSelection()
        let token = UUID()
        doneNoticeID = token
        withAnimation { doneNotice = (saved, saved.count) }
        Task {
            try? await Task.sleep(for: .seconds(5))
            if doneNoticeID == token { withAnimation { doneNotice = nil } }
        }
    }

    private var inboxTitle: String {
        switch source.base {
        case .videos: "동영상 정리함"
        case .animated: "움직이는 항목 정리함"
        case .favorites: "즐겨찾기 정리함"
        default: "정리함"
        }
    }

    /// 제목 아래: [정리함 n ›]  모두 읽음
    @ViewBuilder
    private var inboxBar: some View {
        let scope: [String] = isInbox ? assets.ids : inboxScoped
        let unreadIDs = scope.filter { inbox.unread.contains($0) }
        if isInbox ? !unreadIDs.isEmpty : !scope.isEmpty {
            HStack(spacing: 12) {
                if !isInbox {
                    NavigationLink {
                        GridContent(title: inboxTitle, source: .inbox(source))
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "tray.full.fill")
                            Text("정리함")
                            Text("\(scope.count)").monospacedDigit().foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                Spacer()
                if !unreadIDs.isEmpty {
                    Button("모두 읽음") { withAnimation { inbox.markRead(unreadIDs) } }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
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

    /// 선택된 항목을 길게 누르면 선택한 것 전부가 대상
    private func groupCount(for id: String) -> Int {
        sel.selecting && sel.ids.contains(id) ? sel.ids.count : 1
    }

    /// 길게 눌렀을 때 메뉴
    @ViewBuilder
    private func quickActions(_ asset: PHAsset) -> some View {
        let id = asset.localIdentifier
        if groupCount(for: id) > 1 {
            groupActions(Array(sel.order))
        } else {
            singleActions(asset)
        }
    }

    @ViewBuilder
    private func groupActions(_ ids: [String]) -> some View {
        Section("선택한 \(ids.count)개") {
            Button("즐겨찾기에 추가", systemImage: "heart") { Task { await library.setFavorite(ids: ids, true) } }
            Button("즐겨찾기 해제", systemImage: "heart.slash") { Task { await library.setFavorite(ids: ids, false) } }
            Menu {
                ForEach([6, 5, 4, 3, 2, 1], id: \.self) { n in
                    Button(n == 6 ? "💎" : String(repeating: "★", count: n)) { Task { await library.setRating(ids: ids, n) } }
                }
                Button("별점 지우기", systemImage: "star.slash") { Task { await library.setRating(ids: ids, 0) } }
            } label: {
                Label("별점", systemImage: "star")
            }
            Button("앨범에 추가", systemImage: "rectangle.stack.badge.plus") {
                pickerIDs = ids
                picker = .add
            }
            if isAlbum {
                Button("이 앨범에서 제거", systemImage: "minus.circle") { removeFromAlbum(ids) }
            }
            if isInbox {
                Button("완료", systemImage: "checkmark.circle") { completeItems(ids) }
            }
        }
        Button("삭제", systemImage: "trash", role: .destructive) { deleteItems(ids) }
    }

    @ViewBuilder
    private func singleActions(_ asset: PHAsset) -> some View {
        let id = asset.localIdentifier
        Button("선택", systemImage: "checkmark.circle") {
            sel.selecting = true
            sel.ids.insert(id)
        }
        Button(asset.isFavorite ? "즐겨찾기 해제" : "즐겨찾기", systemImage: asset.isFavorite ? "heart.slash" : "heart") {
            Task { await library.setFavorite(ids: [id], !asset.isFavorite) }
        }
        Menu {
            ForEach([6, 5, 4, 3, 2, 1], id: \.self) { n in
                Button(n == 6 ? "💎" : String(repeating: "★", count: n)) { Task { await library.setRating(ids: [id], n) } }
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
        if isInbox {
            Button("완료", systemImage: "checkmark.circle") { completeItems([id]) }
        }
        if let g = assets.cluster[id], let n = assets.clusterSize[g] {
            Button("비슷한 항목 모두 선택 (\(n))", systemImage: "square.on.square") { selectCluster(of: id) }
        }
        Divider()
        Button("삭제", systemImage: "trash", role: .destructive) { deleteItems([id]) }
    }

    // MARK: 끌어서 옮기기

    /// 선택 모드에서 선택된 항목을 끌면 선택한 것 전부, 아니면 그 항목 하나
    private func movingIDs(for id: String) -> [String] {
        sel.selecting && sel.ids.contains(id) ? sel.order : [id]
    }

    /// 끌기 미리보기용: 이미 불러온 선명한 썸네일 (앞: 누른 항목, 뒤: 겹쳐 보일 항목)
    private func dragImages(for id: String) -> [UIImage] {
        guard sel.selecting, sel.ids.contains(id), sel.ids.count > 1 else { return [] }
        let ids = [id] + sel.order.lazy.filter { $0 != id }.prefix(2)
        return ids.map { viewer.images.object(forKey: $0 as NSString) ?? UIImage() }
    }

    /// 여러 개를 끌 때 뒤에 겹쳐 보일 다른 항목 (최대 2개)
    private func stackAssets(for id: String) -> [PHAsset] {
        guard sel.selecting, sel.ids.contains(id), sel.ids.count > 1 else { return [] }
        return sel.order.lazy.filter { $0 != id }.prefix(2).compactMap { assets.indexOf[$0].map { assets[$0] } }
    }

    /// iOS 27 끌기 세션: 끝(놓기·취소)만 받아서 확실히 정리
    private func handleDrag(_ session: DragSession) {
        if case .ended = session.phase { finishDrag() }
    }

    /// 그리드 위에서 손가락이 움직일 때 (실제 끌기 시작은 여기서)
    private func gridDragMoved(_ local: CGPoint) {
        lastDragEvent = Date()
        exitCheck?.cancel()
        if hoverZone != nil { hoverZone = nil }
    }

    /// 그리드 밖으로 나갔을 때: 맨 앞/맨 뒤 영역이 아니고 한동안 소식이 없으면 취소된 것으로 보고 정리
    private func gridDragExited() {
        exitCheck?.cancel()
        exitCheck = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if Task.isCancelled || hoverZone != nil { return }
            if Date().timeIntervalSince(lastDragEvent) > 2.4 { finishDrag() }
        }
    }

    private func hitID(_ p: CGPoint) -> String? {
        viewer.frames.first { $0.value.contains(p) && assets.indexOf[$0.key] != nil }?.key
    }

    private func startDrag(_ id: String) {
        dragStartOffset = assets.sections.isEmpty ? nil : metrics.offsetY
        dragIDs = movingIDs(for: id)
        let ms = Set(dragIDs ?? [])
        originSlots = assets.ids.indices.filter { ms.contains(assets.ids[$0]) }
        lastTarget = nil
        lastReorder = nil
        guard !assets.sections.isEmpty, let idx = assets.indexOf[id], let r = viewer.frames[id] else {
            liveIDs = assets.ids
            return
        }
        // 날짜 구분이 사라지면 제목 높이와 각 날짜 마지막 줄의 빈칸이 함께 없어져 사진이 당겨진다.
        // 끌던 사진이 정리 후 몇 번째 줄에 오는지 계산해 그 줄을 지금과 같은 높이에 둔다
        let cellW = (width - spacing * CGFloat(cols - 1)) / CGFloat(cols)
        let pitch = cellW + spacing
        let rowY = CGFloat(idx / cols) * pitch                       // 정리 후 내용 안 위치
        let nowY = r.minY - gridFrame.minY + metrics.offsetY          // 지금 내용 안 위치
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            liveIDs = assets.ids
            setContentOffset(metrics.offsetY + (rowY - nowY))
        }
        // 한 프레임 뒤 실제 위치로 미세 보정
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            if let newY = viewer.frames[id]?.minY, abs(newY - r.minY) > 1 {
                withTransaction(t) { setContentOffset(metrics.offsetY + (newY - r.minY)) }
            }
        }
    }

    /// 손가락이 올라간 칸이 직접 알려준다 (좌표 변환 없이)
    private func cellDragMoved(_ id: String, _ local: CGPoint) {
        lastDragEvent = Date()
        exitCheck?.cancel()
        if dragIDs == nil {
            startDrag(pendingDragID ?? id)
            return
        }
        guard let r = viewer.frames[id] else { return }
        let p = CGPoint(x: r.minX + local.x, y: r.minY + local.y)
        lastPoint = p
        if hoverZone != nil { hoverZone = nil }
        // 칸 가운데 부분에 들어왔을 때만
        let inner = CGRect(origin: .zero, size: r.size).insetBy(dx: r.width * 0.22, dy: r.height * 0.22)
        if inner.contains(local) { reorder(onto: id, at: p) }
        if edgeSpeed(p) != 0 { runAutoScroll() }
    }

    private func updateDrag(_ p: CGPoint) {
        let zone = zoneFrames.first { $0.value.insetBy(dx: -6, dy: -10).contains(p) }?.key
        if zone != hoverZone { withAnimation(.spring(duration: 0.2)) { hoverZone = zone } }
        guard zone == nil else { return }
        reorderToward(p)
        if edgeSpeed(p) != 0 { runAutoScroll() }
    }

    /// 손가락이 다른 칸의 가운데 부분에 들어왔을 때만 한 번 옮긴다 (흔들림 방지)
    private func reorderToward(_ p: CGPoint) {
        guard let m = dragIDs, let l = liveIDs else { return }
        // 지나간 칸에서 손가락이 벗어나면 다시 옮길 수 있게
        if let lt = lastTarget, let r = viewer.frames[lt], !r.contains(p) { lastTarget = nil }
        // 이 화면의 칸만 찾는다 (다른 탭에 남은 칸 위치와 헷갈리지 않게)
        guard let (hit, rect) = viewer.frames.first(where: { $0.value.contains(p) && assets.indexOf[$0.key] != nil })
                .map({ ($0.key, $0.value) })
        else { return }
        let ms = Set(m)
        if ms.contains(hit) { return }
        guard rect.insetBy(dx: rect.width * 0.22, dy: rect.height * 0.22).contains(p) else { return }
        reorder(onto: hit, at: p)
    }

    private func reorder(onto hit: String, at p: CGPoint) {
        guard let m = dragIDs, let l = liveIDs else { return }
        let ms = Set(m)
        if ms.contains(hit) { return }
        if let lt = lastTarget, lt != hit { lastTarget = nil }
        guard hit != lastTarget else { return }
        if let r = lastReorder,
           Date().timeIntervalSince(r.time) < 0.22 || hypot(p.x - r.point.x, p.y - r.point.y) < 10 { return }
        guard let oldT = l.firstIndex(of: hit), let firstM = l.firstIndex(where: { ms.contains($0) }) else { return }
        let block = l.filter { ms.contains($0) }
        var rest = l.filter { !ms.contains($0) }
        guard let t = rest.firstIndex(of: hit) else { return }
        rest.insert(contentsOf: block, at: oldT > firstM ? t + 1 : t)
        lastTarget = hit
        lastReorder = (Date(), p)
        withAnimation(.snappy(duration: 0.22)) { liveIDs = rest }
    }

    /// 스크롤 위치 지정. scrollTo(y:)는 상단 막대 높이를 뺀 기준이라 그만큼 더해준다
    private func setContentOffset(_ y: CGFloat) {
        let minY = -metrics.insetTop
        let maxY = max(minY, metrics.contentH - metrics.containerH + metrics.insetBottom)
        scrollPos.scrollTo(y: min(max(y, minY), maxY) + metrics.insetTop)
    }

    /// 끌어서 선택하다 위·아래 끝에 닿으면 자동으로 스크롤하면서 계속 선택
    private func selEdgeSpeed(_ p: CGPoint) -> CGFloat {
        let top = gridFrame.minY + metrics.insetTop
        let bottom = gridFrame.maxY - metrics.insetBottom
        let band: CGFloat = 90
        if p.y < top + band { return -max(2, min(1, (top + band - p.y) / band) * 14) }
        if p.y > bottom - band { return max(2, min(1, (p.y - (bottom - band)) / band) * 14) }
        return 0
    }

    private func runSelectScroll() {
        guard selScroll == nil else { return }
        selScroll = Task {
            while !Task.isCancelled, drag?.active == true, selArmed {
                let v = selEdgeSpeed(selPoint)
                if v == 0 { break }
                let minY = -metrics.insetTop
                let maxY = max(minY, metrics.contentH - metrics.containerH + metrics.insetBottom)
                let y = min(max(metrics.offsetY + v, minY), maxY)
                if abs(y - metrics.offsetY) < 0.5 { break }
                setContentOffset(y)
                try? await Task.sleep(for: .milliseconds(16))
                applySelection(at: selPoint)   // 손가락 밑으로 새로 들어온 칸까지 선택
            }
            selScroll = nil
        }
    }

    /// 위·아래 가장자리에 가까울수록 빠르게 스크롤
    private func edgeSpeed(_ p: CGPoint) -> CGFloat {
        let top = gridFrame.minY + metrics.insetTop
        let bottom = (zoneFrames.values.map(\.minY).min() ?? gridFrame.maxY - metrics.insetBottom) - 4
        let band: CGFloat = 110
        if p.y < top + band { return -max(2, min(1, (top + band - p.y) / band) * 11) }
        if p.y > bottom - band { return max(2, min(1, (p.y - (bottom - band)) / band) * 11) }
        return 0
    }

    private func runAutoScroll() {
        guard autoScroll == nil else { return }
        autoScroll = Task {
            while !Task.isCancelled, dragIDs != nil, hoverZone == nil {
                let v = edgeSpeed(lastPoint)
                if v == 0 { break }
                let minY = -metrics.insetTop
                let maxY = max(minY, metrics.contentH - metrics.containerH + metrics.insetBottom)
                let y = min(max(metrics.offsetY + v, minY), maxY)
                if abs(y - metrics.offsetY) < 0.5 { break }
                setContentOffset(y)
                try? await Task.sleep(for: .milliseconds(16))
                reorderToward(lastPoint)
            }
            autoScroll = nil
        }
    }

    private func finishDrag() {
        exitCheck?.cancel()
        autoScroll?.cancel()
        autoScroll = nil
        pendingDragID = nil
        guard let m = dragIDs, let live = liveIDs else { resetDrag(); return }
        if hoverZone == 1 {
            cancelDrag()
        } else if let zone = hoverZone {
            let ms = Set(m)
            let rest = live.filter { !ms.contains($0) }
            let block = live.filter { ms.contains($0) }
            liveIDs = zone == 0 ? block + rest : rest + block
            commitDrag(position: zone == 0 ? .front : .end)
        } else if live != assets.ids {
            commitDrag(position: nil)
        } else {
            withAnimation(.easeInOut(duration: 0.25)) { resetDrag() }
        }
    }

    /// 취소: 아무것도 바꾸지 않고, 날짜 구분과 스크롤 위치도 끌기 전으로
    private func cancelDrag() {
        let back = dragStartOffset
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            resetDrag()
            if let back { setContentOffset(back) }
        }
        if let back {
            Task {
                try? await Task.sleep(for: .milliseconds(60))
                withTransaction(t) { setContentOffset(back) }
            }
        }
    }

    private func resetDrag() {
        originSlots = []
        dragStartOffset = nil
        pendingDragID = nil
        dragIDs = nil
        liveIDs = nil
        hoverZone = nil
        lastTarget = nil
        lastReorder = nil
    }

    /// 끄는 동안 탭 막대 자리에 나타나는 '맨 앞으로 / 취소 / 맨 뒤로'
    private var dropZonesBar: some View {
        HStack(spacing: 10) {
            zoneButton(0, title: "맨 앞으로", systemImage: "arrow.up.to.line")
            zoneButton(1, title: nil, systemImage: "xmark")
            zoneButton(2, title: "맨 뒤로", systemImage: "arrow.down.to.line")
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    private func zoneButton(_ zone: Int, title: String?, systemImage: String) -> some View {
        let on = hoverZone == zone
        let tint: Color = zone == 1 ? .red : .accentColor
        return Group {
            if let title {
                Label(title, systemImage: systemImage).frame(maxWidth: .infinity)
            } else {
                Image(systemName: systemImage).frame(width: 52)
            }
        }
        .font(.headline)
        .foregroundStyle(on ? Color.white : Color.primary)
        .padding(.vertical, 20)
        .glassEffect(.regular.tint(tint.opacity(on ? 0.9 : (zone == 1 ? 0.12 : 0.25))), in: RoundedRectangle(cornerRadius: 22))
        .scaleEffect(on ? 1.05 : 1)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { zoneFrames[zone] = $0 }
        .onDisappear { zoneFrames[zone] = nil }
        .onDrop(of: [.text], delegate: ZoneDrop(
            onEnter: { exitCheck?.cancel(); withAnimation(.spring(duration: 0.2)) { hoverZone = zone } },
            onExit: { if hoverZone == zone { withAnimation { hoverZone = nil } } },
            onPerform: finishDrag))
    }

    private func commitDrag() { commitDrag(position: nil) }

    /// 놓은 순서를 저장. 앨범은 사진 앱 앨범 순서에, 그 외는 앱 안에 기억
    private func commitDrag(position: PhotoLibrary.MovePosition?) {
        guard let m = dragIDs, let live = liveIDs else { resetDrag(); return }
        let ms = Set(m)
        let block = live.filter { ms.contains($0) }
        var pos = position
        if pos == nil {
            if let last = live.lastIndex(where: { ms.contains($0) }),
               let anchor = live[(last + 1)...].first(where: { !ms.contains($0) }) {
                pos = .before(anchor)
            } else {
                pos = .end
            }
        }
        // 화면은 놓은 순서 그대로 유지
        assets = AssetList(live.compactMap { assets.indexOf[$0].map { assets[$0] } })
        resetDrag()
        let target = pos!
        let wasCustom = prefs.sort == .custom
        Task {
            if let albumID = currentAlbumID {
                if wasCustom {
                    await library.moveInAlbum(albumID, moving: block, to: target)
                } else {
                    // 처음 옮길 때: 사진 앱 앨범 순서를 지금 보이던 정렬(필터 없이)로 먼저 맞추고 옮긴다
                    let base = ViewPrefs(filter: GridFilter(), sort: prefs.sort)
                    let src = source, animated = library.animatedIDs, sizes = library.sizes
                    let order = await Task.detached(priority: .userInitiated) {
                        PhotoLibrary.query(source: src, prefs: base, searchIDs: nil, albumedIDs: nil,
                                           animatedIDs: animated, sizes: sizes).ids
                    }.value
                    await library.setAlbumOrder(albumID, PhotoLibrary.moved(order, moving: block, to: target))
                }
            } else if let key = prefsKey {
                var order = library.customOrder(key) ?? []
                if order.isEmpty || !wasCustom {
                    // 처음 옮길 때: 지금 보이는 정렬(필터 없이) 그대로를 기준 순서로
                    let base = ViewPrefs(filter: GridFilter(), sort: wasCustom ? defaultSort : prefs.sort)
                    let src = source, animated = library.animatedIDs, sizes = library.sizes
                    let inboxIDs: Set<String>? = isInbox ? inbox.ids : nil
                    let index = library.metaIndex
                    order = await Task.detached(priority: .userInitiated) {
                        PhotoLibrary.query(source: src, prefs: base, searchIDs: nil, albumedIDs: nil,
                                           animatedIDs: animated, sizes: sizes, inboxIDs: inboxIDs, index: index).ids
                    }.value
                }
                library.setCustomOrder(key, PhotoLibrary.moved(order, moving: block, to: target))
            }
            if !wasCustom {
                let before = prefs.sort
                prefs.sort = .custom
                withAnimation { customNotice = before }
                try? await Task.sleep(for: .seconds(5))
                withAnimation { if customNotice == before { customNotice = nil } }
            }
        }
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

    /// 위·아래 끝에 손가락이 '있기만' 해서는 스크롤하지 않는다.
    /// 끝 쪽으로 14pt 이상 밀고 들어가야 스크롤을 시작하고, 그 뒤로는 끝에 머무는 동안 계속.
    private func dragChanged(_ p: CGPoint) {
        selPoint = p
        let v = selEdgeSpeed(p)
        if v == 0 {
            selBandEntry = nil
            selArmed = false
        } else {
            if selBandEntry == nil { selBandEntry = p.y }
            if !selArmed, let entry = selBandEntry {
                let pushed = v < 0 ? entry - p.y : p.y - entry
                if pushed >= 14 { selArmed = true }
            }
            if selArmed { runSelectScroll() }
        }
        applySelection(at: p)
    }

    private func applySelection(at p: CGPoint) {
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
        var searchIDs: Set<String>? = q.isEmpty ? nil : library.searchIDs(q)
        // 하위 앨범 칩: 항목 수 계산 + 고른 분류만 남기기
        if let albumID = currentAlbumID, !searchMode {
            let kids = (library.tree.children[albumID] ?? []).map(\.localIdentifier)
            let picked = subSel
            let (counts, total, allowed) = await Task.detached(priority: .userInitiated) { () -> ([String: Int], Int, Set<String>?) in
                func members(_ id: String) -> Set<String> {
                    guard let c = PhotoLibrary.album(id) else { return [] }
                    var s = Set<String>()
                    PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, _ in s.insert(a.localIdentifier) }
                    return s
                }
                let parentIDs = members(albumID)
                var counts: [String: Int] = [:]
                var union = Set<String>()
                var allowed = Set<String>()
                for k in kids {
                    let m = members(k).intersection(parentIDs)
                    counts[k] = m.count
                    union.formUnion(m)
                    if picked.contains(k) { allowed.formUnion(m) }
                }
                let unclassified = parentIDs.subtracting(union)
                counts["unc"] = unclassified.count
                if picked.contains("unc") { allowed.formUnion(unclassified) }
                return (counts, parentIDs.count, picked.isEmpty ? nil : allowed)
            }.value
            if Task.isCancelled { return }
            subCounts = counts
            subTotal = total
            if let allowed { searchIDs = searchIDs.map { $0.intersection(allowed) } ?? allowed }
        }
        let animated = library.animatedIDs
        let albumed: Set<String>? = prefs.filter.unalbumed && !isAlbum ? library.albumedIDs : nil
        let src = source, p = prefs
        let sizes = (p.sort == .sizeDesc || p.sort == .sizeAsc) ? library.sizes : [:]
        let order: [String]? = (p.sort == .custom && !isAlbum) ? (prefsKey.flatMap { library.customOrder($0) } ?? []) : nil
        let inboxIDs: Set<String>? = isInbox ? inbox.ids : nil
        let simOn = p.grouping
        let sim = simOn ? library.simPrints : [:]
        let simF = simOn ? library.simFirst : [:]
        let vectors = simOn ? library.vectors : [:]
        let vision = Float(simVision)
        let diamonds = Diamonds.shared.ids
        let index = library.metaIndex
        // 처음 열 때: 지난번 마지막 화면(앞쪽 600개)을 바로 보여주고, 전체는 이어서
        if !loaded && assets.count == 0, let key = prefsKey, searchIDs == nil {
            let snap = await Task.detached(priority: .userInitiated) { GridSnapshot.load(key: key, prefs: p) }.value
            if Task.isCancelled { return }
            if let snap, assets.count == 0 { assets = snap; fromSnapshot = true }
        }
        // 저장된 화면이 없으면: 화면을 채울 만큼 먼저 보여주고, 전체는 이어서 (최신순·오래된순일 때만 순서가 같음)
        if index == nil && !loaded && assets.count == 0 && (p.sort == .newest || p.sort == .oldest) && !isInbox && searchIDs == nil {
            let preview = await Task.detached(priority: .userInitiated) {
                PhotoLibrary.query(source: src, prefs: p, searchIDs: nil, albumedIDs: albumed,
                                   animatedIDs: animated, sizes: [:], limit: 240)
            }.value
            if Task.isCancelled { return }
            if assets.count == 0 { assets = preview }
        }
        let result = await Task.detached(priority: .userInitiated) {
            PhotoLibrary.query(source: src, prefs: p, searchIDs: searchIDs, albumedIDs: albumed,
                               animatedIDs: animated, sizes: sizes, customOrder: order, inboxIDs: inboxIDs,
                               sim: sim, simF: simF, vectors: vectors, vision: vision, diamonds: diamonds, index: index)
        }.value
        if Task.isCancelled { return }
        if loaded && assets.sections.isEmpty != result.sections.isEmpty {
            withAnimation(.easeInOut(duration: 0.3)) { assets = result }
        } else {
            assets = result
        }
        loaded = true
        fromSnapshot = false
        // 다음에 켤 때 바로 보여줄 화면 저장 (목록 + 첫 화면 썸네일)
        if let key = prefsKey, searchIDs == nil {
            ThumbCache.note(key: key, ids: result.ids)
            let snapList = result
            Task.detached(priority: .utility) { GridSnapshot.save(snapList, prefs: p, key: key) }
        }
        if hasInboxEntry {
            let ids = inbox.ids
            let base = source
            let scoped = await Task.detached(priority: .utility) {
                PhotoLibrary.inboxScope(ids, base: base, animatedIDs: animated)
            }.value
            if Task.isCancelled { return }
            inboxScoped = scoped
        }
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
                let r = Diamonds.shared.level(asset)
                let unread = showsBadges && Inbox.shared.unread.contains(asset.localIdentifier)
                if showsBadges && (unread || (r > 0 && selected == nil)) {
                    HStack(spacing: 3) {
                        if unread {
                            // 새로 들어온 항목
                            Circle().fill(Color.red)
                                .frame(width: 9, height: 9)
                                .overlay(Circle().stroke(.white, lineWidth: 1.2))
                                .shadow(color: .black.opacity(0.35), radius: 1.5)
                        }
                        if r > 0 && selected == nil {
                            Text(r == 6 ? "💎" : "★\(r)")
                                .font(.system(size: 10, weight: .heavy, design: .rounded))
                                .foregroundStyle(.yellow)
                                .shadow(color: .black.opacity(0.6), radius: 2)
                        }
                    }
                    .padding(5)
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
            .onAppear {
                if inGrid { viewer.cellAppeared(asset.localIdentifier) }
                load()
            }
            .onDisappear {
                if let requestID { PhotoLibrary.sharedImageManager.cancelImageRequest(requestID) }
                if inGrid { viewer.cellDisappeared(asset.localIdentifier) }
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
        let id = asset.localIdentifier
        // 앱을 켠 직후: 저장해 둔 첫 화면 썸네일을 먼저 보여주고, 사진 앱 그림이 오면 바꾼다
        if let cached = viewer.images.object(forKey: id as NSString) ?? ThumbCache.read(id) { image = cached }
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        requestID = PhotoLibrary.sharedImageManager.requestImage(
            for: asset,
            targetSize: CGSize(width: 300, height: 300),
            contentMode: .aspectFill,
            options: options
        ) { img, info in
            if let img {
                image = img
                viewer.images.setObject(img, forKey: id as NSString)
                if (info?[PHImageResultIsDegradedKey] as? Bool) != true { ThumbCache.store(id, img) }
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
                                chip("💎", 6)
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

extension PhotoLibrary.MovePosition {
    var isFront: Bool { if case .front = self { true } else { false } }
}

/// 칸마다: 꾹 눌러 끌기 + 손가락이 이 칸 위에 있으면 알려주기
private struct ReorderModifier: ViewModifier {
    let enabled: Bool
    let id: String
    let asset: PHAsset
    let count: Int
    let stack: [PHAsset]
    let stackImages: [UIImage]
    let cellSize: CGFloat
    let onLift: () -> Void
    let onMove: (CGPoint) -> Void
    let onDrop: () -> Void

    func body(content: Content) -> some View {
        if !enabled {
            content
        } else if stackImages.count > 1 {
            // 여러 장: 칸 크기 그대로, 이미 불러온 선명한 썸네일을 겹쳐서
            content
                .onDrag {
                    onLift()
                    return NSItemProvider(object: id as NSString)
                } preview: {
                    // 칸 크기 안에서 카드 모서리가 위·오른쪽으로 겹쳐 보이게 (빈 곳 없이 → 흰 테두리 안 생김)
                    let c = cellSize
                    let back2 = stackImages.count > 2 ? stackImages[2] : stackImages[0]
                    let back1 = stackImages.count > 1 ? stackImages[1] : stackImages[0]
                    ZStack(alignment: .bottomLeading) {
                        Image(uiImage: back2).resizable().scaledToFill()
                            .frame(width: c, height: c).clipped()
                            .overlay(Color.black.opacity(0.35))
                        Image(uiImage: back1).resizable().scaledToFill()
                            .frame(width: c - 7, height: c - 7).clipped()
                            .overlay(Color.black.opacity(0.15))
                            .overlay(Rectangle().strokeBorder(.white, lineWidth: 1.5))
                        Image(uiImage: stackImages[0]).resizable().scaledToFill()
                            .frame(width: c - 14, height: c - 14).clipped()
                            .overlay(Rectangle().strokeBorder(.white, lineWidth: 1.5))
                            .overlay(alignment: .topTrailing) {
                                Text("\(count)")
                                    .font(.caption.weight(.bold)).foregroundStyle(.white)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(Color.accentColor, in: .capsule)
                                    .padding(5)
                            }
                    }
                    .frame(width: c, height: c)
                }
                .onDrop(of: [.text], delegate: CellDrop(onMove: onMove, onPerform: onDrop))
        } else {
            // 한 장: 화면의 칸을 그대로 들어 올린다 (선명하고 크기 같음)
            content
                .contentShape(.dragPreview, Rectangle())
                .onDrag {
                    onLift()
                    return NSItemProvider(object: id as NSString)
                }
                .onDrop(of: [.text], delegate: CellDrop(onMove: onMove, onPerform: onDrop))
        }
    }
}

private struct CellDrop: DropDelegate {
    let onMove: (CGPoint) -> Void
    let onPerform: () -> Void
    func dropEntered(info: DropInfo) { onMove(info.location) }
    func dropUpdated(info: DropInfo) -> DropProposal? { onMove(info.location); return DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { onPerform(); return true }
}

/// 그리드 전체: 손가락 위치 전달, '이동'으로 표시
private struct GridDrop: DropDelegate {
    let onUpdate: (CGPoint) -> Void
    let onExit: () -> Void
    let onPerform: () -> Void
    func dropEntered(info: DropInfo) { onUpdate(info.location) }
    func dropUpdated(info: DropInfo) -> DropProposal? { onUpdate(info.location); return DropProposal(operation: .move) }
    func dropExited(info: DropInfo) { onExit() }
    func performDrop(info: DropInfo) -> Bool { onPerform(); return true }
}

private struct ZoneDrop: DropDelegate {
    let onEnter: () -> Void
    let onExit: () -> Void
    let onPerform: () -> Void
    func dropEntered(info: DropInfo) { onEnter() }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func dropExited(info: DropInfo) { onExit() }
    func performDrop(info: DropInfo) -> Bool { onPerform(); return true }
}

struct ScrollMetrics: Equatable {
    var offsetY: CGFloat = 0
    var insetTop: CGFloat = 0
    var insetBottom: CGFloat = 0
    var contentH: CGFloat = 0
    var containerH: CGFloat = 0
}


/// 비슷한 것끼리 묶음을 하나의 테두리 상자로 감싼다.
/// 칸마다 바깥쪽 변에만 선을 긋고, 같은 묶음 이웃 쪽으로는 선을 칸 사이 틈까지 이어서 한 덩어리로 보이게
private struct ClusterCard: ViewModifier {
    struct Info {
        let tint: Int
        let left, right, top, bottom: Bool
        let badge: Int?          // 상자 오른쪽 위 칸에만 (묶음 개수)
        let selectBadge: Int?    // 선택 모드: 묶음 첫 칸에
    }
    let info: Info?
    let spacing: CGFloat
    let selecting: Bool
    let onSelectAll: () -> Void

    private static let line: CGFloat = 3
    private static let radius: CGFloat = 10

    func body(content: Content) -> some View {
        if let info {
            let color = info.tint == 0 ? Color.accentColor : Color.purple
            let r = Self.radius
            let corners = RectangleCornerRadii(
                topLeading: info.left || info.top ? 0 : r,
                bottomLeading: info.left || info.bottom ? 0 : r,
                bottomTrailing: info.right || info.bottom ? 0 : r,
                topTrailing: info.right || info.top ? 0 : r)
            let gap = spacing / 2 + 0.5
            content
                .clipShape(UnevenRoundedRectangle(cornerRadii: corners))
                .overlay {
                    EdgeBorder(top: !info.top, left: !info.left, bottom: !info.bottom, right: !info.right,
                               corners: corners, width: Self.line)
                        .fill(color)
                        // 이웃 쪽으로는 틈까지 늘려서 위아래 선이 끊기지 않게
                        .padding(.leading, info.left ? -gap : 0)
                        .padding(.trailing, info.right ? -gap : 0)
                        .padding(.top, info.top ? -gap : 0)
                        .padding(.bottom, info.bottom ? -gap : 0)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .topTrailing) {
                    if !selecting, let n = info.badge { badge(n, color: color) .padding(6) }
                }
                .overlay(alignment: .topLeading) {
                    if selecting, let n = info.selectBadge {
                        Button(action: onSelectAll) { badge(n, color: color, all: true) }
                            .buttonStyle(.plain)
                            .padding(6)
                    }
                }
        } else {
            content
        }
    }

    private func badge(_ n: Int, color: Color, all: Bool = false) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "square.on.square").font(.system(size: 9, weight: .bold))
            Text(all ? "\(n) 전체" : "\(n)")
        }
        .font(.system(size: 12, weight: .heavy, design: .rounded))
        .foregroundStyle(.white)
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(color, in: .capsule)
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
    }
}

/// 원하는 변에만 선을 긋는 테두리 (둥근 모서리는 양쪽 변이 다 바깥일 때만)
private struct EdgeBorder: Shape {
    let top, left, bottom, right: Bool
    let corners: RectangleCornerRadii
    let width: CGFloat

    func path(in rect: CGRect) -> Path {
        // 바깥 둥근 사각형에서 안쪽 둥근 사각형을 빼되, 이어지는 쪽은 안쪽 사각형을 바깥까지 넓혀서 선이 안 생기게
        let outer = UnevenRoundedRectangle(cornerRadii: corners).path(in: rect)
        var inner = rect
        if left { inner.origin.x += width; inner.size.width -= width } else { inner.origin.x -= 1; inner.size.width += 1 }
        if right { inner.size.width -= width } else { inner.size.width += 1 }
        if top { inner.origin.y += width; inner.size.height -= width } else { inner.origin.y -= 1; inner.size.height += 1 }
        if bottom { inner.size.height -= width } else { inner.size.height += 1 }
        let ir = RectangleCornerRadii(topLeading: max(0, corners.topLeading - width),
                                      bottomLeading: max(0, corners.bottomLeading - width),
                                      bottomTrailing: max(0, corners.bottomTrailing - width),
                                      topTrailing: max(0, corners.topTrailing - width))
        let innerPath = UnevenRoundedRectangle(cornerRadii: ir).path(in: inner)
        return outer.subtracting(innerPath)
    }
}
