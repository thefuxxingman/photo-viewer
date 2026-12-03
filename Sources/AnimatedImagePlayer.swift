import UIKit
import ImageIO

/// 시간 기준 움짤 재생기.
/// 아이폰 기본 재생 기능(CGAnimateImage)은 초당 약 17프레임에서 막혀 60fps 움짤이 0.3배속으로 느려진다.
/// 여기서는 백그라운드에서 다음 프레임 몇 장을 미리 풀어 두고, 화면 갱신마다 "지금 시각의 프레임"을 보여준다.
/// 밀리면 건너뛰어 원래 속도를 지킨다.
final class AnimatedImagePlayer {
    private let source: CGImageSource
    private let count: Int
    private let ends: [Double]
    private let total: Double
    private let queue = DispatchQueue(label: "photoviewer.anim", qos: .userInteractive)
    private let lock = NSLock()
    private var buffer: [(seq: Int, image: CGImage)] = []
    private var nextSeq = 0
    private var minSeq = 0
    private var decoding = false
    private var stopped = true
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var shownSeq = -1
    private let bufferSize = 6
    var onFrame: ((CGImage) -> Void)?

    init?(data: Data) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let n = CGImageSourceGetCount(src)
        guard n > 1 else { return nil }
        var ends: [Double] = []
        var t = 0.0
        for i in 0..<n {
            let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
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
            t += d
            ends.append(t)
        }
        source = src
        count = n
        self.ends = ends
        total = t
    }

    func start() {
        guard stopped else { return }
        stopped = false
        lock.lock()
        buffer.removeAll()
        nextSeq = 0
        minSeq = 0
        lock.unlock()
        shownSeq = -1
        startTime = CACurrentMediaTime()
        let l = CADisplayLink(target: WeakTarget(self), selector: #selector(WeakTarget.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
        pump()
    }

    func stop() {
        stopped = true
        link?.invalidate()
        link = nil
        lock.lock()
        buffer.removeAll()
        lock.unlock()
    }

    deinit { link?.invalidate() }

    private func seq(at elapsed: Double) -> Int {
        let loops = Int(elapsed / total)
        let within = elapsed - Double(loops) * total
        var lo = 0, hi = count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if ends[mid] > within { hi = mid } else { lo = mid + 1 }
        }
        return loops * count + lo
    }

    fileprivate func tick(_ l: CADisplayLink) {
        guard !stopped else { return }
        let target = seq(at: l.targetTimestamp - startTime)
        var pick: (seq: Int, image: CGImage)?
        lock.lock()
        while let f = buffer.first, f.seq <= target {
            pick = f
            buffer.removeFirst()
        }
        // 디코딩이 크게 밀렸으면 지금 시각으로 건너뛴다
        if pick == nil, buffer.isEmpty, nextSeq < target - 2 {
            minSeq = target
            nextSeq = target
        }
        lock.unlock()
        if let pick, pick.seq != shownSeq {
            shownSeq = pick.seq
            onFrame?(pick.image)
        }
        pump()
    }

    private func pump() {
        lock.lock()
        guard !stopped, !decoding, buffer.count < bufferSize else { lock.unlock(); return }
        decoding = true
        let s = nextSeq
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            let img = CGImageSourceCreateImageAtIndex(self.source, s % self.count, opts)
            self.lock.lock()
            if let img, s >= self.minSeq { self.buffer.append((s, img)) }
            self.nextSeq = max(s + 1, self.minSeq)
            self.decoding = false
            self.lock.unlock()
            DispatchQueue.main.async { self.pump() }
        }
    }
}

private final class WeakTarget: NSObject {
    weak var player: AnimatedImagePlayer?
    init(_ p: AnimatedImagePlayer) { player = p }
    @objc func tick(_ l: CADisplayLink) {
        if let player { player.tick(l) } else { l.invalidate() }
    }
}
