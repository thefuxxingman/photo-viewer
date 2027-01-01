import Foundation
import AVFoundation
import VideoToolbox
#if os(iOS)
import UIKit
#endif

// MKV 재생기: 꺼낸 조각을 풀어서 애플의 화면·소리 부품에 시간 맞춰 넣는다.
//   읽기 스레드(MKVFeeder) → 대기줄(MKVStore) → q 큐에서 풀기 → displayLayer / audioRenderer → synchronizer가 싱크를 맞춤

/// 앞이 빠지는 줄
struct MKVFifo<T> {
    private var a: [T] = []
    private var h = 0
    var count: Int { a.count - h }
    var isEmpty: Bool { h >= a.count }
    var first: T? { isEmpty ? nil : a[h] }
    var last: T? { isEmpty ? nil : a[a.count - 1] }
    subscript(i: Int) -> T { a[h + i] }
    mutating func append(_ x: T) { a.append(x) }
    mutating func pop() -> T? {
        guard h < a.count else { return nil }
        let x = a[h]; h += 1
        if h > 256 && h * 2 > a.count { a.removeFirst(h); h = 0 }
        return x
    }
    mutating func removeAll() { a.removeAll(); h = 0 }
}

/// 압축된 조각 대기줄 (읽기 스레드와 재생 큐가 같이 쓴다)
final class MKVStore {
    let c = NSCondition()
    private var video = MKVFifo<MKVPacket>(), audio = MKVFifo<MKVPacket>()
    private var bytes = 0
    private(set) var gen = 0
    private var eofFlag = false
    var hasVideo = true, hasAudio = true

    private func locked<T>(_ f: () -> T) -> T { c.lock(); defer { c.unlock() }; return f() }

    var eof: Bool { locked { eofFlag } }
    var videoCount: Int { locked { video.count } }
    var audioEmpty: Bool { locked { audio.isEmpty } }

    func reset() -> Int { locked { video.removeAll(); audio.removeAll(); bytes = 0; eofFlag = false; gen += 1; c.broadcast(); return gen } }
    func setEOF(_ g: Int) { locked { if g == gen { eofFlag = true } } }

    func append(_ p: MKVPacket, isVideo: Bool, gen g: Int) {
        locked {
            guard g == gen else { return }
            if isVideo { video.append(p) } else { audio.append(p) }
            bytes += p.data.count
        }
    }

    /// 넉넉히 받아 뒀으면 true (25초 또는 64MB. 한쪽이 비어 있으면 더 받는다)
    private var full: Bool {
        if bytes > 160 << 20 { return true }
        let v = hasVideo ? span(video) : 1e9, a = hasAudio ? span(audio) : 1e9
        let s = min(v, a)
        return s > 25 || (bytes > 64 << 20 && s > 1.5)
    }
    private func span(_ q: MKVFifo<MKVPacket>) -> Double { guard let f = q.first, let l = q.last else { return 0 }; return l.pts - f.pts }

    /// 자리가 날 때까지 기다림. stop()이 true면 바로 돌아온다
    func waitForRoom(_ stop: () -> Bool) {
        c.lock(); defer { c.unlock() }
        while full && !stop() { c.wait(until: Date().addingTimeInterval(0.5)) }
    }
    func wake() { locked { c.broadcast() } }

    func popVideo() -> MKVPacket? { locked { let p = video.pop(); if let p { bytes -= p.data.count; c.signal() }; return p } }
    func popAudio() -> MKVPacket? { locked { let p = audio.pop(); if let p { bytes -= p.data.count; c.signal() }; return p } }

    /// 앞으로 나올 영상 조각들 중 가장 이른 시각 (화면 순서를 되돌릴 때 기준). 볼 조각이 모자라면 nil
    func minUpcomingVideo() -> Double? {
        locked {
            guard video.count >= 5 || eofFlag else { return nil }
            var m = Double.infinity
            for i in 0..<min(16, video.count) { m = min(m, video[i].pts) }
            return m
        }
    }

    /// 지금(t)부터 몇 초치가 준비돼 있나
    func ahead(of t: Double) -> Double {
        locked {
            if eofFlag { return 1e9 }
            var r = 1e9
            if hasVideo { r = min(r, (video.last?.pts ?? t) - t) }
            if hasAudio { r = min(r, (audio.last?.pts ?? t) - t) }
            return max(0, r)
        }
    }
    var info: (bytes: Int, video: Int, audio: Int) { locked { (bytes, video.count, audio.count) } }

    /// 받아 둔 범위 안으로 앞으로 이동: 앞부분만 버린다. 범위 밖이면 false
    func trim(to t: Double) -> Bool {
        locked {
            if hasVideo {
                guard let l = video.last, l.pts > t + 0.3 || eofFlag else { return false }
                var k = -1
                for i in 0..<video.count { let p = video[i]; if p.pts > t + 0.001 && k >= 0 && p.key { break }; if p.key && p.pts <= t + 0.001 { k = i } }
                guard k >= 0 else { return false }
                if hasAudio { guard let f = audio.first, f.pts <= t, let al = audio.last, al.pts > t || eofFlag else { return false } }
                for _ in 0..<k { if let p = video.pop() { bytes -= p.data.count } }
            } else {
                guard let f = audio.first, f.pts <= t, let l = audio.last, l.pts > t || eofFlag else { return false }
            }
            while let f = audio.first, f.pts < t - 0.2 { _ = audio.pop(); bytes -= f.data.count }
            c.broadcast()
            return true
        }
    }

    /// 화면을 안 그리는 동안(앱이 뒤에 있을 때): 지금 시각 바로 앞 키 화면보다 옛 조각을 버린다
    func dropVideo(before t: Double) {
        locked {
            var k = 0
            for i in 0..<video.count { let p = video[i]; if p.key && p.pts <= t { k = i } else if p.key { break } }
            for _ in 0..<k { if let p = video.pop() { bytes -= p.data.count } }
            if k > 0 { c.signal() }
        }
    }
}

final class MKVPlayer {
    let displayLayer: AVSampleBufferDisplayLayer
    private let vout: AVSampleBufferVideoRenderer
    private let aout = AVSampleBufferAudioRenderer()
    private let sync = AVSampleBufferRenderSynchronizer()

    // 알림 (모두 메인에서)
    var onReady: ((MKVInfo) -> Void)?
    var onState: ((_ playing: Bool, _ waiting: Bool) -> Void)?
    var onTime: ((Double) -> Void)?
    var onEnd: (() -> Void)?
    var onFail: ((String) -> Void)?
    /// 확장자만 MKV인 다른 형식 (MP4 등)
    var onOther: ((String) -> Void)?
    var onIssue: ((String?) -> Void)?
    /// 받아 온 길이가 뒤늦게 밝혀졌을 때
    var onDuration: ((Double) -> Void)?
    /// 소리 처리 (스테레오 L R L R…, 표본 수, 주파수, 이 소리의 시각). q 큐에서 불린다
    var processAudio: ((UnsafeMutablePointer<Float>, Int, Double, Double) -> Void)?

    private(set) var info = MKVInfo()
    /// 화면 크기 (비율 반영). 영상이 없으면 0
    private(set) var videoSize: CGSize = .zero
    private(set) var audioTrack: UInt64 = 0

    private let q = DispatchQueue(label: "mkv.player", qos: .userInteractive)
    private let store = MKVStore()
    private let demuxer: AutoDemuxer
    private var timer: DispatchSourceTimer?
    private var observer: Any?
    private var tokens: [NSObjectProtocol] = []

    // 읽기 스레드에 보내는 부탁
    private let cmdLock = NSLock()
    private var pendingSeek: (t: Double, gen: Int)?
    private var stopped = false

    // 아래는 q 큐에서만
    private var vdec: MKVVideoDecoder?
    private var adec: MKVAudioDecoder?
    private var videoTrack: MKVTrack?
    private var opened = false
    private var wantPlay = false
    private var rate: Float = 1
    /// 이동·처음 열기 뒤, 첫 화면과 소리가 준비되기를 기다리는 중
    private var priming = true
    private var stalled = false
    private var ended = false
    private var target: Double = 0
    private var seekDone: (() -> Void)?
    private var playGen = 0
    private var needKey = true
    private var dropBefore: Double = 0
    private var frameLen: Double = 1.0 / 24
    private var inflight = 0
    private var inflightPTS: [Double] = []
    private var waitingFrames: [(pts: Double, dur: Double, image: CVPixelBuffer)] = []
    private var queuedPTS: [Double] = []
    private var firstShown = false
    private var videoEnd: Double = 0
    private var audioEnd: Double = 0
    private var clock = MKVAudioClock()
    private var imageFormat: CMVideoFormatDescription?
    private var audioFormat: CMAudioFormatDescription?
    /// 화면을 안 그려도 되는 상태 (앱이 뒤에 있고 PIP도 없음)
    private var background = false
    private var appInBack = false, pip = false
    private var lastState: (Bool, Bool)?
    private var badFrames = 0, goodFrames = 0
    private var videoDead = false
    private var primeStart = CACurrentMediaTime()

    struct Stats { var ahead = 0.0, bytes = 0, frames = 0, late = 0, errors = 0, notReady = 0 }
    private var stats = Stats()
    /// 상태 표시용
    func readStats() -> Stats { q.sync { var s = stats; s.ahead = min(999, store.ahead(of: now)); s.bytes = store.info.bytes; s.errors = badFrames; return s } }

    private var now: Double { CMTimebaseGetTime(sync.timebase).seconds }

    init(start: Double, play: Bool, rate: Float, makeSource: @escaping () -> MKVByteSource) {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        displayLayer = layer
        vout = layer.sampleBufferRenderer
        demuxer = AutoDemuxer(makeSource: makeSource)
        wantPlay = play
        self.rate = rate
        target = max(0, start)
        dropBefore = target
        sync.delaysRateChangeUntilHasSufficientMediaData = false
        aout.audioTimePitchAlgorithm = .timeDomain
        sync.addRenderer(vout)
        sync.addRenderer(aout)
        sync.setRate(0, time: CMTime(seconds: target, preferredTimescale: 90000))
        observer = sync.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
            guard let self, !self.isStopped else { return }
            self.onTime?(t.seconds)
        }
        observeSystem()
        let t = Thread { [weak self] in self?.feedLoop() }
        t.name = "mkv.feeder"; t.qualityOfService = .userInitiated
        t.start()
        let tm = DispatchSource.makeTimerSource(queue: q)
        tm.schedule(deadline: .now() + 0.03, repeating: 0.03, leeway: .milliseconds(5))
        tm.setEventHandler { [weak self] in self?.pump() }
        tm.resume()
        timer = tm
    }

    private var isStopped: Bool { cmdLock.lock(); defer { cmdLock.unlock() }; return stopped }

    // MARK: 조작 (메인에서)

    func play() { q.async { self.wantPlay = true; if self.ended { self.beginSeek(0, nil) }; self.applyRate(); self.report() } }
    func pause() { q.async { self.wantPlay = false; self.applyRate(); self.report() } }
    func setRate(_ r: Float) { q.async { self.rate = r; self.applyRate() } }
    var volume: Float { get { aout.volume } set { aout.volume = newValue } }
    func seek(to t: Double, completion: (() -> Void)? = nil) { q.async { self.beginSeek(t, completion) } }

    /// 다 쓰고 닫기 (다시 쓸 수 없음)
    func stop() {
        cmdLock.lock(); stopped = true; cmdLock.unlock()
        onReady = nil; onState = nil; onTime = nil; onEnd = nil; onFail = nil; onOther = nil; onIssue = nil; onDuration = nil
        if let o = observer { sync.removeTimeObserver(o); observer = nil }
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens = []
        timer?.cancel(); timer = nil
        sync.rate = 0
        demuxer.close(); demuxer.extraSource?.close()
        store.wake()
        q.async {
            self.aout.flush()
            self.vout.flush(removingDisplayedImage: true, completionHandler: nil)
            self.vdec?.close(); self.vdec = nil; self.adec = nil
            self.waitingFrames = []
            self.processAudio = nil
            _ = self.store.reset()
            let d = self.seekDone; self.seekDone = nil
            if let d { DispatchQueue.main.async(execute: d) }
        }
    }

    /// PIP가 떠 있으면 앱이 뒤에 있어도 화면을 계속 푼다
    func setPiP(_ on: Bool) {
        q.async {
            self.pip = on
            if on { self.comeBack() } else if self.appInBack { self.background = true }
        }
    }

    // MARK: 시스템 알림

    private func observeSystem() {
        let nc = NotificationCenter.default
        // 이어폰을 바꾸는 등으로 넣어 둔 소리가 비워졌을 때: 지금 자리부터 다시 채운다
        tokens.append(nc.addObserver(forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: aout, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.q.async { if self.opened && !self.ended { self.beginSeek(self.priming ? self.target : self.now, nil) } }
        })
        #if os(iOS)
        tokens.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.q.async { self.appInBack = true; if !self.pip { self.background = true } }
        })
        tokens.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.q.async { self.appInBack = false; self.comeBack() }
        })
        tokens.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.pause()
        })
        tokens.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] n in
            // 이어폰이 빠지면 멈춘다
            guard let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt, AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            self?.pause()
        })
        #endif
    }

    /// 앱으로 돌아옴: 화면 부품과 칩 연결을 새로 하고, 소리는 끊지 않은 채 화면만 따라잡는다
    private func comeBack() {
        guard background else { return }
        background = false
        guard opened, vdec != nil, !videoDead else { return }
        restartVideo(at: priming ? target : now)
    }

    private func restartVideo(at t: Double) {
        playGen += 1
        inflight = 0; inflightPTS = []; waitingFrames = []; queuedPTS = []
        vout.flush()
        vdec?.reopen()
        needKey = true; firstShown = false
        dropBefore = t - frameLen * 0.99
        store.dropVideo(before: t)
    }

    // MARK: 읽기 스레드

    private func feedLoop() {
        var gen = 0
        do {
            try demuxer.open()
            let inf = demuxer.info
            let v = inf.tracks.first { $0.kind == .video }
            var issue: String?
            var vd: MKVVideoDecoder?
            if let v {
                issue = MKVCodec.video(v).issue
                if issue == nil { vd = MKVVideoDecoder(v); if vd == nil { issue = "\(MKVCodec.video(v).name) 영상을 여는 데 실패했어요" } }
            }
            // 소리: 기본 트랙을 먼저, 아이폰이 못 푸는 것이면 다른 트랙으로
            let auds = inf.tracks.filter { $0.kind == .audio }
            var ad: MKVAudioDecoder?, at: MKVTrack?
            for t in auds.filter(\.isDefault) + auds.filter({ !$0.isDefault }) {
                if let d = MKVAudioDecoder(t) { ad = d; at = t; break }
            }
            guard vd != nil || ad != nil else {
                throw MKVError.unsupported([issue, auds.first.flatMap { MKVCodec.audio($0).issue }].compactMap { $0 }.joined(separator: "\n") + (issue == nil && auds.isEmpty ? "틀 수 있는 영상·소리가 없어요" : ""))
            }
            if ad == nil, let a = auds.first { issue = [issue, (MKVCodec.audio(a).issue ?? "") + " 소리 없이 재생해요."].compactMap { $0 }.joined(separator: "\n") }
            demuxer.wanted = Set([vd != nil ? v?.number : nil, at?.number].compactMap { $0 })
            store.hasVideo = vd != nil; store.hasAudio = ad != nil
            q.sync {
                vdec = vd; adec = ad; videoTrack = v
                if let v, v.frameDuration > 0.004, v.frameDuration < 0.5 { frameLen = v.frameDuration }
                dropBefore = target - frameLen * 0.99
            }
            let size = vd.map { MKVVideoFormat.presentationSize($0.format) } ?? .zero
            let first = q.sync { target }
            gen = store.gen
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isStopped else { return }
                self.info = inf; self.videoSize = size; self.audioTrack = at?.number ?? 0
                self.onReady?(inf)
                if let issue { self.onIssue?(issue) }
            }
            if first > 0.05 {
                try demuxer.seek(to: first)
                // 이동하면서 길이를 알아낸 파일(TS·FLV·소리만 든 것)은 그때 알려 준다
                if demuxer.info.duration != inf.duration { sendDuration() }
            }
            q.async { self.opened = true }
            let vn = vd != nil ? v?.number : nil
            var cuesAsked = first > 0.05
            var errors = 0
            while !isStopped {
                // 부탁을 꺼내는 것과 끼어들기 표시를 지우는 것은 한 번에 (사이에 새 부탁이 들어와도 놓치지 않게)
                cmdLock.lock()
                let cmd = pendingSeek; pendingSeek = nil
                if cmd != nil { demuxer.clearInterrupt() }
                cmdLock.unlock()
                if let cmd {
                    gen = cmd.gen
                    cuesAsked = true
                    do { try demuxer.seek(to: cmd.t) } catch MKVError.interrupted { continue } catch MKVError.eof { store.setEOF(gen); continue }
                    if demuxer.info.duration != inf.duration { sendDuration() }
                }
                if store.eof {
                    // 끝까지 읽음: 다음 부탁이 올 때까지 쉰다
                    if !cuesAsked { cuesAsked = true; demuxer.loadCues(); demuxer.findDuration(); sendDuration() }
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                store.waitForRoom { self.hasCommand }
                if hasCommand { continue }
                do {
                    if let ps = try demuxer.next() {
                        for (t, p) in ps { store.append(p, isVideo: t == vn, gen: gen) }
                        errors = 0
                    } else { store.setEOF(gen) }
                } catch MKVError.interrupted {
                    cmdLock.lock(); if pendingSeek == nil && !stopped { demuxer.clearInterrupt() }; cmdLock.unlock()
                } catch {
                    errors += 1
                    if errors > 2 { throw error }
                    // 끊긴 조각의 처음부터 다시 받는다
                    demuxer.retryElement()
                }
                // 처음 몇 초를 받아 재생이 시작되면, 탐색용 색인을 미리 받아 둔다 (첫 탐색이 빨라짐)
                if !cuesAsked, store.ahead(of: q.sync { now }) > 6 {
                    cuesAsked = true
                    demuxer.loadCues()
                    if demuxer.info.duration <= 0 { demuxer.findDuration(); sendDuration() }
                }
            }
        } catch {
            if isStopped { return }
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            let inf = demuxer.info
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isStopped else { return }
                self.info = inf
                if case MKVError.other(let kind) = error, let f = self.onOther { f(kind); return }
                self.onFail?(msg)
            }
        }
    }

    private func sendDuration() {
        let d = demuxer.info.duration
        guard d > 0 else { return }
        DispatchQueue.main.async { [weak self] in self?.onDuration?(d) }
    }

    private var hasCommand: Bool { cmdLock.lock(); defer { cmdLock.unlock() }; return stopped || pendingSeek != nil }

    // MARK: 이동 (q)

    private func beginSeek(_ t: Double, _ done: (() -> Void)?) {
        let t = max(0, t)
        if let old = seekDone { DispatchQueue.main.async(execute: old) }
        seekDone = done
        playGen += 1
        target = t
        priming = true; stalled = false; ended = false; primeStart = CACurrentMediaTime()
        sync.setRate(0, time: CMTime(seconds: t, preferredTimescale: 90000))
        vout.flush(); aout.flush()
        inflight = 0; inflightPTS = []; waitingFrames = []; queuedPTS = []
        needKey = true; firstShown = false
        dropBefore = t - frameLen * 0.99
        videoEnd = t; audioEnd = t
        clock.reset(); adec?.reset()
        if !opened {
            cmdLock.lock(); pendingSeek = (t, store.gen); cmdLock.unlock()
        } else if !store.trim(to: t) {
            let g = store.reset()
            cmdLock.lock(); pendingSeek = (t, g); demuxer.interrupt(); cmdLock.unlock()
            store.wake()
        }
        report()
    }

    // MARK: 채우기 (q, 0.03초마다)

    private func pump() {
        guard opened, !isStopped else { return }
        let n = priming ? target : now
        if vout.status == .failed || vout.requiresFlushToResumeDecoding, !background { restartVideo(at: n) }
        if background { if !priming { store.dropVideo(before: n) } } else { pumpVideo(n); releaseFrames(n) }
        pumpAudio(n)
        updateState(n)
    }

    private func pumpVideo(_ n: Double) {
        guard var dec = vdec, !videoDead else { return }
        let big = videoIsBig
        for _ in 0..<32 {
            queuedPTS.removeAll { $0 <= n }
            guard inflight < 6 else { break }
            let ready = waitingFrames.count + queuedPTS.count + inflight
            // 미리 풀어 두는 화면 수 (그림 한 장이 커서 많이 쌓지 않는다). 순서를 되돌리려고 기다리는 중이면 더 푼다
            if ready >= (big ? 7 : 12), !(queuedPTS.isEmpty && inflight == 0 && waitingFrames.count < 20) { break }
            guard let p = store.popVideo() else { break }
            if needKey { if !p.key { continue }; needKey = false }
            if let pr = p.newPriv, var t = videoTrack, pr != t.priv {
                // 중간에 해상도·설정이 바뀜: 풀던 것을 마저 내보내고 해독기를 새로 만든다
                t.priv = pr
                dec.drain()
                if let nd = MKVVideoDecoder(t) { vdec = nd; videoTrack = t; dec = nd }
            }
            let show = p.pts > dropBefore
            let g = playGen
            inflight += 1; inflightPTS.append(p.pts)
            let len = p.duration > 0 ? p.duration : frameLen
            let ok = dec.decode(p, show: show) { [weak self] img, st in
                guard let self else { return }
                self.q.async {
                    guard g == self.playGen else { return }
                    self.inflight -= 1
                    if let i = self.inflightPTS.firstIndex(of: p.pts) { self.inflightPTS.remove(at: i) }
                    if let img {
                        self.goodFrames += 1; self.stats.frames += 1
                        let at = self.waitingFrames.firstIndex { $0.pts > p.pts } ?? self.waitingFrames.count
                        self.waitingFrames.insert((p.pts, len, img), at: at)
                    } else if show, st != noErr {
                        self.badFrames += 1
                        // 한 장도 못 그리고 계속 실패하면 화면은 포기하고 소리만
                        if self.goodFrames == 0 && self.badFrames > 60 {
                            self.videoDead = true
                            DispatchQueue.main.async { self.onIssue?("영상을 푸는 데 계속 실패했어요 (오류 \(st)). 소리만 나와요.") }
                        }
                    }
                    // 안 보여 줄 화면을 빨리 지나가야 할 때는 다음 차례를 기다리지 않고 바로 이어서
                    if !show || self.priming { let n = self.priming ? self.target : self.now; self.pumpVideo(n); self.releaseFrames(n) }
                }
            }
            if !ok { restartVideo(at: n); break }
        }
    }
    private var videoIsBig: Bool { guard let f = vdec?.format else { return false }; return CMVideoFormatDescriptionGetDimensions(f).width > 2000 }

    /// 다 풀린 그림을 시간 순서대로 화면 부품에 넘긴다
    private func releaseFrames(_ n: Double) {
        // 쌓는 양은 우리가 정하므로(12장) 부품의 '더 받을 수 있음' 신호는 기다리지 않는다
        if !vout.isReadyForMoreMediaData { stats.notReady += 1 }
        while let f = waitingFrames.first {
            // 아직 안 푼 조각 중에 더 이른 화면이 있으면 기다린다
            if let m = inflightPTS.min(), m < f.pts { break }
            if let m = store.minUpcomingVideo() { if m < f.pts { break } } else if waitingFrames.count < 6 { break }
            waitingFrames.removeFirst()
            if firstShown, !priming, f.pts + f.dur < n - 0.05 { stats.late += 1 }
            guard let sb = imageSample(f.image, f.pts, f.dur) else { continue }
            if !firstShown {
                firstShown = true
                // 이동 뒤 첫 화면은 멈춰 있어도 바로 보이게
                if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
                    let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
                    CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                }
            }
            vout.enqueue(sb)
            queuedPTS.append(f.pts)
            videoEnd = max(videoEnd, f.pts + f.dur)
        }
    }

    private func imageSample(_ img: CVPixelBuffer, _ pts: Double, _ dur: Double) -> CMSampleBuffer? {
        if imageFormat == nil || !CMVideoFormatDescriptionMatchesImageBuffer(imageFormat!, imageBuffer: img) {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: img, formatDescriptionOut: &f)
            imageFormat = f
        }
        guard let f = imageFormat else { return nil }
        var t = CMSampleTimingInfo(duration: CMTime(seconds: dur, preferredTimescale: 90000), presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 90000), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: img, formatDescription: f, sampleTiming: &t, sampleBufferOut: &sb)
        return sb
    }

    private func pumpAudio(_ n: Double) {
        guard let dec = adec else { return }
        // 음향 효과를 바꾸면 빨리 들리게, 미리 넣어 두는 양은 0.7초 정도만
        let lead = 0.7 * Double(max(1, rate))
        while audioEnd < n + lead, aout.isReadyForMoreMediaData, let p = store.popAudio() {
            var s = dec.decode(p.data)
            guard !s.isEmpty else { continue }
            let sr = dec.sampleRate
            var frames = s.count / 2
            var t = clock.stamp(pts: p.pts, packet: p.duration, frames: frames, rate: sr)
            // 이동한 자리보다 앞의 소리는 잘라 낸다
            if t < target {
                let cut = min(frames, Int((target - t) * sr))
                if cut >= frames { continue }
                if cut > 0 { s.removeFirst(cut * 2); frames -= cut; t += Double(cut) / sr }
            }
            s.withUnsafeMutableBufferPointer { b in processAudio?(b.baseAddress!, frames, sr, t) }
            if let sb = audioSample(s, frames, sr, t) { aout.enqueue(sb) }
            audioEnd = t + Double(frames) / sr
        }
    }

    private func audioSample(_ s: [Float], _ frames: Int, _ sr: Double, _ t: Double) -> CMSampleBuffer? {
        if audioFormat == nil {
            var a = AudioStreamBasicDescription(mSampleRate: sr, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &a, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &audioFormat)
        }
        guard let f = audioFormat, let bb = s.withUnsafeBytes({ mkvBlockBuffer($0) }) else { return nil }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: bb, formatDescription: f, sampleCount: frames,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue((t * sr).rounded()), timescale: CMTimeScale(sr)),
                                                             packetDescriptions: nil, sampleBufferOut: &sb)
        return sb
    }

    // MARK: 상태 (q)

    private func updateState(_ n: Double) {
        let eof = store.eof
        let videoLive = vdec != nil && !videoDead && !background
        let videoDry = !videoLive || (eof && store.videoCount == 0 && inflight == 0 && waitingFrames.isEmpty)
        let audioDry = adec == nil || (eof && store.audioEmpty)
        if priming {
            let vOK = firstShown || videoDry
            let aOK = audioDry || audioEnd >= target + 0.25
            // 잠깐 끊겨도 바로 멈추지 않게 조금 쌓아 두고 시작
            let cushion = store.ahead(of: target) > 0.8
            guard vOK, aOK, cushion || eof else { return }
            priming = false
            sync.setRate(wantPlay ? rate : 0, time: CMTime(seconds: target, preferredTimescale: 90000))
            let d = seekDone; seekDone = nil
            let t = target
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isStopped else { return }
                self.onTime?(t)
                d?()
            }
            report()
            return
        }
        guard wantPlay, !ended else { return }
        if stalled {
            if store.ahead(of: n) > 2 || eof { stalled = false; applyRate(); report() }
            return
        }
        if videoDry && audioDry {
            if n >= max(videoLive ? videoEnd : 0, adec != nil ? audioEnd : 0) - 0.02 {
                ended = true; wantPlay = false
                sync.rate = 0
                report()
                DispatchQueue.main.async { [weak self] in guard let self, !self.isStopped else { return }; self.onEnd?() }
            }
            return
        }
        let aStarved = adec != nil && !audioDry && audioEnd < n + 0.05 && store.audioEmpty
        let vStarved = videoLive && !videoDry && videoEnd < n - 0.1 && store.videoCount == 0 && inflight == 0
        if aStarved || vStarved { stalled = true; sync.rate = 0; report() }
    }

    private func applyRate() {
        guard opened, !priming else { return }
        let r: Float = wantPlay && !stalled && !ended ? rate : 0
        if sync.rate != r { sync.rate = r }
    }

    private func report() {
        let s = (wantPlay, wantPlay && (priming || stalled))
        if let l = lastState, l == s { return }
        lastState = s
        DispatchQueue.main.async { [weak self] in guard let self, !self.isStopped else { return }; self.onState?(s.0, s.1) }
    }
}
