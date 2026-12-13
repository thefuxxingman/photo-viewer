import Foundation
import CryptoKit

/// 파일마다 잰 크기를 앱 전용 폴더(Application Support/loudness)에 작은 파일로 저장한다.
/// 파일을 10초 칸으로 나눠 어느 칸을 쟀는지 기록하고, 새로 들은 칸만 더한다 →
/// 같은 부분을 여러 번 들어도 두 번 세지 않고, 나눠 들은 것도 합쳐진다. 다 들으면 파일 전체 값과 같다
struct LoudRecord: Codable {
    var v = 1
    /// 잰 칸 표시 (칸 하나 = 10초, 1비트씩)
    var seg: [UInt8] = []
    /// 0.4초 묶음 크기 분포: -70~0 LUFS를 0.1 간격 700칸
    var hist: [UInt32] = Array(repeating: 0, count: 700)
    var maxShort: Float?
    var peak3: Float?

    static let segSeconds = 10.0

    func has(_ i: Int) -> Bool {
        let b = i >> 3
        return b < seg.count && seg[b] & (1 << UInt8(i & 7)) != 0
    }
    mutating func mark(_ i: Int) {
        let b = i >> 3
        if b >= seg.count { seg += Array(repeating: 0, count: b - seg.count + 1) }
        seg[b] |= 1 << UInt8(i & 7)
    }
    var measuredSegments: Int { seg.reduce(0) { $0 + $1.nonzeroBitCount } }
    var measuredSeconds: Double { Double(measuredSegments) * Self.segSeconds }

    /// 묶음 하나 (평균 제곱) 추가
    mutating func add(power p: Float) {
        if let i = Self.bin(p) { hist[i] &+= 1 }
    }

    /// 묶음 크기 → 분포 칸 번호 (-70 LUFS 이하는 절대 게이트로 버림)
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

    var integrated: Float? { hist.withUnsafeBufferPointer { Self.integrated($0) } }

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
        let d = base.appendingPathComponent("loudness", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private static func url(_ key: String) -> URL {
        let h = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(String(h.prefix(32)) + ".plist")
    }

    static func load(_ key: String) -> LoudRecord? {
        guard let d = try? Data(contentsOf: url(key)) else { return nil }
        return try? PropertyListDecoder().decode(LoudRecord.self, from: d)
    }

    static func save(_ r: LoudRecord, _ key: String) {
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        guard let d = try? enc.encode(r) else { return }
        try? d.write(to: url(key), options: .atomic)
    }

    static func remove(_ key: String) { try? FileManager.default.removeItem(at: url(key)) }

    static func removeAll() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// 저장된 측정 파일들 크기 합 (바이트)
    static var totalBytes: Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}
