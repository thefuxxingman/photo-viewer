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
    var isMuted = false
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
        // AVPlayerLooper: 끝과 처음 사이 끊김 없는 반복
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: avAsset))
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
    func toggleMute() { isMuted.toggle(); player.isMuted = isMuted }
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
        m.play()
        hub.active = m
    }

    private func deactivate(_ m: VideoModel) {
        m.pause()
        if hub.active === m { hub.active = nil }
    }
}

/// 얇은 재생 막대. 끄는 동안 굵어지고 그 위치로 바로 이동한다.
struct Scrubber: View {
    let model: VideoModel
    @State private var dragging = false

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { g in
                let frac = model.duration > 0 ? min(1, max(0, model.time / model.duration)) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.35))
                    Capsule().fill(Color.primary.opacity(0.85))
                        .frame(width: max(0, g.size.width * frac))
                }
                .frame(height: dragging ? 9 : 4)
                .frame(maxHeight: .infinity)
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
            .frame(height: 22)
            HStack {
                Text(fmt(model.time))
                Spacer()
                Text("-" + fmt(max(0, model.duration - model.time)))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 22)
        .animation(.easeOut(duration: 0.15), value: dragging)
    }

    private func fmt(_ s: Double) -> String {
        Duration.seconds(s.isFinite ? s : 0).formatted(.time(pattern: .minuteSecond))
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
