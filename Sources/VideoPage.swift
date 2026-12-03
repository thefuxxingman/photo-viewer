import SwiftUI
import Photos
import AVFoundation

@MainActor @Observable
final class VideoModel {
    @ObservationIgnored let player = AVQueuePlayer()
    @ObservationIgnored private var looper: AVPlayerLooper?
    @ObservationIgnored var scrubbing = false
    @ObservationIgnored private var loading = false
    var time: Double = 0
    var duration: Double = 0
    var isPlaying = false
    var isMuted = true
    var ready = false

    func load(_ asset: PHAsset) async {
        guard !loading else { return }
        loading = true
        duration = asset.duration
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        let avAsset: AVAsset? = await withCheckedContinuation { cont in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { a, _, _ in
                cont.resume(returning: a)
            }
        }
        guard let avAsset else { return }
        player.isMuted = isMuted
        player.automaticallyWaitsToMinimizeStalling = false
        // 오디오 트랙이 영상보다 조금 길면 끝에서 멈칫하므로, 반복 구간을 영상 트랙 길이에 정확히 맞춘다.
        // AVPlayerLooper는 다음 회차를 미리 준비해 두어 이음새 없이 이어 붙인다.
        let item = AVPlayerItem(asset: avAsset)
        if let track = try? await avAsset.loadTracks(withMediaType: .video).first,
           let range = try? await track.load(.timeRange), range.duration.seconds > 0.05 {
            looper = AVPlayerLooper(player: player, templateItem: item, timeRange: range)
            duration = range.duration.seconds
        } else {
            looper = AVPlayerLooper(player: player, templateItem: item)
        }
        player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, !self.scrubbing else { return }
                self.time = t.seconds
            }
        }
        ready = true
    }

    func play() { player.play(); isPlaying = true }
    func pause() { player.pause(); isPlaying = false }
    func toggle() { isPlaying ? pause() : play() }
    func setMuted(_ m: Bool) { isMuted = m; player.isMuted = m }
    func seek(_ s: Double) {
        time = s
        player.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func skip(_ d: Double) {
        guard duration > 0 else { return }
        seek(min(max(0, time + d), max(0, duration - 0.05)))
    }
}

struct VideoPage: View {
    let asset: PHAsset
    let isCurrent: Bool
    let onTap: () -> Void
    @Environment(PlaybackHub.self) private var hub
    @State private var model: VideoModel?

    var body: some View {
        ZStack {
            if let model {
                PlayerLayerView(player: model.player)
            }
            if model?.ready != true { ProgressView().tint(.gray) }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .task(id: asset.localIdentifier) {
            let m = model ?? VideoModel()
            model = m
            await m.load(asset)
            if isCurrent { activate(m) }
        }
        .onChange(of: isCurrent) { _, cur in
            guard let model else { return }
            if cur { activate(model) } else { deactivate(model) }
        }
        .onDisappear { if let model { deactivate(model) } }
    }

    private func activate(_ m: VideoModel) {
        m.setMuted(hub.muted)
        m.play()
        hub.active = m
    }

    private func deactivate(_ m: VideoModel) {
        m.pause()
        if hub.active === m { hub.active = nil }
    }
}

/// 기본 사진 앱처럼 떠 있는 글래스 막대: 재생/일시정지 · 5초 이동 · 재생바 · 음소거
struct VideoBar: View {
    let model: VideoModel
    @Environment(PlaybackHub.self) private var hub
    @State private var dragging = false

    var body: some View {
        HStack(spacing: 14) {
            Button { model.toggle() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title2)
                    .frame(width: 28, height: 28)
                    .contentTransition(.symbolEffect(.replace))
            }
            Button { model.skip(-5) } label: { Image(systemName: "gobackward.5").font(.body.weight(.semibold)) }
            Button { model.skip(5) } label: { Image(systemName: "goforward.5").font(.body.weight(.semibold)) }
            GeometryReader { g in
                let frac = model.duration > 0 ? min(1, max(0, model.time / model.duration)) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.15))
                    Capsule().fill(Color.primary.opacity(0.75))
                        .frame(width: max(0, g.size.width * frac))
                }
                .frame(height: dragging ? 12 : 7)
                .frame(maxHeight: .infinity)
                .overlay(alignment: .top) {
                    if dragging {
                        Text(Duration.seconds(model.time.isFinite ? model.time : 0)
                            .formatted(.time(pattern: .minuteSecond)))
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .offset(y: -14)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            dragging = true
                            model.scrubbing = true
                            model.seek(min(1, max(0, v.location.x / g.size.width)) * model.duration)
                        }
                        .onEnded { _ in
                            dragging = false
                            model.scrubbing = false
                        }
                )
            }
            .frame(height: 28)
            Button {
                hub.muted.toggle()
                model.setMuted(hub.muted)
            } label: {
                Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.body.weight(.semibold))
                    .frame(width: 28, height: 28)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(.horizontal, 16)
        .animation(.easeOut(duration: 0.15), value: dragging)
    }
}

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        return v
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {}
}
