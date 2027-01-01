import Foundation

/// 확장자와 상관없이 파일 앞부분을 보고 알맞은 여는 방법을 고른다
final class AutoDemuxer {
    private let makeSource: () -> MKVByteSource
    private let src: MKVByteSource
    private let r: MKVReader
    private var d: MediaDemuxer?
    private var early = MKVInfo()

    init(makeSource: @escaping () -> MKVByteSource) {
        self.makeSource = makeSource
        src = makeSource()
        r = MKVReader(src)
        early.size = src.size
    }

    func open() throws {
        let m = MKVDemuxer(reader: r, makeSource: makeSource)
        d = m
        do { try m.open() } catch MKVError.other(let kind) {
            r.seek(to: 0)
            switch kind {
            case "TS", "M2TS": d = TSDemuxer(reader: r, makeSource: makeSource, m2ts: kind == "M2TS")
            case "FLV": d = FLVDemuxer(reader: r, makeSource: makeSource)
            case "AVI": d = AVIProbe(reader: r)
            case "소리": d = RawAudioDemuxer(reader: r, makeSource: makeSource)
            default: throw MKVError.other(kind)
            }
            try d!.open()
        }
    }

    var info: MKVInfo { d?.info ?? early }
    var wanted: Set<UInt64> { get { d?.wanted ?? [] } set { d?.wanted = newValue } }
    var extraSource: MKVByteSource? { d?.extraSource }
    func seek(to t: Double) throws { try d?.seek(to: t) }
    func next() throws -> [(track: UInt64, packet: MKVPacket)]? { try d?.next() }
    func loadCues() { d?.loadCues() }
    func findDuration() { d?.findDuration() }
    func retryElement() { d?.retryElement() }
    func interrupt() { src.interrupt() }
    func clearInterrupt() { src.clearInterrupt() }
    func close() { src.close() }
}

/// AVI는 대부분 옛 코덱(DivX·Xvid)이라 재생은 안 되지만, 무슨 코덱인지는 읽어서 알려 준다
final class AVIProbe: MediaDemuxer {
    private let r: MKVReader
    private(set) var info = MKVInfo()
    var wanted: Set<UInt64> = []
    var extraSource: MKVByteSource? { nil }
    init(reader: MKVReader) { r = reader; info.docType = "AVI"; info.size = reader.src.size }

    func open() throws {
        _ = try r.read(12)
        let d = [UInt8](try r.read(Int(min(65536, max(0, info.size - 12)))))
        func le(_ i: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 | (i + $1 < d.count ? Int(d[i + $1]) << (8 * $1) : 0) } }
        func cc(_ i: Int) -> String { i + 4 <= d.count ? String(decoding: d[i..<(i + 4)], as: UTF8.self) : "" }
        var i = 0, kind = "", num: UInt64 = 0, fps = 0.0
        while i + 8 <= d.count {
            let id = cc(i), n = le(i + 4, 4)
            if id == "LIST" { if cc(i + 8) == "movi" { break }; i += 12; continue }
            if id == "strh" {
                kind = cc(i + 8)
                let scale = le(i + 28, 4), rate = le(i + 32, 4), len = le(i + 40, 4)
                fps = scale > 0 ? Double(rate) / Double(scale) : 0
                if kind == "vids", fps > 0 { info.duration = Double(len) / fps }
            } else if id == "strf" {
                num += 1
                var t = MKVTrack(); t.number = num; t.language = "und"
                if kind == "vids" {
                    t.kind = .video; t.width = le(i + 12, 4); t.height = abs(Int(Int32(truncatingIfNeeded: le(i + 16, 4))))
                    t.codec = "V_MS/VFW/FOURCC"; t.priv = Data(d[(i + 8)..<min(d.count, i + 8 + n)])
                    if fps > 0 { t.frameDuration = 1 / fps }
                    info.tracks.append(t)
                } else if kind == "auds" {
                    let f = le(i + 8, 2)
                    t.kind = .audio; t.channels = max(1, le(i + 10, 2)); t.sampleRate = Double(le(i + 12, 4)); t.bitDepth = le(i + 22, 2)
                    t.codec = [1: "PCM", 0x55: "MP3", 0x2000: "AC-3", 0x2001: "DTS", 0xFF: "AAC", 0x161: "WMA"][f] ?? "소리 형식 \(f)"
                    info.tracks.append(t)
                }
            }
            i += 8 + n + (n & 1)
        }
        guard !info.tracks.isEmpty else { throw MKVError.corrupt("AVI 머리말") }
        let v = info.tracks.first { $0.kind == .video }.map { String(decoding: $0.priv.dropFirst(16).prefix(4), as: UTF8.self) } ?? "?"
        throw MKVError.unsupported("AVI 파일이에요. 안의 영상(\(v))은 옛 형식이라 아직 틀 수 없어요. PC에서 MP4로 변환하면 볼 수 있어요.")
    }
    func seek(to t: Double) throws {}
    func next() throws -> [(track: UInt64, packet: MKVPacket)]? { nil }
    func loadCues() {}
    func findDuration() {}
    func retryElement() {}
}

/// FLV (방송 저장본): H.264·HEVC + AAC·MP3
final class FLVDemuxer: MediaDemuxer {
    private let makeSource: () -> MKVByteSource
    private let r: MKVReader
    private(set) var info = MKVInfo()
    private(set) var extraSource: MKVByteSource?
    var wanted: Set<UInt64> = []
    private var video = MKVTrack(), audio = MKVTrack()
    private var cues: [(time: Double, pos: Int64)] = []
    private var points: [(pos: Int64, time: Double)] = []
    private var tagAt: Int64 = 0
    private var dataAt: Int64 = 13
    private var base: Double?
    private var keyGap = 2.0, lastKey: Double?

    init(reader: MKVReader, makeSource: @escaping () -> MKVByteSource) {
        r = reader; self.makeSource = makeSource
        info.docType = "FLV"; info.size = reader.src.size
        video.number = 9; audio.number = 8
        video.language = "und"; audio.language = "und"
    }

    func open() throws {
        r.startRecording()
        let h = [UInt8](try r.read(9))
        dataAt = Int64(h[5]) << 24 | Int64(h[6]) << 16 | Int64(h[7]) << 8 | Int64(h[8]) + 4
        try r.skip(dataAt - 9)
        var times: [Double] = []
        while r.pos < 12 << 20 {
            guard let t = try tag() else { break }
            for p in t where p.track == 9 { times.append(p.packet.pts) }
            let vOK = !video.codec.isEmpty, aOK = !audio.codec.isEmpty
            if vOK, times.count >= 12, aOK || (times.max()! - times.min()!) > 2 { break }
        }
        guard !video.codec.isEmpty || !audio.codec.isEmpty else { throw MKVError.corrupt("FLV 안에 영상·소리 없음") }
        let s = Array(Set(times.map { ($0 * 1000).rounded() })).sorted(), g = zip(s, s.dropFirst()).map { ($1 - $0) / 1000 }.filter { $0 > 0.004 }.sorted()
        if !g.isEmpty { video.frameDuration = g[g.count / 2] }
        if !video.codec.isEmpty { video.kind = .video; info.tracks.append(video) }
        if !audio.codec.isEmpty { audio.kind = .audio; info.tracks.append(audio) }
        points = [(dataAt, 0)]
        r.rewindRecording()
        try r.skip(dataAt)
        lastKey = nil
    }

    /// 꼬리표 하나. 파일 끝이면 nil, 쓸 게 없으면 빈 배열
    private func tag() throws -> [(track: UInt64, packet: MKVPacket)]? {
        do {
            tagAt = r.pos
            let h = [UInt8](try r.read(11))
            let type = h[0] & 0x1F, n = Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
            guard type == 8 || type == 9 || type == 18, h[8] == 0, h[9] == 0, h[10] == 0 else { try resync(); return [] }
            let ts = Double(UInt32(h[7]) << 24 | UInt32(h[4]) << 16 | UInt32(h[5]) << 8 | UInt32(h[6])) / 1000
            let d = [UInt8](try r.read(n))
            _ = try r.read(4)
            if type == 18 { meta(d); return [] }
            guard n > 1 else { return [] }
            if base == nil { base = ts }
            return type == 9 ? videoTag(d, ts - base!) : audioTag(d, ts - base!)
        } catch MKVError.eof { return nil }
    }

    private func videoTag(_ d: [UInt8], _ ts: Double) -> [(track: UInt64, packet: MKVPacket)] {
        var type = 0, p = 5, cts = 0
        let key: Bool
        if d[0] & 0x80 != 0 {
            // 새 규격(Enhanced): 네 글자 코덱 이름
            guard d.count > 5 else { return [] }
            key = d[0] >> 4 & 7 == 1
            guard ["hvc1", "avc1"].contains(String(decoding: d[1..<5], as: UTF8.self)) else { return [] }
            let k = Int(d[0] & 15), hevc = d[1] == 0x68
            if k == 0 { video.codec = hevc ? "V_MPEGH/ISO/HEVC" : "V_MPEG4/ISO/AVC"; config(Array(d[5...])); return [] }
            guard k == 1 || k == 3 else { return [] }
            type = 1
            if k == 1 { guard d.count > 8 else { return [] }; cts = Int(Int32(bitPattern: UInt32(d[5]) << 24 | UInt32(d[6]) << 16 | UInt32(d[7]) << 8) >> 8); p = 8 }
        } else {
            key = d[0] >> 4 == 1
            let c = d[0] & 15
            guard d.count > 5, c == 7 || c == 12 else {
                if video.codec.isEmpty { video.codec = c == 2 ? "Sorenson H.263" : c == 4 || c == 5 ? "VP6" : "영상 형식 \(c)" }
                return []
            }
            type = Int(d[1])
            cts = Int(Int32(bitPattern: UInt32(d[2]) << 24 | UInt32(d[3]) << 16 | UInt32(d[4]) << 8) >> 8)
            if type == 0 { video.codec = c == 12 ? "V_MPEGH/ISO/HEVC" : "V_MPEG4/ISO/AVC"; config(Array(d[5...])); return [] }
        }
        guard type == 1, d.count > p, !video.priv.isEmpty else { return [] }
        let t = ts + Double(cts) / 1000
        if key { if let k = lastKey, t > k, t - k < 30 { keyGap = max(keyGap, t - k) }; lastKey = t }
        defer { fresh = nil }
        return [(9, MKVPacket(data: Data(d[p...]), pts: t, duration: video.frameDuration, key: key, newPriv: fresh))]
    }
    private var fresh: Data?
    private func config(_ c: [UInt8]) {
        guard Data(c) != video.priv else { return }
        if !video.priv.isEmpty { fresh = Data(c) }
        video.priv = Data(c)
        if video.codec.hasSuffix("AVC"), c.count > 8 {
            let l = Int(c[6]) << 8 | Int(c[7])
            if 8 + l <= c.count, let s = H264SPS(Array(c[8..<(8 + l)])) { video.width = s.width; video.height = s.height; video.interlaced = !s.frameOnly }
        }
    }

    private func audioTag(_ d: [UInt8], _ ts: Double) -> [(track: UInt64, packet: MKVPacket)] {
        switch d[0] >> 4 {
        case 10:
            guard d.count > 2 else { return [] }
            if d[1] == 0 {
                let asc = Array(d[2...])
                guard asc.count >= 2 else { return [] }
                let rates = [96000.0, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
                let fi = Int(asc[0] & 7) << 1 | Int(asc[1] >> 7), ch = Int(asc[1] >> 3) & 15
                audio.codec = "A_AAC"; audio.priv = Data(asc)
                audio.sampleRate = fi < rates.count ? rates[fi] : 44100; audio.channels = ch == 7 ? 8 : max(1, ch)
                audio.frameDuration = 1024 / audio.sampleRate
                return []
            }
            guard !audio.priv.isEmpty else { return [] }
            return [(8, MKVPacket(data: Data(d[2...]), pts: ts, duration: audio.frameDuration, key: true))]
        case 2, 14:
            let b = Array(d[1...])
            guard case .frame(let f) = AudioFramer.parse(b, 0, .mpeg) else { return [] }
            if audio.codec.isEmpty { audio.codec = f.codec; audio.sampleRate = f.rate; audio.channels = f.channels; audio.frameDuration = f.seconds }
            return [(8, MKVPacket(data: Data(b), pts: ts, duration: f.seconds, key: true))]
        default:
            if audio.codec.isEmpty { audio.codec = "소리 형식 \(d[0] >> 4)" }
            return []
        }
    }

    /// 머리말(onMetaData)의 길이와 키 화면 목록
    private func meta(_ d: [UInt8]) {
        guard cues.isEmpty else { return }
        var p = 0
        func num() -> Double { guard p + 8 <= d.count else { p = d.count; return 0 }; let v = d[p..<(p + 8)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }; p += 8; return Double(bitPattern: v) }
        func str() -> String { guard p + 2 <= d.count else { p = d.count; return "" }; let n = Int(d[p]) << 8 | Int(d[p + 1]); p += 2; let e = min(d.count, p + n); defer { p = e }; return String(decoding: d[p..<e], as: UTF8.self) }
        var times: [Double] = [], pos: [Double] = []
        func value(_ name: String, _ depth: Int) {
            guard p < d.count, depth < 6 else { p = d.count; return }
            let t = d[p]; p += 1
            switch t {
            case 0: let v = num(); if name == "duration", v > 0 { info.duration = v }
            case 1: p += 1
            case 2: _ = str()
            case 3, 8:
                if t == 8 { p += 4 }
                while p + 3 <= d.count { let k = str(); if k.isEmpty { p += 1; break }; value(k, depth + 1) }
            case 10:
                guard p + 4 <= d.count else { p = d.count; return }
                let n = d[p..<(p + 4)].reduce(0) { $0 << 8 | Int($1) }; p += 4
                var a: [Double] = []
                for _ in 0..<min(n, d.count) { guard p < d.count else { break }; if d[p] == 0 { p += 1; a.append(num()) } else { value("", depth + 1) } }
                if name == "times" { times = a } else if name == "filepositions" { pos = a }
            case 11: p += 10
            case 12: guard p + 4 <= d.count else { p = d.count; return }; p += 4 + d[p..<(p + 4)].reduce(0) { $0 << 8 | Int($1) }
            default: break
            }
        }
        while p < d.count { value("", 0) }
        if times.count == pos.count, times.count > 1 { cues = zip(times, pos).map { ($0, Int64($1)) }.filter { $0.1 >= dataAt }.sorted { $0.0 < $1.0 } }
    }

    private func resync() throws {
        // 꼬리표처럼 보이고, 뒤따르는 '앞 꼬리표 크기'까지 맞는 곳을 찾는다
        var w = [UInt8](try r.read(11))
        while true {
            let n = Int(w[1]) << 16 | Int(w[2]) << 8 | Int(w[3])
            if w[0] == 8 || w[0] == 9, w[8] == 0, w[9] == 0, w[10] == 0, n > 1, n < 32 << 20 {
                let at = r.pos - 11
                let rest = [UInt8](try r.read(min(n + 4, 1 << 20)))
                if n + 4 <= 1 << 20, rest.suffix(4).reduce(0, { $0 << 8 | Int($1) }) == n + 11 { r.seek(to: at); return }
                r.seek(to: at + 1); w = [UInt8](try r.read(11)); continue
            }
            w.removeFirst(); w.append(try r.u8())
        }
    }

    func next() throws -> [(track: UInt64, packet: MKVPacket)]? {
        while let t = try tag() {
            let g = t.filter { wanted.contains($0.track) }
            if !g.isEmpty { return g }
        }
        return nil
    }
    func retryElement() { r.reopen(at: tagAt) }
    func loadCues() {}

    func findDuration() {
        guard info.duration <= 0, info.size > 64 else { return }
        let s = makeSource(); extraSource = s
        defer { s.close(); extraSource = nil }
        let q = MKVReader(s, at: info.size - 4)
        guard let e = try? q.read(4) else { return }
        let n = e.reduce(Int64(0)) { $0 << 8 | Int64($1) }
        guard n > 11, n < info.size else { return }
        q.reopen(at: info.size - 4 - n)
        guard let h = (try? q.read(11)).map({ [UInt8]($0) }) else { return }
        let t = Double(UInt32(h[7]) << 24 | UInt32(h[4]) << 16 | UInt32(h[5]) << 8 | UInt32(h[6])) / 1000 - (base ?? 0)
        if t > 0 { info.duration = t + 0.04; points.append((info.size, info.duration)) }
    }

    func seek(to t: Double) throws {
        lastKey = nil
        if t <= 0.05 { r.seek(to: dataAt); return }
        if let c = cues.last(where: { $0.time - (base ?? 0) <= t + 0.001 }) { r.seek(to: c.pos); return }
        findDuration()
        guard info.duration > 0 else { r.seek(to: dataAt); return }
        let want = max(0, t - keyGap * 1.15)
        if want < 0.3 { r.seek(to: dataAt); return }
        var best = dataAt
        for _ in 0..<5 {
            let ps = points.sorted { $0.pos < $1.pos }
            let lo = ps.last { $0.time <= want } ?? (dataAt, 0), hi = ps.first { $0.time > want && $0.pos > lo.pos } ?? (info.size, max(info.duration, want + 1))
            best = lo.pos
            if (want - lo.time < 3 && lo.pos > dataAt) || hi.pos - lo.pos < 1 << 20 { break }
            let f = (want - 0.7 - lo.time) / max(0.1, hi.time - lo.time)
            r.seek(to: lo.pos + Int64(Double(hi.pos - lo.pos) * max(0.01, min(0.99, f))))
            do { try resync() } catch MKVError.eof { break }
            let at = r.pos, h = [UInt8](try r.read(11))
            points.append((at, Double(UInt32(h[7]) << 24 | UInt32(h[4]) << 16 | UInt32(h[5]) << 8 | UInt32(h[6])) / 1000 - (base ?? 0)))
        }
        r.seek(to: best)
    }
}
