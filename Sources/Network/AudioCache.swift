import Foundation
import CryptoKit

/// MP3·FLAC은 정확한 위치를 알려면 어차피 파일 전체를 읽어야 해서,
/// FTP에서 처음부터 끝까지 한 번에 내려받아 휴대폰에 두고 거기서 재생한다.
/// (스트리밍으로 정확한 위치를 계산하면 아이폰이 잘게 여러 번 나눠 읽느라 훨씬 느리고, FLAC은 실패해 다시 여는 일도 있었다)
/// 한 번 받은 파일은 보관해 두어 다시 열면 바로 재생. 한도를 넘으면 오래 안 들은 것부터 지운다.
enum AudioCache {
    static let limitKey = "audioCacheLimitGB"
    static var limitBytes: Int64 {
        let gb = UserDefaults.standard.object(forKey: limitKey) as? Double ?? 5
        return Int64(gb * 1_000_000_000)
    }

    static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("audio-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func wants(_ item: RemoteItem) -> Bool { item.ext == "mp3" || item.ext == "flac" }

    /// 서버·경로·크기·수정 시각이 같으면 같은 파일로 본다 (서버에서 바뀌면 새로 받음)
    static func url(_ server: ServerConfig, _ item: RemoteItem) -> URL {
        let key = "\(server.id.uuidString)|\(item.pathData.base64EncodedString())|\(item.size ?? -1)|\(item.modified?.timeIntervalSince1970 ?? 0)"
        let h = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
        return dir.appendingPathComponent(String(h) + "." + item.ext)
    }

    static func cached(_ server: ServerConfig, _ item: RemoteItem) -> URL? {
        let u = url(server, item)
        guard FileManager.default.fileExists(atPath: u.path) else { return nil }
        // 최근에 들은 것으로 표시 (오래 안 들은 것부터 지우려고)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
        return u
    }

    final class Cancel: @unchecked Sendable { var flag = false }

    /// 처음부터 끝까지 내려받기. progress는 0~1 (크기를 모르면 nil)
    static func download(_ server: ServerConfig, _ item: RemoteItem, cancel: Cancel,
                         progress: @escaping @Sendable (Double?) -> Void) throws -> URL {
        let dest = url(server, item)
        let tmp = dest.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: tmp)
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil),
              let h = try? FileHandle(forWritingTo: tmp) else { throw FTPError("임시 파일을 만들 수 없어요") }
        var got: Int64 = 0
        let total = item.size ?? 0
        var lastReport = Date.distantPast
        var attempt = 0
        defer { try? h.close() }
        while true {
            do {
                try FTPPool.shared.with(server, lane: .stream) { c in
                    _ = try c.retrieve(item.pathData, offset: got) { chunk in
                        if cancel.flag { return false }
                        do { try h.write(contentsOf: UnsafeRawBufferPointer(chunk)) } catch { return false }
                        got += Int64(chunk.count)
                        if Date().timeIntervalSince(lastReport) > 0.2 {
                            lastReport = Date()
                            progress(total > 0 ? min(1, Double(got) / Double(total)) : nil)
                        }
                        return true
                    }
                }
            } catch {
                if cancel.flag { break }
                attempt += 1
                if attempt > 3 { try? FileManager.default.removeItem(at: tmp); throw error }
                Thread.sleep(forTimeInterval: 0.5 * Double(attempt))
                continue   // 받은 데까지는 두고 이어서
            }
            break
        }
        if cancel.flag { try? FileManager.default.removeItem(at: tmp); throw CancellationError() }
        if total > 0 && got < total {
            try? FileManager.default.removeItem(at: tmp)
            throw FTPError("파일을 끝까지 받지 못했어요")
        }
        try? h.close()
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        progress(1)
        trim(keep: dest)
        return dest
    }

    /// 한도를 넘으면 오래 안 들은 것부터 지운다
    static func trim(keep: URL? = nil) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var list = files.compactMap { u -> (URL, Int64, Date)? in
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (u, Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast)
        }
        var total = list.reduce(Int64(0)) { $0 + $1.1 }
        list.sort { $0.2 < $1.2 }
        for (u, size, _) in list where total > limitBytes {
            if u == keep { continue }
            try? fm.removeItem(at: u)
            total -= size
        }
    }

    static var totalBytes: Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}

/// MP3가 고정 비트레이트(CBR)인지: 고정이면 1초당 데이터 양이 같아 위치를 곱셈으로 정확히 알 수 있으므로
/// 통째로 받지 않고 바로 스트리밍한다. 가변(VBR)일 때만 받아서 재생
enum Mp3Probe {
    /// 파일별 결과: 고정이면 비트레이트(kbps), 가변이면 -1
    private static let storeKey = "mp3Kind"
    private static let lock = NSLock()
    private static var memo: [String: Int] = (UserDefaults.standard.dictionary(forKey: storeKey) as? [String: Int]) ?? [:]

    private static func key(_ server: ServerConfig, _ item: RemoteItem) -> String {
        "\(server.id.uuidString)|\(item.pathData.base64EncodedString())|\(item.size ?? -1)|\(item.modified?.timeIntervalSince1970 ?? 0)"
    }

    /// 전에 확인한 결과: true = 고정, false = 가변, nil = 아직 모름
    static func known(_ server: ServerConfig, _ item: RemoteItem) -> Bool? {
        kbps(server, item).map { $0 > 0 }
    }

    /// 고정이면 비트레이트, 가변이면 -1, 모르면 nil
    static func kbps(_ server: ServerConfig, _ item: RemoteItem) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return memo[key(server, item)]
    }

    /// 목록·상세 화면 표시용: "고정 320kbps" / "가변"
    static func label(_ server: ServerConfig, _ item: RemoteItem) -> String? {
        guard item.ext == "mp3", let k = kbps(server, item) else { return nil }
        return k > 0 ? "고정 \(k)kbps" : "가변"
    }

    private static func remember(_ server: ServerConfig, _ item: RemoteItem, _ v: Int) {
        lock.lock()
        if memo.count > 5000 { memo.removeAll() }
        memo[key(server, item)] = v
        let copy = memo
        lock.unlock()
        UserDefaults.standard.set(copy, forKey: storeKey)
    }

    /// 이미 받아 둔 파일 앞부분으로 판단해 기억 (썸네일 만들 때 같이)
    static func note(_ server: ServerConfig, _ item: RemoteItem, head: Data) {
        guard item.ext == "mp3", kbps(server, item) == nil else { return }
        var start = 0
        if let tag = FileThumbs.id3Size(head) {
            guard tag + 16 * 1024 <= head.count else { return }
            start = tag
        }
        remember(server, item, analyze([UInt8](head), from: start))
    }

    private static func read(_ server: ServerConfig, _ item: RemoteItem, offset: Int64, bytes: Int) -> Data? {
        var data = Data()
        _ = try? FTPPool.shared.with(server) { c in
            try c.retrieve(item.pathData, offset: offset) { chunk in
                data.append(contentsOf: chunk.prefix(bytes - data.count))
                return data.count < bytes
            }
        }
        return data.isEmpty ? nil : data
    }

    /// 파일 앞부분을 읽어 판단 (백그라운드에서). 모르겠으면 false(가변 취급 = 안전한 쪽)
    static func check(_ server: ServerConfig, _ item: RemoteItem) -> Bool {
        if let k = known(server, item) { return k }
        guard let first = read(server, item, offset: 0, bytes: 64 * 1024) else { return false }
        var data = first
        var start = 0
        if let tag = FileThumbs.id3Size(first) {
            if tag + 16 * 1024 <= first.count {
                start = tag
            } else {
                guard let rest = read(server, item, offset: Int64(tag), bytes: 32 * 1024) else { return false }
                data = rest
                start = 0
            }
        }
        let v = analyze([UInt8](data), from: start)
        remember(server, item, v)
        return v > 0
    }

    private static let bitratesV1: [Int] = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
    private static let bitratesV2: [Int] = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]
    private static let rates: [[Int]] = [[11025, 12000, 8000], [0, 0, 0], [22050, 24000, 16000], [44100, 48000, 32000]]

    /// 프레임 머리 해석: (비트레이트 kbps, 프레임 길이, MPEG1인지, 모노인지)
    private static func header(_ b: [UInt8], _ i: Int) -> (kbps: Int, len: Int, v1: Bool, mono: Bool)? {
        guard i + 4 <= b.count, b[i] == 0xFF, b[i + 1] & 0xE0 == 0xE0 else { return nil }
        let ver = Int((b[i + 1] >> 3) & 3)        // 3 = MPEG1, 2 = MPEG2, 0 = MPEG2.5
        let layer = Int((b[i + 1] >> 1) & 3)      // 1 = Layer III
        let bi = Int(b[i + 2] >> 4), si = Int((b[i + 2] >> 2) & 3), pad = Int((b[i + 2] >> 1) & 1)
        guard ver != 1, layer == 1, bi != 0, bi != 15, si != 3 else { return nil }
        let v1 = ver == 3
        let kbps = (v1 ? bitratesV1 : bitratesV2)[bi]
        let sr = rates[ver][si]
        guard sr > 0 else { return nil }
        let len = (v1 ? 144_000 : 72_000) * kbps / sr + pad
        return (kbps, len, v1, (b[i + 3] >> 6) == 3)
    }

    /// 고정이면 비트레이트(kbps), 가변이거나 모르면 -1
    static func analyze(_ b: [UInt8], from: Int) -> Int {
        // 첫 프레임 찾기 (이어지는 프레임도 맞는지 확인해 우연한 0xFF를 거른다)
        var i = from
        var first: (kbps: Int, len: Int, v1: Bool, mono: Bool)?
        while i + 4 < b.count {
            if let h = header(b, i), let _ = header(b, i + h.len) { first = h; break }
            i += 1
        }
        guard let h = first else { return -1 }
        // 첫 프레임 안의 표시: Xing·VBRI = 가변, Info = 고정 (LAME)
        let side = h.v1 ? (h.mono ? 17 : 32) : (h.mono ? 9 : 17)
        let tagAt = i + 4 + side
        if tagAt + 4 <= b.count, let t = String(bytes: b[tagAt..<tagAt + 4], encoding: .ascii) {
            if t == "Xing" { return -1 }
            if t == "Info" { return h.kbps }
        }
        if i + 36 + 4 <= b.count, String(bytes: b[i + 36..<i + 40], encoding: .ascii) == "VBRI" { return -1 }
        // 표시가 없으면: 이어지는 프레임들의 비트레이트가 모두 같은지
        var p = i, n = 0
        while let f = header(b, p), n < 40 {
            if f.kbps != h.kbps { return -1 }
            p += f.len; n += 1
        }
        return n >= 10 ? h.kbps : -1
    }
}
