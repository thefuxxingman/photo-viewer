import SwiftUI
import Photos

struct SelectedIndex: Identifiable { let id: Int }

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
    var searchable = false

    @EnvironmentObject private var library: PhotoLibrary
    @State private var filter = GridFilter()
    @State private var assets = AssetList.empty
    @State private var loaded = false
    @State private var query = ""
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var viewerStart: SelectedIndex?
    @State private var picker: PickerMode?
    @State private var width: CGFloat = 390
    @State private var drag: DragSelect?
    @Namespace private var ns

    private let spacing: CGFloat = 2
    private var cols: Int { max(3, Int(width / 100)) }
    private var pitch: CGFloat { (width - spacing * CGFloat(cols - 1)) / CGFloat(cols) + spacing }

    private var isAlbum: Bool { if case .album = source { true } else { false } }
    private var showsMediaFilter: Bool { source != .videos && source != .animated }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: cols), spacing: spacing) {
                ForEach(0..<assets.count, id: \.self) { i in
                    let asset = assets[i]
                    Thumbnail(asset: asset, selected: selecting ? selection.contains(asset.localIdentifier) : nil)
                        .id(asset.localIdentifier)
                        .matchedTransitionSource(id: asset.localIdentifier, in: ns)
                        .contentShape(Rectangle())
                        .onTapGesture { tap(i) }
                }
            }
            .simultaneousGesture(dragSelect, including: selecting ? .all : .subviews)
        }
        .scrollDisabled(drag?.active == true)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .overlay {
            if loaded && assets.count == 0 {
                ContentUnavailableView(query.isEmpty ? "항목 없음" : "검색 결과 없음", systemImage: "photo")
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .toolbar(selecting ? .hidden : .visible, for: .tabBar)
        .modifier(SearchModifier(enabled: searchable, text: $query))
        .task(id: ReloadKey(version: library.version, filter: filter, query: query)) { await reload() }
        .fullScreenCover(item: $viewerStart) { s in
            AssetViewer(assets: assets, start: s.id, ns: ns)
        }
        .sheet(item: $picker) { mode in
            AlbumPicker(title: mode == .move ? "이동할 앨범" : "추가할 앨범",
                        excluding: currentAlbumID) { album in
                let ids = Array(selection)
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
        if selecting { return "\(selection.count)개 선택됨" }
        let f = filter.summary
        return f.isEmpty ? "\(assets.count)개" : "\(assets.count)개 · \(f)"
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if selecting {
                Button("완료") { endSelection() }
            } else {
                Menu {
                    if showsMediaFilter {
                        Picker("미디어 유형", selection: $filter.media) {
                            ForEach(MediaFilter.allCases, id: \.self) { Text($0.title).tag($0) }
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
                          : "line.3.horizontal.decrease.circle")
                }
                Button("선택") { selecting = true }
            }
        }
        if selecting {
            ToolbarItemGroup(placement: .bottomBar) {
                Button(selection.count == assets.count && assets.count > 0 ? "전체 해제" : "전체 선택") {
                    if selection.count == assets.count {
                        selection.removeAll()
                    } else {
                        selection = Set((0..<assets.count).map { assets[$0].localIdentifier })
                    }
                }
                Spacer()
                Menu {
                    Button("즐겨찾기에 추가", systemImage: "heart") { favorite(true) }
                    Button("즐겨찾기 해제", systemImage: "heart.slash") { favorite(false) }
                } label: { Image(systemName: "heart") }
                    .disabled(selection.isEmpty)
                if isAlbum {
                    Menu {
                        Button("다른 앨범으로 이동", systemImage: "arrow.right.square") { picker = .move }
                        Button("다른 앨범에도 추가", systemImage: "plus.square.on.square") { picker = .add }
                        Button("이 앨범에서 제거", systemImage: "minus.circle", role: .destructive) { removeFromAlbum() }
                    } label: { Image(systemName: "rectangle.stack") }
                        .disabled(selection.isEmpty)
                } else {
                    Button { picker = .add } label: { Image(systemName: "rectangle.stack.badge.plus") }
                        .disabled(selection.isEmpty)
                }
            }
        }
    }

    private func tap(_ i: Int) {
        if selecting {
            let id = assets[i].localIdentifier
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else {
            viewerStart = SelectedIndex(id: i)
        }
    }

    private func endSelection() {
        selecting = false
        selection.removeAll()
    }

    private func favorite(_ value: Bool) {
        let ids = Array(selection)
        Task { await library.setFavorite(ids: ids, value); endSelection() }
    }

    private func removeFromAlbum() {
        guard let album = currentAlbumID.flatMap(PhotoLibrary.album) else { return }
        let ids = Array(selection)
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
                                          adding: !selection.contains(assets[s].localIdentifier),
                                          base: selection)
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
                selection = s
            }
            .onEnded { _ in drag = nil }
    }

    private func reload() async {
        if !query.isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
        }
        let searchIDs: Set<String>? = query.trimmingCharacters(in: .whitespaces).isEmpty ? nil : library.searchIDs(query)
        let animated = library.animatedIDs
        let albumed: Set<String>? = filter.unalbumed && !isAlbum ? library.albumedIDs : nil
        let src = source, f = filter
        let result = await Task.detached(priority: .userInitiated) {
            PhotoLibrary.query(source: src, filter: f, searchIDs: searchIDs, albumedIDs: albumed, animatedIDs: animated)
        }.value
        if Task.isCancelled { return }
        assets = result
        loaded = true
    }
}

private struct SearchModifier: ViewModifier {
    let enabled: Bool
    @Binding var text: String
    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $text, prompt: "메모 검색")
        } else {
            content
        }
    }
}

struct Thumbnail: View {
    let asset: PHAsset
    var selected: Bool? = nil
    @EnvironmentObject private var library: PhotoLibrary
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
            .overlay(alignment: .bottomTrailing) {
                if asset.mediaType == .video {
                    badge(Text(Duration.seconds(asset.duration).formatted(.time(pattern: .minuteSecond))))
                } else if asset.playbackStyle == .imageAnimated {
                    badge(Text(Image(systemName: "play.fill")))
                }
            }
            .overlay(alignment: .bottomLeading) {
                if asset.isFavorite { badge(Text(Image(systemName: "heart.fill"))) }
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
            .onAppear(perform: load)
            .onDisappear {
                if let requestID { library.imageManager.cancelImageRequest(requestID) }
            }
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
        requestID = library.imageManager.requestImage(
            for: asset,
            targetSize: CGSize(width: 300, height: 300),
            contentMode: .aspectFill,
            options: options
        ) { img, _ in
            if let img { image = img }
        }
    }
}
