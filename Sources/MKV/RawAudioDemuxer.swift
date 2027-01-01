import Foundation

/// 상자 없이 소리 프레임만 이어진 데이터 훑기 (AAC ADTS · MP3 · AC-3). 사이사이에 낀 ID3 꼬리표도 읽는다
private final class RawAudioScan {
    enum Item { case frame(AudioFramer.Frame, ArraySlice<UInt8>), stamp(Int64?) }

    let r: MKVReader
    private let size: Int64
    var kind: AudioFramer.Kind = .adts
    private(set) var buf: [UInt8] = []
    private(set) var at = 0
    private var end: Int64
    /// 마지막으로 꺼낸 것이 시작된 자리
    private(set) var itemPos: Int64 = 0
    var pos: Int64 { end - Int64(buf.count - at) }

    init(_ r: MKVReader, size: Int64) { self.r = r; self.size = size; end = r.pos }

    func restart(at p: Int64) { r.seek(to: p); forget(p) }
    /// 읽어 둔 것을 버리고, 지금 reader의 자리에서 다시
    func forget(_ p: Int64) { buf = []; at = 0; end = p }
    func retry() { r.reopen(at: end) }

    /// n바이트가 모일 때까지 읽는다. 파일 끝이라 모자라면 false
    func need(_ n: Int) throws -> Bool {
        while buf.count - at < n {
            if at > 1 << 16 { buf.removeFirst(at); at = 0 }
            if r.pos != end { r.reopen(at: end) }       // 읽다 끊겨 자리가 어긋났으면 맞춘다
            let left = size > 0 ? size - end : 1
            guard left > 0 else { return false }
            let k = Int(min(left, size > 0 ? 8192 : 1))
            do { buf.append(contentsOf: [UInt8](try r.read(k))) } catch MKVError.eof { return false }
            end += Int64(k)
        }
        return true
    }

    func step() { at += 1 }
    var isTag: Bool { tagLength(at) != nil }

    /// 이 자리가 ID3 꼬리표면 전체 길이
    private func tagLength(_ i: Int) -> Int? {
        guard i + 10 <= buf.count, buf[i] == 0x49, buf[i + 1] == 0x44, buf[i + 2] == 0x33, (2...4).contains(buf[i + 3]), buf[i + 4] != 0xFF,
              buf[(i + 6)..<(i + 10)].allSatisfy({ $0 < 0x80 }) else { return nil }
        let n = buf[(i + 6)..<(i + 10)].reduce(0) { $0 << 7 | Int($1) }
        return 10 + n + (buf[i + 5] & 0x10 != 0 ? 10 : 0)
    }

    /// 방송 조각(HLS) 앞에 붙는 시각 (90kHz, 33비트)
    private func stamp(_ i: Int, _ n: Int) -> Int64? {
        let owner = Array("com.apple.streaming.transportStreamTimestamp".utf8) + [0]
        var p = i + 10
        while p + 10 <= i + n, buf[p] != 0 {
            let v4 = buf[i + 3] == 4
            let len = buf[(p + 4)..<(p + 8)].reduce(0) { v4 ? $0 << 7 | Int($1 & 0x7F) : $0 << 8 | Int($1) }
            let d = p + 10, e = d + len
            guard len > 0, e <= i + n else { return nil }
            if buf[p..<(p + 4)].elementsEqual("PRIV".utf8), len >= owner.count + 8, buf[d..<(d + owner.count)].elementsEqual(owner) {
                return buf[(d + owner.count)..<(d + owner.count + 8)].reduce(Int64(0)) { $0 << 8 | Int64($1) } & 0x1_FFFF_FFFF
            }
            p = e
        }
        return nil
    }

    /// 여기가 프레임이고 바로 뒤에도 프레임(또는 꼬리표·파일 끝)이 이어지는지
    func verify(_ k: AudioFramer.Kind) throws -> Bool {
        guard try need(10) else { return false }
        var f = AudioFramer.parse(buf, at, k)
        if case .more = f { _ = try need(8192); f = AudioFramer.parse(buf, at, k) }
        guard case .frame(let x) = f else { return false }
        guard try need(x.length + 10) else { return true }
        if tagLength(at + x.length) != nil { return true }
        if case .bad = AudioFramer.parse(buf, at + x.length, k) { return false }
        return true
    }

    /// 깨진 곳이나 아무 데나 짚은 자리에서 다음 프레임·꼬리표까지 건너뛴다
    func resync() throws -> Bool {
        while try need(10) {
            if tagLength(at) != nil { return true }
            if try verify(kind) { return true }
            at += 1
        }
        return false
    }

    /// 다음 프레임 또는 꼬리표. 파일 끝이면 nil
    func next() throws -> Item? {
        while try need(10) {
            itemPos = pos
            if let n = tagLength(at), n < 64 << 20 {
                guard try need(n) else { return nil }
                defer { at += n }
                return .stamp(stamp(at, n))
            }
            var p = AudioFramer.parse(buf, at, kind)
            if case .more = p { _ = try need(8192); p = AudioFramer.parse(buf, at, kind) }
            switch p {
            case .frame(let f):
                defer { at += f.length }
                return .frame(f, buf[(at + f.head)..<(at + f.length)])
            case .more: return nil      // 마지막 프레임이 잘려 있음
            case .bad: at += 1; guard try resync() else { return nil }
            }
        }
        return nil
    }
}

/// 소리만 저장한 방송 녹화본처럼, 확장자와 달리 소리 프레임만 이어진 파일 (ID3 + AAC 등)
final class RawAudioDemuxer: MediaDemuxer {
    private let makeSource: () -> MKVByteSource
    private let scan: RawAudioScan
    private let r: MKVReader
    private(set) var info = MKVInfo()
    private(set) var extraSource: MKVByteSource?
    var wanted: Set<UInt64> = []

    private var clock = 0.0                 // 다음 프레임의 시각
    private var base: Int64?                // 첫 꼬리표의 시각
    private var stamped = false             // 꼬리표의 시각을 믿어도 되는지 (끝까지 맞아떨어질 때만)
    private var byteRate = 16000.0          // 1초에 몇 바이트
    private var gap = 6.0                   // 꼬리표 사이 간격(초)
    private var points: [(pos: Int64, time: Double)] = [(0, 0)]
    private var byBytes = 0.0               // 크기로 어림한 길이

    init(reader: MKVReader, makeSource: @escaping () -> MKVByteSource) {
        r = reader; self.makeSource = makeSource
        scan = RawAudioScan(reader, size: reader.src.size)
        info.size = reader.src.size
    }

    func open() throws {
        r.startRecording()
        try findKind()
        var track = MKVTrack(), secs = 0.0, n = 0, last: Double?, gaps: [Double] = []
        let from = scan.pos
        while n < 2000, scan.pos < 2 << 20, let i = try scan.next() {
            switch i {
            case .stamp(let t?):
                if base == nil { base = t }
                if let last, secs - last > 0.2 { gaps.append(secs - last) }
                last = secs
            case .stamp(nil): break
            case .frame(let f, _):
                if n == 0 {
                    track.number = 1; track.kind = .audio; track.codec = f.codec; track.priv = f.priv; track.language = "und"
                    track.sampleRate = f.rate; track.channels = f.channels; track.frameDuration = f.seconds
                }
                n += 1; secs += f.seconds
            }
        }
        guard n > 0, secs > 0 else { throw MKVError.corrupt("소리 프레임 없음") }
        byteRate = max(100, Double(scan.pos - from) / secs)
        if let g = gaps.max() { gap = g } else if last != nil { gap = max(6, secs) }
        info.docType = scan.kind == .adts ? "AAC" : track.codec.hasPrefix("A_MPEG") ? "MP3" : "AC-3"
        info.tracks = [track]
        r.rewindRecording()
        scan.forget(r.pos)
        clock = 0
    }

    /// 꼬리표를 지나 첫 프레임을 보고 형식을 정한다
    private func findKind() throws {
        let first = try scan.need(12) ? Array(scan.buf.prefix(12)) : []
        var tries = 0
        while tries < 1 << 18, try scan.need(10) {
            for k in [AudioFramer.Kind.adts, .ac3, .mpeg] { if try scan.verify(k) { scan.kind = k; return } }
            // 꼬리표면 통째로, 아니면 한 바이트씩
            if scan.isTag, case .stamp(let t)? = try scan.next() { if let t, base == nil { base = t } } else { scan.step(); tries += 1 }
        }
        throw MKVError.corrupt("소리 형식을 알 수 없음: " + first.map { String(format: "%02X", $0) }.joined(separator: " "))
    }

    private func time(_ raw: Int64) -> Double {
        var d = (raw - (base ?? raw)) & 0x1_FFFF_FFFF
        if d > 1 << 32 { d -= 1 << 33 }
        return Double(d) / 90000
    }

    func next() throws -> [(track: UInt64, packet: MKVPacket)]? {
        while let i = try scan.next() {
            switch i {
            case .stamp(let raw):
                // 방송이 잠깐 끊긴 만큼은 건너뛴 시각으로 (자막과 어긋나지 않게)
                if stamped, let raw { let t = time(raw); if t > clock + 0.1, t <= info.duration { clock = t } }
            case .frame(let f, let d):
                if f.joinPrevious { continue }
                defer { clock += f.seconds }
                return [(1, MKVPacket(data: Data(d), pts: clock, duration: f.seconds, key: true))]
            }
        }
        return nil
    }

    func retryElement() { scan.retry() }
    func loadCues() {}

    /// 파일 끝부분을 읽어 길이를 정한다
    func findDuration() {
        guard info.duration <= 0, info.size > 0 else { return }
        let s = makeSource(); extraSource = s
        defer { s.close(); extraSource = nil }
        let back = Int64(max(Double(512 << 10), gap * byteRate * 2.5)), from = max(0, info.size - back)
        let q = RawAudioScan(MKVReader(s, at: from), size: info.size)
        q.kind = scan.kind
        var last: Double?, after = 0.0, secs = 0.0, start: Int64?
        do {
            if from > 0 { _ = try q.resync() }
            while let i = try q.next() {
                if start == nil { start = q.itemPos }
                switch i {
                case .stamp(let t?): if base != nil { last = time(t); after = 0 }
                case .stamp(nil): break
                case .frame(let f, _): secs += f.seconds; after += f.seconds
                }
            }
        } catch MKVError.interrupted { return } catch { }
        // 앞쪽과 뒤쪽의 평균으로 어림
        let tail = start.map { Double(q.pos - $0) / max(0.01, secs) } ?? byteRate
        let guess = from == 0 && secs > 0 ? secs : Double(info.size) / (secs > 1 ? (byteRate + tail) / 2 : byteRate)
        byBytes = guess
        if let last, last + after > guess * 0.6, last + after < guess * 2 { stamped = true; info.duration = last + after } else { info.duration = guess }
        points.append((info.size, info.duration))
    }

    func seek(to t: Double) throws {
        if t <= 0.05 { begin(0, 0); return }
        findDuration()
        guard info.duration > 0, info.size > 0 else { begin(0, 0); return }
        guard stamped else {
            // 시각이 안 적힌 파일: 크기 비율로
            if t < 2 { begin(0, 0); return }
            scan.restart(at: Int64(min(1, t / info.duration) * Double(info.size)))
            _ = try scan.resync()
            clock = Double(scan.pos) / Double(info.size) * info.duration
            return
        }
        // 꼬리표에 적힌 시각을 보며 좁혀 간다
        let want = min(t, info.duration) - 0.05, seg = gap * byteRate
        var best = (pos: Int64(0), time: 0.0)
        for _ in 0..<8 {
            let ps = points.sorted { $0.time < $1.time }
            let lo = ps.last { $0.time <= want } ?? (0, 0), hi = ps.first { $0.time > want && $0.pos > lo.pos } ?? (info.size, info.duration)
            best = lo
            if want - lo.time < gap * 1.5 + 0.5 || hi.pos - lo.pos < 32 << 10 { break }
            let f = (want - lo.time) / max(0.1, hi.time - lo.time)
            let p = lo.pos + Int64(Double(hi.pos - lo.pos) * f - seg * 1.1)
            scan.restart(at: max(lo.pos + 1, min(hi.pos - 1, p)))
            guard try scan.resync() else { break }
            var found = false, wrong = false
            let limit = scan.pos + Int64(seg * 4) + Int64(256 << 10)
            while scan.pos < min(limit, hi.pos), let i = try scan.next() {
                if case .stamp(let raw?) = i, scan.itemPos > lo.pos, scan.itemPos < hi.pos {
                    let at = time(raw)
                    // 중간에 시각이 처음으로 돌아가는 등 앞뒤가 안 맞으면 시각을 믿지 않는다
                    if at < lo.time - 1 || at > hi.time + 1 { wrong = true } else { points.append((scan.itemPos, at)); found = true }
                    break
                }
            }
            if wrong { stamped = false; info.duration = byBytes; try seek(to: t); return }
            if !found { break }
        }
        begin(best.pos, best.time)
    }

    private func begin(_ p: Int64, _ t: Double) { scan.restart(at: p); clock = t }
}
