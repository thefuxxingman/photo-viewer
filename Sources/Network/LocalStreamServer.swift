import Foundation
import Network

/// 127.0.0.1 에서 도는 작은 HTTP 서버.
/// AVPlayer의 Range 요청을 FTP의 REST+RETR 로 바꿔서 원격 파일을 스트리밍 재생하게 해줌.
final class LocalStreamServer {
    static let shared = LocalStreamServer()

    private struct Entry {
        let server: ServerConfig
        let item: RemoteItem
        var size: Int64?
        var lane: FTPPool.Lane = .stream
        /// 실제 형식 (확장자가 틀린 파일이 있어서 따로 둔다)
        var ext = ""
        /// 지금까지 내보낸 가장 먼 위치 (불러오는 중 % 표시용)
        var served: Int64 = 0
    }
    private var latestToken: String?

    /// 가장 최근에 연 파일을 아이폰이 어디까지 읽어 갔는지 (0~1). 크기를 모르면 nil
    var loadProgress: Double? {
        lock.lock(); defer { lock.unlock() }
        guard let t = latestToken, let e = entries[t], let total = e.size, total > 0, e.served > 0 else { return nil }
        return min(1, Double(e.served) / Double(total))
    }

    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private let queue = DispatchQueue(label: "ftplay.stream.server")
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    // MARK: 시작 / 등록

    func ensureRunning() throws {
        lock.lock()
        var ok = false
        switch listener?.state {
        case .ready?, .setup?, .waiting?: ok = true   // 살아 있으면 다시 만들지 않는다 (재생 중 연결이 끊기지 않게)
        default: ok = false
        }
        lock.unlock()
        if ok { return }
        try start()
    }

    private func start() throws {
        listener?.cancel()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let wanted = port == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: port) ?? .any)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: wanted)

        let l = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        var failure: Error?
        l.stateUpdateHandler = { [weak self, weak l] state in
            switch state {
            case .ready:
                if let p = l?.port?.rawValue { self?.port = p }
                ready.signal()
            case .failed(let e):
                failure = e
                ready.signal()
                self?.lock.lock(); self?.listener = nil; self?.lock.unlock()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.start(queue: queue)
        lock.lock(); listener = l; lock.unlock()

        if ready.wait(timeout: .now() + 3) == .timedOut { throw FTPError("로컬 스트리밍 서버 시작 실패 (시간 초과)") }
        if let failure {
            // 예전 포트가 막혔으면 아무 포트로 재시도
            if port != 0 { port = 0; try start(); return }
            throw failure
        }
    }

    /// lane: 재생은 .stream, 썸네일 만들기 등은 .background (재생·폴더 열기 자리를 뺏지 않게)
    func register(_ item: RemoteItem, server: ServerConfig, lane: FTPPool.Lane = .stream, ext forced: String? = nil) -> URL {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        lock.lock()
        entries[String(token)] = Entry(server: server, item: item, size: item.size, lane: lane, ext: forced ?? item.ext)
        if lane == .stream { latestToken = String(token) }
        lock.unlock()
        let ext = forced ?? (item.ext.isEmpty ? "bin" : item.ext)
        return URL(string: "http://127.0.0.1:\(port)/s/\(token)/media.\(ext)")!
    }

    // MARK: HTTP 처리

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHead(conn, Data())
    }

    private func receiveHead(_ conn: NWConnection, _ acc: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = acc
            if let data { buf.append(data) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self)
                DispatchQueue.global(qos: .userInitiated).async { self.serve(conn, head: head) }
            } else if done || err != nil || buf.count > 64 * 1024 {
                conn.cancel()
            } else {
                self.receiveHead(conn, buf)
            }
        }
    }

    /// 워커 스레드에서 실행 (블로킹 FTP 사용)
    private func serve(_ conn: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let req = lines.first?.split(separator: " ") ?? []
        guard req.count >= 2 else { return finish(conn, status: "400 Bad Request") }
        let method = String(req[0])
        let parts = req[1].split(separator: "/")   // ["s", token, name]
        guard parts.count >= 2, parts[0] == "s" else { return finish(conn, status: "404 Not Found") }
        let token = String(parts[1])

        lock.lock(); let found = entries[token]; lock.unlock()
        guard var e = found else { return finish(conn, status: "404 Not Found") }

        // 파일 크기 확보
        if e.size == nil {
            let path = e.item.pathData
            let fetched: Int64?? = try? FTPPool.shared.with(e.server, lane: e.lane) { (c: FTPConnection) -> Int64? in
                try c.size(path)
            }
            e.size = fetched ?? nil
            lock.lock(); entries[token]?.size = e.size; lock.unlock()
        }
        let item = e.item
        let server = e.server
        let lane = e.lane
        guard let total = e.size, total > 0 else { return finish(conn, status: "502 Bad Gateway") }

        // Range 파싱
        var start: Int64 = 0
        var end: Int64 = total - 1
        var partial = false
        if let rl = lines.first(where: { $0.lowercased().hasPrefix("range:") }) {
            let v = rl.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
            if v.lowercased().hasPrefix("bytes=") {
                let spec = v.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
                let se = spec.split(separator: "-", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
                if se.count == 2 {
                    if se[0].isEmpty, let suf = Int64(se[1]) {
                        start = max(0, total - suf)
                    } else {
                        start = Int64(se[0]) ?? 0
                        if let en = Int64(se[1]) { end = min(en, total - 1) }
                    }
                    partial = true
                }
            }
        }
        guard start <= end, start < total else {
            return finish(conn, status: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(total)\r\n")
        }
        let length = end - start + 1

        var h = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        h += "Content-Type: \(MediaTypes.mime(e.ext))\r\n"
        h += "Content-Length: \(length)\r\n"
        if partial { h += "Content-Range: bytes \(start)-\(end)/\(total)\r\n" }
        h += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
        guard sendSync(conn, Data(h.utf8)) else { return conn.cancel() }
        if method == "HEAD" { return close(conn) }

        // 본문: FTP에서 읽어서 흘려보냄.
        // 중간에 FTP 연결이 끊기면 보낸 데까지 이어서 새 연결로 다시 받는다 (최대 3번).
        // 예전엔 그냥 끊어서, AVPlayer가 '열 수 없음'으로 재생을 포기하는 경우가 있었다
        var remaining = length
        var clientGone = false
        var attempt = 0
        // HEVC 'hev1' 표기를 'hvc1'로 바꿔서 보낸다 (아이폰은 hev1 표기 MP4의 화면을 못 그림. 크기는 그대로)
        let patcher = HEVCTagPatcher()
        while remaining > 0 && !clientGone {
            let offset = end - remaining + 1
            let pump: (FTPConnection) throws -> Void = { ftp in
                try ftp.retrieve(item.pathData, offset: offset) { chunk in
                    let n = Int(min(Int64(chunk.count), remaining))
                    remaining -= Int64(n)
                    let d = patcher.feed(Data(bytes: chunk.baseAddress!, count: n), last: remaining == 0)
                    if !d.isEmpty, !self.sendSync(conn, d) { clientGone = true; return false }
                    let reached = end - remaining + 1
                    self.lock.lock()
                    if let s = self.entries[token]?.served, reached > s { self.entries[token]?.served = reached }
                    self.lock.unlock()
                    // 파일 끝까지 요청이면 EOF까지 정상 수신 (불필요한 ABOR 방지)
                    return remaining > 0 || end == total - 1
                }
            }
            do {
                try FTPPool.shared.with(server, lane: lane, pump)
                if remaining > 0 && !clientGone { attempt += 1 }   // 서버가 일찍 끝냄
            } catch {
                attempt += 1
            }
            if attempt > 3 { break }
            if remaining > 0 && !clientGone { Thread.sleep(forTimeInterval: 0.3 * Double(attempt)) }
        }
        if !clientGone && remaining == 0 {
            let tail = patcher.flush()
            if !tail.isEmpty && !sendSync(conn, tail) { clientGone = true }
        }
        if clientGone || remaining > 0 { conn.cancel() } else { close(conn) }
    }

    private func sendSync(_ conn: NWConnection, _ data: Data) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var ok = true
        conn.send(content: data, completion: .contentProcessed { err in
            if err != nil { ok = false }
            sem.signal()
        })
        if sem.wait(timeout: .now() + 30) == .timedOut { return false }
        return ok
    }

    private func close(_ conn: NWConnection) {
        conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func finish(_ conn: NWConnection, status: String, extra: String = "") {
        let h = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\n\(extra)Connection: close\r\n\r\n"
        _ = sendSync(conn, Data(h.utf8))
        close(conn)
    }
}


/// MP4 안의 영상 표기 'hev1'(Dolby Vision은 'dvhe')을 'hvc1'('dvh1')로 바꾼다.
/// 'stsd' 상자 바로 뒤 첫 항목 이름만 바꾸므로 다른 데이터는 건드리지 않는다.
/// 덩어리 경계에 걸칠 수 있어서 끝 19바이트는 다음 덩어리와 이어 붙여 검사한 뒤 보낸다
final class HEVCTagPatcher {
    private var pending = Data()
    private static let stsd: [UInt8] = Array("stsd".utf8)
    private static let swaps: [([UInt8], [UInt8])] = [(Array("hev1".utf8), Array("hvc1".utf8)),
                                                       (Array("dvhe".utf8), Array("dvh1".utf8))]

    func feed(_ chunk: Data, last: Bool) -> Data {
        var buf = pending
        buf.append(chunk)
        pending.removeAll(keepingCapacity: true)
        let n = buf.count
        if n >= 20 {
            buf.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                let b = p.bindMemory(to: UInt8.self)
                var i = 0
                while i + 20 <= n {
                    if b[i] == 0x73, b[i + 1] == 0x74, b[i + 2] == 0x73, b[i + 3] == 0x64 {   // "stsd"
                        for (from, to) in Self.swaps where b[i + 16] == from[0] && b[i + 17] == from[1] && b[i + 18] == from[2] && b[i + 19] == from[3] {
                            b[i + 16] = to[0]; b[i + 17] = to[1]; b[i + 18] = to[2]; b[i + 19] = to[3]
                        }
                    }
                    i += 1
                }
            }
        }
        if last { return buf }
        let keep = min(19, n)
        pending = buf.suffix(keep)
        return buf.prefix(n - keep)
    }

    func flush() -> Data {
        defer { pending.removeAll() }
        return pending
    }
}
