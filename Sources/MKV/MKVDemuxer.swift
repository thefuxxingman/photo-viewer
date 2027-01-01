import Foundation

// MKV(Matroska)·WebM 상자를 여는 부분. 영상·소리 조각을 압축된 그대로, 시간표와 함께 꺼낸다.
// (화면·소리·네트워크와 상관없는 순수 해석기라 맥에서 따로 시험할 수 있다: Tests/mkvtest)

enum MKVError: LocalizedError {
    /// 확장자만 MKV이고 실제로는 다른 형식 (mp4면 기본 재생기로 틀 수 있다)
    case other(String)
    case notMatroska, eof, interrupted, corrupt(String), unsupported(String)
    var errorDescription: String? {
        switch self {
        case .other(let s): "확장자는 MKV지만 실제로는 \(s) 파일이에요"
        case .notMatroska: "MKV 파일이 아니거나 앞부분이 깨졌어요"
        case .eof: "파일 끝"
        case .interrupted: "중단됨"
        case .corrupt(let s): "파일 구조를 읽지 못했어요 (\(s))"
        case .unsupported(let s): s
        }
    }
}

/// 파일을 앞에서부터 조각조각 읽어 주는 것 (FTP 또는 시험용 로컬 파일)
protocol MKVByteSource: AnyObject {
    /// 전체 크기 (모르면 0)
    var size: Int64 { get }
    /// 이 자리부터 다시 읽기 시작
    func open(at pos: Int64)
    /// 다음 조각. 파일 끝이면 nil. 기다리는 중에 interrupt()가 불리면 .interrupted
    func nextChunk() throws -> [UInt8]?
    func interrupt()
    func clearInterrupt()
    func close()
}

struct MKVPacket {
    var data: Data
    var pts: Double
    var duration: Double
    var key: Bool
    /// 여기서부터 영상 설정(해상도 등)이 바뀜 (방송 녹화에서 광고가 끼는 등)
    var newPriv: Data? = nil
}

struct MKVTrack {
    enum Kind { case video, audio, subtitle, other }
    var number: UInt64 = 0
    var kind: Kind = .other
    var codec = ""
    var priv = Data()
    var isDefault = true
    var forced = false
    var language = "eng"
    var name = ""
    /// 한 조각의 길이(초). 모르면 0
    var frameDuration: Double = 0
    var codecDelay: Double = 0
    // 영상
    var interlaced = false
    var width = 0, height = 0, displayWidth = 0, displayHeight = 0, displayUnit = 0
    var primaries = 0, transfer = 0, matrix = 0, range = 0
    // 소리
    var sampleRate: Double = 8000, outputRate: Double = 0
    var channels = 1, bitDepth = 0
    /// 조각마다 앞에서 떼어 둔 바이트 (header stripping)
    var stripped = Data()
    /// 조각마다 zlib로 압축돼 있음
    var zlib = false
    /// 풀 수 없는 압축·암호화가 걸려 있음
    var encodingIssue: String?
}

struct MKVInfo {
    var title = ""
    var duration: Double = 0
    var tracks: [MKVTrack] = []
    var docType = "matroska"
    var size: Int64 = 0
}

/// 조각(chunk)을 이어서 바이트 단위로 읽는다
final class MKVReader {
    let src: MKVByteSource
    private(set) var pos: Int64 = 0
    private var cur: [UInt8] = []
    private var ci = 0
    /// 이만큼까지는 건너뛸 때 새로 접속하지 않고 읽어서 버린다
    private let nearSkip: Int64 = 1_500_000

    init(_ src: MKVByteSource, at p: Int64 = 0) { self.src = src; pos = p; src.open(at: p) }

    // 앞부분을 살펴본 뒤 다시 접속하지 않고 처음으로 돌아가려고, 읽은 조각을 잠깐 모아 둔다
    private var record: [[UInt8]]?
    private var recordPos: Int64 = 0
    private var replay: [[UInt8]] = []
    func startRecording() { record = cur.isEmpty ? [] : [cur]; recordPos = pos - Int64(ci) }
    func rewindRecording() {
        guard let rec = record else { return }
        replay = rec; record = nil; cur = []; ci = 0; pos = recordPos
    }

    private func fill() throws {
        if !replay.isEmpty { cur = replay.removeFirst(); ci = 0; return }
        guard let d = try src.nextChunk() else { throw MKVError.eof }
        cur = d; ci = 0
        record?.append(d)
    }

    /// 정해진 크기만큼 buf에 바로 읽기 (작은 꾸러미를 많이 읽을 때)
    func read(into buf: inout [UInt8], _ n: Int) throws {
        var k = 0
        while k < n {
            while ci >= cur.count { try fill() }
            let m = min(n - k, cur.count - ci)
            for i in 0..<m { buf[k + i] = cur[ci + i] }
            k += m; ci += m; pos += Int64(m)
        }
    }

    func u8() throws -> UInt8 {
        while ci >= cur.count { try fill() }
        let b = cur[ci]
        ci += 1; pos += 1
        return b
    }

    func read(_ n: Int) throws -> Data {
        var out = Data(capacity: n)
        var left = n
        while left > 0 {
            while ci >= cur.count { try fill() }
            let k = min(left, cur.count - ci)
            cur.withUnsafeBufferPointer { out.append($0.baseAddress! + ci, count: k) }
            ci += k; pos += Int64(k); left -= k
        }
        return out
    }

    func skip(_ n: Int64) throws {
        guard n > 0 else { return }
        if n > nearSkip, n > Int64(cur.count - ci), record == nil, replay.isEmpty { seek(to: pos + n); return }
        var left = n
        while left > 0 {
            while ci >= cur.count { try fill() }
            let k = min(left, Int64(cur.count - ci))
            ci += Int(k); pos += k; left -= k
        }
    }

    /// 접속부터 새로
    func reopen(at p: Int64) { src.open(at: p); replay = []; record = nil; cur = []; ci = 0; pos = p }

    func seek(to p: Int64) {
        // 지금 조각 안이면 그냥 자리만 옮긴다
        let lo = pos - Int64(ci), hi = lo + Int64(cur.count)
        if p >= lo && p < hi { ci = Int(p - lo); pos = p; return }
        reopen(at: p)
    }

    // MARK: EBML

    /// 이름표 (표시 비트 포함)
    func elementID() throws -> UInt32 {
        let b = try u8()
        let len: Int = b >= 0x80 ? 1 : b >= 0x40 ? 2 : b >= 0x20 ? 3 : b >= 0x10 ? 4 : 0
        guard len > 0 else { throw MKVError.corrupt("이름표") }
        var v = UInt32(b)
        for _ in 1..<max(1, len) where len > 1 { v = v << 8 | UInt32(try u8()) }
        return v
    }

    /// 크기 (-1 = 정해지지 않음)
    func elementSize() throws -> Int64 {
        let b = try u8()
        guard b != 0 else { throw MKVError.corrupt("크기") }
        let len = b.leadingZeroBitCount + 1
        var v = Int64(b) & (Int64(1) << (8 - len) - 1)
        var allOnes = v == Int64(1) << (8 - len) - 1
        for _ in 1..<max(1, len) where len > 1 {
            let c = try u8()
            if c != 0xFF { allOnes = false }
            v = v << 8 | Int64(c)
        }
        return allOnes ? -1 : v
    }
}

/// 메모리에 올린 덩어리 안을 훑는다
struct EBML {
    let d: [UInt8]
    var p: Int
    let end: Int
    init(_ data: Data) { d = [UInt8](data); p = 0; end = d.count }
    private init(_ d: [UInt8], _ p: Int, _ end: Int) { self.d = d; self.p = p; self.end = end }

    struct Element {
        let id: UInt32
        let start: Int
        let end: Int
    }

    mutating func next() -> Element? {
        guard p < end else { return nil }
        let b = d[p]
        let il = b >= 0x80 ? 1 : b >= 0x40 ? 2 : b >= 0x20 ? 3 : b >= 0x10 ? 4 : 0
        guard il > 0, p + il < end else { return nil }
        var id: UInt32 = 0
        for i in 0..<il { id = id << 8 | UInt32(d[p + i]) }
        p += il
        guard let size = Self.vint(d, &p, end) else { return nil }
        let e = size < 0 ? end : min(end, p + Int(min(size, Int64(end - p))))
        defer { p = e }
        return Element(id: id, start: p, end: e)
    }

    /// 크기 숫자 (-1 = 정해지지 않음)
    static func vint(_ d: [UInt8], _ p: inout Int, _ end: Int) -> Int64? {
        guard p < end, d[p] != 0 else { return nil }
        let len = d[p].leadingZeroBitCount + 1
        guard p + len <= end else { return nil }
        let mask = Int64(1) << (8 - len) - 1
        var v = Int64(d[p]) & mask
        var ones = v == mask
        for i in 1..<max(1, len) where len > 1 { if d[p + i] != 0xFF { ones = false }; v = v << 8 | Int64(d[p + i]) }
        p += len
        return ones ? -1 : v
    }

    func children(_ e: Element) -> EBML { EBML(d, e.start, e.end) }
    func uint(_ e: Element) -> UInt64 {
        var v: UInt64 = 0
        for i in e.start..<min(e.end, e.start + 8) { v = v << 8 | UInt64(d[i]) }
        return v
    }
    func float(_ e: Element) -> Double {
        switch e.end - e.start {
        case 4: return Double(Float(bitPattern: UInt32(truncatingIfNeeded: uint(e))))
        case 8: return Double(bitPattern: uint(e))
        default: return 0
        }
    }
    func bytes(_ e: Element) -> Data { Data(d[e.start..<e.end]) }
    func string(_ e: Element) -> String {
        String(decoding: d[e.start..<e.end].prefix { $0 != 0 }, as: UTF8.self)
    }
}

final class MKVDemuxer: MediaDemuxer {
    private let makeSource: () -> MKVByteSource
    private let r: MKVReader
    private(set) var info = MKVInfo()

    private var scale: Double = 1_000_000 / 1e9    // 시간 단위(초)
    private var segStart: Int64 = 0
    private var firstCluster: Int64 = 0
    private var clusterTime: Double = 0
    private var cuesAt: Int64?
    private var moreSeekHead: Int64?

    struct Cue { let time: Double; let pos: Int64 }
    private(set) var cues: [Cue] = []
    private(set) var cuesTried = false

    /// 꺼낼 트랙 번호 (나머지는 건너뜀)
    var wanted: Set<UInt64> = []
    private var trackMap: [UInt64: MKVTrack] = [:]

    init(reader: MKVReader, makeSource: @escaping () -> MKVByteSource) { self.makeSource = makeSource; r = reader }
    convenience init(makeSource: @escaping () -> MKVByteSource) { self.init(reader: MKVReader(makeSource()), makeSource: makeSource) }

    // MARK: 앞부분 읽기

    /// 첫 영상 덩어리 바로 앞까지 읽어 트랙·길이를 알아낸다
    func open() throws {
        info.size = r.src.size
        try findHeader()
        let hs = try r.elementSize()
        guard hs >= 0, hs < 1 << 20 else { throw MKVError.notMatroska }
        var h = EBML(try r.read(Int(hs)))
        while let e = h.next() { if e.id == 0x4282 { info.docType = h.string(e) } }
        // Segment (앞에 Void가 낄 수 있음)
        while true {
            let id = try r.elementID(), sz = try r.elementSize()
            if id == 0x18538067 { break }
            guard sz >= 0 else { throw MKVError.corrupt("Segment 없음") }
            try r.skip(sz)
        }
        segStart = r.pos
        while true {
            let at = r.pos
            let id = try r.elementID(), sz = try r.elementSize()
            switch id {
            case 0x1F43B675:   // Cluster: 여기부터 영상·소리
                // 트랙 정보가 영상 뒤에 적힌 파일: 목차에 적힌 자리에서 따로 읽는다
                if info.tracks.isEmpty { loadLateHeaders() }
                guard !info.tracks.isEmpty else { throw MKVError.corrupt("트랙 정보 없음") }
                firstCluster = at
                r.seek(to: at)
                return
            case 0x114D9B74: parseSeekHead(try body(sz))
            case 0x1549A966: parseInfo(try body(sz))
            case 0x1654AE6B: parseTracks(try body(sz))
            case 0x1C53BB6B: parseCues(try body(sz)); cuesTried = true
            default:
                guard sz >= 0 else { throw MKVError.corrupt("크기를 모르는 항목") }
                try r.skip(sz)
            }
        }
    }

    /// 맨 앞 이름표를 찾는다. MKV가 아니면 무엇인지 알려 준다
    private func findHeader() throws {
        let h: [UInt8]
        do { h = [UInt8](try r.read(16)) } catch MKVError.eof { throw MKVError.corrupt("파일이 비어 있음") }
        if h[0] == 0x1A, h[1] == 0x45, h[2] == 0xDF, h[3] == 0xA3 { r.seek(to: 4); return }
        let four = String(decoding: h[4..<8], as: UTF8.self)
        if ["ftyp", "moov", "mdat", "free", "skip", "wide"].contains(four) { throw MKVError.other("MP4") }
        if h.starts(with: Array("RIFF".utf8)) { throw MKVError.other("AVI") }
        if h.starts(with: Array("FLV".utf8)) { throw MKVError.other("FLV") }
        if h.starts(with: [0x30, 0x26, 0xB2, 0x75]) { throw MKVError.other("WMV") }
        if h.starts(with: [0, 0, 1, 0xBA]) { throw MKVError.other("MPEG") }
        if h.starts(with: Array("ID3".utf8)) { throw MKVError.other("소리") }
        // 앞에 다른 데이터가 붙은 파일: 조금 뒤까지 찾아본다
        let more = [UInt8]((try? r.read(1024)) ?? Data())
        let all = h + more
        if all.count > 400, all[0] == 0x47, all[188] == 0x47, all[376] == 0x47 { throw MKVError.other("TS") }
        if all.count > 400, all[4] == 0x47, all[196] == 0x47, all[388] == 0x47 { throw MKVError.other("M2TS") }
        // 소리 프레임만 이어진 파일: 앞의 두 프레임이 맞아떨어질 때만
        for k in [AudioFramer.Kind.adts, .ac3, .mpeg] {
            if case .frame(let f) = AudioFramer.parse(all, 0, k), f.length + 8 <= all.count, case let g = AudioFramer.parse(all, f.length, k) {
                if case .bad = g { continue }
                throw MKVError.other("소리")
            }
        }
        r.seek(to: 0)
        var w: UInt32 = 0
        for _ in 0..<(4 << 20) {
            guard let b = try? r.u8() else { break }
            w = w << 8 | UInt32(b)
            if w == 0x1A45DFA3 { return }
        }
        throw MKVError.corrupt("시작 표시 없음: " + h.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " "))
    }

    private var tracksAt: Int64?, infoAt: Int64?
    private func loadLateHeaders() {
        for (at, id) in [(infoAt, UInt32(0x1549A966)), (tracksAt, UInt32(0x1654AE6B))] {
            guard let at else { continue }
            let s = makeSource()
            extraSource = s
            defer { s.close(); extraSource = nil }
            let q = MKVReader(s, at: at)
            guard (try? q.elementID()) == id, let n = try? q.elementSize(), n > 0, n <= 64 << 20, let d = try? q.read(Int(n)) else { continue }
            if id == 0x1654AE6B { parseTracks(d) } else if rawDuration == 0 { parseInfo(d) }
        }
    }

    private func body(_ n: Int64) throws -> Data {
        guard n >= 0, n <= 64 << 20 else { throw MKVError.corrupt("항목이 너무 큼") }
        return try r.read(Int(n))
    }

    private func parseSeekHead(_ d: Data) {
        var b = EBML(d)
        while let e = b.next() {
            guard e.id == 0x4DBB else { continue }
            var c = b.children(e), id: UInt64 = 0, pos: Int64?
            while let f = c.next() {
                if f.id == 0x53AB { id = c.uint(f) } else if f.id == 0x53AC { pos = Int64(clamping: c.uint(f)) }
            }
            guard let pos else { continue }
            if id == 0x1C53BB6B { cuesAt = segStart + pos }
            if id == 0x114D9B74 { moreSeekHead = segStart + pos }
            if id == 0x1654AE6B { tracksAt = segStart + pos }
            if id == 0x1549A966 { infoAt = segStart + pos }
        }
    }

    private var rawDuration: Double = 0
    private func parseInfo(_ d: Data) {
        var b = EBML(d)
        while let e = b.next() {
            switch e.id {
            case 0x2AD7B1: scale = Double(b.uint(e)) / 1e9
            case 0x4489: rawDuration = b.float(e)
            case 0x7BA9: info.title = b.string(e)
            default: break
            }
        }
        if rawDuration.isFinite, rawDuration > 0 { info.duration = rawDuration * scale }
    }

    private func parseTracks(_ d: Data) {
        var b = EBML(d)
        while let e = b.next() {
            guard e.id == 0xAE else { continue }
            var c = b.children(e), t = MKVTrack()
            while let f = c.next() {
                switch f.id {
                case 0xD7: t.number = c.uint(f)
                case 0x83: t.kind = switch c.uint(f) { case 1: .video; case 2: .audio; case 17: .subtitle; default: .other }
                case 0x86: t.codec = c.string(f)
                case 0x63A2: t.priv = c.bytes(f)
                case 0x88: t.isDefault = c.uint(f) != 0
                case 0x55AA: t.forced = c.uint(f) != 0
                case 0x22B59C: t.language = c.string(f)
                case 0x22B59D: t.language = c.string(f)
                case 0x536E: t.name = c.string(f)
                case 0x23E383: t.frameDuration = Double(c.uint(f)) / 1e9
                case 0x56AA: t.codecDelay = Double(c.uint(f)) / 1e9
                case 0xE0:
                    var v = c.children(f)
                    while let g = v.next() {
                        switch g.id {
                        case 0xB0: t.width = Int(clamping: v.uint(g))
                        case 0xBA: t.height = Int(clamping: v.uint(g))
                        case 0x54B0: t.displayWidth = Int(clamping: v.uint(g))
                        case 0x54BA: t.displayHeight = Int(clamping: v.uint(g))
                        case 0x54B2: t.displayUnit = Int(clamping: v.uint(g))
                        case 0x55B0:
                            var k = v.children(g)
                            while let q = k.next() {
                                switch q.id {
                                case 0x55B1: t.matrix = Int(clamping: k.uint(q))
                                case 0x55B9: t.range = Int(clamping: k.uint(q))
                                case 0x55BA: t.transfer = Int(clamping: k.uint(q))
                                case 0x55BB: t.primaries = Int(clamping: k.uint(q))
                                default: break
                                }
                            }
                        default: break
                        }
                    }
                case 0xE1:
                    var a = c.children(f)
                    while let g = a.next() {
                        switch g.id {
                        case 0xB5: t.sampleRate = a.float(g)
                        case 0x78B5: t.outputRate = a.float(g)
                        case 0x9F: t.channels = Int(clamping: a.uint(g))
                        case 0x6264: t.bitDepth = Int(clamping: a.uint(g))
                        default: break
                        }
                    }
                case 0x6D80:
                    var encs = c.children(f)
                    while let g = encs.next() {
                        guard g.id == 0x6240 else { continue }
                        var x = encs.children(g)
                        while let k = x.next() {
                            if k.id == 0x5035 { t.encodingIssue = "암호화된 트랙" }
                            if k.id == 0x5034 {
                                var z = x.children(k), algo: UInt64 = 0, set = Data()
                                while let q = z.next() {
                                    if q.id == 0x4254 { algo = z.uint(q) } else if q.id == 0x4255 { set = z.bytes(q) }
                                }
                                if algo == 3 { t.stripped = set } else if algo == 0 { t.zlib = true } else { t.encodingIssue = "압축된 트랙(방식 \(algo))" }
                            }
                        }
                    }
                default: break
                }
            }
            guard t.number > 0 else { continue }
            // 조각 길이가 안 적힌 소리 트랙: 코덱마다 정해진 길이로 (묶음을 풀 때 시간을 나누려고)
            if t.kind == .audio, t.frameDuration == 0, t.sampleRate > 0 {
                if t.codec.hasPrefix("A_AAC") { t.frameDuration = 1024 / t.sampleRate }
                else if t.codec.hasPrefix("A_MPEG") { t.frameDuration = (t.sampleRate < 32000 ? 576 : 1152) / t.sampleRate }
                else if t.codec.hasPrefix("A_AC3") || t.codec.hasPrefix("A_EAC3") { t.frameDuration = 1536 / t.sampleRate }
                else if t.codec == "A_OPUS" { t.frameDuration = 0.02 }
            }
            info.tracks.append(t)
            trackMap[t.number] = t
        }
    }

    // MARK: 색인

    /// 탐색용 색인을 읽는다 (보통 파일 맨 뒤에 있어서 따로 접속). 없으면 빈 채로
    func loadCues() {
        guard !cuesTried else { return }
        cuesTried = true
        let s = makeSource()
        defer { s.close() }
        extraSource = s
        defer { extraSource = nil }
        do {
            if cuesAt == nil, let m = moreSeekHead {
                let q = MKVReader(s, at: m)
                if try q.elementID() == 0x114D9B74 { parseSeekHead(try q.read(Int(min(1 << 20, max(0, try q.elementSize()))))) }
            }
            guard let at = cuesAt, info.size == 0 || at < info.size else { return }
            let q = MKVReader(s, at: at)
            guard try q.elementID() == 0x1C53BB6B else { return }
            let n = try q.elementSize()
            guard n > 0, n <= 64 << 20 else { return }
            parseCues(try q.read(Int(n)))
        } catch { }
    }

    /// 길이가 안 적힌 파일(녹화본 등): 파일 끝부분의 마지막 조각 시각으로 알아낸다
    func findDuration() {
        guard info.duration <= 0, info.size > 0 else { return }
        let s = makeSource()
        defer { s.close(); extraSource = nil }
        extraSource = s
        let q = MKVReader(s, at: max(firstCluster, info.size - (8 << 20)))
        var w: UInt32 = 0, last = 0.0, inside = false, base = 0.0
        do {
            while true {
                if !inside {
                    w = w << 8 | UInt32(try q.u8())
                    if w == 0x1F43B675 { _ = try q.elementSize(); inside = true; w = 0; base = 0 }
                    continue
                }
                guard let id = try? q.elementID(), let n = try? q.elementSize() else { inside = false; if q.pos >= info.size { break }; continue }
                if id == 0x1F43B675 { base = 0; continue }
                if id == 0xE7, n > 0, n <= 8 {
                    base = Double(try q.read(Int(n)).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) * scale
                    last = max(last, base)
                } else if (id == 0xA3 || id == 0xA0), n > 16 {
                    var d = [UInt8](try q.read(16)), left = n - 16
                    if id == 0xA0, d[0] == 0xA1 { var p = 1; _ = EBML.vint(d, &p, d.count); d = Array(d[min(p, 12)...]) }
                    var p = 0
                    if EBML.vint(d, &p, d.count) != nil, p + 2 <= d.count {
                        last = max(last, base + Double(Int16(bitPattern: UInt16(d[p]) << 8 | UInt16(d[p + 1]))) * scale)
                    }
                    if left < 0 { left = 0 }
                    try q.skip(left)
                } else if n >= 0, n < 1 << 28 { try q.skip(n) } else { inside = false }
            }
        } catch { }
        if last > 0 { info.duration = last + 0.04 }
    }
    /// 색인을 받는 중인 접속 (닫을 때 같이 끊으려고)
    private(set) var extraSource: MKVByteSource?

    private func parseCues(_ d: Data) {
        var all: [(Cue, UInt64)] = []
        var b = EBML(d)
        while let e = b.next() {
            guard e.id == 0xBB else { continue }
            var c = b.children(e), time: Double = 0
            while let f = c.next() {
                if f.id == 0xB3 { time = Double(c.uint(f)) * scale }
                if f.id == 0xB7 {
                    var t = c.children(f), tr: UInt64 = 0, pos: Int64?
                    while let g = t.next() {
                        if g.id == 0xF7 { tr = t.uint(g) } else if g.id == 0xF1 { pos = Int64(clamping: t.uint(g)) }
                    }
                    if let pos { all.append((Cue(time: time, pos: segStart + pos), tr)) }
                }
            }
        }
        let v = Set(info.tracks.filter { $0.kind == .video }.map(\.number))
        let mine = all.filter { v.contains($0.1) }
        cues = (mine.isEmpty ? all : mine).map(\.0).sorted { $0.time < $1.time }
    }

    // MARK: 이동

    /// t초를 보여 주는 데 필요한 자리(바로 앞 키 화면이 든 덩어리)로 옮긴다
    func seek(to t: Double) throws {
        clusterTime = 0
        if t <= 0.05 { r.seek(to: firstCluster); return }
        loadCues()
        if !cues.isEmpty {
            var lo = 0, hi = cues.count
            while lo < hi { let m = (lo + hi) / 2; if cues[m].time <= t + 0.001 { lo = m + 1 } else { hi = m } }
            r.seek(to: lo == 0 ? firstCluster : cues[lo - 1].pos)
            return
        }
        findDuration()
        try seekByGuess(t)
    }

    /// 색인이 없는 파일: 크기 비율로 자리를 어림잡고, 덩어리 시간을 읽어 좁혀 간다
    private func seekByGuess(_ t: Double) throws {
        guard info.size > 0, info.duration > 0 else { r.seek(to: firstCluster); return }
        var lo = firstCluster, loT = 0.0
        var hi = info.size, hiT = info.duration
        var best = firstCluster
        for _ in 0..<5 {
            guard hiT - loT > 1, hi - lo > 2 << 20 else { break }
            // 키 화면이 목표보다 앞에 있어야 해서 조금 앞을 노린다
            let f = max(0, min(1, (t - 3 - loT) / (hiT - loT)))
            let g = lo + Int64(Double(hi - lo) * f)
            guard g > lo + 65536, let c = try findCluster(from: g) else { break }
            if c.time <= t - 2 { best = c.pos; lo = c.pos; loT = c.time; if t - c.time < 12 { break } }
            else { hi = g; hiT = c.time }
        }
        r.seek(to: best)
    }

    private func findCluster(from p: Int64) throws -> (pos: Int64, time: Double)? {
        r.seek(to: p)
        var w: UInt32 = 0
        do {
            for _ in 0..<(24 << 20) {
                w = w << 8 | UInt32(try r.u8())
                guard w == 0x1F43B675 else { continue }
                let at = r.pos - 4
                guard (try? r.elementSize()) != nil else { continue }
                // 덩어리 안 첫머리에서 시간 찾기
                for _ in 0..<4 {
                    guard let id = try? r.elementID(), let n = try? r.elementSize(), n >= 0, n < 64 else { break }
                    let d = try r.read(Int(n))
                    if id == 0xE7 { return (at, Double(d.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) * scale) }
                }
            }
        } catch MKVError.eof { }
        return nil
    }

    // MARK: 조각 꺼내기

    private var elementStart: Int64 = 0
    /// 읽다가 연결이 끊긴 뒤: 읽던 조각의 처음으로 돌아간다
    func retryElement() { r.reopen(at: elementStart) }

    /// 다음 조각들 (원하는 트랙만). 파일 끝이면 nil
    func next() throws -> [(track: UInt64, packet: MKVPacket)]? {
        do {
            while true {
                let id: UInt32, sz: Int64
                elementStart = r.pos
                do { id = try r.elementID(); sz = try r.elementSize() }
                catch MKVError.corrupt { try resync(); continue }
                switch id {
                case 0x1F43B675, 0x18538067: clusterTime = 0      // Cluster / 이어 붙인 Segment: 안으로
                case 0xE7:
                    let d = try body(min(sz, 8))
                    clusterTime = Double(d.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) * scale
                case 0xA3:
                    if let p = try readBlock(sz, group: nil), !p.isEmpty { return p }
                case 0xA0:
                    if let p = try readGroup(sz), !p.isEmpty { return p }
                default:
                    guard sz >= 0, info.size == 0 || r.pos + sz <= info.size else { try resync(); continue }
                    try r.skip(sz)
                }
            }
        } catch MKVError.eof { return nil }
    }

    /// 깨진 곳: 다음 덩어리를 찾아 이어 간다
    private func resync() throws {
        var w: UInt32 = 0
        while true {
            w = w << 8 | UInt32(try r.u8())
            if w == 0x1F43B675 { _ = try? r.elementSize(); clusterTime = 0; return }
        }
    }

    /// zlib 풀기 (앞 2바이트 머리말을 떼고 푼다)
    static func inflate(_ d: Data) -> Data? {
        guard d.count > 6 else { return nil }
        return try? (d.dropFirst(2) as NSData).decompressed(using: .zlib) as Data
    }

    private struct Group { var key: Bool; var duration: Double? }

    private func readGroup(_ sz: Int64) throws -> [(track: UInt64, packet: MKVPacket)]? {
        guard sz >= 0, sz < 256 << 20 else { try resync(); return nil }
        let d = try r.read(Int(sz))
        var b = EBML(d), block: EBML.Element?, g = Group(key: true, duration: nil)
        while let e = b.next() {
            switch e.id {
            case 0xA1: block = e
            case 0x9B: g.duration = Double(b.uint(e)) * scale
            case 0xFB: g.key = false
            default: break
            }
        }
        guard let block else { return nil }
        return parseBlock(Data(b.d[block.start..<block.end]), group: g)
    }

    private func readBlock(_ sz: Int64, group: Group?) throws -> [(track: UInt64, packet: MKVPacket)]? {
        guard sz >= 4, sz < 256 << 20 else { try resync(); return nil }
        // 트랙 번호만 먼저 보고, 안 쓰는 트랙이면 통째로 건너뛴다
        let b0 = try r.u8()
        guard b0 != 0 else { try r.skip(sz - 1); return nil }
        if b0 >= 0x80, !wanted.contains(UInt64(b0 & 0x7F)) { try r.skip(sz - 1); return nil }
        var d = Data([b0])
        d.append(try r.read(Int(sz) - 1))
        return parseBlock(d, group: group)
    }

    private func parseBlock(_ data: Data, group: Group?) -> [(track: UInt64, packet: MKVPacket)]? {
        let d = [UInt8](data)
        var p = 0
        guard let tn = EBML.vint(d, &p, d.count), tn > 0, p + 3 <= d.count else { return nil }
        let num = UInt64(tn)
        guard wanted.contains(num), let tr = trackMap[num] else { return nil }
        let rel = Int16(bitPattern: UInt16(d[p]) << 8 | UInt16(d[p + 1]))
        let flags = d[p + 2]
        p += 3
        let key = group?.key ?? (flags & 0x80 != 0)
        var t = clusterTime + Double(rel) * scale - tr.codecDelay
        // 묶음(lacing) 풀기
        var sizes: [Int] = []
        let lacing = (flags >> 1) & 3
        if lacing == 0 { sizes = [d.count - p] } else {
            guard p < d.count else { return nil }
            let n = Int(d[p]) + 1; p += 1
            switch lacing {
            case 1:   // Xiph
                for _ in 0..<(n - 1) {
                    var s = 0
                    while p < d.count { let b = d[p]; p += 1; s += Int(b); if b != 255 { break } }
                    sizes.append(s)
                }
                sizes.append(d.count - p - sizes.reduce(0, +))
            case 3:   // EBML
                guard n > 1 else { sizes = [d.count - p]; break }
                guard let first = EBML.vint(d, &p, d.count), first >= 0 else { return nil }
                sizes.append(Int(first))
                for _ in 1..<max(1, n - 1) where n > 2 {
                    guard p < d.count, d[p] != 0 else { return nil }
                    let len = d[p].leadingZeroBitCount + 1
                    guard let raw = EBML.vint(d, &p, d.count) else { return nil }
                    // 부호 있는 차이값 (가운데 값을 빼서 구한다)
                    let full = raw < 0 ? Int64(1) << (7 * len) - 1 : raw
                    sizes.append(sizes.last! + Int(full - (Int64(1) << (7 * len - 1) - 1)))
                }
                sizes.append(d.count - p - sizes.reduce(0, +))
            default:   // 같은 크기
                sizes = [Int](repeating: (d.count - p) / n, count: n)
            }
        }
        guard sizes.allSatisfy({ $0 >= 0 }), p + sizes.reduce(0, +) <= d.count else { return nil }
        var out: [(track: UInt64, packet: MKVPacket)] = []
        let each = tr.frameDuration > 0 ? tr.frameDuration : (group?.duration).map { $0 / Double(sizes.count) } ?? 0
        for s in sizes {
            var body = tr.stripped
            if tr.zlib { body = Self.inflate(Data(d[p..<(p + s)])) ?? Data() } else { body.append(contentsOf: d[p..<(p + s)]) }
            p += s
            out.append((num, MKVPacket(data: body, pts: t, duration: each, key: key)))
            t += each
        }
        return out
    }
}
