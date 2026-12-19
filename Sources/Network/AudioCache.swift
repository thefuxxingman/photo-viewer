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
                try FTPPool.shared.with(server) { c in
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
