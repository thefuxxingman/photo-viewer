import SwiftUI
import Photos
import AVFoundation

@MainActor
final class VideoModel: ObservableObject {
    let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var isPlaying = false
    @Published var ready = false
    var scrubbing = false
    private var loading = false

    func load(_ asset: PHAsset) async {
        guard !loading, looper == nil else { return }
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
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: avAsset))
        player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self] t in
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
    func seek(_ s: Double) {
        time = s
        player.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

struct VideoPage: View {
    let asset: PHAsset
    let isCurrent: Bool
    let showChrome: Bool
    let onTap: () -> Void
    @StateObject private var model = VideoModel()

    var body: some View {
        ZStack {
            PlayerLayerView(player: model.player)
            if !model.ready { ProgressView().tint(.white) }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .overlay(alignment: .bottom) {
            if showChrome && model.ready { controls.padding(.bottom, 100) }
        }
        .task(id: asset.localIdentifier) {
            await model.load(asset)
            if isCurrent { model.play() }
        }
        .onChange(of: isCurrent) { _, cur in
            if cur { model.play() } else { model.pause() }
        }
        .onDisappear { model.pause() }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button { model.toggle() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 28)
            }
            Slider(value: Binding(get: { model.time }, set: { model.seek($0) }),
                   in: 0...max(model.duration, 0.1)) { editing in
                model.scrubbing = editing
            }
            Text(Duration.seconds(model.time).formatted(.time(pattern: .minuteSecond)))
                .font(.caption.monospacedDigit())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 20)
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
