import SwiftUI
import Photos

@MainActor @Observable
final class PlaybackHub {
    var active: VideoModel?
}

private enum Phase { case opening, open, closing }

/// 기본 사진 앱처럼 썸네일에서 커지며 열리고, 아래로 끌면 썸네일 자리로 돌아가며 닫히는 뷰어
struct ViewerHost: View {
    let session: ViewerSession

    @EnvironmentObject private var library: PhotoLibrary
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

    init(session: ViewerSession) {
        self.session = session
        _position = State(initialValue: session.start)
    }

    private var assets: AssetList { session.assets }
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
        let bottom = ins.bottom + 58 + (a.mediaType == .video ? 52 : 0)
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
                if chromeVisible, isVideo, let m = hub.active {
                    Scrubber(model: m)
                        .padding(.bottom, 64)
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
        }
        .onAppear { open(size) }
        .sheet(isPresented: $showInfo) {
            if let current { InfoSheet(asset: current) }
        }
    }

    private var pager: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(0..<assets.count, id: \.self) { i in
                        AssetPage(
                            asset: assets[i],
                            isCurrent: position == i && phase != .closing,
                            onTap: { showChrome.toggle() },
                            onZoom: { z in if position == i { zoomed = z } }
                        )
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
        if isVideo, let m = hub.active {
            ToolbarItem(placement: .topBarTrailing) {
                Button { m.toggleMute() } label: {
                    Image(systemName: m.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
            }
        }
        ToolbarItem(placement: .bottomBar) {
            if let a = current {
                let fav = favoriteOverrides[a.localIdentifier] ?? a.isFavorite
                Button { toggleFavorite(a, to: !fav) } label: {
                    Image(systemName: fav ? "heart.fill" : "heart")
                        .foregroundStyle(fav ? Color.pink : Color.primary)
                }
            }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        if isVideo, let m = hub.active {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { m.skip(-5) } label: { Image(systemName: "gobackward.5") }
                Button { m.toggle() } label: { Image(systemName: m.isPlaying ? "pause.fill" : "play.fill") }
                Button { m.skip(5) } label: { Image(systemName: "goforward.5") }
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
        }
        ToolbarItem(placement: .bottomBar) {
            Button { showInfo = true } label: { Image(systemName: "info.circle") }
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
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(ViewerController.self) private var viewer
    @State private var image: UIImage?
    @State private var animatedData: NSData?
    @State private var requestID: PHImageRequestID?
    @State private var started = false

    var body: some View {
        ZoomableImage(image: image, animatedData: animatedData, playing: isCurrent,
                      resetZoom: !isCurrent, onTap: onTap, onZoomChange: onZoom)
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
        if library.isAnimated(asset) {
            Task {
                guard let data = await PhotoLibrary.originalData(asset) else { return }
                if let first = UIImage(data: data) {
                    image = first
                    viewer.images.setObject(first, forKey: "f:\(id)" as NSString)
                }
                animatedData = data as NSData
            }
        } else {
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.isNetworkAccessAllowed = true
            requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 3000, height: 3000),
                contentMode: .aspectFit,
                options: options
            ) { img, info in
                guard let img else { return }
                image = img
                if (info?[PHImageResultIsDegradedKey] as? Bool) != true {
                    viewer.images.setObject(img, forKey: "f:\(id)" as NSString)
                }
            }
        }
    }
}
