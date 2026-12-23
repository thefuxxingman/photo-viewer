import Foundation
import AVKit
import UIKit
import CoreMedia

/// 오디오 + 자막(가사)을 PiP 창에 띄우는 컨트롤러.
/// 자막 텍스트를 이미지로 그려 AVSampleBufferDisplayLayer에 넣고,
/// 그 레이어를 PiP 소스로 사용 (iOS 15+).
final class LyricPiPController: NSObject, ObservableObject {
    weak var engine: PlayerEngine?

    let displayLayer = AVSampleBufferDisplayLayer()
    @Published private(set) var isActive = false
    @Published private(set) var isPossible = false
    @Published private(set) var isEnabled = false
    /// 앱 안 미리보기용 (PIP 소스 레이어는 앱 전체에 하나만 붙여 두고, 화면에는 이 그림을 보여준다)
    @Published private(set) var preview: UIImage?

    var title = ""
    var artist = ""

    private var pip: AVPictureInPictureController?
    private var possibleObs: NSKeyValueObservation?
    private var timebase: CMTimebase?
    /// 가로로 길고 납작한 띠 → PIP 창도 이 모양으로 뜬다. 비율(가로÷세로)은 설정에서 (기본 3:1)
    static let aspectKey = "pipAspect"
    static let fontKey = "pipFont"
    static var aspect: Double { UserDefaults.standard.object(forKey: aspectKey) as? Double ?? 3.0 }
    private var size: CGSize { CGSize(width: 1200, height: (1200 / Self.aspect).rounded()) }

    /// 글씨 크기·높이를 바꿨을 때 다시 그린다
    func redraw() { render(current: lastCurrent, next: lastNext, previous: lastPrev, force: true) }
    private var lastKey = ""
    private var lastCurrent = ""
    private var lastNext = ""
    private var lastPrev = ""
    private var wasPlayingBeforeStop = false
    private var pool: CVPixelBufferPool?
    private var poolSize: CGSize = .zero
    private var lastBuffer: CVPixelBuffer?
    /// PIP가 떠 있는 동안 지금 그림을 1초에 5번 다시 넣는다.
    /// (가사가 안 바뀌어 몇 초씩 그림이 안 들어오면 시스템이 영상이 멈춘 줄 알고 기다리는 상태가 되어
    ///  PIP 창을 옮길 때 뚝뚝 끊기는 것으로 보여서. 새로 그리지 않고 같은 그림을 다시 보내기만 함)
    private var heartbeat: Timer?
    private func startHeartbeat() {
        heartbeat?.invalidate()
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self, let pb = self.lastBuffer, self.displayLayer.isReadyForMoreMediaData else { return }
            self.enqueue(pb)
        }
        RunLoop.main.add(t, forMode: .common)
        heartbeat = t
    }
    private func stopHeartbeat() { heartbeat?.invalidate(); heartbeat = nil }
    private var lastSkip = Date.distantPast

    /// 앱 밖에서 떠 있던 PIP는, 확대 버튼 없이 앱으로 돌아와도 닫는다
    private var closeOnReturn = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if self.pip?.isPictureInPictureActive == true { self.closeOnReturn = true }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.closeOnReturn else { return }
            self.closeOnReturn = false
            if let pip = self.pip, pip.isPictureInPictureActive { pip.stopPictureInPicture() }
        }
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        if let tb {
            CMTimebaseSetTime(tb, time: .zero)
            CMTimebaseSetRate(tb, rate: 0)
            displayLayer.controlTimebase = tb
            timebase = tb
        }
    }

    /// 레이어가 화면(뷰 계층)에 붙은 뒤 호출
    func attachIfNeeded() {
        guard pip == nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        let c = AVPictureInPictureController(contentSource: source)
        c.delegate = self
        c.canStartPictureInPictureAutomaticallyFromInline = isEnabled && !autoBlocked
        possibleObs = c.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            DispatchQueue.main.async { self?.isPossible = c.isPictureInPicturePossible }
        }
        pip = c
        render(current: lastCurrent, next: lastNext, previous: lastPrev, force: true)
    }

    func setEnabled(_ on: Bool) {
        isEnabled = on
        pip?.canStartPictureInPictureAutomaticallyFromInline = on && !autoBlocked
        if !on, let pip, pip.isPictureInPictureActive { pip.stopPictureInPicture() }
        if on { render(current: lastCurrent, next: lastNext, previous: lastPrev, force: true) }
    }

    /// 시계 PIP가 떠 있는 동안 저절로 켜지지 않게
    private var autoBlocked = false
    func blockAuto(_ on: Bool) {
        autoBlocked = on
        pip?.canStartPictureInPictureAutomaticallyFromInline = isEnabled && !on
    }

    func toggle() {
        guard let pip else { return }
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() } else { pip.startPictureInPicture() }
    }

    func invalidate() { pip?.invalidatePlaybackState() }

    func syncClock(time: Double, rate: Float) {
        guard let tb = timebase, time.isFinite else { return }
        let cur = CMTimebaseGetTime(tb).seconds
        // 조금 어긋난 건 그냥 둔다 (시계를 자주 튀기면 PIP가 화면을 다시 맞추느라 버벅임).
        // 이동·속도 변경처럼 확실히 바뀐 경우에만 맞춘다
        let rateChanged = CMTimebaseGetRate(tb) != Float64(rate)
        if abs(cur - time) > 1.0 || rateChanged {
            CMTimebaseSetTime(tb, time: CMTime(seconds: time, preferredTimescale: 600))
            CMTimebaseSetRate(tb, rate: Float64(rate))
            // 시계가 뒤로 가면 '미래' 그림이 되어 안 보일 수 있어서, 지금 그림을 새 시각으로 다시 넣는다
            if abs(cur - time) > 1.0, let pb = lastBuffer { enqueue(pb) }
        }
    }

    // MARK: 렌더링

    func render(current: String, next: String, previous: String = "", force: Bool = false) {
        lastCurrent = current; lastNext = next; lastPrev = previous
        let key = "\(title)\u{1}\(artist)\u{1}\(current)\u{1}\(next)\u{1}\(previous)"
        guard force || key != lastKey else { return }
        lastKey = key
        guard let pb = drawFrame(current: current, next: next, previous: previous) else { return }
        enqueue(pb)
    }

    private func drawFrame(current: String, next: String, previous: String = "") -> CVPixelBuffer? {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let rect = CGRect(origin: .zero, size: size)
        let size = self.size
        let fontPt = CGFloat(UserDefaults.standard.object(forKey: Self.fontKey) as? Double ?? 64)
        // 위아래 여백을 높이에 맞춰 줄이고, 작은 줄(이전·다음) 글씨는 그 칸 높이를 넘지 않게
        let pad = max(8, size.height * 0.05)
        let smallH = size.height * 0.22
        let smallFont = min(fontPt * 0.62, smallH * 0.78)
        let image = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            UIColor.black.setFill()
            UIRectFill(rect)
            // 자막 빈 구간: 첫 줄에 바로 앞 줄을 작고 흐리게 (다음 줄과 같은 모양)
            if current.isEmpty && !previous.isEmpty {
                drawText(previous.replacingOccurrences(of: "\n", with: " "),
                         in: CGRect(x: 36, y: pad, width: size.width - 72, height: smallH),
                         font: .systemFont(ofSize: smallFont, weight: .medium), color: UIColor(white: 0.55, alpha: 1), maxLines: 1)
            }
            // 위 두 줄분: 지금 자막 (자막 파일의 줄바꿈은 그대로, 길면 두 줄 + 자동 축소)
            drawText(current,
                     in: CGRect(x: 36, y: pad, width: size.width - 72, height: size.height * 0.655 - pad),
                     font: .systemFont(ofSize: fontPt, weight: .bold), color: .white, maxLines: 2, shrink: true)
            // 아래 한 줄분: 다음 자막 (길면 … 생략)
            if !next.isEmpty {
                drawText(next.replacingOccurrences(of: "\n", with: " "),
                         in: CGRect(x: 36, y: size.height * 0.67, width: size.width - 72, height: smallH),
                         font: .systemFont(ofSize: smallFont, weight: .medium), color: UIColor(white: 0.55, alpha: 1), maxLines: 1)
            }
        }
        DispatchQueue.main.async { self.preview = image }
        guard let cg = image.cgImage else { return nil }

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        // 그림 버퍼를 매번 새로 만들지 않고 돌려 쓴다 (새 버퍼마다 화면 합성 쪽에서 메모리를 새로 잡느라 끊길 수 있음)
        if pool == nil || poolSize != size {
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary,
                                    attrs.merging([kCVPixelBufferWidthKey as String: Int(size.width),
                                                   kCVPixelBufferHeightKey as String: Int(size.height),
                                                   kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]) { $1 } as CFDictionary,
                                    &p)
            pool = p; poolSize = size
        }
        var pbOut: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) }
        if pbOut == nil {
            CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOut)
        }
        guard let pb = pbOut else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb),
                                  width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.draw(cg, in: rect)
        return pb
    }

    private func drawText(_ text: String, in box: CGRect, font: UIFont, color: UIColor, maxLines: Int, shrink: Bool = false) {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping
        var f = font
        // 자막 파일의 꾸밈(굵게·기울임·색 등)이 있으면 살려서 그린다
        func make() -> NSAttributedString {
            SubtitleMarkup.ns(text, font: f, color: color, para: para)
                ?? NSAttributedString(string: text, attributes: [.font: f, .foregroundColor: color, .paragraphStyle: para])
        }
        var str = make()
        // 검은 배경 위에서 잘 안 보이는 색 글자에만 흰 테두리
        func drawWithHalo(_ r: CGRect) {
            if let h = SubtitleMarkup.ns(text, font: f, color: color, para: para, haloOnly: true) {
                let d = max(1, f.pointSize * 0.05)
                for (dx, dy) in [(d, d), (-d, -d), (d, -d), (-d, d), (d, 0), (-d, 0), (0, d), (0, -d)] {
                    h.draw(with: r.offsetBy(dx: dx, dy: dy), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
                }
            }
            str.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }
        func measure() -> CGRect {
            str.boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], context: nil)
        }
        func limit(_ lines: Int) -> CGFloat { min(box.height, f.lineHeight * CGFloat(lines) + 2) }
        var bounds = measure()
        if shrink {
            // 정해진 줄 수(두 줄) 안에 다 들어갈 때까지 글씨를 줄인다 → … 생략 없이
            while bounds.height > limit(maxLines) && f.pointSize > 16 {
                f = f.withSize(f.pointSize - 2)
                str = make()
                bounds = measure()
            }
            // 그래도 길면 영역 안에서 한 줄 더 쓴다
            var lines = maxLines
            while bounds.height > limit(lines) && f.lineHeight * CGFloat(lines + 1) <= box.height { lines += 1 }
            let h = min(bounds.height, limit(lines))
            let r = CGRect(x: box.minX, y: box.midY - h / 2, width: box.width, height: h)
            if bounds.height > h { para.lineBreakMode = .byTruncatingTail; str = make() }
            drawWithHalo(r)
            return
        }
        para.lineBreakMode = .byTruncatingTail
        str = make()
        let h = min(bounds.height, limit(maxLines))
        let r = CGRect(x: box.minX, y: box.midY - h / 2, width: box.width, height: h)
        drawWithHalo(r)
    }

    private func enqueue(_ pb: CVPixelBuffer) {
        lastBuffer = pb
        if displayLayer.status == .failed { displayLayer.flush() }
        var fmtDesc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fmtDesc)
        guard let fmtDesc else { return }
        let now = timebase.map { CMTimebaseGetTime($0) } ?? .zero
        // 다음 그림이 올 때까지 보여 줄 길이를 적어 둔다 (0.2초마다 같은 그림이 다시 들어옴)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 5), presentationTimeStamp: now, decodeTimeStamp: .invalid)
        var sbOut: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                                 formatDescription: fmtDesc, sampleTiming: &timing, sampleBufferOut: &sbOut)
        guard let sb = sbOut else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        displayLayer.enqueue(sb)
    }
}

// MARK: - PiP 델리게이트

extension LyricPiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let e = self.engine else { return }
            // 10초 건너뛰기 직후 PIP가 보내는 '멈춤'은 무시 (건너뛰면 재생이 멈추던 문제)
            if !playing && Date().timeIntervalSince(self.lastSkip) < 1.0 { return }
            if playing == e.isPlaying { return }
            if playing { e.resume() } else { e.pause() }
        }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        let d = engine?.duration ?? 0
        if d > 0 { return CMTimeRange(start: .zero, duration: CMTime(seconds: d, preferredTimescale: 600)) }
        return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool {
        !(engine?.isPlaying ?? false)
    }

    func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let e = self.engine else { completionHandler(); return }
            self.lastSkip = Date()
            let wasPlaying = e.isPlaying
            e.seek(to: e.currentTime + skipInterval.seconds) { [weak self] in
                // 이동하면서 멈췄으면 다시 재생
                if wasPlaying && !e.isPlaying { e.resume() }
                self?.lastSkip = Date()
                self?.invalidate()
                completionHandler()
            }
        }
    }
}

extension LyricPiPController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isActive = true
            self.startHeartbeat()
            // 앱을 내리면서 저절로 켜진 PIP
            if UIApplication.shared.applicationState != .active { self.closeOnReturn = true }
            self.render(current: self.lastCurrent, next: self.lastNext, previous: self.lastPrev, force: true)
        }
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ c: AVPictureInPictureController) {
        wasPlayingBeforeStop = engine?.isPlaying ?? false
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isActive = false
            self.stopHeartbeat()
            self.closeOnReturn = false
            // PIP에서 앱으로 돌아올 때 재생이 멈추지 않게
            if self.wasPlayingBeforeStop {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if self.engine?.isPlaying == false { self.engine?.resume() }
                }
            }
        }
    }

    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.engine?.errorMessage = "PiP 시작 실패: \(error.localizedDescription)" }
    }

    func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}
