import Foundation
import Darwin

struct FTPError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// 동기식(블로킹) FTP/FTPS 연결. 반드시 백그라운드 스레드에서 사용.
/// - FTPS는 Explicit(AUTH TLS) 방식, 데이터 채널은 PROT P
/// - 패시브 전용 (iOS에선 액티브 모드가 사실상 불가능)
/// - 경로는 서버가 준 바이트를 그대로 되돌려 보내므로 인코딩이 꼬이지 않음
final class FTPConnection {
    let config: ServerConfig
    private let password: String

    private var input: InputStream?
    private var output: OutputStream?
    private var readBuf: [UInt8] = []
    private var ctrlTLS: FTPTLS?
    /// 컨트롤·데이터 연결이 같은 TLS 세션을 쓰도록 하는 표식 (연결마다 하나)
    private let tlsSessionID = Data(UUID().uuidString.utf8)
    private var features: Set<String> = []

    private(set) var isBroken = false
    private(set) var lastUsed = Date()

    // 워치독: I/O가 timeout초 이상 멈추면 소켓을 shutdown 해서 블로킹 read를 깨움
    private let lock = NSLock()
    private var fds: Set<Int32> = []
    private var ioActive = false
    private var lastActivity = Date()
    private var timeout: TimeInterval = 20
    private var watchdog: DispatchSourceTimer?

    struct Response {
        let code: Int
        let lines: [String]
        var text: String { lines.joined(separator: "\n") }
    }

    init(config: ServerConfig, password: String) {
        self.config = config
        self.password = password
    }

    deinit { close() }

    // MARK: 연결

    func connect() throws {
        startWatchdog()
        let (i, o) = try openStreams(port: config.port)
        input = i; output = o

        let greet = try readResponse()
        guard greet.code == 220 else { throw FTPError("서버 응답 오류: \(greet.text)") }

        if config.useFTPS {
            let r = try send("AUTH TLS")
            guard r.code == 234 else { throw FTPError("서버가 FTPS(AUTH TLS)를 지원하지 않습니다: \(r.text)") }
            let t = try FTPTLS(input: i, output: o, host: config.host, sessionID: tlsSessionID)
            try t.handshake()
            ctrlTLS = t
        }

        let user = config.user.isEmpty ? "anonymous" : config.user
        let u = try send("USER", Data(user.utf8))
        if u.code == 331 || u.code == 332 {
            let p = try send("PASS", Data(password.utf8))
            guard p.code == 230 || p.code == 202 else { throw FTPError("로그인 실패: \(p.text)") }
        } else if u.code != 230 {
            throw FTPError("로그인 실패: \(u.text)")
        }

        if config.useFTPS {
            _ = try send("PBSZ 0")
            let p = try send("PROT P")
            guard p.code == 200 else { throw FTPError("PROT P 거부됨: \(p.text)") }
        }

        if let f = try? send("FEAT"), f.code == 211 {
            for line in f.lines.dropFirst().dropLast() {
                let t = line.trimmingCharacters(in: .whitespaces).uppercased()
                if let first = t.split(separator: " ").first { features.insert(String(first)) }
            }
        }
        if config.encoding != .cp949 && features.contains("UTF8") {
            _ = try? send("OPTS UTF8 ON")
        }
        let t = try send("TYPE I")
        guard t.code == 200 else { throw FTPError("TYPE I 실패: \(t.text)") }
    }

    func close() {
        watchdog?.cancel(); watchdog = nil
        if let o = output, !isBroken {
            // QUIT은 응답 안 기다림
            let d = Array("QUIT\r\n".utf8)
            if let t = ctrlTLS { _ = d.withUnsafeBytes { try? t.write($0.baseAddress!, d.count) } }
            else { _ = o.write(d, maxLength: d.count) }
        }
        ctrlTLS?.close(); ctrlTLS = nil
        input?.close(); output?.close()
        input = nil; output = nil
        lock.lock(); fds.removeAll(); lock.unlock()
        isBroken = true
    }

    func markBroken() { isBroken = true }

    // MARK: 명령

    func noop() -> Bool {
        guard !isBroken, let r = try? send("NOOP") else { return false }
        return r.code == 200
    }

    func size(_ path: Data) throws -> Int64? {
        let r = try send("SIZE", path)
        guard r.code == 213 else { return nil }
        let s = r.lines.last?.dropFirst(4).trimmingCharacters(in: .whitespaces) ?? ""
        return Int64(s)
    }

    /// 파일이 있는지 (서버가 SIZE를 몰라 알 수 없으면 nil). 데이터 연결을 열지 않는다
    func exists(_ path: Data) throws -> Bool? {
        let r = try send("SIZE", path)
        return r.code == 213 ? true : r.code == 550 ? false : nil
    }

    /// 폴더가 있는지 (그 폴더로 들어가 본다)
    func dirExists(_ path: Data) throws -> Bool {
        let r = try send("CWD", path)
        if r.code == 250 || r.code == 200 { return true }
        guard r.code == 550 else { throw FTPError("폴더를 확인하지 못했어요: \(r.text)") }
        return false
    }

    func list(_ path: Data) throws -> [RemoteItem] {
        let cwd = try send("CWD", path)
        guard cwd.code == 250 || cwd.code == 200 else { throw FTPError("폴더를 열 수 없습니다: \(cwd.text)") }

        let useMLSD = features.contains("MLSD")
        var raw = Data()
        try transfer(useMLSD ? "MLSD" : "LIST", arg: nil, offset: 0) { chunk in
            raw.append(chunk.baseAddress!, count: chunk.count)
            return true
        }
        return FTPListParser.parse(raw, mlsd: useMLSD, parent: path, encoding: config.encoding)
    }

    /// 작은 파일(자막 등) 통째로 받기
    func download(_ path: Data, maxBytes: Int = 20 * 1024 * 1024) throws -> Data {
        var out = Data()
        let done = try transfer("RETR", arg: path, offset: 0) { chunk in
            out.append(chunk.baseAddress!, count: chunk.count)
            return out.count <= maxBytes
        }
        if !done { throw FTPError("파일이 너무 큽니다") }
        return out
    }

    /// offset부터 스트리밍. handler가 false를 돌려주면 중단(ABOR) 후 false 반환.
    @discardableResult
    func retrieve(_ path: Data, offset: Int64, handler: (UnsafeBufferPointer<UInt8>) -> Bool) throws -> Bool {
        try transfer("RETR", arg: path, offset: offset, handler: handler)
    }

    /// 파일 올리기 (STOR). 같은 이름이 있으면 덮어쓴다. progress가 false를 돌려주면 멈춘다
    func store(_ path: Data, data: Data, progress: ((Int) -> Bool)? = nil) throws {
        try transfer("STOR", arg: path, offset: 0, upload: data, uploadProgress: progress) { _ in true }
    }

    /// 이름 바꾸기·이동 (RNFR → RNTO). 같은 서버 안이라 내용을 복사하지 않는다
    func rename(_ from: Data, to: Data) throws {
        let a = try send("RNFR", from)
        guard a.code == 350 else { throw FTPError("이름 바꾸기 실패: \(a.text)") }
        let b = try send("RNTO", to)
        guard b.code == 250 || b.code == 200 else { throw FTPError("이름 바꾸기 실패: \(b.text)") }
    }

    /// 폴더 만들기 (MKD). 이미 있으면 그냥 넘어감
    func makeDir(_ path: Data) throws {
        let r = try send("MKD", path)
        guard r.code == 257 || r.code == 250 || r.code == 550 || r.code == 521 else { throw FTPError("폴더 만들기 실패: \(r.text)") }
    }

    /// 빈 폴더 지우기 (RMD)
    func removeDir(_ path: Data) throws {
        let r = try send("RMD", path)
        guard r.code == 250 || r.code == 200 else { throw FTPError("폴더 지우기 실패: \(r.text)") }
    }

    /// 파일 지우기 (DELE)
    func delete(_ path: Data) throws {
        let r = try send("DELE", path)
        guard r.code == 250 || r.code == 200 else { throw FTPError("지우기 실패: \(r.text)") }
    }

    // MARK: 데이터 전송 공통

    @discardableResult
    private func transfer(_ verb: String, arg: Data?, offset: Int64, upload: Data? = nil, uploadProgress: ((Int) -> Bool)? = nil,
                          handler: (UnsafeBufferPointer<UInt8>) -> Bool) throws -> Bool {
        let (di, dout) = try openDataStreams()
        var dataTLS: FTPTLS?
        var dataOpen = true
        func closeData() {
            guard dataOpen else { return }
            dataOpen = false
            dataTLS?.close()
            unregisterFD(of: di)
            di.close(); dout.close()
        }
        defer { closeData() }

        if offset > 0 {
            let r = try send("REST", Data(String(offset).utf8))
            guard r.code == 350 else { throw FTPError("이어받기(REST) 미지원: \(r.text)") }
        }
        // 명령을 보내고, FTPS면 데이터 연결 TLS를 동시에 맺는다 (컨트롤 연결과 같은 세션을 이어 씀).
        // 서버에 따라 TLS를 먼저 맺어야 150 응답을 주기도 해서 둘을 나란히 진행한다
        var cmd = Data(verb.utf8)
        if let arg { cmd.append(0x20); cmd.append(arg) }
        cmd.append(contentsOf: [0x0D, 0x0A])
        try writeAll(cmd)
        let box = TLSResultBox()
        let sem = DispatchSemaphore(value: 0)
        if config.useFTPS {
            let host = config.host, sid = tlsSessionID
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let t = try FTPTLS(input: di, output: dout, host: host, sessionID: sid)
                    try t.handshake()
                    box.tls = t
                } catch { box.error = error }
                sem.signal()
            }
        }
        let r: Response
        do { r = try readResponse() } catch {
            closeData()
            if config.useFTPS { _ = sem.wait(timeout: .now() + 5) }
            throw error
        }
        if r.code == 421 { isBroken = true }
        // 시작 답으로 2xx(227·229·226 등)가 오면 앞 명령의 답이 밀려 있는 것 → 이 연결은 버림
        if r.code >= 200 && r.code < 300 { isBroken = true }
        guard r.code == 150 || r.code == 125 else {
            closeData()
            if config.useFTPS { _ = sem.wait(timeout: .now() + 5) }
            throw FTPError("전송 시작 실패: \(r.text)")
        }
        if config.useFTPS {
            if sem.wait(timeout: .now() + 15) == .timedOut {
                closeData(); _ = sem.wait(timeout: .now() + 5)
                // 이 연결은 서버와 상태가 어긋났을 수 있어 버리고, 풀에서 새 연결로 한 번 더 시도하게 한다
                isBroken = true
                throw FTPError("데이터 연결 TLS 시간 초과")
            }
            guard let t = box.tls else {
                closeData()
                _ = try? readResponse()
                throw FTPError("데이터 연결 TLS 실패: \(box.error?.localizedDescription ?? "")")
            }
            dataTLS = t
        }

        // 올리기: 데이터 연결로 내용을 다 쓰고 닫으면, 서버가 226으로 완료를 알려 준다
        if let upload {
            // 큰 파일도 통째로 복사하지 않고 조금씩 보낸다 (받는 쪽이 멈추면 감시 타이머가 끊는다)
            var writeFailed = false, stopped = false
            upload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.baseAddress else { return }
                var off = 0
                while off < raw.count {
                    let len = min(raw.count - off, 256 * 1024)
                    beginIO()
                    let n: Int
                    if let t = dataTLS { n = (try? t.write(base + off, len)) ?? -1 }
                    else { n = dout.write((base + off).assumingMemoryBound(to: UInt8.self), maxLength: len) }
                    endIO()
                    if n <= 0 { writeFailed = true; return }
                    off += n
                    if let uploadProgress, !uploadProgress(off) { stopped = true; return }
                }
            }
            if writeFailed { closeData(); _ = try? readResponse(); throw FTPError("올리기 실패 (쓰기 오류)") }
            closeData()
            if stopped { _ = try readResponse(); throw BackupStopped() }
            let done = try readResponse()
            guard done.code == 226 || done.code == 250 else { throw FTPError("올리기 실패: \(done.text)") }
            lastUsed = Date()
            return true
        }

        var buf = [UInt8](repeating: 0, count: 128 * 1024)
        while true {
            // TLS 데이터 채널은 close_notify 없이 끊기는 서버가 많아서 읽기 오류 = 데이터 끝으로 보고,
            // 성공 여부는 컨트롤 채널의 226 응답으로 판단
            let n = (try? ioRead(di, tls: dataTLS, &buf, fatal: false)) ?? 0
            if n == 0 { break }
            let keepGoing = buf.withUnsafeBufferPointer { handler(UnsafeBufferPointer(rebasing: $0[0..<n])) }
            if !keepGoing {
                closeData()
                abortTransfer()
                return false
            }
        }
        closeData()
        let done = try readResponse()
        guard done.code == 226 || done.code == 250 else { throw FTPError("전송 실패: \(done.text)") }
        lastUsed = Date()
        return true
    }

    /// 전송 도중 끊은 뒤 컨트롤 채널을 재사용 가능한 상태로 복구 시도
    private func abortTransfer() {
        let saved = timeout
        timeout = 4
        defer { timeout = saved }
        do {
            try writeAll(Data("ABOR\r\n".utf8))
            var aborted = false
            for _ in 0..<3 {
                let r = try readResponse()
                if r.code == 225 || r.code == 226 { aborted = true; break }
                if r.code == 426 || r.code == 450 || r.code == 451 { continue }
                break
            }
            guard aborted else { isBroken = true; return }
            // 중간에 끊은 연결은 서버 응답이 늦게 하나 더 오는 경우가 있어(→ 다음 명령이 엉뚱한 응답을 받음:
            // '227 Entering Passive Mode' 같은 오류), 다시 쓰지 않고 새 연결로 바꾼다
            isBroken = true
        } catch {
            isBroken = true
        }
    }

    private func openDataStreams() throws -> (InputStream, OutputStream) {
        var port: Int?
        if let r = try? send("EPSV") {
            if r.code == 229 { port = Self.parseEPSV(r.text) }
            // EPSV를 모르는 서버는 5xx. 그 밖의 답(226·227 등)이 오면 앞 명령의 답이 밀려 있는 것 → 이 연결은 버림
            else if r.code < 500 { isBroken = true; throw FTPError("응답 순서가 어긋났어요 (\(r.code))") }
        }
        if isBroken { throw FTPError("연결이 끊어졌습니다") }
        if port == nil {
            let r = try send("PASV")
            if r.code != 227 && r.code < 500 { isBroken = true }
            guard r.code == 227, let p = Self.parsePASV(r.text) else { throw FTPError("패시브 모드 실패: \(r.text)") }
            port = p   // PASV가 내부 IP(192.168.x)를 주는 공유기 대비, 항상 컨트롤 호스트로 접속
        }
        return try openStreams(port: port!)
    }

    static func parseEPSV(_ s: String) -> Int? {
        guard let a = s.range(of: "(|||"), let b = s.range(of: "|)", range: a.upperBound..<s.endIndex) else { return nil }
        return Int(s[a.upperBound..<b.lowerBound])
    }

    static func parsePASV(_ s: String) -> Int? {
        guard let a = s.firstIndex(of: "("), let b = s.firstIndex(of: ")"), a < b else {
            // 괄호 없는 서버 대비: 숫자 6개 찾기
            let nums = s.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            guard nums.count >= 7 else { return nil }   // 227 + 6개
            let n = Array(nums.suffix(6))
            return n[4] * 256 + n[5]
        }
        let parts = s[s.index(after: a)..<b].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 6 else { return nil }
        return parts[4] * 256 + parts[5]
    }

    // MARK: 스트림 / TLS

    private func openStreams(port: Int) throws -> (InputStream, OutputStream) {
        var i: InputStream?
        var o: OutputStream?
        Stream.getStreamsToHost(withName: config.host, port: port, inputStream: &i, outputStream: &o)
        guard let i, let o else { throw FTPError("소켓 생성 실패") }
        i.open(); o.open()

        let deadline = Date().addingTimeInterval(12)
        while i.streamStatus == .opening || o.streamStatus == .opening {
            if Date() > deadline { i.close(); o.close(); throw FTPError("접속 시간 초과 (\(config.host):\(port))") }
            usleep(5_000)
        }
        if i.streamStatus == .error || o.streamStatus == .error {
            let msg = (i.streamError ?? o.streamError)?.localizedDescription ?? "알 수 없는 오류"
            throw FTPError("접속 실패 (\(config.host):\(port)): \(msg)")
        }
        registerFD(of: i)
        return (i, o)
    }

    private func enableTLS(_ i: InputStream, _ o: OutputStream) {
        // 공유기/NAS 자체서명 인증서 + DDNS 호스트명 불일치를 허용 (개인용)
        let settings: [String: Any] = [
            "kCFStreamSSLLevel": "kCFStreamSocketSecurityLevelNegotiatedSSL",
            "kCFStreamSSLValidatesCertificateChain": false,
            "kCFStreamSSLPeerName": config.host,
        ]
        let key = Stream.PropertyKey(rawValue: kCFStreamPropertySSLSettings as String)
        i.setProperty(settings, forKey: key)
        o.setProperty(settings, forKey: key)
    }

    // MARK: 저수준 I/O

    private func registerFD(of s: InputStream) {
        let key = Stream.PropertyKey(rawValue: "kCFStreamPropertySocketNativeHandle")
        guard let d = s.property(forKey: key) as? Data, d.count >= MemoryLayout<Int32>.size else { return }
        let fd = d.withUnsafeBytes { $0.load(as: Int32.self) }
        lock.lock(); fds.insert(fd); lock.unlock()
    }

    private func unregisterFD(of s: InputStream) {
        let key = Stream.PropertyKey(rawValue: "kCFStreamPropertySocketNativeHandle")
        guard let d = s.property(forKey: key) as? Data, d.count >= MemoryLayout<Int32>.size else { return }
        let fd = d.withUnsafeBytes { $0.load(as: Int32.self) }
        lock.lock(); fds.remove(fd); lock.unlock()
    }

    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.ioActive && Date().timeIntervalSince(self.lastActivity) > self.timeout {
                for fd in self.fds { Darwin.shutdown(fd, SHUT_RDWR) }
                self.isBroken = true
            }
            self.lock.unlock()
        }
        t.resume()
        watchdog = t
    }

    private func beginIO() { lock.lock(); ioActive = true; lastActivity = Date(); lock.unlock() }
    private func endIO() { lock.lock(); ioActive = false; lock.unlock() }

    private func ioRead(_ s: InputStream, tls: FTPTLS? = nil, _ buf: inout [UInt8], fatal: Bool = true) throws -> Int {
        beginIO(); defer { endIO() }
        let cap = buf.count
        if let tls {
            do {
                return try buf.withUnsafeMutableBytes { try tls.read($0.baseAddress!, cap) }
            } catch {
                if fatal { isBroken = true }
                throw error
            }
        }
        let n = buf.withUnsafeMutableBufferPointer { s.read($0.baseAddress!, maxLength: cap) }
        if n < 0 {
            if fatal { isBroken = true }
            throw FTPError(s.streamError?.localizedDescription ?? "읽기 실패 (시간 초과)")
        }
        return n
    }

    private func writeAll(_ data: Data) throws {
        guard let o = output else { throw FTPError("연결 안 됨") }
        beginIO(); defer { endIO() }
        let bytes = [UInt8](data)
        var off = 0
        while off < bytes.count {
            let n: Int
            if let t = ctrlTLS {
                n = (try? bytes.withUnsafeBytes { try t.write($0.baseAddress! + off, bytes.count - off) }) ?? -1
            } else {
                n = bytes.withUnsafeBufferPointer { o.write($0.baseAddress! + off, maxLength: bytes.count - off) }
            }
            if n <= 0 {
                isBroken = true
                isBroken = true
                throw FTPError(o.streamError?.localizedDescription ?? "쓰기 실패")
            }
            off += n
        }
    }

    private func readLine() throws -> Data {
        guard let i = input else { throw FTPError("연결 안 됨") }
        while true {
            if let nl = readBuf.firstIndex(of: 0x0A) {
                var line = Array(readBuf[0..<nl])
                readBuf.removeSubrange(0...nl)
                if line.last == 0x0D { line.removeLast() }
                return Data(line)
            }
            var tmp = [UInt8](repeating: 0, count: 4096)
            let n = try ioRead(i, tls: ctrlTLS, &tmp)
            if n == 0 { isBroken = true; throw FTPError("서버가 연결을 닫았습니다") }
            readBuf.append(contentsOf: tmp[0..<n])
        }
    }

    func readResponse() throws -> Response {
        // 응답을 끝까지 못 읽었으면(시간 초과·끊김) 이 연결은 응답 순서를 믿을 수 없다 → 다시 쓰지 않음
        do { return try readResponseRaw() } catch { isBroken = true; throw error }
    }

    private func readResponseRaw() throws -> Response {
        let first = TextDecoding.decodeName(try readLine(), encoding: config.encoding)
        guard first.count >= 3, let code = Int(first.prefix(3)) else { throw FTPError("잘못된 응답: \(first)") }
        var lines = [first]
        let chars = Array(first)
        if chars.count > 3 && chars[3] == "-" {
            while true {
                let l = TextDecoding.decodeName(try readLine(), encoding: config.encoding)
                lines.append(l)
                if l.hasPrefix("\(code) ") || l == "\(code)" { break }
            }
        }
        return Response(code: code, lines: lines)
    }

    @discardableResult
    func send(_ verb: String, _ arg: Data? = nil) throws -> Response {
        var d = Data(verb.utf8)
        if let arg { d.append(0x20); d.append(arg) }
        d.append(contentsOf: [0x0D, 0x0A])
        try writeAll(d)
        let r = try readResponse()
        if r.code == 421 { isBroken = true }
        lastUsed = Date()
        return r
    }
}


private final class TLSResultBox: @unchecked Sendable {
    var tls: FTPTLS?
    var error: Error?
}
