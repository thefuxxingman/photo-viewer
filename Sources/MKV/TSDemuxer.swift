import Foundation

// TS·M2TS(방송 녹화, 블루레이, 스트리밍 저장본)를 여는 부분.
// 188바이트 꾸러미를 모아 영상·소리 조각으로 되돌리고, MKV와 같은 모양(이름·설정 정보·조각)으로 넘긴다.

/// 상자 여는 것들의 공통 모양 (MKV, TS, FLV …)
protocol MediaDemuxer: AnyObject {
    var info: MKVInfo { get }
    var wanted: Set<UInt64> { get set }
    var extraSource: MKVByteSource? { get }
    func open() throws
    func seek(to t: Double) throws
    func next() throws -> [(track: UInt64, packet: MKVPacket)]?
    func loadCues()
    func findDuration()
    func retryElement()
}

/// 비트 단위로 읽기 (영상 설정 정보 해석용)
struct NALBits {
    private var d: [UInt8] = []
    private var p = 0
    /// 끼워 넣은 바이트(00 00 03의 03)를 빼고 읽는다
    init(_ n: ArraySlice<UInt8>) {
        var z = 0
        for b in n { if z >= 2 && b == 3 { z = 0; continue }; d.append(b); z = b == 0 ? z + 1 : 0 }
    }
    var over: Bool { p > d.count * 8 }
    mutating func u(_ n: Int) -> Int {
        var v = 0
        for _ in 0..<n { v = v << 1 | (p >> 3 < d.count ? Int(d[p >> 3] >> UInt8(7 - p & 7)) & 1 : 0); p += 1 }
        return v
    }
    mutating func skip(_ n: Int) { p += n }
    mutating func ue() -> Int {
        var z = 0
        while z < 32 && !over && u(1) == 0 { z += 1 }
        return z == 0 ? 0 : (1 << z) - 1 + u(z)
    }
    mutating func se() -> Int { let k = ue(); return k & 1 == 1 ? (k + 1) / 2 : -(k / 2) }
}

struct H264SPS {
    var width = 0, height = 0, frameNumBits = 4, frameOnly = true, separatePlanes = false
    init?(_ s: [UInt8]) {
        guard s.count > 4 else { return nil }
        var b = NALBits(s[1...])
        let prof = b.u(8); b.skip(16); _ = b.ue()
        var chroma = 1
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(prof) {
            chroma = b.ue()
            if chroma == 3 { separatePlanes = b.u(1) == 1 }
            _ = b.ue(); _ = b.ue(); b.skip(1)
            if b.u(1) == 1 {
                for i in 0..<(chroma == 3 ? 12 : 8) where b.u(1) == 1 {
                    var last = 8, nxt = 8
                    for _ in 0..<(i < 6 ? 16 : 64) { if nxt != 0 { nxt = (last + b.se() + 256) % 256 }; last = nxt == 0 ? last : nxt }
                }
            }
        }
        frameNumBits = b.ue() + 4
        let poc = b.ue()
        if poc == 0 { _ = b.ue() } else if poc == 1 { b.skip(1); _ = b.se(); _ = b.se(); for _ in 0..<min(256, b.ue()) { _ = b.se() } }
        _ = b.ue(); b.skip(1)
        let w = b.ue() + 1, h = b.ue() + 1
        frameOnly = b.u(1) == 1
        if !frameOnly { b.skip(1) }
        b.skip(1)
        width = w * 16; height = h * 16 * (frameOnly ? 1 : 2)
        if b.u(1) == 1 {
            let l = b.ue(), r = b.ue(), t = b.ue(), m = b.ue()
            let cx = chroma == 1 || chroma == 2 ? 2 : 1, cy = (chroma == 1 ? 2 : 1) * (frameOnly ? 1 : 2)
            width -= (l + r) * cx; height -= (t + m) * cy
        }
        guard !b.over, width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
    }
}

struct HEVCSPS {
    var width = 0, height = 0, chroma = 1, depth = 8
    var ptl: [UInt8] = []   // 프로필·등급 12바이트
    init?(_ s: [UInt8]) {
        guard s.count > 16 else { return nil }
        var b = NALBits(s[2...])
        b.skip(4); let sub = b.u(3); b.skip(1)
        for _ in 0..<12 { ptl.append(UInt8(b.u(8))) }
        var f: [(Bool, Bool)] = []
        for _ in 0..<sub { f.append((b.u(1) == 1, b.u(1) == 1)) }
        if sub > 0 { b.skip(2 * (8 - sub)) }
        for x in f { if x.0 { b.skip(88) }; if x.1 { b.skip(8) } }
        _ = b.ue(); chroma = b.ue()
        if chroma == 3 { b.skip(1) }
        width = b.ue(); height = b.ue()
        if b.u(1) == 1 {
            let l = b.ue(), r = b.ue(), t = b.ue(), m = b.ue()
            width -= (l + r) * (chroma == 1 || chroma == 2 ? 2 : 1); height -= (t + m) * (chroma == 1 ? 2 : 1)
        }
        depth = 8 + b.ue()
        guard !b.over, width > 0, height > 0, width <= 16384, height <= 16384, depth <= 16 else { return nil }
    }
}

/// 시작 표시(00 00 01)로 이어진 영상 조각 → MKV·MP4와 같은 '길이+내용' 모양
struct AnnexB {
    let hevc: Bool
    private(set) var priv = Data()
    private(set) var h264: H264SPS?
    private(set) var h265: HEVCSPS?
    private var vps: [[UInt8]] = [], sps: [[UInt8]] = [], pps: [[UInt8]] = []

    init(hevc: Bool) { self.hevc = hevc }

    static func split(_ d: [UInt8]) -> [Range<Int>] {
        var out: [Range<Int>] = [], start = -1, i = 0
        let n = d.count
        d.withUnsafeBufferPointer { p in
            while i + 2 < n {
                if p[i + 2] > 1 { i += 3; continue }
                if p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1 {
                    if start >= 0 { var e = i; while e > start && p[e - 1] == 0 { e -= 1 }; if e > start { out.append(start..<e) } }
                    start = i + 3; i += 3
                } else { i += 1 }
            }
            if start >= 0 { var e = n; while e > start && p[e - 1] == 0 { e -= 1 }; if e > start { out.append(start..<e) } }
        }
        return out
    }

    struct Unit { var data = Data(); var key = false; var field: (num: Int, bottom: Bool)?; var newPriv: Data?; var hasPicture = false }

    /// 한 덩어리 안의 화면들 (보통 하나)
    mutating func units(_ d: [UInt8]) -> [Unit] {
        var out: [Unit] = [], cur = Unit()
        var nv: [[UInt8]] = [], ns: [[UInt8]] = [], np: [[UInt8]] = []
        var iOnly = true, recovery = false, sawSPS = false
        func finishSets(_ me: inout AnnexB) {
            guard !ns.isEmpty, !np.isEmpty else { return }
            if ns != me.sps || np != me.pps || nv != me.vps {
                me.sps = ns; me.pps = np; me.vps = nv
                if let p = me.makePriv() { me.priv = p; cur.newPriv = p }
            }
            nv = []; ns = []; np = []
        }
        func close(_ me: inout AnnexB) {
            guard cur.hasPicture else { return }
            if !me.hevc, !cur.key { cur.key = iOnly && (recovery || sawSPS) }
            out.append(cur)
            cur = Unit(); iOnly = true; recovery = false; sawSPS = false
        }
        for r in Self.split(d) {
            let h = d[r.lowerBound]
            if hevc {
                guard r.count > 2 else { continue }
                let t = (h >> 1) & 0x3F
                switch t {
                case 32, 33, 34, 35:
                    if cur.hasPicture { close(&self) }
                    if t == 32 { nv.append(Array(d[r])) } else if t == 33 { ns.append(Array(d[r])) } else if t == 34 { np.append(Array(d[r])) }
                    continue
                case 0...31:
                    if d[r.lowerBound + 2] & 0x80 != 0, cur.hasPicture { close(&self) }
                    finishSets(&self)
                    cur.hasPicture = true
                    if t >= 16 && t <= 21 { cur.key = true }
                case 36...38: continue
                default: break
                }
            } else {
                let t = h & 0x1F
                switch t {
                case 9:
                    if cur.hasPicture { close(&self) }
                    continue
                case 7, 8:
                    if cur.hasPicture { close(&self) }
                    if t == 7 { ns.append(Array(d[r])); sawSPS = true } else { np.append(Array(d[r])) }
                    continue
                case 10, 11, 12: continue
                case 6: if r.count > 1, d[r.lowerBound + 1] == 6 { recovery = true }
                case 1, 5:
                    finishSets(&self)
                    var b = NALBits(d[(r.lowerBound + 1)..<min(r.upperBound, r.lowerBound + 24)])
                    let first = b.ue(), type = b.ue() % 5
                    if first == 0, cur.hasPicture { close(&self) }
                    if type != 2 && type != 4 { iOnly = false }
                    if t == 5 { cur.key = true }
                    if !cur.hasPicture, let s = h264, !s.frameOnly {
                        _ = b.ue(); if s.separatePlanes { b.skip(2) }
                        let num = b.u(s.frameNumBits)
                        if b.u(1) == 1 { cur.field = (num, b.u(1) == 1) }
                    }
                    cur.hasPicture = true
                case 2, 3, 4: finishSets(&self); cur.hasPicture = true
                default: break
                }
            }
            var len = UInt32(r.count).bigEndian
            withUnsafeBytes(of: &len) { cur.data.append(contentsOf: $0) }
            d.withUnsafeBufferPointer { cur.data.append($0.baseAddress! + r.lowerBound, count: r.count) }
        }
        close(&self)
        return out
    }

    private mutating func makePriv() -> Data? {
        func u16(_ n: Int) -> [UInt8] { [UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)] }
        if hevc {
            guard let s = HEVCSPS(sps[0]) else { return nil }
            h265 = s
            var p: [UInt8] = [1] + s.ptl
            p += [0xF0, 0, 0xFC, 0xFC | UInt8(s.chroma & 3), 0xF8 | UInt8((s.depth - 8) & 7), 0xF8 | UInt8((s.depth - 8) & 7), 0, 0, 0x0F]
            let arr: [(UInt8, [[UInt8]])] = [(32, vps), (33, sps), (34, pps)].filter { !$0.1.isEmpty }
            p.append(UInt8(arr.count))
            for (t, l) in arr { p += [0x80 | t] + u16(l.count); for n in l { p += u16(n.count) + n } }
            return Data(p)
        }
        guard let s = H264SPS(sps[0]) else { return nil }
        h264 = s
        var p: [UInt8] = [1, sps[0][1], sps[0][2], sps[0][3], 0xFF, 0xE0 | UInt8(min(31, sps.count))]
        for n in sps.prefix(31) { p += u16(n.count) + n }
        p.append(UInt8(min(255, pps.count)))
        for n in pps.prefix(255) { p += u16(n.count) + n }
        return Data(p)
    }
}

/// 이어진 소리 데이터에서 한 프레임씩 떼기
enum AudioFramer {
    enum Kind { case adts, ac3, mpeg }
    struct Frame { var head = 0; var length = 0; var seconds = 0.0; var rate = 0.0; var channels = 2; var codec = ""; var priv = Data(); var joinPrevious = false }
    enum Result { case frame(Frame), more, bad }

    static func parse(_ d: [UInt8], _ i: Int, _ k: Kind) -> Result {
        let n = d.count - i
        switch k {
        case .adts:
            guard n >= 7 else { return .more }
            guard d[i] == 0xFF, d[i + 1] & 0xF6 == 0xF0 else { return .bad }
            let rates = [96000.0, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
            let fi = Int(d[i + 2] >> 2) & 15, obj = Int(d[i + 2] >> 6) + 1
            let ch = Int(d[i + 2] & 1) << 2 | Int(d[i + 3] >> 6)
            let len = Int(d[i + 3] & 3) << 11 | Int(d[i + 4]) << 3 | Int(d[i + 5] >> 5)
            let head = d[i + 1] & 1 == 1 ? 7 : 9
            guard fi < rates.count, len > head else { return .bad }
            guard n >= len else { return .more }
            let c = ch == 0 ? 2 : ch, v = obj << 11 | fi << 7 | c << 3
            return .frame(Frame(head: head, length: len, seconds: 1024 / rates[fi], rate: rates[fi], channels: c == 7 ? 8 : c, codec: "A_AAC", priv: Data([UInt8(v >> 8), UInt8(v & 255)])))
        case .ac3:
            guard n >= 8 else { return .more }
            guard d[i] == 0x0B, d[i + 1] == 0x77 else { return .bad }
            let bsid = Int(d[i + 5] >> 3), fs = Int(d[i + 4] >> 6), chs = [2, 1, 2, 3, 3, 4, 4, 5]
            let rates = [48000.0, 44100, 32000]
            if bsid > 10 {
                guard bsid <= 16 else { return .bad }
                let len = ((Int(d[i + 2] & 7) << 8 | Int(d[i + 3])) + 1) * 2
                guard n >= len else { return .more }
                let half = Int(d[i + 4] >> 4) & 3
                let blocks = fs == 3 ? 6 : [1, 2, 3, 6][half], rate = fs == 3 ? [24000.0, 22050, 16000, 16000][half] : rates[fs]
                let c = chs[Int(d[i + 4] >> 1) & 7] + Int(d[i + 4] & 1)
                return .frame(Frame(length: len, seconds: Double(blocks * 256) / rate, rate: rate, channels: c, codec: "A_EAC3", joinPrevious: d[i + 2] >> 6 == 1))
            }
            let fc = Int(d[i + 4] & 63), br = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640]
            guard fs < 3, fc >> 1 < br.count else { return .bad }
            let b = br[fc >> 1], len = 2 * (fs == 0 ? b * 2 : fs == 2 ? b * 3 : b * 320 / 147 + fc & 1)
            guard n >= len else { return .more }
            let ac = Int(d[i + 6] >> 5)
            var pos = 3
            if ac & 1 == 1 && ac != 1 { pos += 2 }; if ac & 4 != 0 { pos += 2 }; if ac == 2 { pos += 2 }
            let lfe = Int((UInt16(d[i + 6]) << 8 | UInt16(d[i + 7])) >> UInt16(15 - pos)) & 1
            return .frame(Frame(length: len, seconds: 1536 / rates[fs], rate: rates[fs], channels: chs[ac] + lfe, codec: "A_AC3"))
        case .mpeg:
            guard n >= 4 else { return .more }
            guard d[i] == 0xFF, d[i + 1] & 0xE0 == 0xE0 else { return .bad }
            let ver = Int(d[i + 1] >> 3) & 3, lay = 4 - Int(d[i + 1] >> 1) & 3, bi = Int(d[i + 2] >> 4), si = Int(d[i + 2] >> 2) & 3
            guard ver != 1, lay < 4, bi > 0, bi < 15, si < 3 else { return .bad }
            let v1 = ver == 3
            let t: [Int] = lay == 1 ? (v1 ? [32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448] : [32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256])
                : !v1 ? [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
                : lay == 2 ? [32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384] : [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
            let rate = [44100, 48000, 32000][si] / (v1 ? 1 : ver == 2 ? 2 : 4), pad = Int(d[i + 2] >> 1) & 1, br = t[bi - 1] * 1000
            let spf = lay == 1 ? 384 : lay == 3 && !v1 ? 576 : 1152
            let len = lay == 1 ? (12 * br / rate + pad) * 4 : spf / 8 * br / rate + pad
            guard len > 4 else { return .bad }
            guard n >= len else { return .more }
            return .frame(Frame(length: len, seconds: Double(spf) / Double(rate), rate: Double(rate), channels: d[i + 3] >> 6 == 3 ? 1 : 2, codec: "A_MPEG/L\(lay)"))
        }
    }
}

final class TSDemuxer: MediaDemuxer {
    private let makeSource: () -> MKVByteSource
    private let r: MKVReader
    private(set) var info = MKVInfo()
    private(set) var extraSource: MKVByteSource?
    var wanted: Set<UInt64> = []

    /// 꾸러미 크기 (TS 188, M2TS 192 = 앞에 4바이트 더)
    private let unit: Int
    private var pre: Int { unit - 188 }
    private var buf = [UInt8](repeating: 0, count: 192)

    private final class Stream {
        enum Payload { case video(AnnexB), audio(AudioFramer.Kind), lpcm, none }
        var track = MKVTrack()
        var payload: Payload = .none
        var ready = false
        var coreOnly = false          // TrueHD 안에 같이 든 AC-3만 쓴다
        var pes: [UInt8] = []
        var inPES = false
        var pts: Int64?
        var carry: [UInt8] = []
        var nextT: Double?
        var held: (p: MKVPacket, field: (num: Int, bottom: Bool)?)?
        func clear() { pes = []; inPES = false; pts = nil; carry = []; nextT = nil; held = nil }
    }
    private var streams: [Int: Stream] = [:]
    private var order: [Int] = []
    private var pmtPIDs: Set<Int> = []
    private var sections: [Int: [UInt8]] = [:]
    private var hdmv = false
    private var scrambled = 0, seen = 0
    private var base: Int64?
    private var points: [(pos: Int64, time: Double)] = []
    private var lastPos: Int64 = 0
    private var keyGap = 1.0, lastKey: Double?
    private var probing = false
    private var firstTimes: [Double] = []

    init(reader: MKVReader, makeSource: @escaping () -> MKVByteSource, m2ts: Bool) {
        r = reader; self.makeSource = makeSource; unit = m2ts ? 192 : 188
        info.docType = m2ts ? "M2TS" : "TS"
        info.size = reader.src.size
    }

    // MARK: 열기

    func open() throws {
        r.startRecording()
        probing = true
        defer { probing = false }
        while r.pos < 24 << 20 {
            guard try step(nil) else { break }
            if order.isEmpty { continue }
            let v = order.compactMap { streams[$0] }.filter { $0.track.kind == .video }, a = order.compactMap { streams[$0] }.filter { $0.track.kind == .audio }
            let vOK = v.isEmpty || v.contains { $0.ready }, aOK = a.allSatisfy(\.ready)
            let span = (firstTimes.max() ?? 0) - (firstTimes.min() ?? 0)
            if vOK && aOK && (v.isEmpty || firstTimes.count >= 12) { break }
            if vOK && (span > 2 || r.pos > 8 << 20) { break }
        }
        guard !order.isEmpty else { throw MKVError.corrupt("TS 안에 프로그램 목록이 없음") }
        if scrambled > 20, scrambled > seen / 2 { throw MKVError.unsupported("암호화된 방송 녹화 파일이라 열 수 없어요") }
        // 화면 간격은 실제 시각 차이로 잰다
        let ts = Array(Set(firstTimes.map { ($0 * 90000).rounded() })).sorted()
        let gaps = zip(ts, ts.dropFirst()).map { ($1 - $0) / 90000 }.filter { $0 > 0.004 }.sorted()
        if !gaps.isEmpty { let g = gaps[gaps.count / 2]; for p in order where streams[p]!.track.kind == .video { streams[p]!.track.frameDuration = g } }
        info.tracks = order.compactMap { pid in
            guard let s = streams[pid] else { return nil }
            // 목록에만 있고 데이터가 없는 트랙은 뺀다
            if case .none = s.payload { return s.track }
            return s.ready ? s.track : nil
        }
        guard !info.tracks.isEmpty else { throw MKVError.corrupt("영상·소리 데이터를 찾지 못함") }
        points = [(0, 0)]
        r.rewindRecording()
        streams.values.forEach { $0.clear() }
        lastKey = nil
    }

    // MARK: 꾸러미 읽기

    /// 꾸러미 하나를 읽어 처리한다. out에 다 모인 조각을 담는다. 파일 끝이면 false
    private func step(_ out: ((UInt64, MKVPacket) -> Void)?) throws -> Bool {
        guard try readPacket() else {
            for p in order { if let s = streams[p] { flush(p, s, out); if let h = s.held { s.held = nil; out?(UInt64(p), h.p) } } }
            return false
        }
        process(out)
        return true
    }

    private func readPacket() throws -> Bool {
        do {
            lastPos = r.pos
            try r.read(into: &buf, unit)
            while buf[pre] != 0x47 {
                // 자리가 어긋남: 두 꾸러미 연속으로 맞는 곳을 다시 찾는다
                var tail = Array(buf[1..<unit])
                tail.append(try r.u8())
                for i in 0..<unit { buf[i] = tail[i] }
                lastPos += 1
            }
            return true
        } catch MKVError.eof { return false }
    }

    private func process(_ out: ((UInt64, MKVPacket) -> Void)?) {
        let o = pre
        guard buf[o + 1] & 0x80 == 0 else { return }     // 전송 오류 표시
        let pid = Int(buf[o + 1] & 0x1F) << 8 | Int(buf[o + 2]), start = buf[o + 1] & 0x40 != 0
        let afc = (buf[o + 3] >> 4) & 3
        guard afc & 1 == 1 else { return }
        var p = o + 4
        if afc == 3 { p += 1 + Int(buf[o + 4]) }
        guard p < unit else { return }
        if pid == 0 || pmtPIDs.contains(pid) { section(pid, start, p); return }
        guard let s = streams[pid] else { return }
        if case .none = s.payload { return }
        guard probing || wanted.contains(UInt64(pid)) else { return }
        seen += 1
        if buf[o + 3] & 0xC0 != 0 { scrambled += 1; return }
        if start {
            flush(pid, s, out)
            // PES 머리말
            guard p + 9 <= unit, buf[p] == 0, buf[p + 1] == 0, buf[p + 2] == 1 else { s.inPES = false; return }
            let f = buf[p + 7], hl = Int(buf[p + 8]), q = p + 9
            s.pts = nil
            if f & 0x80 != 0, q + 5 <= unit {
                s.pts = Int64(buf[q] >> 1 & 7) << 30 | Int64(buf[q + 1]) << 22 | Int64(buf[q + 2] >> 1) << 15 | Int64(buf[q + 3]) << 7 | Int64(buf[q + 4] >> 1)
            }
            s.inPES = true
            if s.coreOnly {
                // 확장 번호 0x76 = AC-3 부분
                var e = q + (f >> 6 == 3 ? 10 : f >> 6 == 2 ? 5 : 0), ext = 0
                if f & 0x20 != 0 { e += 6 }; if f & 0x10 != 0 { e += 3 }; if f & 8 != 0 { e += 1 }; if f & 4 != 0 { e += 1 }; if f & 2 != 0 { e += 2 }
                if f & 1 != 0, e < unit {
                    let g = buf[e]; e += 1
                    if g & 0x80 != 0 { e += 16 }; if g & 0x40 != 0, e < unit { e += 1 + Int(buf[e]) }; if g & 0x20 != 0 { e += 2 }; if g & 0x10 != 0 { e += 2 }
                    if g & 1 != 0, e + 1 < unit { ext = Int(buf[e + 1] & 0x7F) }
                }
                if ext != 0x76 { s.inPES = false; return }
            }
            p = q + hl
            guard p <= unit else { s.inPES = false; return }
        }
        guard s.inPES, p < unit else { return }
        s.pes.append(contentsOf: buf[p..<unit])
        if s.pes.count > 64 << 20 { s.clear() }
    }

    func time(_ pts: Int64) -> Double {
        guard let b = base else { return 0 }
        var d = (pts - b) & 0x1FFFFFFFF
        if d >= 1 << 32 { d -= 1 << 33 }
        return Double(d) / 90000
    }

    private func flush(_ pid: Int, _ s: Stream, _ out: ((UInt64, MKVPacket) -> Void)?) {
        guard s.inPES, !s.pes.isEmpty else { s.pes.removeAll(keepingCapacity: true); return }
        let d = s.pes, pts = s.pts
        s.pes = []; s.pes.reserveCapacity(d.count); s.inPES = false
        if let pts {
            if base == nil { base = pts } else if probing, time(pts) < 0, time(pts) > -10 { base = pts }
        }
        guard base != nil else { return }
        let id = UInt64(pid)
        switch s.payload {
        case .video(var an):
            let us = an.units(d)
            s.payload = .video(an)
            if !an.priv.isEmpty, !s.ready {
                s.ready = true
                s.track.priv = an.priv
                s.track.width = an.h264?.width ?? an.h265?.width ?? 0
                s.track.height = an.h264?.height ?? an.h265?.height ?? 0
                s.track.interlaced = an.h264.map { !$0.frameOnly } ?? false
            }
            guard s.ready else { return }
            if probing, let pts { firstTimes.append(time(pts)) }
            let fd = s.track.frameDuration
            var t = pts.map(time)
            for u in us {
                // 짝이 되는 두 번째 필드(비월 방송)는 앞 화면에 붙인다
                if let h = s.held {
                    if let a = h.field, let b = u.field, a.num == b.num, a.bottom != b.bottom || t == nil {
                        var p = h.p; p.data.append(u.data); s.held = nil
                        emit(id, p, out); if t != nil { t! += fd }
                        continue
                    }
                    if t == nil { s.held!.p.data.append(u.data); continue }
                    s.held = nil
                    emit(id, h.p, out)
                }
                guard let at = t else { continue }
                s.held = (MKVPacket(data: u.data, pts: at, duration: fd, key: u.key, newPriv: u.newPriv), u.field)
                t = at + fd
            }
        case .audio(let k):
            let c = s.carry.count, all = s.carry + d
            var i = 0, t = s.nextT, anchored = false
            var list: [MKVPacket] = []
            loop: while i < all.count {
                switch AudioFramer.parse(all, i, k) {
                case .more: break loop
                case .bad: i += 1
                case .frame(let f):
                    if i >= c, !anchored { anchored = true; if let pts { t = time(pts) } }
                    if !s.ready {
                        s.ready = true
                        s.track.codec = f.codec; s.track.priv = f.priv; s.track.sampleRate = f.rate; s.track.channels = f.channels; s.track.frameDuration = f.seconds
                    }
                    if f.joinPrevious, !list.isEmpty { list[list.count - 1].data.append(contentsOf: all[i..<(i + f.length)]) }
                    else if let at = t {
                        list.append(MKVPacket(data: Data(all[(i + f.head)..<(i + f.length)]), pts: at, duration: f.seconds, key: true))
                        t = at + f.seconds
                    }
                    i += f.length
                }
            }
            s.carry = i < all.count && all.count - i < 1 << 16 ? Array(all[i...]) : []
            s.nextT = t
            for p in list { emit(id, p, out) }
        case .lpcm:
            guard d.count > 4, let pts else { return }
            let rates: [Int: Double] = [1: 48000, 4: 96000, 5: 192000]
            let rate: Double = rates[Int(d[2] & 15)] ?? 0
            let ch = [0, 1, 0, 2, 3, 3, 4, 4, 5, 6, 7, 8, 0, 0, 0, 0][Int(d[2] >> 4)], bits = [0, 16, 24, 24][Int(d[3] >> 6)]
            guard ch > 0, rate > 0, bits > 0 else { return }
            let c = (ch + 1) & ~1
            if !s.ready { s.ready = true; s.track.sampleRate = rate; s.track.channels = c; s.track.bitDepth = bits }
            let n = (d.count - 4) / (c * bits / 8)
            emit(id, MKVPacket(data: Data(d[4..<(4 + n * c * bits / 8)]), pts: time(pts), duration: Double(n) / rate, key: true), out)
        case .none: break
        }
    }

    private func emit(_ id: UInt64, _ p: MKVPacket, _ out: ((UInt64, MKVPacket) -> Void)?) {
        if p.key, streams[Int(id)]?.track.kind == .video {
            if let k = lastKey, p.pts > k, p.pts - k < 30 { keyGap = max(keyGap, p.pts - k) }
            lastKey = p.pts
        }
        out?(id, p)
    }

    // MARK: 프로그램 목록

    private func section(_ pid: Int, _ start: Bool, _ at: Int) {
        var p = at
        if start {
            p += 1 + Int(buf[p])
            guard p < unit else { return }
            sections[pid] = Array(buf[p..<unit])
        } else { guard sections[pid] != nil else { return }; sections[pid]!.append(contentsOf: buf[p..<unit]) }
        guard let d = sections[pid], d.count > 3 else { return }
        let len = 3 + (Int(d[1] & 15) << 8 | Int(d[2]))
        guard d.count >= len, len >= 12 else { return }
        sections[pid] = nil
        if pid == 0, d[0] == 0 {
            var i = 8
            while i + 4 <= len - 4 {
                if Int(d[i]) << 8 | Int(d[i + 1]) != 0 { pmtPIDs.insert(Int(d[i + 2] & 0x1F) << 8 | Int(d[i + 3])) }
                i += 4
            }
        } else if d[0] == 2, order.isEmpty { pmt(d, len) }
    }

    private func pmt(_ d: [UInt8], _ len: Int) {
        let pl = Int(d[10] & 15) << 8 | Int(d[11])
        guard 12 + pl <= len else { return }
        if pl >= 6, Array(d[12..<(12 + pl)]).contains("HDMV") { hdmv = true }
        var i = 12 + pl
        var found: [(Int, Stream)] = []
        while i + 5 <= len - 4 {
            let type = d[i], pid = Int(d[i + 1] & 0x1F) << 8 | Int(d[i + 2]), el = Int(d[i + 3] & 15) << 8 | Int(d[i + 4])
            guard i + 5 + el <= len else { break }
            let desc = Array(d[(i + 5)..<(i + 5 + el)])
            i += 5 + el
            let s = Stream()
            s.track.number = UInt64(pid)
            s.track.language = "und"
            var q = 0, tags: Set<UInt8> = []
            while q + 2 <= desc.count {
                let n = Int(desc[q + 1]); tags.insert(desc[q])
                if desc[q] == 0x0A, n >= 3, q + 5 <= desc.count { s.track.language = String(decoding: desc[(q + 2)..<(q + 5)], as: UTF8.self) }
                q += 2 + n
            }
            func set(_ k: MKVTrack.Kind, _ c: String, _ p: Stream.Payload) { s.track.kind = k; s.track.codec = c; s.payload = p }
            switch type {
            case 0x1B: set(.video, "V_MPEG4/ISO/AVC", .video(AnnexB(hevc: false)))
            case 0x24: set(.video, "V_MPEGH/ISO/HEVC", .video(AnnexB(hevc: true)))
            case 0x01, 0x02: set(.video, "V_MPEG2", .none)
            case 0x10: set(.video, "V_MPEG4/ISO/ASP", .none)
            case 0xEA: set(.video, "VC-1", .none)
            case 0x0F: set(.audio, "A_AAC", .audio(.adts))
            case 0x11: set(.audio, "AAC (LATM)", .none)
            case 0x03, 0x04: set(.audio, "A_MPEG/L2", .audio(.mpeg))
            case 0x81, 0x84, 0x87, 0xA1: set(.audio, type == 0x81 ? "A_AC3" : "A_EAC3", .audio(.ac3))
            case 0x83 where hdmv: set(.audio, "A_AC3", .audio(.ac3)); s.coreOnly = true; s.track.name = "TrueHD에 같이 든 AC-3"
            case 0x80 where hdmv: set(.audio, "A_PCM/INT/BIG/BD", .lpcm)
            case 0x82, 0x85, 0x86, 0x8A: set(.audio, "A_DTS", .none)
            case 0x90 where hdmv: set(.subtitle, "S_HDMV/PGS", .none)
            case 0x06:
                if desc.contains("HEVC") { set(.video, "V_MPEGH/ISO/HEVC", .video(AnnexB(hevc: true))) }
                else if tags.contains(0x6A) || desc.contains("AC-3") { set(.audio, "A_AC3", .audio(.ac3)) }
                else if tags.contains(0x7A) || desc.contains("EAC3") { set(.audio, "A_EAC3", .audio(.ac3)) }
                else if tags.contains(0x7B) || desc.contains("DTS") { set(.audio, "A_DTS", .none) }
                else if desc.contains("Opus") { set(.audio, "Opus (TS)", .none) }
                else { continue }
            default: continue
            }
            found.append((pid, s))
        }
        // 첫 화면·소리가 있는 프로그램 하나만
        guard found.contains(where: { $0.1.track.kind == .video || $0.1.track.kind == .audio }) else { return }
        for (pid, s) in found where streams[pid] == nil { streams[pid] = s; order.append(pid) }
    }

    // MARK: 꺼내기·이동

    func next() throws -> [(track: UInt64, packet: MKVPacket)]? {
        var got: [(track: UInt64, packet: MKVPacket)] = []
        while got.isEmpty {
            if try !step({ got.append(($0, $1)) }) { return got.isEmpty ? nil : got }
        }
        return got
    }

    func retryElement() { r.reopen(at: lastPos) }
    func loadCues() {}

    private func mainPID() -> Int? { order.first { streams[$0]?.track.kind == .video && streams[$0]?.ready == true } ?? order.first { streams[$0]?.ready == true } }

    /// 파일 끝부분에서 마지막 시각을 찾는다
    func findDuration() {
        guard info.duration <= 0, info.size > 0, base != nil else { return }
        let s = makeSource()
        extraSource = s
        defer { s.close(); extraSource = nil }
        for back in [Int64(3) << 20, 24 << 20] {
            let at = max(0, (info.size - back) / Int64(unit) * Int64(unit))
            let q = MKVReader(s, at: at)
            var b = [UInt8](repeating: 0, count: 192), last = 0.0
            do {
                while true {
                    try q.read(into: &b, unit)
                    while b[pre] != 0x47 { var t = Array(b[1..<unit]); t.append(try q.u8()); for i in 0..<unit { b[i] = t[i] } }
                    if let t = headPTS(b, pid: nil) { last = max(last, t) }
                }
            } catch { }
            if last > 0 { info.duration = last + max(0.03, streams[mainPID() ?? -1]?.track.frameDuration ?? 0); points.append((info.size, info.duration)); return }
            if at == 0 { return }
        }
    }

    /// 이 꾸러미가 조각의 시작이면 그 시각
    private func headPTS(_ b: [UInt8], pid want: Int?) -> Double? {
        let o = pre
        guard b[o + 1] & 0xC0 == 0x40, b[o + 3] & 0xD0 == 0x10 else { return nil }
        let pid = Int(b[o + 1] & 0x1F) << 8 | Int(b[o + 2])
        guard want.map({ $0 == pid }) ?? (streams[pid]?.ready == true) else { return nil }
        var p = o + 4
        if b[o + 3] & 0x20 != 0 { p += 1 + Int(b[o + 4]) }
        guard p + 14 <= unit, b[p] == 0, b[p + 1] == 0, b[p + 2] == 1, b[p + 7] & 0x80 != 0 else { return nil }
        let q = p + 9
        return time(Int64(b[q] >> 1 & 7) << 30 | Int64(b[q + 1]) << 22 | Int64(b[q + 2] >> 1) << 15 | Int64(b[q + 3]) << 7 | Int64(b[q + 4] >> 1))
    }

    /// 색인이 없으므로 크기 비율로 자리를 짚고, 거기 적힌 시각을 보고 고쳐 간다. 한 번 짚은 곳은 기억해서 갈수록 정확해진다
    func seek(to t: Double) throws {
        streams.values.forEach { $0.clear() }
        lastKey = nil
        if t <= 0.05 { r.seek(to: 0); return }
        findDuration()
        guard info.duration > 0, let pid = mainPID() else { r.seek(to: 0); return }
        let want = max(0, min(t, info.duration) - max(1.2, keyGap * 1.15))
        if want <= 0.3 { r.seek(to: 0); return }
        var best: Int64 = 0, bestT = 0.0
        for _ in 0..<5 {
            let ps = points.sorted { $0.pos < $1.pos }
            let lo = ps.last { $0.time <= want } ?? (0, 0), hi = ps.first { $0.time > want && $0.pos > lo.pos } ?? (info.size, max(info.duration, want + 1))
            if want - lo.time < 3, lo.pos > 0 { best = lo.pos; bestT = lo.time; break }
            let f = (want - 0.7 - lo.time) / max(0.1, hi.time - lo.time)
            let g = (lo.pos + Int64(Double(hi.pos - lo.pos) * max(0.01, min(0.99, f)))) / Int64(unit) * Int64(unit)
            if hi.pos - lo.pos < 1 << 20 { best = lo.pos; bestT = lo.time; break }
            r.seek(to: g)
            var found: Double?
            let limit = r.pos + (16 << 20)
            while r.pos < limit, try readPacket() { if let x = headPTS(buf, pid: pid) { found = x; break } }
            guard let x = found else { break }
            points.append((lastPos, x))
            if x <= want { best = lastPos; bestT = x; if want - x < 4 { r.seek(to: lastPos); return } }
        }
        _ = bestT
        r.seek(to: best)
    }
}

extension Array where Element == UInt8 {
    func contains(_ s: String) -> Bool {
        let k = Array(s.utf8)
        guard count >= k.count else { return false }
        for i in 0...(count - k.count) where self[i] == k[0] && Array(self[i..<(i + k.count)]) == k { return true }
        return false
    }
}
