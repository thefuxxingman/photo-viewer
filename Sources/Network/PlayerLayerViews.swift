import SwiftUI
import AVKit
import Combine

// MARK: - 비디오 (AVPlayerLayer + 기본 PiP)

final class VideoPiPHolder: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    static let shared = VideoPiPHolder()
    @Published var isPossible = false
    @Published var isActive = false
    private(set) var controller: AVPictureInPictureController?
    private var obs: NSKeyValueObservation?
    /// 앱 밖에서 떠 있던 PIP는, 확대 버튼 없이 앱으로 돌아와도 닫는다
    private var closeOnReturn = false

    override init() {
        super.init()
        _ = PiPSubtitles.shared      // PIP용 창이 만들어지기 전부터 알림을 받고 있어야 한다
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if self.controller?.isPictureInPictureActive == true { self.closeOnReturn = true }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.closeOnReturn else { return }
            self.closeOnReturn = false
            if let c = self.controller, c.isPictureInPictureActive { c.stopPictureInPicture() }
        }
    }

    /// 시계 PIP가 떠 있는 동안 저절로 켜지지 않게
    private var autoBlocked = false
    func blockAuto(_ on: Bool) {
        autoBlocked = on
        controller?.canStartPictureInPictureAutomaticallyFromInline = !on
    }

    func attach(_ layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        sample = nil; bag = []
        if controller?.playerLayer === layer { return }
        let c = AVPictureInPictureController(playerLayer: layer)
        c?.delegate = self
        c?.canStartPictureInPictureAutomaticallyFromInline = !autoBlocked
        obs = c?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            DispatchQueue.main.async { self?.isPossible = c.isPictureInPicturePossible }
        }
        controller = c
    }

    /// MKV 등 직접 만든 재생기의 화면을 PIP 원본으로
    private var sample: AVSampleBufferDisplayLayer?
    private var bag = Set<AnyCancellable>()
    private var lastSkip = Date.distantPast
    func attachSample(_ layer: AVSampleBufferDisplayLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported(), sample !== layer else { return }
        let c = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: self))
        c.delegate = self
        c.canStartPictureInPictureAutomaticallyFromInline = !autoBlocked
        obs = c.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            DispatchQueue.main.async { if self?.controller === c { self?.isPossible = c.isPictureInPicturePossible } }
        }
        controller = c
        sample = layer
        // 재생·멈춤, 길이가 바뀌면 PIP 조작 버튼에 알린다
        let e = PlayerEngine.shared
        bag = []
        e.$isPlaying.removeDuplicates().map { _ in () }.merge(with: e.$duration.removeDuplicates().map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.controller?.invalidatePlaybackState() }
            .store(in: &bag)
    }
    func detachSample(_ layer: AVSampleBufferDisplayLayer) {
        guard sample === layer else { return }
        sample = nil; bag = []
        guard let c = controller, c.playerLayer == nil else { return }
        c.canStartPictureInPictureAutomaticallyFromInline = false
        if c.isPictureInPictureActive { c.stopPictureInPicture() }
        controller = nil; obs = nil; isPossible = false
    }

    /// layer: 사라지는 화면의 레이어. 그 레이어에 붙은 PIP일 때만 뗀다
    /// (전체 화면 ↔ 미니 플레이어 전환 때 새 화면이 먼저 붙고 옛 화면이 나중에 사라지면서 PIP를 떼 버리던 문제)
    func detach(_ layer: AVPlayerLayer) {
        guard controller?.playerLayer === layer else { return }
        if controller?.isPictureInPictureActive == true { return }
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        controller = nil
        obs = nil
        isPossible = false
    }

    func toggle() {
        guard let c = controller else { return }
        c.isPictureInPictureActive ? c.stopPictureInPicture() : c.startPictureInPicture()
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        // 앱이 뒤로 가도 MKV 화면을 계속 풀게 (바로)
        PlayerEngine.shared.mkv?.setPiP(true)
        DispatchQueue.main.async {
            self.isActive = true
            PiPSubtitles.shared.start()
            if UIApplication.shared.applicationState != .active { self.closeOnReturn = true }
        }
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        DispatchQueue.main.async { PiPSubtitles.shared.start() }
    }
    private var wasPlaying = false
    func pictureInPictureControllerWillStopPictureInPicture(_ c: AVPictureInPictureController) {
        wasPlaying = PlayerEngine.shared.isPlaying
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        PlayerEngine.shared.mkv?.setPiP(false)
        DispatchQueue.main.async {
            self.isActive = false
            PiPSubtitles.shared.stop()
            self.closeOnReturn = false
            // PIP에서 앱으로 돌아올 때 재생이 멈추지 않게
            if self.wasPlaying {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if !PlayerEngine.shared.isPlaying { PlayerEngine.shared.resume() }
                }
            }
        }
    }
    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}

// MKV 등의 PIP 조작 (재생·멈춤, 10초 이동)
extension VideoPiPHolder: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        DispatchQueue.main.async {
            let e = PlayerEngine.shared
            // 건너뛰기 직후 보내는 '멈춤'은 무시
            if !playing && Date().timeIntervalSince(self.lastSkip) < 1 { return }
            if playing != e.isPlaying { playing ? e.resume() : e.pause() }
        }
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        let d = PlayerEngine.shared.duration
        return d > 0 ? CMTimeRange(start: .zero, duration: CMTime(seconds: d, preferredTimescale: 600)) : CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { !PlayerEngine.shared.isPlaying }
    func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            let e = PlayerEngine.shared, was = e.isPlaying
            self.lastSkip = Date()
            e.seek(to: e.currentTime + skipInterval.seconds) {
                if was && !e.isPlaying { e.resume() }
                self.lastSkip = Date()
                self.controller?.invalidatePlaybackState()
                completionHandler()
            }
        }
    }
}

final class FTPPlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct VideoLayerView: UIViewRepresentable {
    let player: AVPlayer
    /// PIP 원본으로 쓸지 (전체 화면만. 미니 플레이어 창은 PIP 원본으로 쓰지 않는다)
    var pipSource = true

    func makeUIView(context: Context) -> FTPPlayerUIView {
        let v = FTPPlayerUIView()
        v.backgroundColor = .black
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        if pipSource { VideoPiPHolder.shared.attach(v.playerLayer) }
        return v
    }

    func updateUIView(_ v: FTPPlayerUIView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }

    static func dismantleUIView(_ v: FTPPlayerUIView, coordinator: ()) {
        VideoPiPHolder.shared.detach(v.playerLayer)
        v.playerLayer.player = nil
    }
}

// MARK: - 가사 카드 (AVSampleBufferDisplayLayer → PiP 소스)

final class LyricHostView: UIView {
    weak var hosted: CALayer?

    func claim(_ l: CALayer) {
        if l.superlayer !== layer { layer.addSublayer(l) }   // 다른 뷰에서 자동으로 떼어짐
        hosted = l
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let hosted, hosted.superlayer === layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hosted.frame = bounds
        CATransaction.commit()
    }
}

/// PiP 소스 레이어는 한 번에 한 뷰에만 붙을 수 있어서,
/// 전체 플레이어 화면과 미니바 중 active인 쪽이 레이어를 가져감.
struct LyricLayerView: UIViewRepresentable {
    let controller: LyricPiPController
    var active: Bool = true

    func makeUIView(context: Context) -> LyricHostView {
        let v = LyricHostView()
        v.backgroundColor = .black
        v.layer.cornerRadius = 12
        v.clipsToBounds = true
        if active { v.claim(controller.displayLayer) }
        DispatchQueue.main.async { controller.attachIfNeeded() }
        return v
    }

    func updateUIView(_ v: LyricHostView, context: Context) {
        if active { v.claim(controller.displayLayer) }
    }
}

/// 가사 PIP 미리보기 (레이어 대신 마지막으로 그린 그림)
struct LyricPreview: View {
    @ObservedObject var controller: LyricPiPController
    var body: some View {
        ZStack {
            Color.black
            if let img = controller.preview { Image(uiImage: img).resizable().scaledToFit() }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
