import SwiftUI
import Photos

/// 캐릭터마다 쓰는 색. 이름표 사진이 있으면 그 색을 그대로, 없으면 사진들에서 분위기 색을 골라 기억한다
@MainActor @Observable
final class CharColors {
    static let shared = CharColors()
    private struct Saved: Codable { var color: CardColor; var from: String; var count: Int }
    private var map: [String: Saved]
    @ObservationIgnored private var busy: Set<String> = []
    private static let key = "charColors"

    private init() {
        map = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Saved].self, from: $0) } ?? [:]
    }

    func color(_ char: String) -> Color {
        if char.isEmpty || char == NAILabels.none { return Color(uiColor: CardColor.neutral.ui) }
        return Color(uiColor: (map[char]?.color ?? .neutral).ui)
    }

    /// 아직 색이 없거나, 이름표가 새로 생겼거나, 사진이 부쩍 늘었으면 다시 고른다
    func ensure(_ char: String, count: Int, images: @escaping (Int) async -> [CGImage]) async {
        guard !char.isEmpty, char != NAILabels.none, !busy.contains(char) else { return }
        let label = NAILabels.asset(for: char), old = map[char]
        if let label { if old?.from == label { return } }
        else if let old, old.from == "auto", old.count >= 9 || count < max(old.count * 2, 3) { return }
        busy.insert(char)
        #if targetEnvironment(simulator)
        Self.log("시작 \(char) 이름표=\(label != nil) \(count)장")
        Task.detached(priority: .utility) { await Self.log("뒷작업 줄 차례 옴 (\(char))") }
        #endif
        defer { busy.remove(char) }
        if let label, let im = await Self.thumbs([label]).first, let c = Self.bar(im) { save(char, Saved(color: c, from: label, count: 0)); return }
        if old?.from == "auto", label != nil { return }
        let ims = await images(16)
        guard !ims.isEmpty else { return }
        let c = await Self.work { CharacterColor.pick(ims) }
        save(char, Saved(color: c, from: "auto", count: ims.count))
    }

    private func save(_ c: String, _ v: Saved) {
        #if targetEnvironment(simulator)
        Self.log("정함 \(c) \(v.from) \(v.color)")
        #endif
        map[c] = v
        UserDefaults.standard.set(try? JSONEncoder().encode(map), forKey: Self.key)
    }

    /// 고르게 띄엄띄엄 n개
    nonisolated static func spread<T>(_ a: [T], _ n: Int) -> [T] {
        a.count <= n ? a : (0..<n).map { a[$0 * a.count / n] }
    }

    /// 작은 그림들 (기기에 있는 것만)
    nonisolated static func thumbs(_ ids: [String]) async -> [CGImage] {
        await work {
            let o = PHImageRequestOptions()
            o.isSynchronous = true; o.deliveryMode = .highQualityFormat; o.resizeMode = .exact; o.isNetworkAccessAllowed = false
            var out: [CGImage] = []
            PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in
                PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: 120, height: 120), contentMode: .aspectFit, options: o) { i, _ in
                    if let c = i?.cgImage { out.append(c) }
                }
            }
            return out
        }
    }

    /// 전용 줄에서 처리한다 (켠 직후의 사진 분석 같은 긴 뒷작업에 밀리지 않게)
    nonisolated private static let queue = DispatchQueue(label: "charColors", qos: .userInitiated)
    nonisolated private static func work<T>(_ f: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in queue.async { c.resume(returning: f()) } }
    }

    #if targetEnvironment(simulator)
    private static let t0 = Date()
    static func log(_ s: String) {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("color.log")
        let old = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        try? (old + String(format: "%.2f ", Date().timeIntervalSince(t0)) + s + "\n").write(to: u, atomically: true, encoding: .utf8)
    }
    #endif

    /// 이름표 왼쪽 띠의 색 (이름표처럼 생기지 않았으면 nil)
    nonisolated private static func bar(_ im: CGImage) -> CardColor? {
        var px = [UInt8](repeating: 0, count: 100 * 100 * 4)
        px.withUnsafeMutableBytes { b in
            let c = CGContext(data: b.baseAddress, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            c?.draw(im, in: CGRect(x: 0, y: 0, width: 100, height: 100))
        }
        func at(_ x: Int, _ y: Int) -> (Int, Int, Int) { let o = (y * 100 + x) * 4; return (Int(px[o]), Int(px[o + 1]), Int(px[o + 2])) }
        let d = at(50, 3), c = at(4, 50)
        guard d.0 < 60, d.1 < 60, d.2 < 60 else { return nil }
        return CardColor(r: Double(c.0) / 255, g: Double(c.1) / 255, b: Double(c.2) / 255)
    }
}

/// 캐릭터 제목 줄: 이름표와 같은 디자인 (검은 띠, 캐릭터 색 막대, 굵은 흰 글씨)
struct CharHeader<Items: View, Trailing: View>: View {
    let char: String
    let count: Int
    let images: (Int) async -> [CGImage]
    @ViewBuilder let menu: () -> Items
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 0) {
            CharColors.shared.color(char).frame(width: 10)
            Menu { menu() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(char.isEmpty ? NAILabels.none : char).font(.title3.weight(.black)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.6)
                    Text("\(count)장").font(.footnote.weight(.bold)).foregroundStyle(.white.opacity(0.62))
                    Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.white.opacity(0.5))
                }
                .padding(.leading, 12).padding(.trailing, 8)
                .frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 8)
            trailing()
                .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                .padding(.trailing, 10)
        }
        .frame(height: 42)
        .background(Color(uiColor: NameCard.background))
        .task(id: "\(char)|\(count)|\(NAILabels.asset(for: char) ?? "")") { await CharColors.shared.ensure(char, count: count, images: images) }
    }
}

/// 제목 줄 안의 버튼
struct CharHeaderButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).padding(.horizontal, 12).padding(.vertical, 5).background(.white.opacity(0.16), in: .capsule).contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
