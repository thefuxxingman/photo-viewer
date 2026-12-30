import SwiftUI
import Photos
import AVFoundation

/// 선택한 동영상·움짤을 그리드 순서대로 이어서 계속 반복 재생.
/// - 동영상이 이어지는 구간: 하나의 타임라인으로 합쳐 재생 (이음새 없음)
/// - 움짤이 이어지는 구간: 하나의 재생기로 프레임을 이어 재생 (이음새 없음)
/// - 둘이 섞이면 구간이 바뀔 때 재생기를 바꿔 낀다
/// 구간 재생기(동영상/움짤)를 바깥에서 조작하기 위한 연결 고리
@MainActor
final class RunHandle {
    var seekItem: ((Int) -> Void)?
    var scrub: ((Double) -> Void)?     // 현재 항목 안에서의 시각(초)
    /// 한 항목만 끊김 없이 반복 (nil = 반복 끄고 이어서 재생)
    var setRepeat: ((Int?) -> Void)?
    var repeatOn = false               // 구간이 바뀌어 새 재생기가 만들어질 때 이어받기
}

/// 이어서 재생할 항목: 사진 보관함의 것 또는 외장하드(백업함)의 것
enum RunMedia {
    case asset(PHAsset), remote(RemoteItem, ServerConfig)

    var isVideo: Bool {
        switch self { case .asset(let a): a.mediaType == .video; case .remote(let i, _): i.kind == .video }
    }

    func avAsset() async -> AVAsset? {
        switch self {
        case .asset(let a):
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            return await withCheckedContinuation { cont in
                PHImageManager.default().requestAVAsset(forVideo: a, options: options) { x, _, _ in cont.resume(returning: x) }
            }
        case .remote(let i, let s):
            guard i.isNativePlayable, let u = try? await BoxMedia.open(i, server: s).url else { return nil }
            return AVURLAsset(url: u)
        }
    }

    func data() async -> Data? {
        switch self {
        case .asset(let a): await PhotoLibrary.originalData(a)
        case .remote(let i, let s): try? await RemoteFetch.data(s, i)
        }
    }
}

struct ContinuousPlayerView: View {
    let assets: [RunMedia]
    @Environment(\.dismiss) private var dismiss
    @State private var segIndex = 0
    @State private var startItem = 0
    @State private var itemInSeg = 0
    @State private var itemTime: Double = 0
    @State private var itemDur: Double = 0
    @State private var scrubbing = false
    @State private var showControls = true
    @State private var muted = false
    @State private var paused = false
    @State private var dragY: CGFloat = 0
    @State private var handle = RunHandle()
    @State private var repeatOne = false        // 지금 항목만 반복

    private let segments: [Segment]

    enum Segment {
        case video([RunMedia])
        case anim([RunMedia])
        var assets: [RunMedia] {
            switch self { case .video(let a), .anim(let a): a }
        }
    }

    init(assets: [PHAsset]) { self.init(media: assets.map { .asset($0) }) }

    init(media assets: [RunMedia]) {
        self.assets = assets
        var segs: [Segment] = []
        for a in assets {
            let isVideo = a.isVideo
            switch segs.last {
            case .video(let list) where isVideo: segs[segs.count - 1] = .video(list + [a])
            case .anim(let list) where !isVideo: segs[segs.count - 1] = .anim(list + [a])
            default: segs.append(isVideo ? .video([a]) : .anim([a]))
            }
        }
        segments = segs
    }

    private var loopSegment: Bool { segments.count == 1 }
    private var segCount: Int { segments.isEmpty ? 0 : segments[segIndex].assets.count }
    private var globalIndex: Int {
        segments.prefix(segIndex).reduce(0) { $0 + $1.assets.count } + itemInSeg
    }
    private var dragProgress: CGFloat { min(1, max(0, dragY) / 400) }

    var body: some View {
        ZStack {
            Color.black.opacity(1 - dragProgress).ignoresSafeArea()
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    paused = true   // 앱을 내리면 연속재생도 멈춤
                }
            if !segments.isEmpty {
                Group {
                    switch segments[segIndex] {
                    case .video(let list):
                        VideoRunView(assets: list, loop: loopSegment, startItem: startItem, muted: muted,
                                     paused: paused, handle: handle, onProgress: progress, onFinish: segmentFinished)
                    case .anim(let list):
                        AnimRunView(assets: list, loop: loopSegment, startItem: startItem, paused: paused,
                                    handle: handle, onProgress: progress, onFinish: segmentFinished)
                    }
                }
                .id(segIndex)
                .modifier(ZoomPan())
                .ignoresSafeArea()
                .scaleEffect(1 - dragProgress * 0.35)
                .offset(y: dragY)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() } }
        .gesture(
            DragGesture(minimumDistance: 20)
                .onChanged { v in
                    if v.translation.height > 0 && abs(v.translation.height) > abs(v.translation.width) {
                        dragY = v.translation.height
                    }
                }
                .onEnded { v in
                    if dragY > 120 || v.predictedEndTranslation.height > 400 {
                        dismiss()
                    } else {
                        withAnimation(.spring(duration: 0.3)) { dragY = 0 }
                    }
                }
        )
        .overlay(alignment: .top) {
            if showControls && dragY == 0 {
                HStack {
                    Button { dismiss() } label: { Image(systemName: "xmark").font(.headline).padding(12) }
                        .glassEffect(.regular.interactive(), in: .circle)
                    Spacer()
                    Text("\(min(globalIndex + 1, assets.count)) / \(assets.count)")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }
                .foregroundStyle(.white)
                .padding(.horizontal)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if showControls && dragY == 0 {
                controls.padding(.bottom, 12).transition(.opacity)
            }
        }
        .statusBarHidden(!showControls)
        .onReceive(NotificationCenter.default.publisher(for: .ftpFullOpened)) { _ in paused = true }
        .preferredColorScheme(.dark)
        .presentationBackground(.clear)
    }

    private var controls: some View {
        VStack(spacing: 10) {
            // 현재 항목 재생바
            GeometryReader { g in
                let frac = itemDur > 0 ? min(1, max(0, itemTime / itemDur)) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.22))
                    Capsule().fill(Color.white.opacity(0.9)).frame(width: max(0, g.size.width * frac))
                }
                .frame(height: scrubbing ? 12 : 7)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            scrubbing = true
                            let t = min(1, max(0, v.location.x / g.size.width)) * itemDur
                            itemTime = t
                            handle.scrub?(t)
                        }
                        .onEnded { _ in scrubbing = false }
                )
            }
            .frame(height: 26)
            HStack {
                Text(fmt(itemTime))
                Spacer()
                Text("-" + fmt(max(0, itemDur - itemTime)))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white.opacity(0.7))
            HStack(spacing: 30) {
                Button {
                    repeatOne.toggle()
                    handle.repeatOn = repeatOne
                    handle.setRepeat?(repeatOne ? itemInSeg : nil)
                } label: {
                    Image(systemName: "repeat.1").font(.body.weight(.semibold))
                        .foregroundStyle(repeatOne ? Color.black : Color.white)
                        .padding(7)
                        .background(repeatOne ? Color.white : Color.clear, in: .circle)
                }
                Button { previous() } label: { Image(systemName: "backward.end.fill").font(.title3) }
                Button { paused.toggle() } label: {
                    Image(systemName: paused ? "play.fill" : "pause.fill").font(.title)
                        .contentTransition(.symbolEffect(.replace))
                }
                Button { next() } label: { Image(systemName: "forward.end.fill").font(.title3) }
                LandscapeButton().font(.body)
                Button { muted.toggle() } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.body)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28))
        .padding(.horizontal, 16)
        .animation(.easeOut(duration: 0.15), value: scrubbing)
    }

    private func fmt(_ s: Double) -> String {
        Duration.seconds(s.isFinite ? s : 0).formatted(.time(pattern: .minuteSecond))
    }

    private func progress(_ item: Int, _ t: Double, _ d: Double) {
        itemInSeg = item
        if !scrubbing { itemTime = t }
        itemDur = d
    }

    private func segmentFinished() {
        if repeatOne { handle.seekItem?(itemInSeg) } else { nextSegment() }
    }

    /// 음악 앱처럼: 1.5초 이상 재생했으면 지금 항목 처음으로, 아니면 이전 항목으로
    private func previous() {
        if itemTime > 1.5 { handle.seekItem?(itemInSeg); return }
        if itemInSeg > 0 { handle.seekItem?(itemInSeg - 1); return }
        if segments.count > 1 {
            let p = (segIndex - 1 + segments.count) % segments.count
            startItem = segments[p].assets.count - 1
            itemInSeg = startItem
            segIndex = p
        } else {
            handle.seekItem?(segCount - 1)
        }
    }

    private func next() {
        if itemInSeg < segCount - 1 { handle.seekItem?(itemInSeg + 1); return }
        if segments.count > 1 { nextSegment() } else { handle.seekItem?(0) }
    }

    private func nextSegment() {
        startItem = 0
        itemInSeg = 0
        segIndex = (segIndex + 1) % max(segments.count, 1)
    }
}

// MARK: - 동영상 구간: 하나의 타임라인

private struct VideoRunView: View {
    let assets: [RunMedia]
    let loop: Bool
    let startItem: Int
    let muted: Bool
    let paused: Bool
    let handle: RunHandle
    let onProgress: (Int, Double, Double) -> Void
    let onFinish: () -> Void

    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?
    @State private var observers: [Any] = []
    @State private var loaded = 0

    var body: some View {
        ZStack {
            if let player { PlayerLayerView(player: player) } else {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    if loaded < assets.count { Text("불러오는 중 \(loaded)/\(assets.count)").font(.caption).foregroundStyle(.white.opacity(0.7)) }
                }
            }
        }
        .task { await build() }
        .onChange(of: muted) { _, m in
            AudioSettings.apply(muted: m)
            player?.volume = AudioSettings.videoVolume
            player?.isMuted = m
        }
        .onChange(of: paused) { _, p in if p { player?.pause() } else { player?.play() } }
        .onDisappear {
            player?.pause()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            if let o = ctlBox?.endObserver { NotificationCenter.default.removeObserver(o) }
            ctlBox?.looper?.disableLooping()
        }
    }

    private func build() async {
        let avs = await RunBuilder.loadAVAssets(assets) { loaded += 1 }
        guard !Task.isCancelled else { return }
        guard var run = await RunBuilder.build(avAssets: avs, repeatToFill: loop, useVideoComposition: nil) else {
            onFinish(); return
        }
        // 비율·방향이 다른 영상이 섞이면 하나로 합치지 않고 하나씩 대기열로 (각자 원래 비율로 재생)
        if run.videoComposition != nil {
            startQueue(avs, durations: run.durations)
            return
        }
        var item = makeItem(run)
        // 합성 규칙 때문에 재생이 실패하면 규칙 없이 다시 시도
        if await Self.failed(item), let plain = await RunBuilder.build(avAssets: avs, repeatToFill: loop, useVideoComposition: false) {
            run = plain
            item = makeItem(run)
        }
        let p = AVQueuePlayer()
        p.isMuted = muted
        p.volume = AudioSettings.videoVolume
        AudioSettings.apply(muted: muted)
        p.automaticallyWaitsToMinimizeStalling = false
        let ctl = Ctl()
        let finalRun = run
        let isLoop = loop
        let finish = onFinish
        /// 보통 재생: 전체를 이어서 (반복 구간이면 끊김 없이 한 바퀴씩)
        func configureNormal() {
            ctl.looper?.disableLooping(); ctl.looper = nil
            if let o = ctl.endObserver { NotificationCenter.default.removeObserver(o); ctl.endObserver = nil }
            p.removeAllItems()
            let it = makeItem(finalRun)
            if isLoop {
                ctl.looper = AVPlayerLooper(player: p, templateItem: it)
            } else {
                p.insert(it, after: nil)
                ctl.endObserver = NotificationCenter.default.addObserver(
                    forName: AVPlayerItem.didPlayToEndTimeNotification, object: it, queue: .main) { _ in finish() }
            }
        }
        /// 한 항목만: 그 영상만 따로 떼어 낸 짧은 타임라인을 통째로 반복 (단일 영상 반복과 같은 방식).
        /// 긴 타임라인의 일부 구간을 반복하면 구간 끝에서 재생을 잘라야 해서 돌아갈 때마다 살짝 멈칫했다
        func configureRepeat(_ i: Int) {
            ctl.looper?.disableLooping(); ctl.looper = nil
            if let o = ctl.endObserver { NotificationCenter.default.removeObserver(o); ctl.endObserver = nil }
            p.removeAllItems()
            ctl.looper = AVPlayerLooper(player: p, templateItem: clipItem(finalRun, i))
        }
        configureNormal()
        let bounds = run.bounds, durs = run.durations, length = run.length
        p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 15), queue: .main) { t in
            MainActor.assumeIsolated {
                guard length > 0 else { return }
                // 한 항목 반복 중에는 그 영상만의 시간
                if let r = ctl.repeating { onProgress(r, t.seconds, durs[r]); return }
                let x = t.seconds.truncatingRemainder(dividingBy: length)
                let i = max(0, bounds.lastIndex { $0 <= x + 0.001 } ?? 0)
                onProgress(i, x - bounds[i], durs[i])
            }
        }
        func seek(_ base: Double) {
            let loopStart = (p.currentTime().seconds / length).rounded(.down) * length
            p.seek(to: CMTime(seconds: loopStart + base, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        func currentItemAndOffset() -> (Int, Double) {
            if let r = ctl.repeating { return (r, max(0, p.currentTime().seconds)) }
            let x = p.currentTime().seconds.truncatingRemainder(dividingBy: length)
            let i = max(0, bounds.lastIndex { $0 <= x + 0.001 } ?? 0)
            return (i, max(0, x - bounds[i]))
        }
        func setRepeat(_ item: Int?, offset: Double) {
            let wasPlaying = p.rate > 0
            if let item {
                ctl.repeating = item
                configureRepeat(item)
                if offset > 0.05 {
                    p.seek(to: CMTime(seconds: min(offset, durs[item] - 0.05), preferredTimescale: 600),
                           toleranceBefore: .zero, toleranceAfter: .zero)
                }
            } else if let r = ctl.repeating {
                ctl.repeating = nil
                configureNormal()
                p.seek(to: CMTime(seconds: bounds[r] + min(offset, durs[r] - 0.05), preferredTimescale: 600),
                       toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if wasPlaying || !paused { p.play() }
        }
        handle.seekItem = { i in
            guard bounds.indices.contains(i) else { return }
            if ctl.repeating != nil { setRepeat(i, offset: 0) } else { seek(bounds[i]) }
        }
        handle.scrub = { t in
            let (i, _) = currentItemAndOffset()
            if ctl.repeating != nil {
                p.seek(to: CMTime(seconds: min(t, durs[i] - 0.05), preferredTimescale: 600),
                       toleranceBefore: .zero, toleranceAfter: .zero)
            } else {
                seek(bounds[i] + min(t, durs[i] - 0.05))
            }
        }
        handle.setRepeat = { item in
            let (cur, off) = currentItemAndOffset()
            setRepeat(item == nil ? nil : (item ?? cur), offset: item == cur || item == nil ? off : 0)
        }
        player = p
        ctlBox = ctl
        if startItem > 0, bounds.indices.contains(startItem) {
            await p.seek(to: CMTime(seconds: bounds[startItem], preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if handle.repeatOn { handle.setRepeat?(startItem) }
        if !paused { p.play() }
    }

    final class Ctl {
        var looper: AVPlayerLooper?
        var endObserver: Any?
        var repeating: Int?
    }
    @State private var ctlBox: Ctl?

    @State private var queue: ClipQueue?

    private func startQueue(_ avs: [AVAsset], durations: [Double]) {
        let q = ClipQueue(assets: avs, durations: durations, loop: loop, onFinish: onFinish)
        q.player.isMuted = muted
        q.player.volume = AudioSettings.videoVolume
        AudioSettings.apply(muted: muted)
        q.player.automaticallyWaitsToMinimizeStalling = false
        q.player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 15), queue: .main) { t in
            MainActor.assumeIsolated {
                let i = q.currentIndex
                onProgress(i, t.seconds, durations[i])
            }
        }
        handle.seekItem = { i in
            if q.repeating != nil { q.setRepeat(i, offset: 0) } else { q.start(at: i) }
        }
        handle.setRepeat = { item in
            let off = q.player.currentTime().seconds
            q.setRepeat(item, offset: item == nil || item == q.currentIndex ? off : 0)
            if !paused { q.player.play() }
        }
        handle.scrub = { t in
            let i = q.currentIndex
            q.player.seek(to: CMTime(seconds: min(t, durations[i] - 0.05), preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .zero)
        }
        q.start(at: max(0, min(startItem, avs.count - 1)))
        if handle.repeatOn { q.setRepeat(max(0, min(startItem, avs.count - 1)), offset: 0) }
        queue = q
        player = q.player
        if !paused { q.player.play() }
    }

    /// 타임라인에서 영상 하나만 정확한 프레임 경계로 떼어 낸 재생 항목
    private func clipItem(_ run: RunBuilder.Run, _ i: Int) -> AVPlayerItem {
        let comp = run.composition
        let vTrack = comp.tracks(withMediaType: .video).first
        // 타임라인을 만들 때 영상마다 조각 하나씩 넣었으므로, i번째 조각의 실제 범위를 그대로 쓴다
        let range: CMTimeRange = {
            if let segs = vTrack?.segments, segs.indices.contains(i), !segs[i].isEmpty { return segs[i].timeMapping.target }
            return CMTimeRange(start: CMTime(seconds: run.bounds[i], preferredTimescale: 600),
                               duration: CMTime(seconds: run.durations[i], preferredTimescale: 600))
        }()
        let sub = AVMutableComposition()
        do {
            try sub.insertTimeRange(range, of: comp, at: .zero)
        } catch {
            return makeItem(run)
        }
        if let t = vTrack?.preferredTransform {
            for tr in sub.tracks(withMediaType: .video) { tr.preferredTransform = t }
        }
        return AVPlayerItem(asset: sub)
    }

    private func makeItem(_ run: RunBuilder.Run) -> AVPlayerItem {
        let item = AVPlayerItem(asset: run.composition)
        item.videoComposition = run.videoComposition
        return item
    }

    /// 재생 준비가 실패하는지 확인 (최대 2초)
    private static func failed(_ item: AVPlayerItem) async -> Bool {
        guard item.videoComposition != nil else { return false }
        let probe = AVPlayer(playerItem: item)
        for _ in 0..<20 {
            if item.status == .readyToPlay { probe.replaceCurrentItem(with: nil); return false }
            if item.status == .failed { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        probe.replaceCurrentItem(with: nil)
        return false
    }
}

// MARK: - 움짤 구간: 하나의 재생기

private struct AnimRunView: View {
    let assets: [RunMedia]
    let loop: Bool
    let startItem: Int
    let paused: Bool
    let handle: RunHandle
    let onProgress: (Int, Double, Double) -> Void
    let onFinish: () -> Void
    @State private var datas: [Data]?
    @State private var progress = 0

    var body: some View {
        ZStack {
            if let datas {
                AnimSurface(datas: datas, loop: loop, paused: paused, startItem: startItem,
                            handle: handle, onProgress: onProgress, onFinish: onFinish)
            } else {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("불러오는 중 \(progress)/\(assets.count)").font(.caption).foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .task {
            var out: [Data] = []
            for a in assets {
                if Task.isCancelled { return }
                if let d = await a.data() { out.append(d) }
                progress += 1
            }
            if out.isEmpty { onFinish() } else { datas = out }
        }
    }
}

/// 움짤 표시. 바깥 상자가 주어진 공간 크기를 그대로 쓰고, 안의 이미지는 원본 비율로 맞춘다
/// (UIImageView를 바로 쓰면 원본 크기만큼 커지려 해서 화면 밖이 잘리고 확대돼 보인다)
final class AnimContainer: UIView {
    let imageView = UIImageView()
    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFit
        imageView.frame = bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(imageView)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric) }
}

struct AnimSurface: UIViewRepresentable {
    let datas: [Data]
    let loop: Bool
    let paused: Bool
    var startItem = 0
    var handle: RunHandle? = nil
    var onProgress: ((Int, Double, Double) -> Void)? = nil
    var onFinish: () -> Void = {}

    final class Coordinator { var player: AnimatedImagePlayer? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> AnimContainer {
        let v = AnimContainer()
        if let p = AnimatedImagePlayer(datas: datas) {
            p.loops = loop
            p.onFrame = { [weak v] cg in v?.imageView.image = UIImage(cgImage: cg) }
            p.onProgress = onProgress
            p.onFinish = onFinish
            context.coordinator.player = p
            handle?.seekItem = { [weak p] i in p?.seek(item: i) }
            handle?.setRepeat = { [weak p] item in p?.setRepeat(item: item) }
            handle?.scrub = { [weak p] t in
                guard let p else { return }
                p.seek(item: p.currentItem, offset: t)
            }
            p.start()
            if startItem > 0 { p.seek(item: startItem) }
            if handle?.repeatOn == true { p.setRepeat(item: startItem) }
            if paused { p.pause() }
        } else {
            DispatchQueue.main.async { onFinish() }
        }
        return v
    }

    func updateUIView(_ v: AnimContainer, context: Context) {
        guard let p = context.coordinator.player else { return }
        if paused { p.pause() } else { p.resume() }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: AnimContainer, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 300, height: 300))
    }

    static func dismantleUIView(_ v: AnimContainer, coordinator: Coordinator) {
        coordinator.player?.stop()
    }
}

/// 비율이 다른 영상을 하나씩 이어 재생하는 대기열. 다음 영상을 항상 미리 준비해 둔다.
@MainActor
final class ClipQueue {
    let player = AVQueuePlayer()
    private let assets: [AVAsset]
    private let durations: [Double]
    private let loop: Bool
    private let onFinish: () -> Void
    private var index: [ObjectIdentifier: Int] = [:]
    private var nextClip = 0
    private var observer: Any?

    init(assets: [AVAsset], durations: [Double], loop: Bool, onFinish: @escaping () -> Void) {
        self.assets = assets
        self.durations = durations
        self.loop = loop
        self.onFinish = onFinish
        observer = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let item = n.object as? AVPlayerItem,
                      let i = self.index[ObjectIdentifier(item)] else { return }
                self.index[ObjectIdentifier(item)] = nil
                if !self.loop && i == self.assets.count - 1 { self.onFinish(); return }
                self.enqueue()
            }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    var currentIndex: Int {
        if let r = repeating { return r }
        return player.currentItem.flatMap { index[ObjectIdentifier($0)] } ?? 0
    }

    private(set) var repeating: Int?
    private var looper: AVPlayerLooper?

    /// 한 클립만 끊김 없이 반복 (nil = 끄고 그 클립부터 이어서)
    func setRepeat(_ i: Int?, offset: Double) {
        looper?.disableLooping(); looper = nil
        if let i, assets.indices.contains(i) {
            repeating = i
            player.removeAllItems()
            index = [:]
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: assets[i]))
        } else if let r = repeating {
            repeating = nil
            start(at: r)
        } else { return }
        let i = i ?? currentIndex
        player.seek(to: CMTime(seconds: min(offset, max(0, durations[i] - 0.05)), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func start(at i: Int) {
        player.removeAllItems()
        index = [:]
        nextClip = i
        enqueue()
        enqueue()
    }

    private func enqueue() {
        if nextClip >= assets.count {
            guard loop else { return }
            nextClip = 0
        }
        let item = AVPlayerItem(asset: assets[nextClip])
        index[ObjectIdentifier(item)] = nextClip
        player.insert(item, after: nil)
        nextClip += 1
    }
}

extension RunBuilder {
    @MainActor
    static func loadAVAssets(_ assets: [RunMedia], each: () -> Void) async -> [AVAsset] {
        var avs: [AVAsset] = []
        for a in assets {
            if Task.isCancelled { break }
            if let av = await a.avAsset() { avs.append(av) }
            each()
        }
        return avs
    }
}
