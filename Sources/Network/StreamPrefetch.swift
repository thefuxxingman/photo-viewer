import Foundation

/// 파일 하나를 FTP 연결 여러 개로 나눠 동시에 받아 휴대폰 임시 파일에 모은다.
/// 연결 하나의 속도가 막혀 있을 때(FTPS) 빨라지고, 다 받은 뒤엔 어디로 옮기든 서버를 다시 거치지 않는다.
/// (MP3 정확한 시간 계산은 재생 전에 파일 전체를 훑어야 해서 이걸 쓴다)
final class StreamPrefetch {
    static let workers = 3          // 서버 연결은 4개까지 — 하나는 자막·측정 기록용으로 남겨 둔다

    let total: Int64
    private let url: URL
    private let write: FileHandle
    private let cond = NSCondition()
    private var ranges: [(start: Int64, end: Int64, done: Int64)] = []   // 조각마다 [start, end), 받은 끝 위치
    private(set) var failed = false
    private var cancelled = false

    private static let dir: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("stream-cache", isDirectory: true)
        try? FileManager.default.removeItem(at: d)   // 앱을 새로 켜면 예전 임시 파일 정리
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    init?(server: ServerConfig, item: RemoteItem, total: Int64) {
        guard total > 0 else { return nil }
        self.total = total
        url = Self.dir.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let h = try? FileHandle(forWritingTo: url) else { return nil }
        write = h
        try? h.truncate(atOffset: UInt64(total))
        let n = total < 4 << 20 ? 1 : Self.workers   // 작은 파일은 나눌 필요 없음
        let piece = (total + Int64(n) - 1) / Int64(n)
        for i in 0..<n {
            let s = Int64(i) * piece
            ranges.append((s, min(total, s + piece), s))
        }
        for i in ranges.indices {
            DispatchQueue.global(qos: .userInitiated).async { [self] in run(i, server: server, item: item) }
        }
    }

    /// 받은 비율 (0~1)
    var progress: Double {
        cond.lock(); defer { cond.unlock() }
        let got = ranges.reduce(Int64(0)) { $0 + ($1.done - $1.start) }
        return Double(got) / Double(total)
    }

    var complete: Bool {
        cond.lock(); defer { cond.unlock() }
        return ranges.allSatisfy { $0.done >= $0.end }
    }

    func cancel() {
        cond.lock(); cancelled = true; cond.broadcast(); cond.unlock()
        try? write.close()
        try? FileManager.default.removeItem(at: url)
    }

    private func run(_ i: Int, server: ServerConfig, item: RemoteItem) {
        var attempt = 0
        while true {
            cond.lock()
            let (from, end, stop) = (ranges[i].done, ranges[i].end, cancelled)
            cond.unlock()
            if stop || from >= end { return }
            do {
                try FTPPool.shared.with(server) { ftp in
                    var pos = from
                    try ftp.retrieve(item.pathData, offset: pos) { chunk in
                        let n = Int(min(Int64(chunk.count), end - pos))
                        guard n > 0 else { return false }
                        self.cond.lock()
                        if self.cancelled { self.cond.unlock(); return false }
                        do {
                            try self.write.seek(toOffset: UInt64(pos))
                            try self.write.write(contentsOf: UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(chunk)[0..<n]))
                        } catch { self.cond.unlock(); return false }
                        pos += Int64(n)
                        self.ranges[i].done = pos
                        self.cond.broadcast()
                        self.cond.unlock()
                        return pos < end
                    }
                }
            } catch {}
            cond.lock()
            let finished = ranges[i].done >= ranges[i].end || cancelled
            cond.unlock()
            if finished { return }
            attempt += 1
            if attempt > 3 {
                cond.lock(); failed = true; cond.broadcast(); cond.unlock()
                return
            }
            Thread.sleep(forTimeInterval: 0.3 * Double(attempt))
        }
    }

    /// offset부터 받은 데이터를 최대 max 바이트 읽는다. 아직 안 왔으면 올 때까지 기다림.
    /// nil = 취소·실패 (서버에서 직접 받는 방식으로 넘어가야 함)
    func read(at offset: Int64, max: Int) -> Data? {
        cond.lock()
        var avail: Int64 = 0
        while true {
            if cancelled || failed { cond.unlock(); return nil }
            if let r = ranges.first(where: { offset >= $0.start && offset < $0.end }) {
                avail = r.done - offset
                if avail > 0 { break }
            } else { cond.unlock(); return nil }
            if !cond.wait(until: Date().addingTimeInterval(30)) { cond.unlock(); return nil }
        }
        cond.unlock()
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(offset))
        return try? h.read(upToCount: Int(min(Int64(max), avail)))
    }
}
