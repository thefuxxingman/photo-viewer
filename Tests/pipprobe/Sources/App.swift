// PIP 창 위에 글자를 얹을 수 있는지 확인하는 시험 앱 (iOS 시뮬레이터용)
import SwiftUI
import AVKit

func log(_ s: String) {
    let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("log.txt")
    let line = Data((s + "\n").utf8)
    if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(line); try? h.close() } else { try? line.write(to: u) }
}

final class Probe: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    static let shared = Probe()
    let sample = ProcessInfo.processInfo.arguments.contains("sample")
    let player = AVPlayer(url: Bundle.main.url(forResource: "clip", withExtension: "mp4")!)
    lazy var layer: CALayer = sample ? AVSampleBufferDisplayLayer() : AVPlayerLayer(player: player)
    var pip: AVPictureInPictureController?
    var label = UILabel(), n = 0, timers: [Timer] = []

    func go() {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play(); watchWindows(); startText()
        if sample { feed() }
        pip = sample ? AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer as! AVSampleBufferDisplayLayer, playbackDelegate: self))
            : AVPictureInPictureController(playerLayer: layer as! AVPlayerLayer)
        pip?.delegate = self
        log("mode \(sample ? "sample" : "player") supported \(AVPictureInPictureController.isPictureInPictureSupported())")
        try_(0)
    }
    func try_(_ k: Int) {
        if pip?.isPictureInPictureActive == true { return }
        if pip?.isPictureInPicturePossible == true { log("possible after \(k)"); pip?.startPictureInPicture() }
        if k > 20 { log("never possible"); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.try_(k + 1) }
    }
    func feed() {
        let l = layer as! AVSampleBufferDisplayLayer
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        CMTimebaseSetTime(tb!, time: CMClockGetTime(CMClockGetHostTimeClock())); CMTimebaseSetRate(tb!, rate: 1); l.controlTimebase = tb
        var hue: CGFloat = 0
        timers.append(.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            hue += 0.01
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
            CVPixelBufferLockBaseAddress(pb!, []); 
            let c = CGContext(data: CVPixelBufferGetBaseAddress(pb!), width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb!), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            c.setFillColor(UIColor(hue: hue.truncatingRemainder(dividingBy: 1), saturation: 1, brightness: 0.6, alpha: 1).cgColor); c.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
            CVPixelBufferUnlockBaseAddress(pb!, [])
            var f: CMVideoFormatDescription?; CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb!, formatDescriptionOut: &f)
            var t = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 10), presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid), sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb!, formatDescription: f!, sampleTiming: &t, sampleBufferOut: &sb)
            l.enqueue(sb!)
        })
    }

    func dump(_ when: String) {
        log("== \(when) state \(UIApplication.shared.applicationState.rawValue)")
        for w in UIApplication.shared.windows { log("  app.windows: \(type(of: w)) \(w.frame) level \(w.windowLevel.rawValue) scene \(w.windowScene.map { "\(type(of: $0)) \($0.session.role.rawValue) \($0.activationState.rawValue)" } ?? "nil") subs \(w.subviews.map { "\(type(of: $0))" }) hidden \(w.isHidden)") }
        for s in UIApplication.shared.connectedScenes { log("  scene \(type(of: s)) \(s.session.role.rawValue)"); for w in (s as? UIWindowScene)?.windows ?? [] { log("    \(type(of: w)) \(w.frame)") } }
        if when != "willStart" { return }
        let l = layer; var v: CALayer? = l, chain: [String] = []
        while let x = v { chain.append("\(type(of: x))[\((x.delegate).map { "\(type(of: $0))" } ?? "-")] \(x.bounds.size)"); v = x.superlayer }
        log("  chain " + chain.joined(separator: " < "))
    }
    // MARK: 여러 방법으로 PIP 창 찾기
    var seenWindows: [String] = []
    func watchWindows() {
        for n in [UIWindow.didBecomeVisibleNotification, UIWindow.didBecomeHiddenNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: nil) { x in
                guard let w = x.object as? UIWindow else { return }
                log("  [A 알림] \(n.rawValue) \(type(of: w)) \(w.frame) \(w.windowScene?.session.role.rawValue ?? "nil")")
                self.found = self.found ?? (w.windowScene?.session.role.rawValue.contains("PictureInPicture") == true ? w : nil)
            }
        }
        for n in [UIScene.willConnectNotification, UIScene.didActivateNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: nil) { x in log("  [장면] \(n.rawValue) \((x.object as? UIScene)?.session.role.rawValue ?? "?")") }
        }
    }
    var found: UIWindow?
    func allWindows() -> [UIWindow] {
        let sel = NSSelectorFromString("allWindowsIncludingInternalWindows:onlyVisibleWindows:")
        guard let m = class_getClassMethod(UIWindow.self, sel) else { log("  [B] 없음"); return [] }
        typealias F = @convention(c) (AnyClass, Selector, Bool, Bool) -> NSArray
        return unsafeBitCast(method_getImplementation(m), to: F.self)(UIWindow.self, sel, true, false) as? [UIWindow] ?? []
    }
    /// 객체 안의 것들을 따라가며 화면 관련 객체 찾기
    func walk(_ o: NSObject, _ path: String, _ depth: Int, _ seen: inout Set<ObjectIdentifier>) {
        guard depth > 0, seen.insert(ObjectIdentifier(o)).inserted else { return }
        var c: AnyClass? = type(of: o)
        while let k = c, k != NSObject.self {
            let kn = NSStringFromClass(k)
            if kn == "UIView" || kn == "UIResponder" || kn == "UIViewController" || kn == "CALayer" { break }
            var n: UInt32 = 0
            if let iv = class_copyIvarList(k, &n) {
                for i in 0..<Int(n) {
                    guard let te = ivar_getTypeEncoding(iv[i]), te.pointee == 64, let nm = ivar_getName(iv[i]) else { continue }
                    let name = String(cString: nm), type = String(cString: te)
                    guard !name.contains("weak"), !type.contains("?"), let v = object_getIvar(o, iv[i]) as? NSObject else { continue }
                    let vn = NSStringFromClass(Swift.type(of: v))
                    guard ["AV", "PG", "UI", "_UI", "CA", "_AV"].contains(where: { vn.hasPrefix($0) }) else { continue }
                    log("  [C] \(path).\(name): \(vn)" + ((v as? UIView).map { " win=\($0.window.map { "\(Swift.type(of: $0)) \($0.frame)" } ?? "nil") frame=\($0.frame)" } ?? "") + ((v as? UIViewController).map { " view=\($0.viewIfLoaded.map { "\($0.frame) win \($0.window != nil)" } ?? "nil")" } ?? ""))
                    walk(v, path + "." + name, depth - 1, &seen)
                }
                free(iv)
            }
            c = class_getSuperclass(k)
        }
    }
    let textLayer = CATextLayer()
    func explore(_ when: String) {
        log("## \(when)")
        for w in allWindows() { log("  [B] \(type(of: w)) \(w.frame) \(w.windowScene?.session.role.rawValue ?? "nil")"); if w.windowScene?.session.role.rawValue.contains("PictureInPicture") == true { found = found ?? w } }
        if when == "didStart" { var s = Set<ObjectIdentifier>(); if let pip { walk(pip, "pip", 5, &s) } }
        if let w = found, label.superview == nil { put(w, when) }
    }

    func attach(_ when: String) {
        explore(when)
        // PIP 창은 우리 앱의 화면(connectedScenes)에 속하지 않는 창이다
        let mine = Set(UIApplication.shared.connectedScenes.map { ObjectIdentifier($0) })
        let w = UIApplication.shared.windows.first { w in w.windowScene.map { !mine.contains(ObjectIdentifier($0)) } ?? false }
        guard let w else { log("\(when): no pip window"); return }
        put(w, when)
    }
    func put(_ w: UIWindow, _ when: String) {
        guard label.superview !== w else { return }
        label.textColor = .yellow; label.backgroundColor = UIColor.black.withAlphaComponent(0.7); label.textAlignment = .center
        label.font = .boldSystemFont(ofSize: 22); label.translatesAutoresizingMaskIntoConstraints = false
        w.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: w.centerXAnchor), label.bottomAnchor.constraint(equalTo: w.bottomAnchor, constant: -8)])
        log("\(when): attached to \(type(of: w)) \(w.frame)")
    }
    func startText() {
        // D: 영상 레이어 위에 글자 레이어를 얹으면 PIP에도 따라가는지
        textLayer.string = "레이어"; textLayer.fontSize = 60; textLayer.foregroundColor = UIColor.white.cgColor; textLayer.backgroundColor = UIColor.blue.cgColor
        textLayer.frame = CGRect(x: 20, y: 20, width: 330, height: 80); textLayer.zPosition = 100
        layer.addSublayer(textLayer)
        do { timers.append(.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in self.n += 1; self.label.text = "자막 \(self.n)"; self.textLayer.string = "레이어 \(self.n)" }) }
    }
    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) { dump("willStart"); attach("willStart") }
    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        dump("didStart"); attach("didStart")
        for d in [3.0, 10, 16] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self.dump("+\(d)"); self.attach("+\(d)"); log("  n \(self.n) label window \(self.label.window.map { "\($0.frame)" } ?? "nil") time \(self.player.currentTime().seconds)") } }
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError e: Error) { log("fail \(e)") }
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange { CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity) }
    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize s: CMVideoDimensions) { log("render \(s)") }
    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval i: CMTime, completion h: @escaping () -> Void) { h() }
}

final class HostView: UIView {
    override func layoutSubviews() { super.layoutSubviews(); let l = Probe.shared.layer; if l.superlayer == nil { layer.addSublayer(l) }; l.frame = bounds }
}
struct Host: UIViewRepresentable { func makeUIView(context: Context) -> HostView { HostView() }; func updateUIView(_ v: HostView, context: Context) {} }

@main struct PiPProbeApp: App {
    var body: some Scene { WindowGroup { Host().frame(height: 300).onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Probe.shared.go() } } } }
}
