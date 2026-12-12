import Foundation

struct SubtitleCue: Hashable {
    let start: Double
    let end: Double
    let text: String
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
                    let text = cleanLines(stripTags(body.joined(separator: "\n")))
                    if !text.isEmpty { cues.append(SubtitleCue(start: st, end: en, text: text)) }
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
        struct Sync { let start: Double; var byClass: [String: String] }
        var list: [Sync] = []
        var classOrder: [String] = []

        for (i, m) in syncs.enumerated() {
            let start = (Double(src.substring(with: m.range(at: 1))) ?? 0) / 1000
            let bodyStart = m.range.location + m.range.length
            let bodyEnd = i + 1 < syncs.count ? syncs[i + 1].range.location : src.length
            let body = src.substring(with: NSRange(location: bodyStart, length: max(0, bodyEnd - bodyStart))) as NSString

            var byClass: [String: String] = [:]
            let ps = pRx.matches(in: body as String, range: NSRange(location: 0, length: body.length))
            if ps.isEmpty {
                byClass[""] = smiText(body as String)
            } else {
                for (j, pm) in ps.enumerated() {
                    let attrs = body.substring(with: pm.range(at: 1))
                    var cls = ""
                    if let cm = classRx.firstMatch(in: attrs, range: NSRange(location: 0, length: (attrs as NSString).length)) {
                        cls = (attrs as NSString).substring(with: cm.range(at: 1)).uppercased()
                    }
                    let tStart = pm.range.location + pm.range.length
                    let tEnd = j + 1 < ps.count ? ps[j + 1].range.location : body.length
                    byClass[cls] = smiText(body.substring(with: NSRange(location: tStart, length: max(0, tEnd - tStart))))
                    if !classOrder.contains(cls) { classOrder.append(cls) }
                }
            }
            list.append(Sync(start: start, byClass: byClass))
        }

        // 한국어 클래스 우선
        let preferred = classOrder.first { $0.contains("KR") || $0.contains("KO") } ?? classOrder.first ?? ""
        let filtered = list.filter { $0.byClass[preferred] != nil || $0.byClass[""] != nil }

        var cues: [SubtitleCue] = []
        for (i, sy) in filtered.enumerated() {
            let text = sy.byClass[preferred] ?? sy.byClass[""] ?? ""
            guard !text.isEmpty else { continue }
            let end = i + 1 < filtered.count ? filtered[i + 1].start : sy.start + 5
            if end > sy.start { cues.append(SubtitleCue(start: sy.start, end: end, text: text)) }
        }
        return cues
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
