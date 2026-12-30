import UIKit

// 이 파일은 PhotoViewer와 NAI 스튜디오가 똑같이 쓴다 (다른 파일에 기대지 않음).
// 이름표의 모습과 캐릭터 색 고르는 방법을 바꾸려면 두 앱을 함께 바꿀 것.

/// 이름표에 쓰는 색
struct CardColor: Equatable, Codable, Sendable {
    var r: Double, g: Double, b: Double
    var ui: UIColor { UIColor(red: r, green: g, blue: b, alpha: 1) }
    /// 뚜렷한 색이 없는 캐릭터 (검은 머리·검은 눈 등)
    static let neutral = CardColor(r: 205 / 255, g: 208 / 255, b: 216 / 255)
}

/// 캐릭터 이름표 그림
enum NameCard {
    static let size: CGFloat = 1200
    static let background = UIColor(red: 18 / 255, green: 18 / 255, blue: 20 / 255, alpha: 1)
    static let barWidth: CGFloat = 0.09        // 왼쪽 색 띠
    private static let textWidth: CGFloat = 0.80, textCenter: CGFloat = 0.545, maxFont: CGFloat = 0.42, lineHeight: CGFloat = 1.18

    static func image(_ name: String, color: CardColor, size s: CGFloat = size) -> UIImage {
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1; f.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: s, height: s), format: f).image { c in
            background.setFill(); c.fill(CGRect(x: 0, y: 0, width: s, height: s))
            color.ui.setFill(); c.fill(CGRect(x: 0, y: 0, width: (s * barWidth).rounded(), height: s))
            let (lines, pt) = layout(name, s)
            let a = attributes(pt), h = pt * lineHeight
            var y = s / 2 - h * CGFloat(lines.count - 1) / 2
            for l in lines {
                let t = NSAttributedString(string: l, attributes: a)
                let font = a[.font] as! UIFont
                // 줄의 가운데(한글 높이 기준)를 y에 맞춘다
                t.draw(at: CGPoint(x: s * textCenter - t.size().width / 2, y: y - font.ascender + font.capHeight / 2))
                y += h
            }
        }
    }

    /// 가장 굵은 글씨. 한글 글꼴에는 아주 굵은 것이 없어서 테두리로 살짝 더 두껍게 한다
    private static func attributes(_ pt: CGFloat) -> [NSAttributedString.Key: Any] {
        [.font: UIFont.systemFont(ofSize: pt, weight: .black), .foregroundColor: UIColor.white, .strokeColor: UIColor.white, .strokeWidth: -3.0]
    }

    /// 이름을 한 줄~세 줄로 나눠 보고 글씨가 가장 크게 들어가는 쪽을 고른다
    private static func layout(_ name: String, _ s: CGFloat) -> ([String], CGFloat) {
        var words = name.split(separator: " ").map(String.init)
        if words.isEmpty { words = [name] }
        // 띄어쓰기 없는 긴 한글·일본어 이름은 가운데에서 나눌 수 있게
        var joiner = " "
        if words.count == 1, let w = words.first, w.count >= 6, w.unicodeScalars.allSatisfy({ $0.value > 0x2E80 }) {
            let k = (w.count + 1) / 2
            words = [String(w.prefix(k)), String(w.dropFirst(k))]; joiner = ""
        }
        var best: ([String], CGFloat) = ([words.joined(separator: joiner)], 0)
        let n = words.count
        for mask in 0..<(1 << min(n - 1, 8)) where mask.nonzeroBitCount <= 2 {
            var lines = [words[0]]
            for i in stride(from: 1, to: n, by: 1) {
                if i - 1 < 8 && mask >> (i - 1) & 1 == 1 { lines.append(words[i]) } else { lines[lines.count - 1] += joiner + words[i] }
            }
            let w = lines.map { ($0 as NSString).size(withAttributes: attributes(100)).width }.max() ?? 1
            let pt = min(s * maxFont, s * textWidth / w * 100, s * 0.86 / (CGFloat(lines.count) * lineHeight))
            if pt > best.1 + 0.5 { best = (lines, pt) }
        }
        return best
    }
}

/// 캐릭터의 분위기 색: 사진 여러 장에서 배경과 피부색을 빼고, 고루 나오는 색(머리·눈·옷)을 찾는다.
/// 사진이 3장은 넘어야 믿을 만하고, 9장쯤이면 넉넉하다
enum CharacterColor {
    private static let bins = 36, side = 48

    static func pick(_ images: [CGImage]) -> CardColor {
        let hs = images.compactMap(histogram)
        guard !hs.isEmpty else { return .neutral }
        var score = [Double](repeating: 0, count: bins), mean = score
        for h in hs {
            for k in 0..<bins {
                let a = min(h[k], 0.12), p = min(h[(k + bins - 1) % bins], 0.12), n = min(h[(k + 1) % bins], 0.12)
                score[k] += (a + 0.6 * p + 0.6 * n).squareRoot()      // 여러 장에 고루 나오는 색일수록 높게
                mean[k] += a
            }
        }
        let k = score.indices.max { score[$0] < score[$1] }!
        let top = score[k] / Double(hs.count)
        guard top * top >= 0.004 else { return .neutral }
        var x = 0.0, y = 0.0
        for d in -1...1 {
            let w = mean[(k + d + bins) % bins] + 1e-6, t = (Double(k + d) + 0.5) * 2 * .pi / Double(bins)
            x += w * cos(t); y += w * sin(t)
        }
        var hue = atan2(y, x) * 180 / .pi
        if hue < 0 { hue += 360 }
        return vivid(hue)
    }

    /// 한 장의 색상 분포 (가운데 위쪽을 중시하고, 가장자리에 많은 색은 배경으로 보고 뺀다)
    private static func histogram(_ im: CGImage) -> [Double]? {
        let s = side
        var px = [UInt8](repeating: 255, count: s * s * 4)
        let ok = px.withUnsafeMutableBytes { b -> Bool in
            guard let c = CGContext(data: b.baseAddress, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: s, height: s))
            c.interpolationQuality = .medium
            c.draw(im, in: CGRect(x: 0, y: 0, width: s, height: s))
            return true
        }
        guard ok else { return nil }
        var center = [Double](repeating: 0, count: bins), edge = center, cw = 0.0, ew = 0.0
        for j in 0..<s {
            for i in 0..<s {
                let x = Double(i) / Double(s - 1), y = Double(j) / Double(s - 1)
                let w = exp(-(pow((x - 0.5) / 0.28, 2) + pow((y - 0.42) / 0.34, 2)) / 2)
                let border = x < 0.1 || x > 0.9 || y < 0.08
                cw += w; if border { ew += 1 }
                let o = (j * s + i) * 4
                let (l, c, h) = oklch(Double(px[o]) / 255, Double(px[o + 1]) / 255, Double(px[o + 2]) / 255)
                let skin = h > 20 && h < 82 && l > 0.68 && c < 0.115
                guard c > 0.045, l > 0.16, l < 0.97, !skin else { continue }
                let v = min(c, 0.16) / 0.16, k = min(bins - 1, Int(h / 360 * Double(bins)))
                center[k] += v * w
                if border { edge[k] += v }
            }
        }
        return (0..<bins).map { max(0, center[$0] / cw - 0.8 * edge[$0] / max(ew, 1)) }
    }

    /// 검은 바탕에서 잘 보이는 밝고 선명한 색으로
    private static func vivid(_ hue: Double) -> CardColor {
        let t: [(h: Double, l: Double, c: Double)] = [(0, 0.70, 0.19), (28, 0.68, 0.20), (60, 0.77, 0.17), (95, 0.86, 0.17), (135, 0.80, 0.18), (165, 0.77, 0.14),
                                                      (200, 0.77, 0.13), (245, 0.72, 0.15), (290, 0.69, 0.17), (330, 0.72, 0.19), (360, 0.70, 0.19)]
        let i = max(1, t.firstIndex { $0.h >= hue } ?? t.count - 1), a = t[i - 1], b = t[i], f = (hue - a.h) / (b.h - a.h)
        let L = a.l + (b.l - a.l) * f
        var C = a.c + (b.c - a.c) * f
        let r = hue * .pi / 180
        while true {
            let x = C * cos(r), y = C * sin(r)
            let l = pow(L + 0.3963377774 * x + 0.2158037573 * y, 3), m = pow(L - 0.1055613458 * x - 0.0638541728 * y, 3), s = pow(L - 0.0894841775 * x - 1.2914855480 * y, 3)
            let v = [4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s, -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s, -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s]
            if v.allSatisfy({ $0 >= -0.001 && $0 <= 1.001 }) || C < 0.01 {
                let e = v.map { q -> Double in let z = min(1, max(0, q)); return z <= 0.0031308 ? 12.92 * z : 1.055 * pow(z, 1 / 2.4) - 0.055 }
                return CardColor(r: e[0], g: e[1], b: e[2])
            }
            C *= 0.96
        }
    }

    static func oklch(_ r: Double, _ g: Double, _ b: Double) -> (l: Double, c: Double, h: Double) {
        func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let R = lin(r), G = lin(g), B = lin(b)
        let l = cbrt(0.4122214708 * R + 0.5363325363 * G + 0.0514459929 * B)
        let m = cbrt(0.2119034982 * R + 0.6806995451 * G + 0.1073969566 * B)
        let s = cbrt(0.0883024619 * R + 0.2817188376 * G + 0.6299787005 * B)
        let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let x = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let y = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        var h = atan2(y, x) * 180 / .pi
        if h < 0 { h += 360 }
        return (L, (x * x + y * y).squareRoot(), h)
    }
}
