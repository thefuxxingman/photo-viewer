import Foundation
import SwiftUI
import UIKit

struct SubtitleCue: Hashable {
    let start: Double
    let end: Double
    let text: String
    /// 꾸밈 태그(<b> <i> <u> <font color> 등)가 있으면 태그를 남긴 원문. 없으면 nil
    var markup: String? = nil
}

struct SubtitleTrack {
    let name: String
    let cues: [SubtitleCue]      // start 기준 정렬
    let isLyrics: Bool

    /// t 시점의 큐 인덱스 (마지막으로 시작된 큐)
    func lastStartedIndex(at t: Double) -> Int? {
        var lo = 0, hi = cues.count - 1, ans: Int? = nil
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= t { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return ans
    }

    /// 현재 표시할 텍스트 (겹치는 큐 포함)
    func text(at t: Double) -> String {
        guard let idx = lastStartedIndex(at: t) else { return "" }
        var parts: [String] = []
        for k in max(0, idx - 4)...idx where cues[k].end > t {
            parts.append(cues[k].text)
        }
        return parts.joined(separator: "\n")
    }

    /// 가사 모드: 현재 줄 인덱스 (끝났어도 다음 줄 전까지 유지)
    func lyricIndex(at t: Double) -> Int? { lastStartedIndex(at: t) }
}

enum SubtitleParser {
    static func parse(data: Data, ext: String, name: String) -> SubtitleTrack? {
        let text = TextDecoding.decodeText(data)
        let cues: [SubtitleCue]
        switch ext.lowercased() {
        case "smi", "sami": cues = parseSMI(text)
        case "lrc": cues = parseLRC(text)
        case "ass", "ssa": cues = parseASS(text)
        default: cues = parseSRTorVTT(text)
        }
        guard !cues.isEmpty else { return nil }
        return SubtitleTrack(name: name, cues: cues.sorted { $0.start < $1.start }, isLyrics: ext.lowercased() == "lrc")
    }

    // MARK: 공통

    static func timestamp(_ raw: String) -> Double? {
        let t = raw.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        let comps = t.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard !comps.isEmpty, comps.count <= 3 else { return nil }
        var secs = 0.0
        for c in comps {
            guard let v = Double(c) else { return nil }
            secs = secs * 60 + v
        }
        return secs
    }

    static func stripTags(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
        return decodeEntities(out)
    }

    static func decodeEntities(_ s: String) -> String {
        var out = s
        let map = ["&nbsp;": " ", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&amp;": "&"]
        for (k, v) in map { out = out.replacingOccurrences(of: k, with: v, options: .caseInsensitive) }
        return out
    }

    private static func normalizeNewlines(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private static func cleanLines(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    // MARK: SRT / VTT

    static func parseSRTorVTT(_ s: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let lines = normalizeNewlines(s).components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.contains("-->") {
                let p = line.components(separatedBy: "-->")
                if p.count == 2, let st = timestamp(p[0]), let en = timestamp(p[1]) {
                    var body: [String] = []
                    i += 1
                    while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        if lines[i].contains("-->") { break }
                        body.append(lines[i]); i += 1
                    }
                    let raw = body.joined(separator: "\n")
                    let text = cleanLines(stripTags(raw))
                    if !text.isEmpty { cues.append(SubtitleCue(start: st, end: en, text: text, markup: styled(raw))) }
                    continue
                }
            }
            i += 1
        }
        return cues
    }

    // MARK: SMI (SAMI)

    static func parseSMI(_ s: String) -> [SubtitleCue] {
        let src = s as NSString
        guard let syncRx = try? NSRegularExpression(pattern: "<sync[^>]*?start\\s*=\\s*[\"']?(\\d+)[^>]*>", options: .caseInsensitive),
              let pRx = try? NSRegularExpression(pattern: "<p([^>]*)>", options: .caseInsensitive),
              let classRx = try? NSRegularExpression(pattern: "class\\s*=\\s*[\"']?([A-Za-z0-9_\\-]+)", options: .caseInsensitive)
        else { return [] }

        let syncs = syncRx.matches(in: s, range: NSRange(location: 0, length: src.length))
        struct Sync { let start: Double; var byClass: [String: String]; var rawByClass: [String: String] = [:] }
        var list: [Sync] = []
        var classOrder: [String] = []

        for (i, m) in syncs.enumerated() {
            let start = (Double(src.substring(with: m.range(at: 1))) ?? 0) / 1000
            let bodyStart = m.range.location + m.range.length
            let bodyEnd = i + 1 < syncs.count ? syncs[i + 1].range.location : src.length
            let body = src.substring(with: NSRange(location: bodyStart, length: max(0, bodyEnd - bodyStart))) as NSString

            var byClass: [String: String] = [:]
            var rawByClass: [String: String] = [:]
            let ps = pRx.matches(in: body as String, range: NSRange(location: 0, length: body.length))
            if ps.isEmpty {
                byClass[""] = smiText(body as String)
                rawByClass[""] = smiRaw(body as String)
            } else {
                for (j, pm) in ps.enumerated() {
                    let attrs = body.substring(with: pm.range(at: 1))
                    var cls = ""
                    if let cm = classRx.firstMatch(in: attrs, range: NSRange(location: 0, length: (attrs as NSString).length)) {
                        cls = (attrs as NSString).substring(with: cm.range(at: 1)).uppercased()
                    }
                    let tStart = pm.range.location + pm.range.length
                    let tEnd = j + 1 < ps.count ? ps[j + 1].range.location : body.length
                    let piece = body.substring(with: NSRange(location: tStart, length: max(0, tEnd - tStart)))
                    byClass[cls] = smiText(piece)
                    rawByClass[cls] = smiRaw(piece)
                    if !classOrder.contains(cls) { classOrder.append(cls) }
                }
            }
            list.append(Sync(start: start, byClass: byClass, rawByClass: rawByClass))
        }

        // 한국어 클래스 우선
        let preferred = classOrder.first { $0.contains("KR") || $0.contains("KO") } ?? classOrder.first ?? ""
        let filtered = list.filter { $0.byClass[preferred] != nil || $0.byClass[""] != nil }

        var cues: [SubtitleCue] = []
        for (i, sy) in filtered.enumerated() {
            let text = sy.byClass[preferred] ?? sy.byClass[""] ?? ""
            guard !text.isEmpty else { continue }
            let end = i + 1 < filtered.count ? filtered[i + 1].start : sy.start + 5
            let raw = sy.rawByClass[preferred] ?? sy.rawByClass[""]
            if end > sy.start { cues.append(SubtitleCue(start: sy.start, end: end, text: text, markup: raw.flatMap(styled))) }
        }
        return cues
    }

    /// 꾸밈 태그가 있으면 원문(태그 포함)을, 없으면 nil
    static func styled(_ raw: String) -> String? {
        guard raw.range(of: "<\\s*(b|i|u|s|strong|em|font|c\\.)[\\s>.]", options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return normalizeNewlines(raw).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// SMI 한 덩어리: 줄바꿈 정리만 하고 꾸밈 태그는 남김
    private static func smiRaw(_ raw: String) -> String {
        var t = normalizeNewlines(raw).replacingOccurrences(of: "\n", with: " ")
        t = t.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: "</?(body|sami|html)[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        return t
    }

    private static func smiText(_ raw: String) -> String {
        var t = normalizeNewlines(raw).replacingOccurrences(of: "\n", with: " ")
        t = t.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: "</?(body|sami|html)[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        t = stripTags(t)
        return cleanLines(t)
    }

    // MARK: LRC

    static func parseLRC(_ s: String) -> [SubtitleCue] {
        var offset = 0.0
        var raw: [(Double, String)] = []
        guard let tagRx = try? NSRegularExpression(pattern: "^\\[(\\d{1,3}):(\\d{1,2})(?:[.:](\\d{1,3}))?\\]") else { return [] }

        for var line in normalizeNewlines(s).components(separatedBy: "\n") {
            line = line.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("[offset:") {
                let v = lower.dropFirst(8).replacingOccurrences(of: "]", with: "").trimmingCharacters(in: .whitespaces)
                offset = (Double(v) ?? 0) / 1000
                continue
            }
            var times: [Double] = []
            while let m = tagRx.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) {
                let ns = line as NSString
                let mm = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let ss = Double(ns.substring(with: m.range(at: 2))) ?? 0
                var frac = 0.0
                if m.range(at: 3).location != NSNotFound {
                    let f = ns.substring(with: m.range(at: 3))
                    frac = (Double(f) ?? 0) / pow(10, Double(f.count))
                }
                times.append(mm * 60 + ss + frac)
                line = ns.substring(from: m.range.location + m.range.length)
            }
            guard !times.isEmpty else { continue }
            // 확장 LRC의 단어 타임태그 <00:01.23> 제거
            let text = line.replacingOccurrences(of: "<\\d{1,3}:\\d{1,2}(?:[.:]\\d{1,3})?>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            for t in times { raw.append((max(0, t - offset), text)) }
        }
        raw.sort { $0.0 < $1.0 }

        var cues: [SubtitleCue] = []
        for (i, r) in raw.enumerated() where !r.1.isEmpty {
            let end = i + 1 < raw.count ? raw[i + 1].0 : r.0 + 8
            cues.append(SubtitleCue(start: r.0, end: max(end, r.0 + 0.1), text: r.1))
        }
        return cues
    }

    // MARK: ASS / SSA

    static func parseASS(_ s: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for line in normalizeNewlines(s).components(separatedBy: "\n") where line.hasPrefix("Dialogue:") {
            let fields = line.dropFirst(9).split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
            guard fields.count == 10, let st = timestamp(String(fields[1])), let en = timestamp(String(fields[2])) else { continue }
            var t = String(fields[9])
            t = t.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
            t = t.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: " ")
            t = cleanLines(t)
            if !t.isEmpty { cues.append(SubtitleCue(start: st, end: en, text: t)) }
        }
        return cues
    }
}


// MARK: - 자막 꾸밈 (굵게·기울임·밑줄·취소선·글자 색)

enum SubtitleMarkup {
    static let enabledKey = "subFileStyle"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    /// 지금 자막의 '태그 뺀 글 → 태그 있는 원문' (꾸밈이 있는 줄만)
    static var map: [String: String] = [:]
    private static var cache: [String: [Run]] = [:]

    static func load(_ track: SubtitleTrack?) {
        var m: [String: String] = [:]
        for c in track?.cues ?? [] {
            guard let mk = c.markup else { continue }
            m[c.text] = mk
            // 한 줄로 이어 붙여 보여 주는 곳(가사 PIP 등)에서도 찾을 수 있게
            if c.text.contains("\n") { m[c.text.replacingOccurrences(of: "\n", with: " ")] = mk }
        }
        map = m
        cache = [:]
    }

    struct Run { var text: String; var b = false, i = false, u = false, s = false; var color: UIColor? }

    /// 글 하나를 꾸밈 조각으로 (꾸밈 없는 글이면 nil)
    static func runs(_ plain: String) -> [Run]? {
        guard enabled, !map.isEmpty, !plain.isEmpty else { return nil }
        if let c = cache[plain] { return c }
        var out: [Run]?
        if let mk = map[plain] {
            out = parse(mk)
        } else {
            // 여러 자막이 겹쳐 한꺼번에 보일 때: 줄마다 찾아본다
            let lines = plain.components(separatedBy: "\n")
            if lines.count > 1 {
                var all: [Run] = [], any = false
                for (k, l) in lines.enumerated() {
                    if k > 0 { all.append(Run(text: "\n")) }
                    if let mk = map[l] { all += parse(mk); any = true } else { all.append(Run(text: l)) }
                }
                out = any ? all : nil
            }
        }
        if cache.count > 500 { cache.removeAll() }
        if let out { cache[plain] = out }
        return out
    }

    private static func parse(_ markup: String) -> [Run] {
        var runs: [Run] = []
        var stack: [(String, Run)] = []
        var cur = Run(text: "")
        let ns = markup as NSString
        guard let rx = try? NSRegularExpression(pattern: "<[^>]+>|[^<]+") else { return [Run(text: markup)] }
        for m in rx.matches(in: markup, range: NSRange(location: 0, length: ns.length)) {
            let tok = ns.substring(with: m.range)
            if tok.hasPrefix("<") {
                let inner = tok.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                let closing = inner.hasPrefix("/")
                let body = closing ? String(inner.dropFirst()).trimmingCharacters(in: .whitespaces) : inner
                let name = body.split(whereSeparator: { $0 == " " || $0 == "." }).first.map { $0.lowercased() } ?? ""
                if name == "br" { var r = cur; r.text = "\n"; runs.append(r); continue }
                guard ["b", "strong", "i", "em", "u", "s", "strike", "font", "c", "span"].contains(name) else { continue }
                if closing {
                    if let k = stack.lastIndex(where: { $0.0 == name }) { cur = stack[k].1; stack.removeSubrange(k...) }
                } else {
                    stack.append((name, cur))
                    switch name {
                    case "b", "strong": cur.b = true
                    case "i", "em": cur.i = true
                    case "u": cur.u = true
                    case "s", "strike": cur.s = true
                    case "font", "span":
                        if let v = attr(body, "color") ?? styleColor(body), let c = color(v) { cur.color = c }
                    case "c":
                        // VTT: <c.yellow> 같은 색 이름 클래스
                        for cls in body.split(separator: ".").dropFirst() { if let c = color(String(cls)) { cur.color = c } }
                    default: break
                    }
                }
            } else {
                var r = cur
                r.text = SubtitleParser.decodeEntities(tok.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression))
                if !r.text.isEmpty { runs.append(r) }
            }
        }
        // 줄 앞뒤 공백 정리
        return runs
    }

    private static func attr(_ tag: String, _ key: String) -> String? {
        guard let r = tag.range(of: "\(key)\\s*=\\s*[\"']?([^\"' >]+)", options: [.regularExpression, .caseInsensitive]) else { return nil }
        let s = String(tag[r])
        guard let eq = s.firstIndex(of: "=") else { return nil }
        return s[s.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
    }

    private static func styleColor(_ tag: String) -> String? {
        guard let r = tag.range(of: "color\\s*:\\s*([#A-Za-z0-9]+)", options: [.regularExpression, .caseInsensitive]) else { return nil }
        let s = String(tag[r])
        return s.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static let named: [String: UInt32] = [
        "white": 0xFFFFFF, "black": 0x000000, "red": 0xFF0000, "lime": 0x00FF00, "green": 0x00C000, "blue": 0x3366FF,
        "yellow": 0xFFFF00, "cyan": 0x00FFFF, "aqua": 0x00FFFF, "magenta": 0xFF00FF, "fuchsia": 0xFF00FF,
        "orange": 0xFFA500, "pink": 0xFFC0CB, "purple": 0xB070FF, "gray": 0x9E9E9E, "grey": 0x9E9E9E,
        "silver": 0xC0C0C0, "maroon": 0xB03030, "navy": 0x5070FF, "olive": 0xB0B000, "teal": 0x00B0B0, "gold": 0xFFD700,
        "skyblue": 0x87CEEB, "violet": 0xEE82EE, "brown": 0xC08040,
    ]

    static func color(_ raw: String) -> UIColor? {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if let v = named[s] { return rgb(v) }
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return rgb(v)
    }

    private static func rgb(_ v: UInt32) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    // MARK: 배경과 비슷한 색에 테두리

    /// 색의 밝기 (WCAG 상대 휘도, 0~1)
    static func luminance(_ c: UIColor) -> CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard c.getRed(&r, green: &g, blue: &b, alpha: &a) else { return 0.5 }
        func lin(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((min(max(v, 0), 1) + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    /// 이 글자 색이 배경 위에서 잘 안 보이나 (대비 3:1 미만)
    static func needsHalo(_ c: UIColor, darkBG: Bool) -> Bool {
        let l = luminance(c)
        let ratio = darkBG ? (l + 0.05) / 0.05 : 1.05 / (l + 0.05)
        return ratio < 3
    }

    /// 테두리 층: 잘 안 보이는 색 글자만 테두리 색, 나머지는 투명
    static func halo(_ plain: String, oneLine: Bool = false, darkBG: Bool) -> AttributedString? {
        guard let rs = runs(plain), rs.contains(where: { $0.color.map { needsHalo($0, darkBG: darkBG) } ?? false }) else { return nil }
        let edge = darkBG ? Color.white : Color.black
        var out = AttributedString()
        for r in rs {
            var a = piece(r, oneLine: oneLine)
            a.foregroundColor = (r.color.map { needsHalo($0, darkBG: darkBG) } ?? false) ? edge : .clear
            a.underlineStyle = nil; a.strikethroughStyle = nil
            out += a
        }
        return out
    }

    private static func piece(_ r: Run, oneLine: Bool) -> AttributedString {
        var a = AttributedString(oneLine ? r.text.replacingOccurrences(of: "\n", with: " ") : r.text)
        var intent: InlinePresentationIntent = []
        if r.b { intent.insert(.stronglyEmphasized) }
        if r.i { intent.insert(.emphasized) }
        if !intent.isEmpty { a.inlinePresentationIntent = intent }
        return a
    }

    /// SwiftUI용 (줄바꿈을 띄어쓰기로 바꿀 수 있음)
    static func attributed(_ plain: String, oneLine: Bool = false) -> AttributedString? {
        guard let rs = runs(plain) else { return nil }
        var out = AttributedString()
        for r in rs {
            var a = AttributedString(oneLine ? r.text.replacingOccurrences(of: "\n", with: " ") : r.text)
            var intent: InlinePresentationIntent = []
            if r.b { intent.insert(.stronglyEmphasized) }
            if r.i { intent.insert(.emphasized) }
            if !intent.isEmpty { a.inlinePresentationIntent = intent }
            if r.u { a.underlineStyle = .single }
            if r.s { a.strikethroughStyle = .single }
            if let c = r.color { a.foregroundColor = Color(c) }
            out += a
        }
        return out
    }

    /// 그림으로 그릴 때 (가사 PIP). haloOnly: 잘 안 보이는 색 글자만 테두리 색으로, 나머지는 투명 (없으면 nil)
    static func ns(_ plain: String, font: UIFont, color: UIColor, para: NSParagraphStyle,
                   haloOnly darkBG: Bool? = nil) -> NSAttributedString? {
        guard let rs = runs(plain) else { return nil }
        if let darkBG, !rs.contains(where: { $0.color.map { needsHalo($0, darkBG: darkBG) } ?? false }) { return nil }
        let out = NSMutableAttributedString()
        for r in rs {
            var f = font
            var traits = font.fontDescriptor.symbolicTraits
            if r.b { traits.insert(.traitBold) }
            if r.i { traits.insert(.traitItalic) }
            if let d = font.fontDescriptor.withSymbolicTraits(traits) { f = UIFont(descriptor: d, size: font.pointSize) }
            var at: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: r.color ?? color, .paragraphStyle: para]
            if let darkBG {
                let bad = r.color.map { needsHalo($0, darkBG: darkBG) } ?? false
                at[.foregroundColor] = bad ? (darkBG ? UIColor.white : UIColor.black) : UIColor.clear
            } else {
                if r.u { at[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if r.s { at[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            // 한 줄로 이어 붙인 글이면 원문의 줄바꿈도 띄어쓰기로
            out.append(NSAttributedString(string: plain.contains("\n") ? r.text : r.text.replacingOccurrences(of: "\n", with: " "), attributes: at))
        }
        return out
    }
}

extension Text {
    /// 꾸밈이 있으면 꾸민 글, 없으면 그냥 글
    init(subtitle plain: String, oneLine: Bool = false) {
        if let a = SubtitleMarkup.attributed(plain, oneLine: oneLine) { self.init(a) }
        else { self.init(oneLine ? plain.replacingOccurrences(of: "\n", with: " ") : plain) }
    }
}

/// 꾸밈 있는 자막 글 + 배경과 비슷한 색 글자에만 얇은 테두리
/// (하얀 배경엔 검은 테두리, 검은 배경엔 흰 테두리)
struct SubtitleText: View {
    let plain: String
    var oneLine = false
    /// nil이면 화면 모드(라이트/다크)로 판단
    var darkBG: Bool? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let main = SubtitleMarkup.attributed(plain, oneLine: oneLine) {
            let dark = darkBG ?? (scheme == .dark)
            ZStack {
                if let h = SubtitleMarkup.halo(plain, oneLine: oneLine, darkBG: dark) {
                    let c = dark ? Color.white : Color.black
                    Text(h)
                        .shadow(color: c, radius: 0, x: 0.8, y: 0.8)
                        .shadow(color: c, radius: 0, x: -0.8, y: -0.8)
                        .shadow(color: c, radius: 0, x: 0.8, y: -0.8)
                        .shadow(color: c, radius: 0, x: -0.8, y: 0.8)
                        .accessibilityHidden(true)
                }
                Text(main)
            }
        } else {
            Text(oneLine ? plain.replacingOccurrences(of: "\n", with: " ") : plain)
        }
    }
}
