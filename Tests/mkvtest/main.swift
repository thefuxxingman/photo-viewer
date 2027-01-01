import Foundation
import CoreVideo
import CoreMedia
import VideoToolbox

final class FileSource: MKVByteSource {
    let h: FileHandle
    let size: Int64
    var stop = false
    nonisolated(unsafe) static var opens = 0
    init(_ p: String) { h = FileHandle(forReadingAtPath: p)!; size = Int64(h.seekToEndOfFile()); h.seek(toFileOffset: 0) }
    func open(at pos: Int64) { FileSource.opens += 1; h.seek(toFileOffset: UInt64(max(0, pos))) }
    func nextChunk() throws -> [UInt8]? { if stop { throw MKVError.interrupted }; let d = h.readData(ofLength: 37_771); return d.isEmpty ? nil : [UInt8](d) }
    func interrupt() { stop = true }
    func clearInterrupt() { stop = false }
    func close() {}
}

nonisolated(unsafe) var fails = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "  ✓ " : "  ✗ ") + what); if !ok { fails += 1 } }

func luma(_ pb: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let f = CVPixelBufferGetPixelFormatType(pb)
    let row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), y = CVPixelBufferGetHeight(pb) / 2, x = CVPixelBufferGetWidth(pb) / 2
    let b = CVPixelBufferGetBaseAddressOfPlane(pb, 0)! + y * row
    let ten = f == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || f == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    if ten { return Double(b.assumingMemoryBound(to: UInt16.self)[x] >> 6) / 4 }
    return Double(b.assumingMemoryBound(to: UInt8.self)[x])
}

func testAV(_ path: String, seekTo: Double, cues: Bool = true) {
    let name = (path as NSString).lastPathComponent
    print("== \(name)")
    do {
        let dm = AutoDemuxer(makeSource: { FileSource(path) })
        try dm.open()
        print("  형식 \(dm.info.docType)")
        var zero: Double?   // 첫 화면의 시각 (TS는 소리가 먼저 시작해서 0이 아닐 수 있다)
        let v = dm.info.tracks.first { $0.kind == .video }!, a = dm.info.tracks.first { $0.kind == .audio }!
        let vl = MKVCodec.video(v), al = MKVCodec.audio(a)
        print("  영상 \(vl.name) · \(vl.detail) \(vl.issue ?? "")")
        print("  소리 \(al.name) · \(al.detail) \(al.issue ?? "")")
        print("  길이 \(dm.info.duration)")
        guard let vd = MKVVideoDecoder(v) else { check(false, "영상 해독기"); return }
        guard let ad = MKVAudioDecoder(a) else { check(false, "소리 해독기"); return }
        dm.wanted = [v.number, a.number]
        for (label, start) in [("처음부터", 0.0), ("다시 처음부터", 0.0), ("\(seekTo)초로 이동", seekTo)] {
            try dm.seek(to: start)
            let lock = NSLock()
            var frames: [(Double, Double)] = [], errs = 0, submitted = 0, firstKeyPts = -1.0
            var pcm: [Float] = [], pcmStart = -9.0, clock = 0.0, gaps = 0, ac = MKVAudioClock()
            var needKey = true, counts: [Int] = []
            ad.reset()
            loop: while let ps = try dm.next() {
                for (t, p) in ps {
                    if t == v.number {
                        if needKey && !p.key { continue }
                        if needKey { firstKeyPts = p.pts }
                        needKey = false
                        submitted += 1
                        let pts = p.pts
                        _ = vd.decode(p, show: true) { img, st in
                            lock.lock(); if let img { frames.append((pts, luma(img))) } else { errs += 1 }; lock.unlock()
                        }
                    } else {
                        let o = ad.decode(p.data)
                        counts.append(o.count / 2)
                        guard !o.isEmpty else { continue }
                        let t = ac.stamp(pts: p.pts, packet: p.duration, frames: o.count / 2, rate: ad.sampleRate)
                        if pcmStart < -8 { pcmStart = t; clock = t }
                        if abs(t - clock) > 0.0005 { gaps += 1 }
                        pcm += o; clock += Double(o.count / 2) / ad.sampleRate
                    }
                }
            }
            vd.drain()
            frames.sort { $0.0 < $1.0 }
            if zero == nil { zero = frames.first?.0 ?? 0 }
            let z = zero!
            let bad = frames.filter { f in
                let n = Int(((f.0 - z) * 24).rounded())
                return abs(f.1 - Double(20 + n * 7 % 200)) > 6
            }
            print("  -- \(label): 화면 \(frames.count)/\(submitted), 오류 \(errs), 키 화면 \(firstKeyPts), 소리 시작 \(pcmStart) 끝 \(clock), 어긋남 \(gaps)")
            check(!frames.isEmpty && bad.count <= frames.count / 100, "화면 번호와 시간이 맞음 (틀림 \(bad.count))")
            check(start == 0 ? frames.count >= 478 : (firstKeyPts <= start && start - firstKeyPts < (cues && dm.info.size > 2 << 20 ? 3.6 : 16)), start == 0 ? "모든 화면이 나옴" : "바로 앞 키 화면에서 시작")
            // 소리: 반초마다 켜지고 꺼지는 때
            var ons: [Double] = [], on = false, quiet = 0
            for i in stride(from: 0, to: pcm.count, by: 2) {
                if abs(pcm[i]) > 0.1 { if !on { on = true; ons.append(pcmStart - z + Double(i / 2) / ad.sampleRate) }; quiet = 0 }
                else { quiet += 1; if quiet > 4800 { on = false } }
            }
            print("     앞 조각별 표본 수 \(counts.prefix(6)), 켜짐 어긋남(ms) \(ons.prefix(5).map { Int((($0 - 0.5) - ($0 - 0.5).rounded()) * 1000) })")
            let off = ons.dropFirst().map { ($0 - 0.5) - ($0 - 0.5).rounded() }
            let worst = off.map(abs).max() ?? 9
            check(worst < 0.012 && ons.count > 5, "소리 시간이 맞음 (최대 \(Int(worst * 1000))ms 차이, \(ons.count)번)")
            check(abs(clock - 20) < 0.25 && gaps == 0, "소리가 끝까지 이어짐")
        }
        dm.findDuration(); check(abs(dm.info.duration - 20) < 0.3, "길이 \(dm.info.duration)")
    } catch { check(false, "오류 \(error)") }
}

/// 소리만 이어진 파일: 1초마다 뒤쪽 절반만 소리가 난다
func testSound(_ path: String, exact: Bool, length: Double) {
    print("== 소리만 \((path as NSString).lastPathComponent)")
    do {
        let dm = AutoDemuxer(makeSource: { FileSource(path) })
        try dm.open()
        guard dm.info.tracks.count == 1, let a = dm.info.tracks.first, let ad = MKVAudioDecoder(a) else { check(false, "소리 해독기"); return }
        print("  형식 \(dm.info.docType) · \(MKVCodec.audio(a).name) \(MKVCodec.audio(a).detail)")
        dm.wanted = [a.number]
        dm.findDuration()       // 재생기에서는 처음 몇 초를 받은 뒤에 부른다
        for start in [0.0, 71.3, 199.8, 3.2, 238.5, 0] {
            let opens = FileSource.opens
            try dm.seek(to: start)
            let tries = FileSource.opens - opens
            ad.reset()
            var ac = MKVAudioClock(), ons: [Double] = [], on = false, quiet = 0, first: Double?, end = 0.0, n = 0, back = 0
            while let ps = try dm.next(), start == 0 || end < start + 20 {
                for (_, p) in ps {
                    let o = ad.decode(p.data)
                    guard !o.isEmpty else { continue }
                    let t = ac.stamp(pts: p.pts, packet: p.duration, frames: o.count / 2, rate: ad.sampleRate)
                    if first == nil { first = t }
                    if t < end - 0.001 { back += 1 }
                    for i in stride(from: 0, to: o.count, by: 2) {
                        if abs(o[i]) > 0.1 { if !on { on = true; ons.append(t + Double(i / 2) / ad.sampleRate) }; quiet = 0 } else { quiet += 1; if quiet > 4800 { on = false } }
                    }
                    end = t + Double(o.count / 2) / ad.sampleRate; n += 1
                }
            }
            let worst = ons.dropFirst().map { abs(($0 - 0.5) - ($0 - 0.5).rounded()) }.max() ?? 9
            let s = first ?? -1
            check(s <= start + 0.06 || !exact && s < start + 1, String(format: "%.1f초 이동: %.2f초부터 %.2f초까지, 소리 시간 차이 %.0fms, 다시 접속 %d번", start, s, end, worst * 1000, tries))
            // 시각이 적힌 파일은 어디로 가도 정확해야 하고, 안 적힌 파일은 처음부터 들을 때만 정확하다
            if exact || start == 0 { check(worst < 0.08 && ons.count > 1, "소리 시간이 맞음 (\(ons.count)번)") }
            if exact, start > 0 { check(start - s < 13, "가까운 데서 시작") }
            if start == 0 { check(abs(end - (exact ? length : 240)) < 0.3 && back == 0, String(format: "끝까지 나옴 %.2f", end)) }
        }
        check(abs(dm.info.duration - length) < (exact ? 0.3 : 3), String(format: "길이 %.2f", dm.info.duration))
    } catch { check(false, "오류 \((error as? LocalizedError)?.errorDescription ?? "\(error)")") }
}

func testSoundPlayer(_ path: String) {
    print("== 재생기 (소리만)")
    var ready = false, ended = false, failed: String?, time = 0.0, dur = 0.0, samples = 0
    let p = MKVPlayer(start: 30, play: true, rate: 1) { FileSource(path) }
    p.volume = 0
    p.onReady = { ready = true; dur = $0.duration }
    p.onDuration = { dur = $0 }
    p.onTime = { time = $0 }
    p.onEnd = { ended = true }
    p.onFail = { failed = $0 }
    p.processAudio = { _, n, _, _ in samples += n }
    func run(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    func wait(_ s: Double, _ f: () -> Bool) { let a = Date(); while !f() && Date().timeIntervalSince(a) < s { run(0.02) } }
    wait(8) { time > 30.5 }
    check(ready && failed == nil && time > 30.5 && time < 33 && abs(dur - 240) < 0.3, "30초부터 재생 \(time) 길이 \(dur) \(failed ?? "")")
    var done = false
    p.seek(to: 150) { done = true }; wait(5) { done }; run(1)
    check(done && time > 150.5 && time < 152, "150초로 이동 \(time)")
    done = false
    p.seek(to: 238.5) { done = true }; wait(5) { done }; wait(5) { ended }
    check(done && ended, "끝까지 가면 끝 알림")
    p.stop(); run(0.3)
}

func testMix(_ dir: String) {
    print("== 5.1 → 스테레오")
    for c in ["aac", "ac3", "eac3", "flac", "libopus"] {
        var res: [String: (Float, Float)] = [:]
        for ch in ["FL", "FR", "FC", "LFE", "BL", "BR"] {
            let dm = MKVDemuxer(makeSource: { FileSource("\(dir)/ch_\(c)_\(ch).mkv") })
            guard (try? dm.open()) != nil, let a = dm.info.tracks.first, let ad = MKVAudioDecoder(a) else { check(false, "\(c) \(ch) 열기"); continue }
            dm.wanted = [a.number]
            var l: Float = 0, r: Float = 0, n: Float = 0
            while let ps = try? dm.next() { for (_, p) in ps where p.pts > 0.5 && p.pts < 2.5 { let o = ad.decode(p.data); for i in stride(from: 0, to: o.count, by: 2) { l += o[i] * o[i]; r += o[i + 1] * o[i + 1]; n += 1 } } }
            res[ch] = (sqrt(l / max(1, n)), sqrt(r / max(1, n)))
        }
        func g(_ k: String) -> (Float, Float) { res[k] ?? (0, 0) }
        print("  \(c): " + ["FL", "FR", "FC", "LFE", "BL", "BR"].map { String(format: "%@ %.3f/%.3f", $0, g($0).0, g($0).1) }.joined(separator: "  "))
        let left = g("FL").0 > 0.05 && g("FL").1 < 0.02 && g("BL").0 > 0.04 && g("BL").1 < 0.02
        let right = g("FR").1 > 0.05 && g("FR").0 < 0.02 && g("BR").1 > 0.04 && g("BR").0 < 0.02
        check(left && right && abs(g("FC").0 - g("FC").1) < 0.01 && g("FC").0 > 0.04 && g("LFE").0 < 0.02, "\(c) 왼쪽·오른쪽·가운데가 제자리")
    }
}

let dir = CommandLine.arguments[1]
for f in ["h264_aac", "h264_mp3", "h264_flac", "h264_pcm24", "h264_opus", "h264_alac", "hevc_ac3", "hevc10_eac3", "smallcluster"] { testAV("\(dir)/\(f).mkv", seekTo: 11.3) }
testAV("\(dir)/nocues.mkv", seekTo: 17.3, cues: false)
do {
    print("== 못 트는 파일 안내")
    let dm = MKVDemuxer(makeSource: { FileSource("\(dir)/bad_hi10_dts.mkv") })
    try dm.open()
    for t in dm.info.tracks { let l = t.kind == .video ? MKVCodec.video(t) : MKVCodec.audio(t); print("  \(l.name) · \(l.detail) → \(l.issue ?? "재생 가능")"); check(l.issue != nil, "막힘 표시") }
    let v = MKVDemuxer(makeSource: { FileSource("\(dir)/vp9.webm") }); try v.open()
    for t in v.info.tracks { let l = t.kind == .video ? MKVCodec.video(t) : MKVCodec.audio(t); print("  \(l.name) · \(l.detail) → \(l.issue ?? "재생 가능")") }
}
for f in ["ts_h264_aac.ts", "ts_big_ac3.ts", "m2ts_hevc10.m2ts", "ts_mp2.ts", "ts_interlaced.ts", "flv_h264.flv", "flv_index.flv", "odd_ts.mkv"] { testAV("\(dir)/\(f)", seekTo: 11.3) }
do {
    let d = AutoDemuxer(makeSource: { FileSource("\(dir)/old.avi") })
    do { try d.open(); check(false, "avi") } catch { print("  \((error as? LocalizedError)?.errorDescription ?? "")"); check(d.info.tracks.count == 2, "AVI 코덱 읽기: \(d.info.tracks.map { $0.kind == .video ? MKVCodec.video($0).name : $0.codec })") }
}
print("== 이상한 파일")
for (f, want) in [("odd_mp4", "MP4")] {
    do { try AutoDemuxer(makeSource: { FileSource("\(dir)/\(f).mkv") }).open(); check(false, f) }
    catch MKVError.other(let k) { check(k == want, "\(f) → \(k)") } catch { check(false, "\(f) \(error)") }
}
for (f, exact, len) in [("raw_hls", true, 240.0), ("raw_hls_gap", true, 250), ("raw_hls_broken", false, 240), ("raw_plain", false, 240), ("raw_mp3", false, 240), ("raw_ac3", false, 240)] { testSound("\(dir)/\(f).mkv", exact: exact, length: len) }
testSoundPlayer("\(dir)/raw_hls.mkv")
testAV("\(dir)/odd_junk.mkv", seekTo: 11.3, cues: true)
testAV("\(dir)/odd_latetracks.mkv", seekTo: 11.3)
testAV("\(dir)/odd_zlib.mkv", seekTo: 11.3, cues: false)
testMix(dir)
for f in ["h264_aac.mkv", "hevc10_eac3.mkv", "nocues.mkv", "vp9.webm", "ts_big_ac3.ts", "m2ts_hevc10.m2ts", "flv_h264.flv"] { testPlayer("\(dir)/\(f)") }
print(fails == 0 ? "전부 통과" : "실패 \(fails)개")
exit(fails == 0 ? 0 : 1)
