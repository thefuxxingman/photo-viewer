import SwiftUI
import Photos
import AVFoundation

@MainActor @Observable
final class PlaybackHub {
    var active: VideoModel?
    var muted = false   // 소리 켜고 시작 (다른 앱 소리와 섞기는 설정에서)
    var animStats: AnimStats?
    var speed: Double = 1
}

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

private enum Phase { case opening, open, closing }

/// 기본 사진 앱처럼 썸네일에서 커지며 열리고, 아래로 끌면 썸네일 자리로 돌아가며 닫히는 뷰어
struct ViewerHost: View {
    let session: ViewerSession

    @State private var assets: AssetList
    @State private var shareItem: ShareItem?
    @State private var preparingShare = false
    @State private var showAlbumPicker = false
    private var library: PhotoLibrary { PhotoLibrary.shared! }
    @Environment(ViewerController.self) private var viewer
    @State private var position: Int?
    @State private var phase: Phase = .opening
    @State private var flyImage: UIImage?
    @State private var flyRect: CGRect = .zero
    @State private var flyOpacity: Double = 1
    @State private var bg: Double = 0
    @State private var hostOpacity: Double = 1
    @State private var showChrome = true
    @State private var drag: CGSize = .zero
    @State private var zoomed = false
    @State private var showInfo = false
    @State private var hub = PlaybackHub()
    @State private var favoriteOverrides: [String: Bool] = [:]
    @State private var sizes: [String: Int64] = [:]
    @AppStorage("fpsMode") private var fpsMode = 0   // 0 끔, 1 기본, 2 상세
    @AppStorage(AudioSettings.mixKey) private var audioMix = false
    @AppStorage(AudioSettings.balanceKey) private var audioBalance = 0
    @AppStorage(MixPolicy.key) private var mixPolicy = 1
    @State private var ratingOverrides: [String: Int] = [:]
    // 별점 모드: 별점 버튼을 길게 눌러 시작. 지금 목록(정렬 순서 그대로)에서 걸러 낸 것만 하나씩 보며 한 번 탭으로 매기고 다음으로
    @State private var rmBase: AssetList?          // 별점 모드에 들어오기 전 목록 (끝내면 되돌림)
    @State private var rmPrefs = ViewPrefs()
    @State private var rmFilterShown = false
    @State private var rmNotice: String?
    private var ratingMode: Bool { rmBase != nil }
    @State private var undoDone: [String: Date] = [:]

    init(session: ViewerSession) {
        self.session = session
        _assets = State(initialValue: session.assets)
        _position = State(initialValue: session.start)
    }

    private var current: PHAsset? {
        guard let position, position >= 0, position < assets.count else { return nil }
        return assets[position]
    }
    private var isVideo: Bool { current?.mediaType == .video }
    private var chromeVisible: Bool { showChrome && phase == .open && drag == .zero }
    private var dragProgress: CGFloat { min(1, max(0, drag.height) / 350) }
    private var dragScale: CGFloat { max(0.55, 1 - max(0, drag.height) / 900) }

    // MARK: geometry

    private func fitRect(_ a: PHAsset, _ size: CGSize) -> CGRect {
        let w = CGFloat(max(a.pixelWidth, 1)), h = CGFloat(max(a.pixelHeight, 1))
        let s = min(size.width / w, size.height / h)
        return CGRect(x: (size.width - w * s) / 2, y: (size.height - h * s) / 2, width: w * s, height: h * s)
    }

    /// 버튼이 보일 때는 위아래 막대와 겹치지 않도록 줄이고 위치를 맞춘다
    private func chromeAdjust(_ a: PHAsset?, _ size: CGSize) -> (scale: CGFloat, dy: CGFloat) {
        guard showChrome, let a else { return (1, 0) }
        let ins = windowInsets()
        let top = ins.top + 52
        let bottom = ins.bottom + 58 + 56 + (a.mediaType == .video ? 66 : 0)
        let avail = size.height - top - bottom
        let r = fitRect(a, size)
        let s = min(1, avail / r.height)
        let h = r.height * s
        let lo = top + h / 2, hi = size.height - bottom - h / 2
        let center = min(max(size.height / 2, lo), hi)
        return (s, center - size.height / 2)
    }

    private func displayRect(_ a: PHAsset, _ size: CGSize) -> CGRect {
        let r = fitRect(a, size)
        let (s, dy) = chromeAdjust(a, size)
        let k = s * dragScale
        let w = r.width * k, h = r.height * k
        return CGRect(x: size.width / 2 + drag.width - w / 2,
                      y: size.height / 2 + dy + drag.height - h / 2, width: w, height: h)
    }

    // MARK: body

    var body: some View {
        let size = windowSize()
        let adj = chromeAdjust(current, size)
        NavigationStack {
            ZStack {
                (showChrome ? Color(.systemBackground) : Color.black)
                    .opacity(bg * (1 - dragProgress))
                pager
                    .scaleEffect(adj.scale * dragScale)
                    .offset(x: drag.width, y: adj.dy + drag.height)
                    .opacity(phase == .open ? 1 : 0)
                if phase != .open, let flyImage {
                    Image(uiImage: flyImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: flyRect.width, height: flyRect.height)
                        .clipped()
                        .position(x: flyRect.midX, y: flyRect.midY)
                        .opacity(flyOpacity)
                }
            }
            .ignoresSafeArea()
            .gesture(DismissPan(enabled: phase == .open && !zoomed,
                                onChanged: { drag = $0 },
                                onEnded: endDrag))
            .overlay(alignment: .bottom) {
                if ratingMode, phase == .open, drag == .zero {
                    VStack(spacing: 10) {
                        if isVideo, let m = hub.active, chromeVisible {
                            VideoBar(model: m)
                        }
                        ratingBar
                    }
                    .padding(.bottom, 6)
                } else if chromeVisible {
                    VStack(spacing: 10) {
                        if isVideo, let m = hub.active {
                            VideoBar(model: m)
                        }
                        FilmStrip(assets: assets, position: $position)
                    }
                    .padding(.bottom, 6)
                    .transition(.opacity)
                }
            }
            .overlay(alignment: .topLeading) {
                if fpsMode > 0, chromeVisible, let id = current?.localIdentifier {
                    FPSBadge(id: id, detailed: fpsMode == 2).padding(.top, chromeVisible ? 4 : 0)
                }
            }
            .overlay(alignment: .topTrailing) {
                if ratingMode, phase == .open, drag == .zero {
                    ratingHeader
                        .padding(.trailing, 14)
                        .padding(.top, 4)
                } else if chromeVisible, let a = current {
                    let id = a.localIdentifier
                    RatingControl(rating: ratingOverrides[id] ?? Diamonds.shared.level(a), onSet: { n in
                        ratingOverrides[id] = n
                        Task { await library.setRating(ids: [id], n) }
                    }, onLongPress: { startRatingMode() })
                    .id(id)
                    .padding(.trailing, 14)
                    .padding(.top, 4)
                    .transition(.opacity)
                }
            }
            .toolbar { toolbar }
            .toolbar(chromeVisible ? .visible : .hidden, for: .navigationBar, .bottomBar)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar, .bottomBar)
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
        }
        .opacity(hostOpacity)
        .environment(hub)
        .statusBarHidden(!chromeVisible)
        .animation(.easeInOut(duration: 0.22), value: showChrome)
        .onChange(of: position) {
            zoomed = false
            viewer.hiddenID = current?.localIdentifier
            if let id = current?.localIdentifier { Inbox.shared.markRead(id) }   // 열어 본 항목은 레드닷 끄기
            loadSize()
        }
        .onAppear {
            if let id = current?.localIdentifier { Inbox.shared.markRead(id) }
            loadSize()
        }
        .onChange(of: rmPrefs) { applyRatingFilter() }
        .sheet(isPresented: $rmFilterShown) {
            FilterPanel(prefs: $rmPrefs, resultCount: assets.count, filterOnly: true)
                .environmentObject(library)
        }
        .onChange(of: audioMix) { applyAudio() }
        .onChange(of: audioBalance) { applyAudio() }
        .onChange(of: mixPolicy) {
            applyAudio()
            // 영상이 재생 중이면 FTP 쪽도 바뀐 설정대로
            if hub.active?.player.rate ?? 0 > 0 {
                MixPolicy.photoVideoStopped()
                MixPolicy.photoVideoStarted()
            }
        }
        .onAppear { open(size) }
        .sheet(isPresented: $showInfo) {
            if let current { InfoSheet(asset: current) }
        }
        .sheet(item: $shareItem) { item in
            ActivityView(items: [item.url]).presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showAlbumPicker) {
            if let current {
                let id = current.localIdentifier
                AlbumPicker(title: "추가할 앨범", excluding: nil) { album in
                    Task { await library.add(ids: [id], to: album, moveFrom: nil) }
                }
            }
        }
    }

    private var pager: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(0..<assets.count, id: \.self) { i in
                        ZStack {
                            AssetPage(
                                asset: assets[i],
                                isCurrent: position == i && phase != .closing,
                                onTap: { showChrome.toggle() },
                                onZoom: { z in if position == i { zoomed = z } }
                            )
                            .id(assets[i].localIdentifier)
                        }
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(i)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $position)
            .scrollIndicators(.hidden)
            .scrollDisabled(zoomed || drag != .zero)
            .onAppear { proxy.scrollTo(session.start) }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { close() } label: { Image(systemName: "chevron.left") }
        }
        ToolbarItem(placement: .principal) {
            if let d = current?.creationDate {
                VStack(spacing: 0) {
                    Text(dayLabel(d)).font(.subheadline.weight(.semibold))
                    Text(d.formatted(date: .omitted, time: .shortened))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { Orientation.toggle() } label: { Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90") }
        }
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker(selection: Binding(get: { hub.speed }, set: { hub.speed = $0 })) {
                    ForEach([2.0, 1.5, 1.25, 1.0, 0.75, 0.5], id: \.self) { v in
                        Text(v == 1 ? "보통 (1×)" : String(format: "%g×", v)).tag(v)
                    }
                } label: {
                    Label(hub.speed == 1 ? "재생 속도" : String(format: "재생 속도 %g×", hub.speed), systemImage: "gauge.with.dots.needle.50percent")
                }
                .pickerStyle(.menu)
                Button("앨범에 추가", systemImage: "rectangle.stack.badge.plus") { showAlbumPicker = true }
                Button("메모 · 정보", systemImage: "info.circle") { showInfo = true }
                Section("소리") {
                    // 두 항목을 같은 모양으로: 둘 다 그대로 → 상대 소리 낮추기 → 이 영상 소리 낮추기 → 그 밖
                    Picker(selection: Binding(get: { audioMix ? audioBalance : -1 },
                                              set: { v in
                                                  if v < 0 { audioMix = false } else { audioBalance = v; audioMix = true }
                                              })) {
                        Text("둘 다 그대로").tag(0)
                        Text("다른 앱 소리 낮추기").tag(1)
                        Text("이 영상 소리 낮추기").tag(2)
                        Text("다른 앱 멈추기").tag(-1)
                    } label: {
                        Label("다른 앱이 재생 중일 때", systemImage: "speaker.wave.2.bubble")
                    }
                    .pickerStyle(.menu)
                    Picker(selection: $mixPolicy) {
                        Text("둘 다 그대로").tag(0)
                        Text("FTP 소리 낮추기").tag(2)
                        Text("이 영상 소리 낮추기").tag(1)
                        Text("이 영상 소리 끄기").tag(3)
                        Text("FTP 일시정지").tag(4)
                    } label: {
                        Label("FTP가 재생 중일 때", systemImage: "music.note.tv")
                    }
                    .pickerStyle(.menu)
                }
                Picker(selection: $fpsMode) {
                    Text("끔").tag(0)
                    Text("기본").tag(1)
                    Text("상세").tag(2)
                } label: {
                    Label("FPS 표시", systemImage: "speedometer")
                }
                .pickerStyle(.menu)
            } label: {
                Image(systemName: "ellipsis")
            }
        }
        ToolbarItem(placement: .bottomBar) {
            Button { share() } label: {
                if preparingShare { ProgressView() } else { Image(systemName: "square.and.arrow.up") }
            }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItemGroup(placement: .bottomBar) {
            if let a = current {
                let fav = favoriteOverrides[a.localIdentifier] ?? a.isFavorite
                Button { toggleFavorite(a, to: !fav) } label: {
                    Image(systemName: fav ? "heart.fill" : "heart")
                        .foregroundStyle(fav ? Color.pink : Color.primary)
                }
            }
            if let a = current {
                VStack(spacing: 0) {
                    MetaLine1(asset: a)
                    Text(sizes[a.localIdentifier].map { $0.formatted(.byteCount(style: .file)) } ?? " ")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 4)
            }
            Button { showInfo = true } label: { Image(systemName: "info.circle") }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItemGroup(placement: .bottomBar) {
            if session.inbox, let a = current {
                let id = a.localIdentifier
                let pending = Inbox.shared.items[id] != nil
                Button { toggleDone(id, pending: pending) } label: {
                    Label(pending ? "완료" : "완료됨", systemImage: pending ? "checkmark.circle" : "checkmark.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(pending ? Color.primary : Color.green)
                }
            }
            Button { deleteCurrent() } label: { Image(systemName: "trash") }
        }
    }

    /// 정리함 '완료': 정리함에서 빼고 다음 항목으로. 다시 누르면 되돌린다
    private func toggleDone(_ id: String, pending: Bool) {
        let inbox = Inbox.shared
        if pending {
            let saved = inbox.snapshot([id])
            inbox.complete([id])
            undoDone[id] = saved[id]
            if let p = position, p + 1 < assets.count {
                withAnimation(.easeInOut(duration: 0.25)) { position = p + 1 }
            }
        } else if let d = undoDone[id] {
            inbox.restore([id: d])
            undoDone[id] = nil
        }
    }

    // MARK: 별점 모드

    private var ratingHeader: some View {
        RatingModeHeader(position: position ?? 0, count: assets.count, filtering: rmPrefs.filter.isActive,
                         onFilter: { rmFilterShown = true }, onEnd: endRatingMode)
    }

    private var ratingBar: some View {
        RatingModeBar(level: current.map { ratingOverrides[$0.localIdentifier] ?? Diamonds.shared.level($0) } ?? 0, notice: rmNotice,
                      canBack: (position ?? 0) > 0, canNext: (position ?? 0) < assets.count - 1, onStep: step, onRate: rate)
    }

    private func step(_ d: Int) {
        guard let p = position else { return }
        let t = p + d
        guard t >= 0, t < assets.count else { return }
        withAnimation(.easeInOut(duration: 0.35)) { position = t }
    }

    /// 한 번 탭으로 매기고, 잠깐 보여 준 뒤 부드럽게 다음 항목으로
    private func rate(_ n: Int) {
        guard let a = current else { return }
        let id = a.localIdentifier
        ratingOverrides[id] = n
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task { await library.setRating(ids: [id], n) }
        let p = position ?? 0
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard ratingMode, position == p else { return }
            if p < assets.count - 1 {
                withAnimation(.easeInOut(duration: 0.35)) { position = p + 1 }
            } else {
                flashNotice("마지막 항목이에요")
            }
        }
    }

    private func flashNotice(_ s: String) {
        rmNotice = s
        Task {
            try? await Task.sleep(for: .seconds(2))
            if rmNotice == s { rmNotice = nil }
        }
    }

    private func startRatingMode() {
        guard !ratingMode else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        rmBase = assets
        var p = ViewPrefs()
        p.filter.ratings = [0]          // 처음엔 별점 없는 것만
        rmPrefs = p
        applyRatingFilter(fromCurrent: true)
    }

    private func endRatingMode() {
        guard let base = rmBase else { return }
        let id = current?.localIdentifier
        rmBase = nil
        rmNotice = nil
        assets = base
        let i = id.flatMap { base.indexOf[$0] } ?? 0
        position = i
    }

    /// 별점 모드 목록 다시 계산: 들어오기 전 목록의 순서는 그대로, 필터에 맞는 것만
    private func applyRatingFilter(fromCurrent: Bool = false) {
        guard let base = rmBase else { return }
        let f = rmPrefs.filter
        let curID = current?.localIdentifier
        let curBase = curID.flatMap { base.indexOf[$0] } ?? 0
        var keep: [String]
        if let index = library.metaIndex {
            var p = ViewPrefs(); p.filter = f
            let hit = Set(index.query(source: .all, prefs: p, searchIDs: Set(base.ids),
                                      albumedIDs: f.unalbumed ? library.albumedIDs : nil,
                                      animatedIDs: library.animatedIDs, sizes: [:], customOrder: nil,
                                      inboxIDs: nil, diamonds: Diamonds.shared.ids).ids)
            keep = base.ids.filter { hit.contains($0) }
        } else {
            // 색인이 아직 없으면 별점만 본다
            keep = f.ratings.isEmpty ? base.ids : (0..<base.count).compactMap { i in
                f.ratings.contains(Diamonds.shared.level(base[i])) ? base.ids[i] : nil
            }
        }
        // 이번 별점 모드에서 방금 매긴 것도 바로 빠지지 않게: 지금 보던 항목은 남긴다 (목록이 갑자기 밀리지 않게)
        if let curID, !fromCurrent, !keep.contains(curID), base.indexOf[curID] != nil {
            let pos = keep.firstIndex { (base.indexOf[$0] ?? 0) > curBase } ?? keep.count
            keep.insert(curID, at: pos)
        }
        let list = AssetList(ids: keep)
        assets = list
        // 들어올 때는 지금 항목부터(없으면 그 뒤의 첫 항목), 필터를 바꿀 때는 보던 항목 자리 그대로
        let target = keep.firstIndex { (base.indexOf[$0] ?? 0) >= curBase } ?? 0
        position = keep.isEmpty ? nil : min(target, keep.count - 1)
        if keep.isEmpty { flashNotice("조건에 맞는 항목이 없어요") }
    }

    private func applyAudio() {
        guard let m = hub.active else { return }
        AudioSettings.apply(muted: m.isMuted)
        m.player.volume = AudioSettings.videoVolume
    }

    private func loadSize() {
        guard let a = current, sizes[a.localIdentifier] == nil else { return }
        let id = a.localIdentifier
        Task {
            let size = await Task.detached { PhotoLibrary.fileSize(a) }.value
            if let size { sizes[id] = size }
        }
    }

    private func share() {
        guard let a = current, let r = PhotoLibrary.originalResource(a), !preparingShare else { return }
        preparingShare = true
        Task {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(r.originalFilename)
            let opts = PHAssetResourceRequestOptions()
            opts.isNetworkAccessAllowed = true
            do {
                try await PHAssetResourceManager.default().writeData(for: r, toFile: url, options: opts)
                shareItem = ShareItem(url: url)
            } catch {}
            preparingShare = false
        }
    }

    private func deleteCurrent() {
        guard let a = current else { return }
        let id = a.localIdentifier
        Task {
            guard await library.delete(ids: [id]) else { return }
            var rest: [PHAsset] = []
            for i in 0..<assets.count where assets[i].localIdentifier != id { rest.append(assets[i]) }
            if rest.isEmpty { viewer.close(); return }
            let p = min(position ?? 0, rest.count - 1)
            assets = AssetList(rest)
            position = p
            viewer.hiddenID = rest[p].localIdentifier
        }
    }

    private func dayLabel(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "오늘" }
        if cal.isDateInYesterday(d) { return "어제" }
        if cal.isDate(d, equalTo: .now, toGranularity: .year) {
            return d.formatted(.dateTime.month(.defaultDigits).day())
        }
        return d.formatted(.dateTime.year().month(.defaultDigits).day())
    }

    // MARK: transitions

    private func open(_ size: CGSize) {
        let a = assets[session.start]
        let id = a.localIdentifier
        guard let img = viewer.images.object(forKey: id as NSString), let src = viewer.frames[id] else {
            hostOpacity = 0
            phase = .open
            withAnimation(.easeOut(duration: 0.2)) { hostOpacity = 1; bg = 1 }
            return
        }
        flyImage = img
        flyRect = src
        withAnimation(.spring(duration: 0.38, bounce: 0.12)) {
            flyRect = displayRect(a, size)
            bg = 1
        } completion: {
            phase = .open
        }
    }

    private func close() {
        guard phase == .open, let a = current else { viewer.close(); return }
        let size = windowSize()
        let id = a.localIdentifier
        hub.active?.pause()
        let img = viewer.images.object(forKey: "f:\(id)" as NSString) ?? viewer.images.object(forKey: id as NSString)
        guard let img else {
            phase = .closing
            withAnimation(.easeOut(duration: 0.2)) { hostOpacity = 0 } completion: { viewer.close() }
            return
        }
        flyImage = img
        flyRect = displayRect(a, size)
        flyOpacity = 1
        phase = .closing
        let dest = viewer.frames[id]
        withAnimation(.spring(duration: 0.36, bounce: 0.06)) {
            if let dest {
                flyRect = dest
            } else {
                flyRect = flyRect.insetBy(dx: flyRect.width * 0.2, dy: flyRect.height * 0.2)
                flyOpacity = 0
            }
            bg = 0
            drag = .zero
        } completion: {
            viewer.close()
        }
    }

    private func endDrag(_ t: CGSize, _ v: CGPoint) {
        if t.height > 110 || v.y > 700 {
            close()
        } else {
            withAnimation(.spring(duration: 0.3, bounce: 0.15)) { drag = .zero }
        }
    }

    private func toggleFavorite(_ asset: PHAsset, to value: Bool) {
        let id = asset.localIdentifier
        favoriteOverrides[id] = value
        PhotoLibrary.setFavorite(asset, value) { ok in
            if !ok { favoriteOverrides[id] = !value }
        }
    }
}

/// 세로로 아래로 끌 때만 시작되는 닫기 제스처. 가로 넘기기·확대 스크롤보다 먼저 판정한다.
struct DismissPan: UIGestureRecognizerRepresentable {
    var enabled: Bool
    var onChanged: (CGSize) -> Void
    var onEnded: (CGSize, CGPoint) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var enabled = true

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard enabled, let p = g as? UIPanGestureRecognizer else { return false }
            let v = p.velocity(in: p.view)
            return v.y > 0 && abs(v.y) > abs(v.x) * 1.2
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
        let t = g.translation(in: g.view)
        switch g.state {
        case .changed:
            onChanged(CGSize(width: t.x, height: t.y))
        case .ended, .cancelled:
            onEnded(CGSize(width: t.x, height: t.y), g.velocity(in: g.view))
        default:
            break
        }
    }
}

struct AssetPage: View {
    let asset: PHAsset
    let isCurrent: Bool
    let onTap: () -> Void
    let onZoom: (Bool) -> Void

    var body: some View {
        if asset.mediaType == .video {
            VideoPage(asset: asset, isCurrent: isCurrent, onTap: onTap)
        } else {
            PhotoPage(asset: asset, isCurrent: isCurrent, onTap: onTap, onZoom: onZoom)
        }
    }
}

struct PhotoPage: View {
    let asset: PHAsset
    let isCurrent: Bool
    let onTap: () -> Void
    let onZoom: (Bool) -> Void
    private var library: PhotoLibrary { PhotoLibrary.shared! }
    @Environment(ViewerController.self) private var viewer
    @Environment(PlaybackHub.self) private var hub
    @State private var image: UIImage?
    @State private var animatedData: NSData?
    @State private var requestID: PHImageRequestID?
    @State private var started = false
    @State private var hiRes = false

    var body: some View {
        ZoomableImage(image: image, animatedData: animatedData, playing: isCurrent,
                      resetZoom: !isCurrent, onTap: onTap,
                      onZoomChange: { z in
                          onZoom(z)
                          if z { loadHiRes() }
                      },
                      speed: hub.speed,
                      onStats: { fps, target, dropped, diag in
                          guard isCurrent else { return }
                          hub.animStats = AnimStats(id: asset.localIdentifier, fps: fps, target: target,
                                                    dropped: dropped, diag: diag)
                      })
            .onAppear(perform: load)
            .onDisappear {
                if let requestID { PHImageManager.default().cancelImageRequest(requestID) }
            }
    }

    private func load() {
        guard !started else { return }
        started = true
        let id = asset.localIdentifier
        image = viewer.images.object(forKey: "f:\(id)" as NSString) ?? viewer.images.object(forKey: id as NSString)
        // 화면 크기만큼만 불러오고, 확대할 때 원본 해상도를 불러온다
        let size = windowSize()
        let scale = UIScreen.main.scale
        request(CGSize(width: size.width * scale, height: size.height * scale))
        // 움직일 수 있는 형식이면 분석 결과와 상관없이 원본 파일을 직접 확인해 재생
        if library.isAnimated(asset) || PhotoLibrary.mayAnimate(asset) {
            Task {
                guard let data = await PhotoLibrary.originalData(asset) else { return }
                let frames = await Task.detached { InfoSheet.frameCount(data) }.value
                library.record(asset, animated: frames > 1)
                guard frames > 1 else { return }
                if let first = UIImage(data: data) {
                    image = first
                    viewer.images.setObject(first, forKey: "f:\(id)" as NSString)
                }
                animatedData = data as NSData
            }
        }
    }

    private func loadHiRes() {
        guard !hiRes, animatedData == nil else { return }
        hiRes = true
        request(CGSize(width: min(asset.pixelWidth, 6000), height: min(asset.pixelHeight, 6000)))
    }

    private func request(_ target: CGSize) {
        let id = asset.localIdentifier
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        requestID = PHImageManager.default().requestImage(
            for: asset, targetSize: target, contentMode: .aspectFit, options: options
        ) { img, info in
            guard let img, animatedData == nil else { return }
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
            if degraded && image != nil && hiRes { return }
            image = img
            if !degraded { viewer.images.setObject(img, forKey: "f:\(id)" as NSString) }
        }
    }
}

/// 길게 눌렀을 때 뜨는 미리보기: 사진은 크게, 움짤은 움직이게, 동영상은 소리 없이 반복 재생
struct AssetPreview: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var animData: Data?
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?

    private var size: CGSize {
        let w = CGFloat(max(asset.pixelWidth, 1)), h = CGFloat(max(asset.pixelHeight, 1))
        let maxW: CGFloat = 340, maxH: CGFloat = 480
        let s = min(maxW / w, maxH / h)
        return CGSize(width: w * s, height: h * s)
    }

    var body: some View {
        ZStack {
            Color(.secondarySystemBackground)
            if let image { Image(uiImage: image).resizable().scaledToFit() }
            if let player { PlayerLayerView(player: player) }
            if let animData {
                AnimSurface(datas: [animData], loop: true, paused: false)
            }
        }
        .frame(width: size.width, height: size.height)
        .onAppear { Inbox.shared.markRead(asset.localIdentifier) }
        .task {
            let o = PHImageRequestOptions()
            o.deliveryMode = .opportunistic
            o.isNetworkAccessAllowed = true
            PhotoLibrary.sharedImageManager.requestImage(for: asset, targetSize: CGSize(width: 1000, height: 1000),
                                                         contentMode: .aspectFit, options: o) { img, _ in
                if let img { image = img }
            }
            if asset.mediaType == .video {
                let vo = PHVideoRequestOptions()
                vo.isNetworkAccessAllowed = true
                let av: AVAsset? = await withCheckedContinuation { cont in
                    PHImageManager.default().requestAVAsset(forVideo: asset, options: vo) { a, _, _ in cont.resume(returning: a) }
                }
                if let av {
                    let p = AVQueuePlayer()
                    p.isMuted = true
                    looper = AVPlayerLooper(player: p, templateItem: AVPlayerItem(asset: av))
                    player = p
                    p.play()
                }
            } else if PhotoLibrary.shared?.isAnimated(asset) == true || PhotoLibrary.mayAnimate(asset) {
                if let d = await PhotoLibrary.originalData(asset), InfoSheet.frameCount(d) > 1 { animData = d }
            }
        }
        .onDisappear { player?.pause() }
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// 하단 썸네일 줄. 현재 항목은 넓게, 누르면 그 항목으로 이동.
struct FilmStrip: View {
    let assets: AssetList
    @Binding var position: Int?

    var body: some View {
        GeometryReader { g in
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 2) {
                        ForEach(0..<assets.count, id: \.self) { i in
                            let cur = i == position
                            StripThumb(asset: assets[i])
                                .frame(width: cur ? 48 : 30, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: cur ? 4 : 2))
                                .padding(.horizontal, cur ? 6 : 0)
                                .id(i)
                                .onTapGesture { position = i }
                        }
                    }
                    .padding(.horizontal, g.size.width / 2)
                }
                .scrollIndicators(.hidden)
                .onAppear { if let position { proxy.scrollTo(position, anchor: .center) } }
                .onChange(of: position) { _, p in
                    if let p { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(p, anchor: .center) } }
                }
            }
        }
        .frame(height: 44)
        .animation(.easeOut(duration: 0.2), value: position)
    }
}

struct StripThumb: View {
    let asset: PHAsset
    private var library: PhotoLibrary { PhotoLibrary.shared! }
    @State private var image: UIImage?

    var body: some View {
        Color(.secondarySystemBackground)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .clipped()
            .onAppear {
                guard image == nil else { return }
                let o = PHImageRequestOptions()
                o.deliveryMode = .opportunistic
                o.resizeMode = .fast
                o.isNetworkAccessAllowed = true
                PhotoLibrary.sharedImageManager.requestImage(for: asset, targetSize: CGSize(width: 120, height: 120),
                                                  contentMode: .aspectFill, options: o) { img, _ in
                    if let img { image = img }
                }
            }
    }
}

/// FPS 수치가 0.5초마다 바뀌어도 보기 화면 전체가 아니라 이 작은 표시만 다시 그려지도록 분리
struct FPSBadge: View {
    let id: String
    var detailed = false
    @Environment(PlaybackHub.self) private var hub

    var body: some View {
        if let st = hub.animStats, st.id == id {
            let warn = st.fps < st.target * 0.9 || st.dropped > 0
            let d = st.diag
            VStack(alignment: .leading, spacing: 2) {
                if !detailed {
                    Text(String(format: "%.0f fps", st.fps))
                } else {
                Text(String(format: "%.0f fps · 건너뜀 %d", st.fps, st.dropped))
                    .foregroundStyle(warn ? Color.yellow : Color.primary)
                Group {
                    Text(String(format: "디코딩 최대 %.0fms (%d바퀴 #%d)", d.maxDecodeMs, d.maxDecodeLoop, d.maxDecodeFrame))
                    Text(String(format: "화면 멈춤 최대 %.0fms", d.maxGapMs))
                    Text("버퍼 최소 \(max(d.minBuffer, 0))/\(d.capacity) · 점프 \(d.jumps)" + (d.jumps > 0 ? " (#\(d.lastJumpFrame))" : ""))
                }
                .foregroundStyle(.secondary)
                }
            }
            .font(.caption2.monospacedDigit().weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: detailed ? 12 : 20))
            .padding(.leading, 14)
        }
    }
}

struct MetaLine1: View {
    let asset: PHAsset
    @Environment(PlaybackHub.self) private var hub

    var body: some View {
        let label = PhotoLibrary.typeLabel(asset)
        let fps = hub.animStats.flatMap { $0.id == asset.localIdentifier ? Int($0.target.rounded()) : nil }
        Text(fps.map { "\(label) \($0)fps" } ?? label).font(.caption2.weight(.semibold))
    }
}

/// 기본 사진 앱처럼 오른쪽 위의 작은 별점 버튼. 누르면 별 다섯 개가 펼쳐진다. 같은 별을 다시 누르면 지움.
struct RatingControl: View {
    let rating: Int
    let onSet: (Int) -> Void
    /// 길게 누르면 별점 모드
    var onLongPress: (() -> Void)? = nil
    @State private var expanded = false

    var body: some View {
        Group {
            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    Text("별점 설정").font(.footnote).foregroundStyle(.secondary)
                    HStack(spacing: 16) {
                        ForEach(1...5, id: \.self) { i in
                            Button {
                                onSet(i == rating ? 0 : i)
                                withAnimation(.spring(duration: 0.3)) { expanded = false }
                            } label: {
                                Image(systemName: i <= rating ? "star.fill" : "star")
                                    .font(.title2)
                                    .foregroundStyle(i <= rating ? Color.yellow : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                        // 5점 위: 💎
                        Button {
                            onSet(rating == 6 ? 5 : 6)
                            withAnimation(.spring(duration: 0.3)) { expanded = false }
                        } label: {
                            Text("💎")
                                .font(.title2)
                                .opacity(rating == 6 ? 1 : 0.35)
                                .grayscale(rating == 6 ? 0 : 1)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 26))
                .transition(.scale(scale: 0.6, anchor: .topTrailing).combined(with: .opacity))
            } else {
                HStack(spacing: 5) {
                        if rating == 6 {
                            Text("💎")
                        } else if rating > 0 {
                            Image(systemName: "star.fill").foregroundStyle(.yellow)
                            Text("\(rating)").fontWeight(.semibold)
                        } else {
                            Image(systemName: "star")
                        }
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Capsule())
                .glassEffect(.regular.interactive(), in: .capsule)
                // 짧게 누르면 펼치기, 길게 누르면 별점 모드
                .onTapGesture { withAnimation(.spring(duration: 0.3)) { expanded = true } }
                .onLongPressGesture(minimumDuration: 0.45) { onLongPress?() }
            }
        }
    }
}

/// 별점 모드 위쪽: 몇 번째인지 · 필터 · 끝내기 (사진 보관함과 백업함이 함께 쓴다)
struct RatingModeHeader: View {
    let position: Int, count: Int, filtering: Bool
    let onFilter: () -> Void, onEnd: () -> Void
    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 0) {
                Text("별점 모드").font(.caption.weight(.bold))
                Text(count == 0 ? "남은 항목 없음" : "\(position + 1) / \(count)")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.leading, 12)
            Button(action: onFilter) {
                Image(systemName: filtering ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.title3).frame(width: 40, height: 40)
            }
            Button(action: onEnd) {
                Text("끝내기").font(.subheadline.weight(.semibold)).padding(.horizontal, 10).frame(height: 40)
            }
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

/// 별점 모드 아래쪽: 앞뒤로 가기 · 한 번 탭으로 매기기
struct RatingModeBar: View {
    let level: Int, notice: String?, canBack: Bool, canNext: Bool
    let onStep: (Int) -> Void, onRate: (Int) -> Void

    var body: some View {
        VStack(spacing: 6) {
            if let notice {
                Text(notice).font(.caption.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)
                    .transition(.opacity)
            }
            HStack(spacing: 2) {
                nav("chevron.left") { onStep(-1) }.disabled(!canBack)
                ForEach(1...6, id: \.self) { n in
                    Button { onRate(n) } label: {
                        Group {
                            if n == 6 { Text("💎") } else {
                                HStack(spacing: 1) {
                                    Image(systemName: "star.fill").font(.caption)
                                    Text("\(n)").font(.subheadline.weight(.bold).monospacedDigit())
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(level == n ? Color.black : Color.primary)
                        .background(level == n ? (n == 6 ? Color.cyan : Color.yellow) : Color.clear, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(PressStyle())
                }
                nav("chevron.right") { onStep(1) }.disabled(!canNext)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .glassEffect(.regular, in: Capsule())
            .padding(.horizontal, 10)
        }
        .animation(.easeOut(duration: 0.2), value: notice)
    }

    private func nav(_ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.body.weight(.bold)).frame(width: 36, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }
}
