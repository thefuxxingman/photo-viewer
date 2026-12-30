import Foundation

/// 서버별 FTP 연결 풀. TLS 핸드셰이크+로그인 비용을 줄이기 위해 유휴 연결을 재사용.
final class FTPPool {
    static let shared = FTPPool()
    private let lock = NSLock()
    private var idle: [UUID: [FTPConnection]] = [:]
    private let maxIdle = 3
    /// 연결 자리를 용도별로 나눈다. 재생 스트리밍은 곡을 듣는 내내 연결을 붙잡고 있고,
    /// 썸네일 등 뒷작업도 오래 걸릴 수 있어서, 한 칸을 같이 쓰면 폴더 열기가 자리를 못 얻어 한없이 '불러오는 중'이었다.
    /// - interactive: 폴더 목록·파일 관리·사진/텍스트 열기 (사용자가 기다리는 것)
    /// - stream: 재생 스트리밍·곡 내려받기
    /// - background: 썸네일·측정 기록 동기화 같은 뒷작업
    /// - backup: 사진 백업·백업본 받기
    enum Lane: String { case interactive, stream, background, backup }
    private func limit(_ l: Lane) -> Int {
        switch l { case .interactive: 2; case .stream: 3; case .background: 1; case .backup: 3 }
    }
    private var slots: [String: DispatchSemaphore] = [:]

    private func slot(_ id: UUID, _ lane: Lane) -> DispatchSemaphore {
        lock.lock(); defer { lock.unlock() }
        let k = "\(id.uuidString)|\(lane.rawValue)"
        if let s = slots[k] { return s }
        let s = DispatchSemaphore(value: limit(lane))
        slots[k] = s
        return s
    }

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
        // 접속이 몰려 거절되면(421 등) 잠깐 쉬었다 다시 (최대 3번 더)
        var lastError: Error?
        for attempt in 0..<4 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.5 * Double(attempt)) }
            let c = FTPConnection(config: server, password: server.password)
            do { try c.connect(); return c } catch { c.close(); lastError = error }
        }
        throw lastError ?? FTPError("연결 실패")
    }

    /// 블로킹. 재사용 연결이 죽어 있으면 새 연결로 한 번 재시도.
    func with<T>(_ server: ServerConfig, lane: Lane = .interactive, _ body: (FTPConnection) throws -> T) throws -> T {
        let s = slot(server.id, lane)
        if s.wait(timeout: .now() + (lane == .interactive ? 20 : 60)) == .timedOut { throw FTPError("서버 연결이 밀려 있어요") }
        defer { s.signal() }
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
            let wasBroken = c.isBroken
            release(c)
            guard wasBroken else { throw error }
        }
        // 새 연결도 중간에 꼬였으면(데이터 연결 시간 초과 등) 한 번만 더
        let c2 = try fresh(server)
        do {
            let r = try body(c2)
            release(c2)
            return r
        } catch {
            release(c2)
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
