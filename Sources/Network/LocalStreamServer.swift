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

    func register(_ item: RemoteItem, server: ServerConfig) -> URL {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        lock.lock()
        entries[String(token)] = Entry(server: server, item: item, size: item.size)
        lock.unlock()
        let ext = item.ext.isEmpty ? "bin" : item.ext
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
            let fetched: Int64?? = try? FTPPool.shared.with(e.server) { (c: FTPConnection) -> Int64? in
                try c.size(path)
            }
            e.size = fetched ?? nil
            lock.lock(); entries[token]?.size = e.size; lock.unlock()
        }
        let item = e.item
        let server = e.server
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
        h += "Content-Type: \(MediaTypes.mime(item.ext))\r\n"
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
        while remaining > 0 && !clientGone {
            let offset = end - remaining + 1
            let pump: (FTPConnection) throws -> Void = { ftp in
                try ftp.retrieve(item.pathData, offset: offset) { chunk in
                    let n = Int(min(Int64(chunk.count), remaining))
                    let d = Data(bytes: chunk.baseAddress!, count: n)
                    if !self.sendSync(conn, d) { clientGone = true; return false }
                    remaining -= Int64(n)
                    // 파일 끝까지 요청이면 EOF까지 정상 수신 (불필요한 ABOR 방지)
                    return remaining > 0 || end == total - 1
                }
            }
            do {
                try FTPPool.shared.with(server, pump)
                if remaining > 0 && !clientGone { attempt += 1 }   // 서버가 일찍 끝냄
            } catch {
                attempt += 1
            }
            if attempt > 3 { break }
            if remaining > 0 && !clientGone { Thread.sleep(forTimeInterval: 0.3 * Double(attempt)) }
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
