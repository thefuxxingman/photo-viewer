import Foundation

/// 서버별 FTP 연결 풀. TLS 핸드셰이크+로그인 비용을 줄이기 위해 유휴 연결을 재사용.
final class FTPPool {
    static let shared = FTPPool()
    private let lock = NSLock()
    private var idle: [UUID: [FTPConnection]] = [:]
    private let maxIdle = 3

    private func takeIdle(_ id: UUID) -> FTPConnection? {
        lock.lock(); defer { lock.unlock() }
        while var list = idle[id], !list.isEmpty {
            let c = list.removeLast()
            idle[id] = list
            // 서버 유휴 타임아웃 대비: 오래 놀던 연결은 버림
            if !c.isBroken && Date().timeIntervalSince(c.lastUsed) < 90 { return c }
            c.close()
        }
        return nil
    }

    func release(_ c: FTPConnection) {
        if c.isBroken { c.close(); return }
        lock.lock()
        var list = idle[c.config.id] ?? []
        list.append(c)
        while list.count > maxIdle { list.removeFirst().close() }
        idle[c.config.id] = list
        lock.unlock()
    }

    func reset(serverID: UUID) {
        lock.lock()
        let list = idle[serverID] ?? []
        idle[serverID] = nil
        lock.unlock()
        list.forEach { $0.close() }
    }

    func fresh(_ server: ServerConfig) throws -> FTPConnection {
        let c = FTPConnection(config: server, password: server.password)
        do { try c.connect() } catch { c.close(); throw error }
        return c
    }

    /// 블로킹. 재사용 연결이 죽어 있으면 새 연결로 한 번 재시도.
    func with<T>(_ server: ServerConfig, _ body: (FTPConnection) throws -> T) throws -> T {
        if let c = takeIdle(server.id) {
            do {
                let r = try body(c)
                release(c)
                return r
            } catch {
                let wasBroken = c.isBroken
                release(c)
                if !wasBroken { throw error }   // 서버가 정상 응답으로 거부한 경우는 재시도 안 함
            }
        }
        let c = try fresh(server)
        do {
            let r = try body(c)
            release(c)
            return r
        } catch {
            release(c)
            throw error
        }
    }
}

/// 블로킹 작업을 GCD 스레드에서 돌리고 async로 결과 받기
func runBlocking<T>(_ body: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
            cont.resume(with: Result { try body() })
        }
    }
}
