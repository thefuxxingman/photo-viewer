#if canImport(UIKit)
import UIKit
#endif
import Foundation
import QuartzCore
import ImageIO

struct AnimStats: Equatable {
    var id: String
    var fps: Double          // 최근 1초 동안 실제로 바뀐 프레임 수
    var target: Double       // 파일 FPS
    var dropped: Int         // 속도를 지키려 건너뛴 누적 프레임
    var diag = AnimDiag()
}

/// 진단용 측정값 (원인 파악용)
struct AnimDiag: Equatable {
    var maxDecodeMs = 0.0
    var maxDecodeFrame = 0
    var maxDecodeLoop = 0
    var maxGapMs = 0.0       // 화면 갱신 사이 최대 간격 (화면 처리 멈춤)
    var minBuffer = -1
    var capacity = 0
    var jumps = 0
    var lastJumpFrame = -1
}

/// 움짤 재생기.
/// - 아이폰 기본 재생 기능(CGAnimateImage)은 초당 약 17프레임에서 막혀 60fps 움짤이 느려지므로 직접 재생한다.
/// - 백그라운드 스레드가 쉬지 않고 다음 프레임을 미리 풀어 둔다 (메모리 약 50MB 한도).
/// - FPS가 일정한 파일은 화면 갱신을 그 FPS에 고정하고 한 번에 정확히 한 프레임씩 넘긴다 (16/17ms 섞임으로 인한 미세 끊김 제거).
/// - 밀리면 따라잡지 않고 지금 위치로 건너뛴다. 앱이 백그라운드로 가면 시계를 멈춘다.
final class AnimatedImagePlayer {
    private let source: CGImageSource
    private let datas: [Data]
    private let starts: [Int]          // 항목별 시작 프레임 (연속 재생용)
    private var diag = AnimDiag()
    private var lastTS: CFTimeInterval = 0
    private let count: Int
    private let ends: [Double]
    private let total: Double
    private let uniformFPS: Double?
    let fileFPS: Double
    private let capacity: Int

    private let cond = NSCondition()
    private var buffer: [(seq: Int, image: CGImage)] = []
    private var nextSeq = 0
    private var generation = 0
    private var stopped = true

    #if canImport(UIKit)
    private var link: CADisplayLink?
    #endif
    private var anchor: CFTimeInterval?
    private var pausedElapsed: Double = 0
    private(set) var speed: Double = 1
    private var lastElapsed: Double = 0
    private var shownSeq = -1
    private var dropped = 0
    private var frameTimes: [CFTimeInterval] = []
    private var lastStats: CFTimeInterval = 0
    private var observers: [NSObjectProtocol] = []

    var onFrame: ((CGImage) -> Void)?
    /// false면 한 바퀴 끝에서 멈추고 onFinish 호출 (연속 재생에서 다음 구간으로 넘어갈 때)
    var loops = true
    var onFinish: (() -> Void)?
    var onItem: ((Int) -> Void)?
    /// 연속 재생용: (항목 번호, 항목 안에서의 시각, 항목 길이) — 초당 약 15번
    var onProgress: ((Int, Double, Double) -> Void)?
    private var lastProgress: CFTimeInterval = 0
    /// 한 항목만 반복할 때 그 항목의 프레임 범위 [lo, hi) — 재생 순서 번호를 이 범위 안으로 돌린다 (끊김 없이)
    private var range: (lo: Int, hi: Int, item: Int)?
    private(set) var repeatingItem: Int?
    private(set) var currentItem = 0
    private var shownItem = -1
    private var finished = false
    var onStats: ((Double, Double, Int, AnimDiag) -> Void)?

    convenience init?(data: Data) {
        self.init(datas: [data], requireAnimated: true)
    }

    /// 여러 움짤을 하나의 타임라인으로 이어 재생 (프레임이 1장인 항목은 2초 표시)
    init?(datas inputs: [Data], requireAnimated: Bool = false) {
        var delays: [Double] = []
        var starts: [Int] = []
        var kept: [Data] = []
        var maxBytes = 1
        var firstSource: CGImageSource?
        for data in inputs {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { continue }
            let n = CGImageSourceGetCount(src)
            if n < 1 || (requireAnimated && n < 2) { continue }
            if firstSource == nil { firstSource = src }
            starts.append(delays.count)
            kept.append(data)
            for i in 0..<n {
                let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
                if i == 0 {
                    let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
                    let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
                    maxBytes = max(maxBytes, w * h * 4)
                }
                if n == 1 { delays.append(2.0); continue }
                let dict = (props?[kCGImagePropertyWebPDictionary]
                            ?? props?[kCGImagePropertyGIFDictionary]
                            ?? props?[kCGImagePropertyPNGDictionary]) as? [CFString: Any]
                var d = (dict?[kCGImagePropertyWebPUnclampedDelayTime]
                         ?? dict?[kCGImagePropertyGIFUnclampedDelayTime]
                         ?? dict?[kCGImagePropertyAPNGUnclampedDelayTime]) as? Double ?? 0
                if d < 0.005 {
                    d = (dict?[kCGImagePropertyWebPDelayTime]
                         ?? dict?[kCGImagePropertyGIFDelayTime]
                         ?? dict?[kCGImagePropertyAPNGDelayTime]) as? Double ?? 0.1
                }
                if d < 0.005 { d = 0.1 }
                delays.append(d)
            }
        }
        guard let firstSource, delays.count > (requireAnimated ? 1 : 0) else { return nil }
        var ends: [Double] = []
        var t = 0.0
        for d in delays { t += d; ends.append(t) }
        source = firstSource
        datas = kept
        self.starts = starts
        count = delays.count
        self.ends = ends
        total = t
        let avg = t / Double(count)
        fileFPS = 1 / avg
        // 1ms 단위 반올림 오차만 있는 일정한 FPS면 가까운 표준 FPS로 맞춘다 (59.84 → 60)
        let isUniform = delays.allSatisfy { abs($0 - avg) <= 0.0015 }
        if isUniform, let snap = [120.0, 60, 50, 48, 30, 25, 24, 20, 15, 12, 10]
            .first(where: { abs($0 - 1 / avg) / $0 < 0.02 }) {
            uniformFPS = snap
        } else {
            uniformFPS = nil
        }
        capacity = min(90, max(6, 50_000_000 / maxBytes))
        diag.capacity = capacity
    }

    /// 프레임 k가 시작하는 시각 (한 바퀴 기준)
    private func time(ofFrame k: Int) -> Double {
        if let f = uniformFPS { return Double(k) / f }
        return k <= 0 ? 0 : ends[min(k, count) - 1]
    }
    private var loopLength: Double { time(ofFrame: count) }
    var itemCount: Int { starts.count }
    func itemStart(_ i: Int) -> Double { time(ofFrame: starts[i]) }
    func itemDuration(_ i: Int) -> Double {
        let end = i + 1 < starts.count ? starts[i + 1] : count
        return time(ofFrame: end) - time(ofFrame: starts[i])
    }

    /// 재생 순서 번호 → 실제 프레임
    private func frame(ofSeq s: Int) -> Int {
        if let r = range { return r.lo + s % (r.hi - r.lo) }
        return s % count
    }
    /// 지금 돌고 있는 한 바퀴 길이 (반복 중이면 그 항목 길이)
    private var cycleLength: Double {
        if let r = range { return time(ofFrame: r.hi) - time(ofFrame: r.lo) }
        return loopLength
    }

    /// 한 항목만 반복 켜기/끄기. 지금 보고 있는 위치는 그대로
    func setRepeat(item i: Int?, offset: Double? = nil) {
        if let i, starts.indices.contains(i) {
            let lo = starts[i], hi = i + 1 < starts.count ? starts[i + 1] : count
            let o = offset ?? currentOffset(in: i)
            range = (lo, hi, i)
            repeatingItem = i
            currentItem = i
            let len = time(ofFrame: hi) - time(ofFrame: lo)
            let t = min(max(0, o), max(0, len - 0.001))
            let target = seq(at: t)
            pausedElapsed = t; lastElapsed = t; anchor = nil
            shownSeq = target - 1
            finished = false
            restartDecoder(at: target)
        } else if let r = range {
            let o = offset ?? currentOffset(in: r.item)
            range = nil
            repeatingItem = nil
            seek(to: itemStart(r.item) + o)
        }
    }

    private func currentOffset(in i: Int) -> Double {
        let m = lastElapsed.truncatingRemainder(dividingBy: max(cycleLength, 0.001))
        if range != nil { return m }
        return max(0, m - itemStart(i))
    }

    /// 한 바퀴 안의 시각 m으로 이동
    func seek(to m: Double) {
        let t = min(max(0, m), max(0, loopLength - 0.001))
        let target = seq(at: t)
        pausedElapsed = t
        lastElapsed = t
        anchor = nil
        shownSeq = target - 1
        finished = false
        restartDecoder(at: target)
    }

    func seek(item i: Int, offset: Double = 0) {
        guard starts.indices.contains(i) else { return }
        // 반복 중이면 옮겨 간 항목을 새로 반복
        if range != nil { setRepeat(item: i, offset: offset); return }
        currentItem = i
        seek(to: itemStart(i) + offset)
    }

    private func item(of frame: Int) -> Int {
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= frame { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    deinit {
        #if canImport(UIKit)
        link?.invalidate()
        #endif
        observers.forEach(NotificationCenter.default.removeObserver)
        cond.lock(); stopped = true; generation += 1; cond.broadcast(); cond.unlock()
    }

    // MARK: control

    func start() {
        guard stopped else { return }
        stopped = false
        pausedElapsed = 0
        shownSeq = -1
        shownItem = -1
        finished = false
        dropped = 0
        restartDecoder(at: 0)
        #if canImport(UIKit)
        startLink()
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.pauseClock()
            },
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.resumeClock()
            },
        ]
        #endif
    }

    func stop() {
        stopped = true
        #if canImport(UIKit)
        link?.invalidate()
        link = nil
        #endif
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        cond.lock()
        generation += 1
        buffer.removeAll()
        cond.broadcast()
        cond.unlock()
    }

    #if canImport(UIKit)
    private func startLink() {
        anchor = nil
        let l = CADisplayLink(target: WeakTarget(self), selector: #selector(WeakTarget.tick(_:)))
        if let f0 = uniformFPS {
            let f = min(120, f0 * speed)
            l.preferredFrameRateRange = CAFrameRateRange(minimum: Float(min(f, 60)), maximum: Float(f), preferred: Float(f))
        } else {
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        }
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func pauseClock() {
        guard !stopped, link != nil else { return }
        pausedElapsed = lastElapsed
        lastTS = 0
        link?.invalidate()
        link = nil
    }

    private func resumeClock() {
        guard !stopped, link == nil else { return }
        startLink()
    }
    #endif

    /// 사용자 일시정지 / 다시 재생 (위치 유지)
    func pause() {
        #if canImport(UIKit)
        pauseClock()
        #endif
    }

    func resume() {
        if stopped && !finished { start(); return }
        #if canImport(UIKit)
        resumeClock()
        #endif
    }

    /// 재생 속도 (0.5~2배). 지금 위치를 유지한 채 바꾼다.
    func setSpeed(_ v: Double) {
        guard v != speed else { return }
        pausedElapsed = lastElapsed
        speed = v
        anchor = nil
        #if canImport(UIKit)
        if !stopped, link != nil {
            link?.invalidate()
            link = nil
            startLink()
        }
        #endif
    }

    // MARK: decoding (백그라운드에서 계속)

    private func restartDecoder(at seq: Int) {
        cond.lock()
        generation += 1
        let gen = generation
        buffer.removeAll()
        nextSeq = seq
        cond.broadcast()
        cond.unlock()
        let thread = Thread { [weak self] in self?.decodeLoop(gen) }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func decodeLoop(_ gen: Int) {
        let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        // 아이폰에서는 같은 디코더로 처음 프레임을 다시 요청하면 디코더가 초기화되면서
        // 이미 화면에 넘긴 프레임까지 붙잡아 화면 처리가 0.9초가량 멈춘다 (실측).
        // 그래서 바퀴가 바뀌거나 건너뛸 때마다 디코더를 새로 만든다.
        var srcItem = -1
        var src = source
        while true {
            cond.lock()
            while !stopped && gen == generation && buffer.count >= capacity { cond.wait() }
            if stopped || gen != generation { cond.unlock(); return }
            let s = nextSeq
            nextSeq += 1
            cond.unlock()
            let g = frame(ofSeq: s)
            let it = item(of: g)
            if it != srcItem || g == starts[it],
               let fresh = CGImageSourceCreateWithData(datas[it] as CFData, nil) {
                src = fresh
                srcItem = it
            }
            let t0 = CACurrentMediaTime()
            let img = CGImageSourceCreateImageAtIndex(src, g - starts[it], opts)
            let ms = (CACurrentMediaTime() - t0) * 1000
            cond.lock()
            if ms > diag.maxDecodeMs {
                diag.maxDecodeMs = ms
                diag.maxDecodeFrame = s % count
                diag.maxDecodeLoop = s / count + 1
            }
            if gen == generation, let img { buffer.append((s, img)) }
            cond.unlock()
        }
    }

    // MARK: display

    private func seq(at elapsed: Double) -> Int {
        if let f = uniformFPS {
            // 화면 갱신 시각이 프레임 경계에 걸려 흔들리지 않도록 1/4 프레임 여유를 둔다
            return Int((elapsed * f + 0.25).rounded(.down))
        }
        let base = range?.lo ?? 0
        let n = range.map { $0.hi - $0.lo } ?? count
        let t0 = time(ofFrame: base)
        let len = range != nil ? cycleLength : total
        let loops = Int(elapsed / max(len, 0.001))
        let within = elapsed - Double(loops) * len
        var lo = 0, hi = n - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if ends[base + mid] - t0 > within { hi = mid } else { lo = mid + 1 }
        }
        return loops * n + lo
    }

    #if canImport(UIKit)
    fileprivate func tick(_ l: CADisplayLink) { step(at: l.targetTimestamp) }
    #endif

    func step(at ts: CFTimeInterval) {
        guard !stopped else { return }
        if anchor == nil { anchor = ts - pausedElapsed / speed }
        let elapsed = (ts - (anchor ?? ts)) * speed
        lastElapsed = elapsed
        if lastTS > 0 { diag.maxGapMs = max(diag.maxGapMs, (ts - lastTS) * 1000) }
        lastTS = ts
        let target = seq(at: elapsed)
        if range == nil && !loops && target >= count {
            if !finished {
                finished = true
                stop()
                onFinish?()
            }
            return
        }

        var pick: (seq: Int, image: CGImage)?
        var popped = 0
        var needJump = false
        cond.lock()
        while let f = buffer.first, f.seq <= target {
            pick = f
            buffer.removeFirst()
            popped += 1
        }
        if popped > 0 { cond.signal() }
        if shownSeq >= capacity {
            diag.minBuffer = diag.minBuffer < 0 ? buffer.count : min(diag.minBuffer, buffer.count)
        }
        if pick == nil && buffer.isEmpty && nextSeq < target - 2 { needJump = true }
        cond.unlock()

        if needJump {
            diag.jumps += 1
            diag.lastJumpFrame = frame(ofSeq: target)
            if shownSeq >= 0 { dropped += target - shownSeq - 1 }
            shownSeq = target - 1
            restartDecoder(at: target)
        }
        if let onProgress, ts - lastProgress > 0.066 {
            lastProgress = ts
            let m = elapsed.truncatingRemainder(dividingBy: max(cycleLength, 0.001))
            if let r = range {
                currentItem = r.item
                onProgress(r.item, m, itemDuration(r.item))
            } else {
                let it = item(of: min(count - 1, seq(at: m)))
                currentItem = it
                onProgress(it, m - itemStart(it), itemDuration(it))
            }
        }
        if let pick, pick.seq != shownSeq {
            if shownSeq >= 0 && pick.seq > shownSeq + 1 { dropped += pick.seq - shownSeq - 1 }
            shownSeq = pick.seq
            onFrame?(pick.image)
            let it = item(of: frame(ofSeq: pick.seq))
            if it != shownItem { shownItem = it; onItem?(it) }
            frameTimes.append(ts)
        }
        let now = ts
        if now - lastStats >= 0.5 {
            lastStats = now
            frameTimes.removeAll { now - $0 > 1.0 }
            cond.lock(); let d = diag; cond.unlock()
            onStats?(Double(frameTimes.count), uniformFPS ?? fileFPS, dropped, d)
        }
    }
}

#if canImport(UIKit)
private final class WeakTarget: NSObject {
    weak var player: AnimatedImagePlayer?
    init(_ p: AnimatedImagePlayer) { player = p }
    @objc func tick(_ l: CADisplayLink) {
        if let player { player.tick(l) } else { l.invalidate() }
    }
}
#endif
