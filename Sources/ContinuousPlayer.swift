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
}

struct ContinuousPlayerView: View {
    let assets: [PHAsset]
    @Environment(\.dismiss) private var dismiss
    @State private var segIndex = 0
    @State private var startItem = 0
    @State private var itemInSeg = 0
    @State private var itemTime: Double = 0
    @State private var itemDur: Double = 0
    @State private var scrubbing = false
    @State private var showControls = true
    @State private var muted = true
    @State private var paused = false
    @State private var dragY: CGFloat = 0
    @State private var handle = RunHandle()

    private let segments: [Segment]

    enum Segment {
        case video([PHAsset])
        case anim([PHAsset])
        var assets: [PHAsset] {
            switch self { case .video(let a), .anim(let a): a }
        }
    }

    init(assets: [PHAsset]) {
        self.assets = assets
        var segs: [Segment] = []
        for a in assets {
            let isVideo = a.mediaType == .video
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
            if !segments.isEmpty {
                Group {
                    switch segments[segIndex] {
                    case .video(let list):
                        VideoRunView(assets: list, loop: loopSegment, startItem: startItem, muted: muted,
                                     paused: paused, handle: handle, onProgress: progress, onFinish: nextSegment)
                    case .anim(let list):
                        AnimRunView(assets: list, loop: loopSegment, startItem: startItem, paused: paused,
                                    handle: handle, onProgress: progress, onFinish: nextSegment)
                    }
                }
                .id(segIndex)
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
            HStack(spacing: 34) {
                Button { previous() } label: { Image(systemName: "backward.end.fill").font(.title3) }
                Button { paused.toggle() } label: {
                    Image(systemName: paused ? "play.fill" : "pause.fill").font(.title)
                        .contentTransition(.symbolEffect(.replace))
                }
                Button { next() } label: { Image(systemName: "forward.end.fill").font(.title3) }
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
    let assets: [PHAsset]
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

    var body: some View {
        ZStack {
            if let player { PlayerLayerView(player: player) } else { ProgressView().tint(.white) }
        }
        .task { await build() }
        .onChange(of: muted) { _, m in player?.isMuted = m }
        .onChange(of: paused) { _, p in if p { player?.pause() } else { player?.play() } }
        .onDisappear {
            player?.pause()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }
    }

    private func build() async {
        guard var run = await RunBuilder.build(assets, repeatToFill: loop, useVideoComposition: nil) else {
            onFinish(); return
        }
        var item = makeItem(run)
        // 합성 규칙 때문에 재생이 실패하면 규칙 없이 다시 시도
        if await Self.failed(item), let plain = await RunBuilder.build(assets, repeatToFill: loop, useVideoComposition: false) {
            run = plain
            item = makeItem(run)
        }
        let p = AVQueuePlayer()
        p.isMuted = muted
        p.automaticallyWaitsToMinimizeStalling = false
        if loop {
            looper = AVPlayerLooper(player: p, templateItem: item)
        } else {
            p.insert(item, after: nil)
            let o = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                           object: item, queue: .main) { _ in onFinish() }
            observers.append(o)
        }
        let bounds = run.bounds, durs = run.durations, length = run.length
        p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 15), queue: .main) { t in
            MainActor.assumeIsolated {
                guard length > 0 else { return }
                let x = t.seconds.truncatingRemainder(dividingBy: length)
                let i = max(0, bounds.lastIndex { $0 <= x + 0.001 } ?? 0)
                onProgress(i, x - bounds[i], durs[i])
            }
        }
        func seek(_ base: Double) {
            let loopStart = (p.currentTime().seconds / length).rounded(.down) * length
            p.seek(to: CMTime(seconds: loopStart + base, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        handle.seekItem = { i in
            guard bounds.indices.contains(i) else { return }
            seek(bounds[i])
        }
        handle.scrub = { t in
            let x = p.currentTime().seconds.truncatingRemainder(dividingBy: length)
            let i = max(0, bounds.lastIndex { $0 <= x + 0.001 } ?? 0)
            seek(bounds[i] + min(t, durs[i] - 0.05))
        }
        player = p
        if startItem > 0, bounds.indices.contains(startItem) {
            await p.seek(to: CMTime(seconds: bounds[startItem], preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if !paused { p.play() }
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

private enum RunBuilder {
    struct Run {
        let composition: AVComposition
        let videoComposition: AVVideoComposition?
        let bounds: [Double]     // 한 바퀴 안에서 각 항목의 시작 시각
        let durations: [Double]
        let length: Double       // 한 바퀴 길이
    }

    /// 여러 동영상을 하나의 타임라인으로. 크기·방향이 달라도 한 화면 안에 맞춘다.
    /// useVideoComposition: nil이면 크기·방향이 모두 같을 때만 생략, false면 항상 생략
    static func build(_ assets: [PHAsset], repeatToFill: Bool, useVideoComposition: Bool?) async -> Run? {
        struct Clip { let video: AVAssetTrack; let audio: AVAssetTrack?; let range: CMTimeRange
                      let transform: CGAffineTransform; let natural: CGSize; let display: CGSize }
        var clips: [Clip] = []
        for a in assets {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            let av: AVAsset? = await withCheckedContinuation { cont in
                PHImageManager.default().requestAVAsset(forVideo: a, options: options) { x, _, _ in cont.resume(returning: x) }
            }
            guard let av, let v = try? await av.loadTracks(withMediaType: .video).first,
                  let range = try? await v.load(.timeRange), range.duration.seconds > 0.05,
                  let tf = try? await v.load(.preferredTransform),
                  let nat = try? await v.load(.naturalSize) else { continue }
            let audio = try? await av.loadTracks(withMediaType: .audio).first
            let r = CGRect(origin: .zero, size: nat).applying(tf)
            clips.append(Clip(video: v, audio: audio, range: range, transform: tf, natural: nat,
                              display: CGSize(width: abs(r.width), height: abs(r.height))))
        }
        guard !clips.isEmpty else { return nil }
        let biggest = clips.max { $0.display.width * $0.display.height < $1.display.width * $1.display.height }!.display
        let render = CGSize(width: (biggest.width / 2).rounded() * 2, height: (biggest.height / 2).rounded() * 2)

        let length = clips.reduce(0) { $0 + $1.range.duration.seconds }
        var bounds: [Double] = []
        var acc = 0.0
        for c in clips { bounds.append(acc); acc += c.range.duration.seconds }
        let reps = repeatToFill ? max(1, min(200, Int((300 / length).rounded(.up)))) : 1

        let uniform = clips.allSatisfy { $0.natural == clips[0].natural && $0.transform == clips[0].transform }
        let needVC = useVideoComposition ?? !uniform
        let hasAudio = clips.contains { $0.audio != nil }
        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        cv.preferredTransform = clips[0].transform
        let ca = hasAudio ? comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var cursor = CMTime.zero
        for _ in 0..<reps {
            for c in clips {
                do {
                    try cv.insertTimeRange(c.range, of: c.video, at: cursor)
                    if let au = c.audio, let ar = try? await au.load(.timeRange) {
                        let r = ar.intersection(c.range)
                        if r.duration.seconds > 0 { try? ca?.insertTimeRange(r, of: au, at: cursor + (r.start - c.range.start)) }
                    }
                } catch { continue }
                let ins = AVMutableVideoCompositionInstruction()
                ins.timeRange = CMTimeRange(start: cursor, duration: c.range.duration)
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: cv)
                let rect = CGRect(origin: .zero, size: c.natural).applying(c.transform)
                let s = min(render.width / c.display.width, render.height / c.display.height)
                let t = c.transform
                    .concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
                    .concatenating(CGAffineTransform(scaleX: s, y: s))
                    .concatenating(CGAffineTransform(translationX: (render.width - c.display.width * s) / 2,
                                                     y: (render.height - c.display.height * s) / 2))
                layer.setTransform(t, at: cursor)
                ins.layerInstructions = [layer]
                instructions.append(ins)
                cursor = cursor + c.range.duration
            }
        }
        var vc: AVVideoComposition?
        if needVC {
            let m = AVMutableVideoComposition()
            m.renderSize = render
            m.frameDuration = CMTime(value: 1, timescale: 60)
            m.instructions = instructions
            vc = m
        }
        return Run(composition: comp, videoComposition: vc, bounds: bounds,
                   durations: clips.map { $0.range.duration.seconds }, length: length)
    }
}

// MARK: - 움짤 구간: 하나의 재생기

private struct AnimRunView: View {
    let assets: [PHAsset]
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
                if let d = await PhotoLibrary.originalData(a) { out.append(d) }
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
            handle?.scrub = { [weak p] t in
                guard let p else { return }
                p.seek(item: p.currentItem, offset: t)
            }
            p.start()
            if startItem > 0 { p.seek(item: startItem) }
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
