import Foundation
import CryptoKit

/// 파일마다 잰 크기 기록. 파일을 10초 칸으로 나눠, 칸마다 그 안에서 잰 0.4초 묶음 크기들을 1바이트씩 담는다.
/// 칸별로 따로 담기 때문에 다른 기기의 기록과 합쳐도 같은 칸을 두 번 세지 않는다 (같은 칸이면 하나만 씀)
struct LoudRecord: Codable {
    var v = 2
    /// 칸 번호 → 그 칸의 묶음 크기들 (1바이트 = -70~0 LUFS를 255단계, 0은 너무 작아서 버린 묶음)
    var segs: [Int: Data] = [:]
    var maxShort: Float?
    var peak3: Float?
    /// 마지막으로 '다시 재기'를 누른 때 (1970년부터 초). 이보다 오래된 기록은 합치지 않고 버린다
    var resetAt: Double?

    static let segSeconds = 10.0

    func has(_ i: Int) -> Bool { segs[i] != nil }
    var measuredSegments: Int { segs.count }
    var measuredSeconds: Double { Double(measuredSegments) * Self.segSeconds }

    /// 칸 하나 기록 (이미 있으면 그대로 둠)
    @discardableResult
    mutating func set(_ i: Int, blocks: [Float]) -> Bool {
        guard segs[i] == nil else { return false }
        segs[i] = Data(blocks.map(Self.code))
        return true
    }

    /// 다른 기록 합치기: 없는 칸만 가져오고, 최대값들은 큰 쪽. 바뀐 게 있으면 true
    @discardableResult
    mutating func merge(_ o: LoudRecord) -> Bool {
        // 어느 한쪽이 더 나중에 초기화됐으면 그쪽만 남긴다 (초기화 전 기록이 되살아나지 않게)
        let a = resetAt ?? 0, b = o.resetAt ?? 0
        if b > a { self = o; return true }
        if a > b { return false }
        var changed = false
        for (i, d) in o.segs where segs[i] == nil { segs[i] = d; changed = true }
        if let m = o.maxShort, m > (maxShort ?? -200) { maxShort = m; changed = true }
        if let p = o.peak3, p > (peak3 ?? 0) { peak3 = p; changed = true }
        return changed
    }

    /// 상대 기록에 없는 게 이쪽에 있는지
    func hasMore(than o: LoudRecord?) -> Bool {
        guard let o else { return !segs.isEmpty || maxShort != nil || peak3 != nil || resetAt != nil }
        let a = resetAt ?? 0, b = o.resetAt ?? 0
        if a != b { return a > b }
        if segs.keys.contains(where: { o.segs[$0] == nil }) { return true }
        if let m = maxShort, m > (o.maxShort ?? -200) { return true }
        if let p = peak3, p > (o.peak3 ?? 0) { return true }
        return false
    }

    /// 묶음 크기(평균 제곱) → 1바이트
    static func code(_ p: Float) -> UInt8 {
        let l = -0.691 + 10 * log10f(max(p, 1e-12))
        guard l > -70 else { return 0 }
        return UInt8(min(255, max(1, Int(((l + 70) / 70 * 255).rounded(.up)))))
    }
    /// 1바이트 → 분포 칸 번호 (0.1 LU 간격 700칸)
    private static let histIndex: [Int] = (0..<256).map { b in
        b == 0 ? -1 : min(699, max(0, Int((Double(b) - 0.5) / 255 * 70 * 10)))
    }

    /// 묶음 크기 → 분포 칸 번호 (-70 LUFS 이하는 절대 게이트로 버림) — 이번 재생 중 실시간 측정용
    static func bin(_ p: Float) -> Int? {
        let l = -0.691 + 10 * log10f(max(p, 1e-12))
        guard l > -70 else { return nil }
        return min(699, max(0, Int((l + 70) * 10)))
    }

    /// 칸마다 대표 세기 (미리 계산해 두어 매번 거듭제곱하지 않음)
    static let binPower: [Double] = (0..<700).map { pow(10, ((-70 + (Double($0) + 0.5) / 10) + 0.691) / 10) }

    /// 분포에서 게이트를 거친 전체 크기 (BS.1770). 메모리를 새로 잡지 않아 소리 처리 중에도 안전
    static func integrated(_ hist: UnsafeBufferPointer<UInt32>) -> Float? {
        var sum = 0.0, n = 0.0
        for i in 0..<700 where hist[i] > 0 { sum += binPower[i] * Double(hist[i]); n += Double(hist[i]) }
        guard n > 0 else { return nil }
        let rel = -0.691 + 10 * log10(sum / n) - 10
        let start = max(0, min(700, Int(((rel + 70) * 10).rounded(.up))))
        var s2 = 0.0, n2 = 0.0
        for i in start..<700 where hist[i] > 0 { s2 += binPower[i] * Double(hist[i]); n2 += Double(hist[i]) }
        guard n2 > 0 else { return nil }
        return Float(-0.691 + 10 * log10(s2 / n2))
    }

    /// 모든 칸을 모은 전체 크기 (기록이 바뀔 때만 부름)
    var integrated: Float? {
        var h = [UInt32](repeating: 0, count: 700)
        for d in segs.values {
            for b in d { let i = Self.histIndex[Int(b)]; if i >= 0 { h[i] &+= 1 } }
        }
        return h.withUnsafeBufferPointer { Self.integrated($0) }
    }

    /// 비어 있는(아직 안 잰) 구간들: (시작 칸, 끝 칸) — total은 전체 칸 수
    func gaps(total: Int) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var i = 0
        while i < total {
            if !has(i) {
                var j = i
                while j + 1 < total && !has(j + 1) { j += 1 }
                out.append((i, j)); i = j + 1
            } else { i += 1 }
        }
        return out
    }
}

enum LoudnessStore {
    private static let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // 예전 형식(칸별로 안 나뉜 기록)은 합칠 수 없어서 버린다
        try? FileManager.default.removeItem(at: base.appendingPathComponent("loudness", isDirectory: true))
        let d = base.appendingPathComponent("loudness2", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private static func url(_ key: String) -> URL {
        let h = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(String(h.prefix(32)) + ".loud")
    }

    private static let magic = Data("PVL2".utf8)

    /// 기록 → 바이트 (압축). 기기와 서버 모두 같은 형식
    static func encode(_ r: LoudRecord) -> Data? {
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        guard let d = try? enc.encode(r),
              let z = try? (d as NSData).compressed(using: .lzfse) as Data else { return nil }
        return magic + z
    }

    static func decode(_ data: Data) -> LoudRecord? {
        guard data.count > 4, data.prefix(4) == magic,
              let d = try? (data.dropFirst(4) as NSData).decompressed(using: .lzfse) as Data,
              let r = try? PropertyListDecoder().decode(LoudRecord.self, from: d), r.v == 2 else { return nil }
        return r
    }

    static func load(_ key: String) -> LoudRecord? {
        guard let d = try? Data(contentsOf: url(key)) else { return nil }
        return decode(d)
    }

    static func save(_ r: LoudRecord, _ key: String) {
        guard let d = encode(r) else { return }
        try? d.write(to: url(key), options: .atomic)
    }

    static func remove(_ key: String) { try? FileManager.default.removeItem(at: url(key)) }

    /// 파일 이름이 바뀌었을 때 기기 기록을 새 이름으로 옮긴다
    static func rename(_ old: String, _ new: String) {
        guard old != new, FileManager.default.fileExists(atPath: url(old).path) else { return }
        try? FileManager.default.removeItem(at: url(new))
        try? FileManager.default.moveItem(at: url(old), to: url(new))
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// 저장된 측정 파일들 크기 합 (바이트)
    static var totalBytes: Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    /// 서버 쪽 기록 위치: 곡이 있는 폴더 안의 숨김 폴더 .photoviewer/<곡 이름>.loud
    static let remoteFolderName = ".photoviewer"
    static func remotePaths(_ item: RemoteItem) -> (dir: Data, file: Data)? { remotePaths(item.pathData) }
    static func remotePaths(_ p: Data) -> (dir: Data, file: Data)? {
        guard let slash = p.lastIndex(of: 0x2F) else { return nil }
        let name = Data(p[p.index(after: slash)...])
        guard !name.isEmpty else { return nil }
        var dir = Data(p[p.startIndex..<slash])
        dir.append(contentsOf: Array(("/" + remoteFolderName).utf8))
        var file = dir
        file.append(0x2F); file.append(name); file.append(contentsOf: Array(".loud".utf8))
        return (dir, file)
    }
}
