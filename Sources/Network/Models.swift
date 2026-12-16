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
        if s.lock == 1 { Keychain.set("1", for: "trust-" + s.id.uuidString) }
    }

    /// '다시 잠그기': 이 기기 통과 기록 지우기
    static func reset(_ s: ServerConfig) {
        thisLaunch.remove(s.id)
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
    /// 목록엔 보이지만 현재 엔진(AVPlayer)으론 재생 불가 → VLC 엔진 추가 시 지원
    static let videoUnsupported: Set<String> = ["mkv", "avi", "wmv", "flv", "webm", "ts", "m2ts", "mpg", "mpeg", "rmvb", "asf"]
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

    /// 자막 파일: BOM → UTF-8 → CP949
    /// 파일이 어떤 글자 방식으로 저장돼 있었는지 (고쳐서 저장할 때 그대로 지키려고)
    enum Format { case utf8, utf8BOM, utf16LE, utf16BE, cp949 }
    static func detect(_ data: Data) -> Format {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8BOM }
        if data.starts(with: [0xFF, 0xFE]) { return .utf16LE }
        if data.starts(with: [0xFE, 0xFF]) { return .utf16BE }
        if String(data: data, encoding: .utf8) != nil { return .utf8 }
        if String(data: data, encoding: cp949) != nil { return .cp949 }
        return .utf8
    }
    /// 글 → 바이트. 그 방식으로 못 담는 글자가 있으면 nil
    static func encode(_ text: String, as f: Format) -> Data? {
        switch f {
        case .utf8: return Data(text.utf8)
        case .utf8BOM: return Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
        case .utf16LE: return text.data(using: .utf16LittleEndian).map { Data([0xFF, 0xFE]) + $0 }
        case .utf16BE: return text.data(using: .utf16BigEndian).map { Data([0xFE, 0xFF]) + $0 }
        case .cp949: return text.data(using: cp949, allowLossyConversion: false)
        }
    }
    static func name(_ f: Format) -> String {
        switch f {
        case .utf8: "UTF-8"
        case .utf8BOM: "UTF-8 (BOM)"
        case .utf16LE, .utf16BE: "UTF-16"
        case .cp949: "CP949"
        }
    }

    static func decodeText(_ data: Data) -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            let s = String(data: data, encoding: .utf16) ?? ""
            return s.replacingOccurrences(of: "\u{FEFF}", with: "")
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: cp949) { return s }
        return String(decoding: data, as: UTF8.self)
    }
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
