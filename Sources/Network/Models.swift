import Foundation
import Security

// MARK: - 서버 설정

enum FTPEncoding: String, Codable, CaseIterable, Identifiable {
    case auto, utf8, cp949
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "자동"
        case .utf8: return "UTF-8"
        case .cp949: return "EUC-KR (CP949)"
        }
    }
}

struct ServerConfig: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String = ""
    var host: String = ""
    var user: String = ""
    var port: Int = 21
    var path: String = "/"
    var encoding: FTPEncoding = .auto
    var useFTPS: Bool = false
    var lockWithBiometrics: Bool = false
    /// 잠금 방식: 0 없음, 1 이 기기에서 한 번만, 2 앱을 켤 때마다, 3 열 때마다 (nil = 예전 설정 따름)
    var lockMode: Int? = nil
    /// 잰 소리 크기를 서버(폴더 안 숨김 폴더 .photoviewer)에도 저장해 다른 기기와 함께 쓰기 (nil = 끔)
    var saveLoudness: Bool? = nil

    var syncLoudness: Bool { saveLoudness ?? false }

    var lock: Int { lockMode ?? (lockWithBiometrics ? 3 : 0) }

    var displayTitle: String { title.isEmpty ? host : title }
    var password: String { Keychain.get(id.uuidString) }

    var rootPathData: Data {
        var p = path.trimmingCharacters(in: .whitespaces)
        if p.isEmpty { p = "/" }
        if !p.hasPrefix("/") { p = "/" + p }
        return Data(p.utf8)
    }
}

final class ServerStore: ObservableObject {
    @Published private(set) var servers: [ServerConfig] = []
    private let key = "servers.v1"

    init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([ServerConfig].self, from: d) {
            servers = list
        }
    }

    func upsert(_ s: ServerConfig, password: String) {
        Keychain.set(password, for: s.id.uuidString)
        if let i = servers.firstIndex(where: { $0.id == s.id }) { servers[i] = s } else { servers.append(s) }
        FTPPool.shared.reset(serverID: s.id)
        save()
    }

    func delete(_ s: ServerConfig) {
        Keychain.set("", for: s.id.uuidString)
        servers.removeAll { $0.id == s.id }
        FTPPool.shared.reset(serverID: s.id)
        save()
    }

    func move(from: IndexSet, to: Int) {
        servers.move(fromOffsets: from, toOffset: to)
        save()
    }

    private func save() {
        if let d = try? JSONEncoder().encode(servers) { UserDefaults.standard.set(d, forKey: key) }
    }
}

/// 서버 잠금 통과 기록
enum ServerLock {
    nonisolated(unsafe) private static var thisLaunch: Set<UUID> = []

    static func needsUnlock(_ s: ServerConfig) -> Bool {
        switch s.lock {
        case 1: return Keychain.get("trust-" + s.id.uuidString) != "1"
        case 2: return !thisLaunch.contains(s.id)
        case 3: return true
        default: return false
        }
    }

    static func passed(_ s: ServerConfig) {
        thisLaunch.insert(s.id)
        DispatchQueue.main.async { FolderShortcuts.shared.lockTick += 1 }
        if s.lock == 1 { Keychain.set("1", for: "trust-" + s.id.uuidString) }
    }

    /// '다시 잠그기': 이 기기 통과 기록 지우기
    static func reset(_ s: ServerConfig) {
        thisLaunch.remove(s.id)
        DispatchQueue.main.async { FolderShortcuts.shared.lockTick += 1 }
        Keychain.set("", for: "trust-" + s.id.uuidString)
    }
}

enum Keychain {
    private static func base(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "FTPlay",
         kSecAttrAccount as String: key]
    }

    static func set(_ value: String, for key: String) {
        SecItemDelete(base(key) as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base(key)
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String {
        var q = base(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data {
            return String(decoding: d, as: UTF8.self)
        }
        return ""
    }
}

// MARK: - 원격 파일

enum MediaKind { case folder, video, audio, subtitle, image, text, pdf, other }

enum MediaTypes {
    /// AVPlayer가 HTTP 스트리밍으로 재생 가능한 포맷
    static let video: Set<String> = ["mp4", "m4v", "mov", "3gp"]
    /// 직접 만든 재생기(MKVPlayer)로 트는 포맷
    static let mkv: Set<String> = ["mkv", "webm", "mk3d", "ts", "m2ts", "mts", "flv"]
    /// 목록엔 보이지만 아이폰 기본 재생기(AVPlayer)로는 못 트는 포맷 (이 중 mkv는 위 재생기로)
    static let videoUnsupported: Set<String> = ["mkv", "mk3d", "avi", "wmv", "flv", "webm", "ts", "m2ts", "mts", "mpg", "mpeg", "rmvb", "asf"]
    static let audio: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "aif", "aiff", "caf", "m4b", "alac"]
    static let subtitle: Set<String> = ["smi", "sami", "srt", "vtt", "lrc", "ass", "ssa"]
    static let image: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tif", "tiff", "avif"]
    static let text: Set<String> = ["txt", "md", "markdown", "log", "json", "xml", "csv", "tsv", "ini", "cfg", "conf", "yml", "yaml", "nfo", "html", "htm", "js", "css", "py", "swift", "sh", "bat"]
    static let pdf: Set<String> = ["pdf"]

    static func mime(_ ext: String) -> String {
        switch ext {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "3gp": return "video/3gpp"
        case "mp3": return "audio/mpeg"
        case "m4a", "m4b", "alac": return "audio/mp4"
        case "aac": return "audio/aac"
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "aif", "aiff": return "audio/aiff"
        case "caf": return "audio/x-caf"
        default: return "application/octet-stream"
        }
    }
}

struct RemoteItem: Identifiable, Hashable {
    let name: String
    let pathData: Data       // 서버에서 받은 원본 바이트 그대로 (인코딩 문제 회피)
    let isDirectory: Bool
    let size: Int64?
    let modified: Date?

    var id: Data { pathData }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var baseName: String { (name as NSString).deletingPathExtension }

    var kind: MediaKind {
        if isDirectory { return .folder }
        let e = ext
        if MediaTypes.video.contains(e) || MediaTypes.videoUnsupported.contains(e) { return .video }
        if MediaTypes.audio.contains(e) { return .audio }
        if MediaTypes.subtitle.contains(e) { return .subtitle }
        if MediaTypes.image.contains(e) { return .image }
        if MediaTypes.text.contains(e) { return .text }
        if MediaTypes.pdf.contains(e) { return .pdf }
        return .other
    }

    var isNativePlayable: Bool {
        MediaTypes.video.contains(ext) || MediaTypes.audio.contains(ext)
    }

    /// 직접 만든 MKV 재생기로 트는 파일
    /// (안 되는 확장자도 내용은 다를 수 있어서 일단 이 재생기가 열어 보고 판단한다)
    var usesMKVEngine: Bool { MediaTypes.videoUnsupported.contains(ext) }
    /// 이 앱에서 틀 수 있는 파일 (기본 재생기 또는 MKV 재생기)
    var isPlayable: Bool { isNativePlayable || MediaTypes.mkv.contains(ext) }

    static func childPath(parent: Data, nameBytes: Data) -> Data {
        var p = parent
        if p.last != UInt8(ascii: "/") { p.append(UInt8(ascii: "/")) }
        p.append(nameBytes)
        return p
    }
}

// MARK: - 텍스트 디코딩

enum TextDecoding {
    static let cp949: String.Encoding = {
        let cf = CFStringEncoding(CFStringEncodings.dosKorean.rawValue)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }()

    /// 파일명/응답 한 줄 디코딩
    static func decodeName(_ data: Data, encoding: FTPEncoding) -> String {
        switch encoding {
        case .utf8: return String(decoding: data, as: UTF8.self)
        case .cp949: return String(data: data, encoding: cp949) ?? String(decoding: data, as: UTF8.self)
        case .auto:
            if let s = String(data: data, encoding: .utf8) { return s }
            if let s = String(data: data, encoding: cp949) { return s }
            return String(decoding: data, as: UTF8.self)
        }
    }

    static let eucKR: String.Encoding = {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)))
    }()
    static let shiftJIS: String.Encoding = {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosJapanese.rawValue)))
    }()

    /// 파일이 어떤 글자 방식으로 저장돼 있었는지 (고쳐서 저장할 때 그대로 지키려고)
    enum Format: CaseIterable { case utf8, utf8BOM, utf16LE, utf16BE, cp949, shiftJIS, eucJP }

    static func encoding(_ f: Format) -> String.Encoding {
        switch f {
        case .utf8, .utf8BOM: .utf8
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .cp949: cp949
        case .shiftJIS: shiftJIS
        case .eucJP: .japaneseEUC
        }
    }

    /// 끝이 글자 중간에서 잘린 표본도 읽히게 1~3바이트까지 줄여 가며 시도
    private static func strict(_ d: Data, _ e: String.Encoding) -> String? {
        for cut in 0...3 where d.count > cut {
            if let s = String(data: d.dropLast(cut), encoding: e) { return s }
        }
        return nil
    }

    /// BOM → UTF-8 → (한국어 CP949 / 일본어 Shift-JIS·EUC-JP 중 글자 분포로 판단)
    static func detect(_ data: Data) -> Format {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8BOM }
        if data.starts(with: [0xFF, 0xFE]) { return .utf16LE }
        if data.starts(with: [0xFE, 0xFF]) { return .utf16BE }
        if String(data: data, encoding: .utf8) != nil { return .utf8 }
        let sample = Data(data.prefix(64 * 1024))
        if strict(sample, .utf8) != nil && data.count > sample.count { return .utf8 }
        // BOM 없는 UTF-16: 한쪽 바이트에 0이 많음
        if sample.count >= 64 {
            var evenZero = 0, oddZero = 0
            for (i, b) in sample.prefix(4096).enumerated() where b == 0 { if i % 2 == 0 { evenZero += 1 } else { oddZero += 1 } }
            let n = min(4096, sample.count) / 2
            if oddZero > n / 3 && evenZero < n / 20 { return .utf16LE }
            if evenZero > n / 3 && oddZero < n / 20 { return .utf16BE }
        }
        var best: (Format, Int)?
        for f in [Format.cp949, .shiftJIS, .eucJP] {
            guard let s = strict(sample, encoding(f)) else { continue }
            var score = 0
            if f == .cp949 {
                // 자주 쓰는 한글(KS X 1001 2350자)은 가산, 드문 확장 한글은 감점 (일본어를 잘못 읽으면 드문 한글이 잔뜩 나옴)
                for ch in s.unicodeScalars where (0xAC00...0xD7A3).contains(ch.value) {
                    if String(ch).data(using: eucKR) != nil { score += 2 } else { score -= 3 }
                }
            } else {
                for ch in s.unicodeScalars where (0x3040...0x30FF).contains(ch.value) { score += 2 }   // 히라가나·가타카나
                for ch in s.unicodeScalars where (0xAC00...0xD7A3).contains(ch.value) { score += 1 }
            }
            if best == nil || score > best!.1 { best = (f, score) }
        }
        return best?.0 ?? .utf8
    }

    /// 글 → 바이트. 그 방식으로 못 담는 글자가 있으면 nil
    static func encode(_ text: String, as f: Format) -> Data? {
        switch f {
        case .utf8: return Data(text.utf8)
        case .utf8BOM: return Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
        case .utf16LE: return text.data(using: .utf16LittleEndian).map { Data([0xFF, 0xFE]) + $0 }
        case .utf16BE: return text.data(using: .utf16BigEndian).map { Data([0xFE, 0xFF]) + $0 }
        default: return text.data(using: encoding(f), allowLossyConversion: false)
        }
    }
    static func name(_ f: Format) -> String {
        switch f {
        case .utf8: "UTF-8"
        case .utf8BOM: "UTF-8 (BOM)"
        case .utf16LE, .utf16BE: "UTF-16"
        case .cp949: "CP949 (한국어)"
        case .shiftJIS: "Shift-JIS (일본어)"
        case .eucJP: "EUC-JP (일본어)"
        }
    }

    /// 정해진 방식으로 읽기 (BOM은 떼고, 못 읽는 바이트는 �로)
    static func decode(_ data: Data, as f: Format) -> String {
        switch f {
        case .utf8BOM: return String(decoding: data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...], as: UTF8.self)
        case .utf8: return String(decoding: data, as: UTF8.self)
        case .utf16LE, .utf16BE:
            let body = (data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])) ? data.dropFirst(2) : data[...]
            return (String(data: Data(body), encoding: encoding(f)) ?? "").replacingOccurrences(of: "\u{FEFF}", with: "")
        default:
            return strict(data, encoding(f)) ?? String(data: data, encoding: encoding(f)) ?? String(decoding: data, as: UTF8.self)
        }
    }

    static func decodeText(_ data: Data) -> String { decode(data, as: detect(data)) }
}

// MARK: - 이어보기 위치

enum PositionStore {
    private static func key(_ server: ServerConfig, _ item: RemoteItem) -> String {
        "pos.\(server.id.uuidString).\(item.pathData.base64EncodedString())"
    }
    static func get(_ server: ServerConfig, _ item: RemoteItem) -> Double {
        UserDefaults.standard.double(forKey: key(server, item))
    }
    static func set(_ server: ServerConfig, _ item: RemoteItem, _ t: Double) {
        UserDefaults.standard.set(t, forKey: key(server, item))
    }
    static func clear(_ server: ServerConfig, _ item: RemoteItem) {
        UserDefaults.standard.removeObject(forKey: key(server, item))
    }
    /// 파일 이름이 바뀌거나 옮겨졌을 때 이어 보기 위치도 따라가게
    static func move(_ server: ServerConfig, from: Data, to: Data) {
        let d = UserDefaults.standard
        let a = "pos.\(server.id.uuidString).\(from.base64EncodedString())"
        let b = "pos.\(server.id.uuidString).\(to.base64EncodedString())"
        guard let v = d.object(forKey: a) else { return }
        d.set(v, forKey: b); d.removeObject(forKey: a)
    }
    /// 폴더가 바뀌었을 때: 그 안 파일들의 위치를 모두 옮긴다
    static func moveFolder(_ server: ServerConfig, from: Data, to: Data) {
        let d = UserDefaults.standard
        let prefix = "pos.\(server.id.uuidString)."
        var dirSlash = from; dirSlash.append(0x2F)
        for (k, v) in d.dictionaryRepresentation() where k.hasPrefix(prefix) {
            guard let p = Data(base64Encoded: String(k.dropFirst(prefix.count))), p.starts(with: dirSlash) else { continue }
            var np = to; np.append(p.dropFirst(from.count))
            d.set(v, forKey: prefix + np.base64EncodedString()); d.removeObject(forKey: k)
        }
    }
    static func remove(_ server: ServerConfig, _ path: Data) {
        UserDefaults.standard.removeObject(forKey: "pos.\(server.id.uuidString).\(path.base64EncodedString())")
    }
}

func formatTime(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "--:--" }
    let s = Int(t)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

func formatSize(_ n: Int64?) -> String {
    guard let n else { return "" }
    return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}
