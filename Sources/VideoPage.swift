import SwiftUI
import Photos
import AVFoundation

@MainActor @Observable
final class VideoModel {
    @ObservationIgnored let player = AVQueuePlayer()
    @ObservationIgnored private var looper: AVPlayerLooper?
    @ObservationIgnored var scrubbing = false
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var rawTime: Double = 0
    /// 한 바퀴 기준 현재 위치와 길이
    var time: Double = 0
    var duration: Double = 0
    var isPlaying = false
    var isMuted = false
    var ready = false
    @ObservationIgnored private var bgObserver: Any?
    @ObservationIgnored private var ftpObserver: Any?

    init() {
        ftpObserver = NotificationCenter.default.addObserver(forName: .ftpFullOpened, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.isPlaying == true { self?.pause() } }
        }
        // 백그라운드 소리 재생이 켜져 있어도 사진 보관함 영상은 앱을 내리면 멈춘다
        bgObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
        }
    }
    deinit {
        if let bgObserver { NotificationCenter.default.removeObserver(bgObserver) }
        if let ftpObserver { NotificationCenter.default.removeObserver(ftpObserver) }
    }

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
        await prepare(avAsset, compose: true)
    }

    /// 파일이나 서버 주소로 열기. compose: 이음새 없이 반복하려고 이어 붙이기 (다 받아 둔 파일만)
    func load(url: URL, compose: Bool) async {
        guard !loading else { return }
        loading = true
        let a = AVURLAsset(url: url)
        duration = (try? await a.load(.duration).seconds) ?? 0
        await prepare(a, compose: compose)
    }

    private func prepare(_ avAsset: AVAsset, compose: Bool) async {
        player.isMuted = isMuted
        player.automaticallyWaitsToMinimizeStalling = false

        // 같은 구간을 하나의 긴 타임라인에 이어 붙인다 (파일 복사가 아니라 "여기를 다시 재생" 목록).
        // 회차가 바뀔 때 영상을 새로 열지 않으므로 이음새가 생기지 않는다.
        let item: AVPlayerItem
        if compose, let (comp, clip) = try? await Self.repeated(avAsset) {
            item = AVPlayerItem(asset: comp)
            duration = clip
        } else {
            item = AVPlayerItem(asset: avAsset)
        }
        looper = AVPlayerLooper(player: player, templateItem: item)
        player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rawTime = t.seconds
                guard !self.scrubbing, self.duration > 0 else { return }
                self.time = t.seconds.truncatingRemainder(dividingBy: self.duration)
            }
        }
        ready = true
    }

    nonisolated private static func repeated(_ asset: AVAsset) async throws -> (AVComposition, Double)? {
        guard let v = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let range = try await v.load(.timeRange)
        let clip = range.duration.seconds
        guard clip > 0.1 else { return nil }
        let reps = max(2, min(300, Int((300 / clip).rounded(.up))))   // 약 5분 분량
        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        cv.preferredTransform = try await v.load(.preferredTransform)
        var audio: (AVAssetTrack, CMTimeRange, AVMutableCompositionTrack)?
        if let a = try await asset.loadTracks(withMediaType: .audio).first,
           let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let ar = try await a.load(.timeRange).intersection(range)
            if ar.duration.seconds > 0 { audio = (a, ar, ca) }
        }
        for i in 0..<reps {
            let at = CMTimeMultiply(range.duration, multiplier: Int32(i))
            try cv.insertTimeRange(range, of: v, at: at)
            if let (a, ar, ca) = audio {
                try ca.insertTimeRange(ar, of: a, at: at + (ar.start - range.start))
            }
        }
        return (comp, clip)
    }

    var speed: Double = 1
    func setSpeed(_ v: Double) {
        speed = v
        player.defaultRate = Float(v)
        if isPlaying { player.rate = Float(v) }
    }
    func play() {
        AudioSettings.apply(muted: isMuted)
        player.volume = AudioSettings.videoVolume
        player.defaultRate = Float(speed)
        player.play()
        isPlaying = true
        MixPolicy.photoVideoStarted()
        NowPlayingHub.photoStarted(self)
    }
    func pause() { player.pause(); isPlaying = false; MixPolicy.photoVideoStopped(); NowPlayingHub.photoStopped(self) }
    /// 화면에서 사라질 때 (제어센터 주인 반납)
    func closed() { NowPlayingHub.photoClosed(self) }
    func toggle() { isPlaying ? pause() : play() }
    func setMuted(_ m: Bool) {
        isMuted = m
        if isPlaying { AudioSettings.apply(muted: m) }
        player.volume = AudioSettings.videoVolume
        player.isMuted = m
        if isPlaying { NowPlayingHub.photoStarted(self) }
    }
    /// s: 한 바퀴 안에서의 위치
    func seek(_ s: Double) {
        time = s
        let base = duration > 0 ? (rawTime / duration).rounded(.down) * duration : 0
        player.seek(to: CMTime(seconds: base + s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        if NowPlayingHub.photo === self { NowPlayingHub.publishPhoto() }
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
                    .modifier(ZoomPan())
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
        .onChange(of: hub.speed) { _, v in model?.setSpeed(v) }
    }

    private func activate(_ m: VideoModel) {
        m.setMuted(hub.muted)
        m.setSpeed(hub.speed)
        m.play()
        hub.active = m
    }

    private func deactivate(_ m: VideoModel) {
        m.pause()
        m.closed()
        if hub.active === m { hub.active = nil }
    }
}

/// 기본 사진 앱처럼 화면 아래 고정 위치에 떠 있는 글래스 막대: 재생/일시정지 · 재생바 · 음소거
struct VideoBar: View {
    let model: VideoModel
    static func fmt(_ t: Double) -> String {
        let s = Int(t.isFinite ? max(0, t) : 0)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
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
            Text("\(Self.fmt(model.time)) / \(Self.fmt(model.duration))")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize()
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
