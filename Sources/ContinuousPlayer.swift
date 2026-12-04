import SwiftUI
import Photos
import AVFoundation

/// 선택한 동영상·움짤을 그리드 순서대로 이어서 계속 반복 재생.
/// - 동영상이 이어지는 구간: 하나의 타임라인으로 합쳐 재생 (이음새 없음)
/// - 움짤이 이어지는 구간: 하나의 재생기로 프레임을 이어 재생 (이음새 없음)
/// - 둘이 섞이면 구간이 바뀔 때 재생기를 바꿔 낀다
struct ContinuousPlayerView: View {
    let assets: [PHAsset]
    @Environment(\.dismiss) private var dismiss
    @State private var segIndex = 0
    @State private var itemInSeg = 0
    @State private var showControls = true
    @State private var muted = true
    @State private var paused = false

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
    private var globalIndex: Int {
        segments.prefix(segIndex).reduce(0) { $0 + $1.assets.count } + itemInSeg
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !segments.isEmpty {
                Group {
                    switch segments[segIndex] {
                    case .video(let list):
                        VideoRunView(assets: list, loop: loopSegment, muted: muted, paused: paused,
                                     onItem: { itemInSeg = $0 }, onFinish: next)
                    case .anim(let list):
                        AnimRunView(assets: list, loop: loopSegment, paused: paused,
                                    onItem: { itemInSeg = $0 }, onFinish: next)
                    }
                }
                .id(segIndex)
                .ignoresSafeArea()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() } }
        .overlay(alignment: .top) {
            if showControls {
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
            if showControls {
                HStack(spacing: 28) {
                    Button { paused.toggle() } label: {
                        Image(systemName: paused ? "play.fill" : "pause.fill").font(.title2)
                    }
                    Button { muted.toggle() } label: {
                        Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.title3)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 26).padding(.vertical, 14)
                .glassEffect(.regular.interactive(), in: .capsule)
                .padding(.bottom, 20)
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showControls)
        .preferredColorScheme(.dark)
    }

    private func next() {
        itemInSeg = 0
        segIndex = (segIndex + 1) % max(segments.count, 1)
    }
}

// MARK: - 동영상 구간: 하나의 타임라인

private struct VideoRunView: View {
    let assets: [PHAsset]
    let loop: Bool
    let muted: Bool
    let paused: Bool
    let onItem: (Int) -> Void
    let onFinish: () -> Void

    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?
    @State private var bounds: [Double] = []
    @State private var runLength: Double = 0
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
        guard let run = await RunBuilder.build(assets, repeatToFill: loop) else { onFinish(); return }
        let item = AVPlayerItem(asset: run.composition)
        item.videoComposition = run.videoComposition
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
        bounds = run.bounds
        runLength = run.length
        p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { t in
            MainActor.assumeIsolated {
                guard runLength > 0 else { return }
                let x = t.seconds.truncatingRemainder(dividingBy: runLength)
                let i = max(0, (bounds.lastIndex { $0 <= x } ?? 0))
                onItem(i)
            }
        }
        player = p
        if !paused { p.play() }
    }
}

private enum RunBuilder {
    struct Run {
        let composition: AVComposition
        let videoComposition: AVVideoComposition
        let bounds: [Double]     // 한 바퀴 안에서 각 항목의 시작 시각
        let length: Double       // 한 바퀴 길이
    }

    /// 여러 동영상을 하나의 타임라인으로. 크기·방향이 달라도 한 화면 안에 맞춘다.
    static func build(_ assets: [PHAsset], repeatToFill: Bool) async -> Run? {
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

        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var cursor = CMTime.zero
        for _ in 0..<reps {
            for c in clips {
                do {
                    try cv.insertTimeRange(c.range, of: c.video, at: cursor)
                    if let au = c.audio, let ar = try? await au.load(.timeRange) {
                        let r = ar.intersection(c.range)
                        if r.duration.seconds > 0 { try? ca.insertTimeRange(r, of: au, at: cursor + (r.start - c.range.start)) }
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
        let vc = AVMutableVideoComposition()
        vc.renderSize = render
        vc.frameDuration = CMTime(value: 1, timescale: 60)
        vc.instructions = instructions
        return Run(composition: comp, videoComposition: vc, bounds: bounds, length: length)
    }
}

// MARK: - 움짤 구간: 하나의 재생기

private struct AnimRunView: View {
    let assets: [PHAsset]
    let loop: Bool
    let paused: Bool
    let onItem: (Int) -> Void
    let onFinish: () -> Void
    @State private var datas: [Data]?
    @State private var progress = 0

    var body: some View {
        ZStack {
            if let datas {
                AnimSurface(datas: datas, loop: loop, paused: paused, onItem: onItem, onFinish: onFinish)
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

private struct AnimSurface: UIViewRepresentable {
    let datas: [Data]
    let loop: Bool
    let paused: Bool
    let onItem: (Int) -> Void
    let onFinish: () -> Void

    final class Coordinator { var player: AnimatedImagePlayer? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIImageView {
        let v = UIImageView()
        v.contentMode = .scaleAspectFit
        v.backgroundColor = .black
        if let p = AnimatedImagePlayer(datas: datas) {
            p.loops = loop
            p.onFrame = { [weak v] cg in v?.image = UIImage(cgImage: cg) }
            p.onItem = onItem
            p.onFinish = onFinish
            context.coordinator.player = p
            if !paused { p.start() }
        } else {
            DispatchQueue.main.async { onFinish() }
        }
        return v
    }

    func updateUIView(_ v: UIImageView, context: Context) {
        guard let p = context.coordinator.player else { return }
        if paused { p.pause() } else { p.resume() }
    }

    static func dismantleUIView(_ v: UIImageView, coordinator: Coordinator) {
        coordinator.player?.stop()
    }
}
