import SwiftUI
import AVKit
import AVFoundation
import CoreMedia

/// 현재 시각을 PIP로 띄운다 (티켓팅용). 정각이 가까워지면 색이 바뀐다.
///
/// 정확도: 그때그때 그려서 보내면 앱이 잠깐 바쁠 때 늦어지므로,
/// 앞으로 1.5초치 그림을 미리 그려 "이 시각에 보여 줘"라고 예약해 둔다. 바뀌는 순간은 시스템이 맞춘다.
@Observable
final class ClockPiP: NSObject {
    static let shared = ClockPiP()
    static let tenthsKey = "clockTenths"

    private(set) var isOn = false
    private(set) var message: String?

    @ObservationIgnored let displayLayer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private let out: AVSampleBufferVideoRenderer
    @ObservationIgnored private var pip: AVPictureInPictureController?
    @ObservationIgnored private var waiting: NSKeyValueObservation?
    @ObservationIgnored private var silence: AVAudioPlayer?

    // 아래는 q 큐에서만
    @ObservationIgnored private let q = DispatchQueue(label: "clock.pip", qos: .userInteractive)
    @ObservationIgnored private var timer: DispatchSourceTimer?
    @ObservationIgnored private var filledTo: Double = 0      // 여기(1970년 기준 초)까지 예약함
    @ObservationIgnored private var lastOffset: Double = 0
    @ObservationIgnored private var pool: CVPixelBufferPool?
    private static let size = CGSize(width: 900, height: 300)

    private override init() {
        out = displayLayer.sampleBufferRenderer
        super.init()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        // 화면 시계 = 기기가 켜진 뒤 흐른 시간 (끊김 없이 흐르는 시계)
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        if let tb {
            CMTimebaseSetTime(tb, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(tb, rate: 1)
            displayLayer.controlTimebase = tb
        }
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            // 전화 등이 끝나면 다시 (앱이 뒤에서 잠들지 않게)
            guard let self, self.isOn, let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self.keepAwake()
        }
    }

    func toggle() { isOn ? stop() : start() }

    // MARK: 켜고 끄기 (메인에서)

    private func start() {
        message = nil
        guard AVPictureInPictureController.isPictureInPictureSupported() else { message = "이 기기는 PIP를 지원하지 않아요"; return }
        isOn = true
        keepAwake()
        begin()
        // 앱을 내릴 때 가사·영상 PIP가 저절로 떠서 시계를 밀어내지 않게
        blockOthers(true)
        if pip == nil {
            let c = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self))
            c.delegate = self
            c.requiresLinearPlayback = true      // 10초 건너뛰기 버튼 숨김
            pip = c
        }
        guard let c = pip else { return }
        if c.isPictureInPicturePossible { c.startPictureInPicture(); return }
        waiting = c.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            DispatchQueue.main.async {
                guard let self, self.isOn, self.waiting != nil, c.isPictureInPicturePossible else { return }
                self.waiting = nil
                c.startPictureInPicture()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.waiting != nil else { return }
            self.message = "PIP를 켜지 못했어요. 다시 눌러 주세요"
            self.finish()
        }
    }

    private func stop() {
        if let pip, pip.isPictureInPictureActive { pip.stopPictureInPicture() }
        finish()
    }

    private func finish() {
        waiting = nil
        guard isOn else { return }
        isOn = false
        blockOthers(false)
        silence?.stop(); silence = nil
        q.async {
            self.timer?.cancel(); self.timer = nil
            self.out.flush()
            self.pool = nil
        }
    }

    private func blockOthers(_ on: Bool) {
        PlayerEngine.shared.lyricPiP.blockAuto(on)
        VideoPiPHolder.shared.blockAuto(on)
    }

    /// 앱이 뒤에 있어도 잠들지 않게: 소리 없는 소리를 틀어 둔다 (다른 앱 소리는 끊지 않음)
    private func keepAwake() {
        let s = AVAudioSession.sharedInstance()
        if !PlayerEngine.shared.hasItem {
            try? s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try? s.setActive(true)
        if silence == nil {
            silence = try? AVAudioPlayer(data: Self.silentWAV)
            silence?.numberOfLoops = -1
        }
        silence?.play()
    }

    /// 1초짜리 무음 (8kHz, 16비트)
    private static let silentWAV: Data = {
        var d = Data()
        func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: "RIFF".utf8); le32(36 + 16000); d.append(contentsOf: "WAVEfmt ".utf8)
        le32(16); le16(1); le16(1); le32(8000); le32(16000); le16(2); le16(16)
        d.append(contentsOf: "data".utf8); le32(16000); d.append(Data(count: 16000))
        return d
    }()

    // MARK: 그림 예약 (q)

    private func begin() {
        q.async {
            self.timer?.cancel()
            self.out.flush()
            self.filledTo = 0
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now(), repeating: 0.25, leeway: .milliseconds(20))
            t.setEventHandler { [weak self] in self?.fill() }
            t.resume()
            self.timer = t
        }
    }

    private func fill() {
        let host = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let now = Date().timeIntervalSince1970
        let offset = now - host
        // 기기 시계가 맞춰지며 튀었으면 예약한 것을 버리고 새로
        if abs(offset - lastOffset) > 0.02 { if lastOffset != 0 { out.flush() }; filledTo = 0 }
        lastOffset = offset
        if out.status == .failed || out.requiresFlushToResumeDecoding { out.flush(); filledTo = 0 }
        let tenths = UserDefaults.standard.object(forKey: Self.tenthsKey) as? Bool ?? true
        // 1/10초를 안 보여도 0.2초마다는 보낸다 (띄엄띄엄 보내면 PIP 창을 옮길 때 끊긴다)
        let step = tenths ? 0.1 : 0.2
        var k = (max(filledTo, now) / step + 0.001).rounded(.down)
        if filledTo > now { k += 1 }
        while k * step < now + 1.5 {
            let t = k * step
            if let b = draw(t, tenths) { enqueue(b, at: t - offset, length: step) }
            filledTo = t
            k += 1
        }
    }

    private func enqueue(_ pb: CVPixelBuffer, at host: Double, length: Double) {
        var f: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &f)
        guard let f else { return }
        var t = CMSampleTimingInfo(duration: CMTime(seconds: length, preferredTimescale: 90000),
                                   presentationTimeStamp: CMTime(seconds: host, preferredTimescale: 1_000_000), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: f, sampleTiming: &t, sampleBufferOut: &sb)
        if let sb { out.enqueue(sb) }
    }

    private func draw(_ t: Double, _ tenths: Bool) -> CVPixelBuffer? {
        let W = Int(Self.size.width), H = Int(Self.size.height)
        if pool == nil {
            CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferWidthKey: W, kCVPixelBufferHeightKey: H,
                                               kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                               kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                               kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &pool)
        }
        var out: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) }
        guard let pb = out else { return nil }
        CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let c = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: W, height: H, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        // 0.1초 단위 정수로 (반올림 오차로 한 칸 어긋나지 않게)
        let ds = Int64((t * 10).rounded()), sec = ds / 10
        let local = Int(sec) + TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: Double(sec)))
        let h = local / 3600 % 24, m = local / 60 % 60, s = local % 60, into = local % 3600
        let left = 3600 - into                                     // 정각까지 남은 초
        let hit = into < 3, near = left <= 10 && !hit

        (hit ? UIColor(red: 0, green: 0.5, blue: 0.2, alpha: 1) : near ? UIColor(red: 0.55, green: 0, blue: 0, alpha: 1) : .black).setFillColor(c)
        c.fill(CGRect(origin: .zero, size: Self.size))
        c.translateBy(x: 0, y: CGFloat(H)); c.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(c); defer { UIGraphicsPopContext() }
        func put(_ str: String, _ size: CGFloat, _ weight: UIFont.Weight, _ color: UIColor, _ y: CGFloat) {
            let a = NSAttributedString(string: str, attributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: color])
            let b = a.size()
            a.draw(at: CGPoint(x: (CGFloat(W) - b.width) / 2, y: y - b.height / 2))
        }
        var clock = String(format: "%02d:%02d:%02d", h, m, s)
        if tenths { clock += ".\(ds % 10)" }
        put(clock, tenths ? 150 : 180, .bold, .white, 122)
        let sub = hit ? "정각" : left > 60 ? String(format: "정각까지 %d:%02d", left / 60, left % 60) : "정각까지 \(left)초"
        put(sub, near || hit ? 62 : 48, near || hit ? .bold : .medium, near || hit ? .white : UIColor(white: 0.6, alpha: 1), 246)
        return pb
    }
}

private extension UIColor {
    func setFillColor(_ c: CGContext) { c.setFillColor(cgColor) }
}

extension ClockPiP: AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    // 시계는 멈출 수 없다
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) { c.invalidatePlaybackState() }
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) { completionHandler() }

    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) { DispatchQueue.main.async { self.finish() } }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        DispatchQueue.main.async { self.message = "PIP를 켜지 못했어요: \(error.localizedDescription)"; self.finish() }
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) { completionHandler(true) }
}

/// 시계 PIP의 원본 레이어를 붙여 두는 자리 (앱 전체에 하나)
struct ClockLayerView: UIViewRepresentable {
    func makeUIView(context: Context) -> LyricHostView {
        let v = LyricHostView()
        v.claim(ClockPiP.shared.displayLayer)
        return v
    }
    func updateUIView(_ v: LyricHostView, context: Context) {}
}

/// 사이드 탭의 시계 PIP 줄
struct ClockPiPRow: View {
    private var clock = ClockPiP.shared
    @AppStorage(ClockPiP.tenthsKey) private var tenths = true
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button { clock.toggle() } label: {
                HStack(spacing: 12) {
                    Image(systemName: "clock").frame(width: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("시계 PIP").font(.body.weight(clock.isOn ? .semibold : .regular))
                        if clock.isOn { Text("켜짐 · 누르면 끄기").font(.caption2).foregroundStyle(.secondary) }
                    }
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 11)
                .background(clock.isOn ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 12))
                .foregroundStyle(clock.isOn ? Color.accentColor : Color.primary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("1/10초 표시", isOn: $tenths)
                .font(.subheadline).foregroundStyle(.secondary)
                .padding(.leading, 46).padding(.trailing, 12)
            if let m = clock.message { Text(m).font(.caption).foregroundStyle(.red).padding(.leading, 46) }
        }
    }
}
