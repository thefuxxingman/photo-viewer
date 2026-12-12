import Photos
import UIKit
import Vision
import Accelerate

/// 비슷한 것끼리 묶기용 지문 (동영상·움직이는 항목의 첫 화면 썸네일)
/// - p: 256비트 무늬 지문 (32×32 흑백 → DCT 저주파 16×16)
/// - c: 4×4 컬러 (48바이트)
/// - flat: 대부분 단색(흰 바탕에 작은 그림 등)이라 무늬 지문을 믿을 수 없음
struct SimPrint: Codable, Sendable {
    var p: [UInt64]
    var c: [UInt8]
    var flat: Bool
}

enum Similarity {
    /// 비슷함 기준 (Vision 내용 거리). 패널에서 조절
    static let visionKey = "simVisionThreshold"
    static let defaultVision = 0.55

    /// 한 장면의 지문 (썸네일 또는 첫 프레임)
    struct View {
        let aspect: Double
        let print: SimPrint
        let vector: [Float]?
    }

    /// 항목 하나: 썸네일과 첫 프레임이 다르면 둘 다 가지고, 어느 쪽이든 맞으면 같은 묶음
    struct Item {
        let index: Int
        let views: [View]
    }

    // MARK: 분석

    static func analyze(_ image: UIImage) -> (SimPrint, [Float]?)? {
        guard let cg = image.cgImage else { return nil }
        // 32×32 흑백
        let n = 32
        var gray = [UInt8](repeating: 0, count: n * n)
        guard let gctx = CGContext(data: &gray, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        gctx.interpolationQuality = .medium
        gctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))

        // 단색 판정: 대부분이 한 밝기에 몰려 있으면
        let sorted = gray.sorted()
        let median = Int(sorted[sorted.count / 2])
        let near = gray.filter { abs(Int($0) - median) <= 10 }.count
        let mean = Double(gray.reduce(0) { $0 + Int($1) }) / Double(gray.count)
        let sd = sqrt(gray.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / Double(gray.count))
        let flat = sd < 10 || Double(near) / Double(gray.count) > 0.82

        // DCT (분리형) → 왼쪽 위 16×16
        let k = 16
        var cosT = [Double](repeating: 0, count: k * n)
        for u in 0..<k { for x in 0..<n { cosT[u * n + x] = cos(Double(2 * x + 1) * Double(u) * .pi / Double(2 * n)) } }
        var rows = [Double](repeating: 0, count: n * k)        // [y][u]
        for y in 0..<n {
            for u in 0..<k {
                var s = 0.0
                for x in 0..<n { s += Double(gray[y * n + x]) * cosT[u * n + x] }
                rows[y * k + u] = s
            }
        }
        var coef = [Double](repeating: 0, count: k * k)        // [v][u]
        for v in 0..<k {
            for u in 0..<k {
                var s = 0.0
                for y in 0..<n { s += rows[y * k + u] * cosT[v * n + y] }
                coef[v * k + u] = s
            }
        }
        let med = Array(coef.dropFirst()).sorted()[(k * k - 1) / 2]
        var p = [UInt64](repeating: 0, count: 4)
        for i in 0..<(k * k) where coef[i] > med { p[i / 64] |= (1 << UInt64(i % 64)) }

        // 4×4 컬러
        var rgba = [UInt8](repeating: 0, count: 4 * 4 * 4)
        if let cctx = CGContext(data: &rgba, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            cctx.interpolationQuality = .medium
            cctx.draw(cg, in: CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        var c: [UInt8] = []
        for i in 0..<16 { c += [rgba[i * 4], rgba[i * 4 + 1], rgba[i * 4 + 2]] }

        // 내용 지문 (Vision)
        var vector: [Float]?
        let req = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        if (try? handler.perform([req])) != nil, let obs = req.results?.first {
            let count = obs.elementCount
            var v = [Float](repeating: 0, count: count)
            obs.data.withUnsafeBytes { raw in
                if obs.elementType == .float {
                    let b = raw.bindMemory(to: Float.self)
                    for i in 0..<min(count, b.count) { v[i] = b[i] }
                } else {
                    let b = raw.bindMemory(to: Double.self)
                    for i in 0..<min(count, b.count) { v[i] = Float(b[i]) }
                }
            }
            var norm: Float = 0
            vDSP_svesq(v, 1, &norm, vDSP_Length(count))
            norm = sqrt(norm)
            if norm > 0 { vDSP_vsdiv(v, 1, &norm, &v, 1, vDSP_Length(count)); vector = v }
        }
        return (SimPrint(p: p, c: c, flat: flat), vector)
    }

    // MARK: 비교

    static func pDist(_ a: SimPrint, _ b: SimPrint) -> Int {
        var d = 0
        for i in 0..<min(a.p.count, b.p.count) { d += (a.p[i] ^ b.p[i]).nonzeroBitCount }
        return d
    }

    static func cDist(_ a: SimPrint, _ b: SimPrint) -> Double {
        guard a.c.count == b.c.count, !a.c.isEmpty else { return 255 }
        var s = 0
        for i in 0..<a.c.count { s += abs(Int(a.c[i]) - Int(b.c[i])) }
        return Double(s) / Double(a.c.count)
    }

    static func vDist(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 2 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return sqrt(max(0, 2 - 2 * dot))
    }

    /// 거의 같음: 같은 영상·움짤의 다른 파일 (크기·화질·포맷만 다름)
    static func nearlySame(_ a: View, _ b: View) -> Bool {
        guard !a.print.flat, !b.print.flat else { return false }
        guard abs(a.aspect - b.aspect) / max(a.aspect, b.aspect) < 0.04 else { return false }
        guard cDist(a.print, b.print) <= 16 else { return false }
        guard pDist(a.print, b.print) <= 30 else { return false }
        if let va = a.vector, let vb = b.vector, vDist(va, vb) > 0.4 { return false }
        return true
    }

    /// 비슷함: 같은 캐릭터의 비슷한 구도 (한 시퀀스, 자세·구도가 살짝 바뀐 정도)
    static func similar(_ a: View, _ b: View, vision: Float) -> Bool {
        guard abs(a.aspect - b.aspect) / max(a.aspect, b.aspect) < 0.2 else { return false }
        guard cDist(a.print, b.print) <= 38 else { return false }
        if let va = a.vector, let vb = b.vector {
            return vDist(va, vb) <= vision
        }
        // 내용 지문이 없으면 무늬 지문으로만 (조금 엄격하게)
        guard !a.print.flat, !b.print.flat else { return false }
        return pDist(a.print, b.print) <= 60
    }

    // MARK: 묶기

    /// 묶음마다 첫 항목(대표)과 비교. 비슷한 것의 비슷한 것으로 계속 이어 붙지 않게
    static func match(_ a: Item, _ b: Item, loose: Bool, vision: Float) -> Bool {
        for x in a.views {
            for y in b.views where loose ? similar(x, y, vision: vision) : nearlySame(x, y) { return true }
        }
        return false
    }

    static func groups(_ items: [Item], loose: Bool, vision: Float) -> [[Int]] {
        // 가로세로 비율이 20% 넘게 다르면 어차피 같은 묶음이 될 수 없다 (비교의 첫 관문).
        // 그래서 대표들을 비율 칸(로그 눈금)에 나눠 두고, 비율이 가까운 칸의 대표하고만 비교한다.
        // 비교 순서(먼저 생긴 묶음 우선)는 그대로라 결과는 예전과 완전히 같다
        let binWidth = log(1.25)   // |ln a - ln b| < ln 1.25 ⇔ 비율 차 20% 미만
        func bin(_ a: Double) -> Int { Int((log(max(a, 0.01)) / binWidth).rounded(.down)) }
        var reps: [Item] = []
        var members: [[Int]] = []
        var bins: [Int: [Int]] = [:]   // 칸 → 그 칸 대표 번호들 (생긴 순서)
        for it in items {
            let k = bin(it.views.first?.aspect ?? 1)
            var cands = (bins[k - 1] ?? []) + (bins[k] ?? []) + (bins[k + 1] ?? [])
            cands.sort()
            var found = -1
            for g in cands where match(it, reps[g], loose: loose, vision: vision) { found = g; break }
            if found >= 0 {
                members[found].append(it.index)
            } else {
                bins[k, default: []].append(reps.count)
                reps.append(it)
                members.append([it.index])
            }
        }
        return members.filter { $0.count > 1 }
    }

    // MARK: 내용 지문 저장 (용량이 커서 따로, Float16)

    static var vectorsURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("vision-prints.plist")
    }

    static func loadVectors() -> [String: [Float]] {
        guard let d = try? Data(contentsOf: vectorsURL),
              let dict = try? PropertyListDecoder().decode([String: Data].self, from: d) else { return [:] }
        var out: [String: [Float]] = [:]
        out.reserveCapacity(dict.count)
        for (k, v) in dict {
            let halves: [Float16] = v.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
            out[k] = halves.map { Float($0) }
        }
        return out
    }

    static func saveVectors(_ vectors: [String: [Float]]) {
        var dict: [String: Data] = [:]
        for (k, v) in vectors {
            let halves = v.map { Float16($0) }
            dict[k] = halves.withUnsafeBufferPointer { Data(buffer: $0) }
        }
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        if let d = try? enc.encode(dict) { try? d.write(to: vectorsURL, options: .atomic) }
    }
}
