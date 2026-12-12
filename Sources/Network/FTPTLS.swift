import Foundation
import Security

/// FTPS용 TLS 계층 (SecureTransport를 스트림 위에서 직접 돌린다).
/// 일부 서버(ProFTPD 등)는 데이터 연결의 TLS가 컨트롤 연결의 TLS 세션을 '재사용'해야만 받아준다
/// (425 TLS session of data connection not resumed). 같은 peerID를 주면 세션을 이어 쓴다.
final class FTPTLS {
    private let ctx: SSLContext
    private let io: FTPTLSIO
    private var ioRef: Unmanaged<FTPTLSIO>
    private var closed = false

    init(input: InputStream, output: OutputStream, host: String, sessionID: Data) throws {
        guard let c = SSLCreateContext(nil, .clientSide, .streamType) else { throw FTPError("TLS 준비 실패") }
        ctx = c
        io = FTPTLSIO(input, output)
        ioRef = Unmanaged.passRetained(io)
        SSLSetIOFuncs(ctx, ftpTLSRead, ftpTLSWrite)
        SSLSetConnection(ctx, ioRef.toOpaque())
        _ = host.withCString { SSLSetPeerDomainName(ctx, $0, strlen($0)) }
        _ = sessionID.withUnsafeBytes { SSLSetPeerID(ctx, $0.baseAddress, sessionID.count) }
        // 공유기/NAS 자체서명 인증서 허용 (개인용): 인증서 확인 단계에서 멈췄다가 그대로 진행
        SSLSetSessionOption(ctx, .breakOnServerAuth, true)
        SSLSetProtocolVersionMin(ctx, .tlsProtocol1)
    }

    deinit {
        ioRef.release()
    }

    func handshake() throws {
        var st: OSStatus
        repeat {
            st = SSLHandshake(ctx)
        } while st == errSSLServerAuthCompleted || st == errSSLWouldBlock
        guard st == noErr else { throw FTPError("TLS 연결 실패 (\(st))") }
    }

    /// 0 = 끝
    func read(_ buf: UnsafeMutableRawPointer, _ cap: Int) throws -> Int {
        var n = 0
        let st = SSLRead(ctx, buf, cap, &n)
        if st == noErr || (st == errSSLWouldBlock && n > 0) { return n }
        if st == errSSLClosedGraceful || st == errSSLClosedNoNotify || st == errSSLClosedAbort { return n }
        if n > 0 { return n }
        throw FTPError("TLS 읽기 실패 (\(st))")
    }

    func write(_ p: UnsafeRawPointer, _ len: Int) throws -> Int {
        var n = 0
        let st = SSLWrite(ctx, p, len, &n)
        guard st == noErr || n > 0 else { throw FTPError("TLS 쓰기 실패 (\(st))") }
        return n
    }

    func close() {
        guard !closed else { return }
        closed = true
        SSLClose(ctx)
    }
}

final class FTPTLSIO {
    let input: InputStream
    let output: OutputStream
    init(_ i: InputStream, _ o: OutputStream) { input = i; output = o }
}

private func ftpTLSRead(_ conn: SSLConnectionRef, _ data: UnsafeMutableRawPointer,
                        _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    let io = Unmanaged<FTPTLSIO>.fromOpaque(conn).takeUnretainedValue()
    let want = length.pointee
    var got = 0
    let p = data.assumingMemoryBound(to: UInt8.self)
    while got < want {
        let n = io.input.read(p + got, maxLength: want - got)
        if n > 0 { got += n; continue }
        length.pointee = got
        return n == 0 ? errSSLClosedNoNotify : errSecIO
    }
    length.pointee = got
    return noErr
}

private func ftpTLSWrite(_ conn: SSLConnectionRef, _ data: UnsafeRawPointer,
                         _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    let io = Unmanaged<FTPTLSIO>.fromOpaque(conn).takeUnretainedValue()
    let want = length.pointee
    var sent = 0
    let p = data.assumingMemoryBound(to: UInt8.self)
    while sent < want {
        let n = io.output.write(p + sent, maxLength: want - sent)
        if n > 0 { sent += n; continue }
        length.pointee = sent
        return errSecIO
    }
    length.pointee = sent
    return noErr
}
