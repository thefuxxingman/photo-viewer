import Foundation

/// FTP 파일을 이어서 읽어 MKV 해석기에 넘긴다. 앞서 12MB까지 받아 두고, 꽉 차면 잠깐 멈춘다.
/// 연결이 끊기면 받은 데서부터 새로 이어받는다
final class FTPByteStream: MKVByteSource {
    let size: Int64
    private let server: ServerConfig
    private let path: Data
    private let lane: FTPPool.Lane
    private let c = NSCondition()
    private var chunks: [[UInt8]] = []
    private var head = 0
    private var buffered = 0
    private let maxBuffer = 12 << 20
    private var gen = 0
    private var fetched: Int64 = 0     // 다음에 받을 자리
    private var eof = false
    private var error: Error?
    private var interrupted = false
    private var closed = false

    init(_ server: ServerConfig, _ item: RemoteItem, lane: FTPPool.Lane = .stream) {
        self.server = server; path = item.pathData; size = item.size ?? 0; self.lane = lane
    }

    func open(at pos: Int64) {
        c.lock()
        gen += 1
        chunks = []; head = 0; buffered = 0
        fetched = max(0, pos); error = nil
        eof = size > 0 && pos >= size
        let g = gen, go = !eof && !closed
        c.broadcast()
        c.unlock()
        guard go else { return }
        let t = Thread { [weak self] in self?.pump(g) }
        t.name = "mkv.ftp"; t.qualityOfService = .userInitiated
        t.start()
    }

    func nextChunk() throws -> [UInt8]? {
        c.lock(); defer { c.unlock() }
        while true {
            if interrupted || closed { throw MKVError.interrupted }
            if head < chunks.count {
                let d = chunks[head]
                chunks[head] = []
                head += 1; buffered -= d.count
                if head > 64 { chunks.removeFirst(head); head = 0 }
                c.broadcast()
                return d
            }
            if eof { return nil }
            if let error { throw error }
            c.wait()
        }
    }

    func interrupt() { c.lock(); interrupted = true; c.broadcast(); c.unlock() }
    func clearInterrupt() { c.lock(); interrupted = false; c.unlock() }
    func close() { c.lock(); closed = true; gen += 1; chunks = []; head = 0; c.broadcast(); c.unlock() }

    private func alive(_ g: Int) -> Bool { c.lock(); defer { c.unlock() }; return g == gen && !closed }

    private func pump(_ g: Int) {
        var fails = 0
        while alive(g) {
            var got = false
            var last: Error?
            do {
                try FTPPool.shared.with(server, lane: lane) { ftp in
                    c.lock(); let off = fetched, ok = g == gen && !closed; c.unlock()
                    guard ok else { return }
                    try ftp.retrieve(path, offset: off) { chunk in
                        self.c.lock(); defer { self.c.unlock() }
                        guard g == self.gen, !self.closed else { return false }
                        got = true
                        self.chunks.append(Array(chunk))
                        self.buffered += chunk.count
                        self.fetched += Int64(chunk.count)
                        self.c.broadcast()
                        while self.buffered > self.maxBuffer && g == self.gen && !self.closed { self.c.wait() }
                        return g == self.gen && !self.closed
                    }
                }
            } catch { last = error }
            c.lock()
            guard g == gen, !closed else { c.unlock(); return }
            if fetched >= size && (size > 0 || last == nil) { eof = true; c.broadcast(); c.unlock(); return }
            fails = got ? 1 : fails + 1
            if fails > 4 { error = last ?? FTPError("서버가 파일을 보내다 멈췄어요"); c.broadcast(); c.unlock(); return }
            c.unlock()
            Thread.sleep(forTimeInterval: 0.4 * Double(fails))
        }
    }
}
