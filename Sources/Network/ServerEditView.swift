import SwiftUI

struct ServerEditView: View {
    @EnvironmentObject var store: ServerStore
    @Environment(\.dismiss) private var dismiss

    @State private var s: ServerConfig
    @State private var password: String
    @State private var portText: String
    @State private var testing = false
    @State private var testResult: String?
    @State private var writeTesting = false
    @State private var writeResult: String?
    private let isNew: Bool

    init(server: ServerConfig) {
        _s = State(initialValue: server)
        _password = State(initialValue: server.password)
        _portText = State(initialValue: String(server.port))
        isNew = server.host.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    row("제목") { TextField("선택", text: $s.title) }
                    row("호스트") {
                        TextField("example.iptime.org", text: $s.host)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    row("사용자") {
                        TextField("anonymous", text: $s.user)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    row("암호") { SecureField("", text: $password) }
                    Picker("잠금", selection: Binding(get: { s.lock }, set: { s.lockMode = $0; s.lockWithBiometrics = $0 != 0 })) {
                        Text("없음").tag(0)
                        Text("이 기기에서 한 번만").tag(1)
                        Text("앱을 켤 때마다").tag(2)
                        Text("열 때마다").tag(3)
                    }
                    if s.lock == 1 {
                        Button("이 기기에서 다시 잠그기") { ServerLock.reset(s) }
                    }
                }

                Section("고급") {
                    row("포트") { TextField("21", text: $portText).keyboardType(.numberPad) }
                    row("경로") {
                        TextField("/", text: $s.path)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    Picker("인코딩", selection: $s.encoding) {
                        ForEach(FTPEncoding.allCases) { Text($0.label).tag($0) }
                    }
                    HStack {
                        Text("전송 모드")
                        Spacer()
                        Text("패시브").foregroundStyle(.secondary)
                    }
                    Toggle("FTPS (Explicit TLS)", isOn: $s.useFTPS)
                }

                Section {
                    Toggle(isOn: Binding(get: { s.syncLoudness }, set: { s.saveLoudness = $0 })) {
                        Text("측정값 서버에 저장")
                        Text("잰 소리 크기를 곡이 있는 폴더의 숨김 폴더(.photoviewer)에 곡마다 저장해서, 다른 기기에서도 이어서 써요. 쓰기 권한이 필요해요")
                    }
                }

                Section {
                    Button {
                        test()
                    } label: {
                        HStack {
                            Text("연결 테스트")
                            Spacer()
                            if testing { ProgressView() }
                        }
                    }
                    .disabled(testing || s.host.isEmpty)
                    if let testResult {
                        Text(testResult).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    // 서버에 파일을 올릴 수 있는지: 작은 임시 파일을 올렸다가 바로 지운다
                    Button { writeTest() } label: {
                        HStack {
                            Text("쓰기 권한 확인")
                            Spacer()
                            if writeTesting { ProgressView() }
                        }
                    }
                    .disabled(writeTesting || s.host.isEmpty)
                    if let writeResult {
                        Text(writeResult).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }

                if !isNew {
                    Section {
                        Button("삭제", role: .destructive) { store.delete(s); dismiss() }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle("FTP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") { save() }.bold().disabled(s.host.isEmpty)
                }
            }
        }
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 16) {
            Text(label).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            content()
        }
    }

    private func normalized() -> ServerConfig {
        var c = s
        c.host = c.host.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "ftp://", with: "").replacingOccurrences(of: "ftps://", with: "")
        c.port = Int(portText) ?? 21
        return c
    }

    private func save() {
        store.upsert(normalized(), password: password)
        dismiss()
    }

    private func writeTest() {
        let c = normalized()
        let pw = password
        writeTesting = true
        writeResult = nil
        Task {
            var msg: String
            do {
                try await runBlocking {
                    let conn = FTPConnection(config: c, password: pw)
                    defer { conn.close() }
                    try conn.connect()
                    var dir = c.rootPathData
                    if dir.last != UInt8(ascii: "/") { dir.append(UInt8(ascii: "/")) }
                    dir.append(Data(".photoviewer-write-test".utf8))
                    var file = dir
                    file.append(Data("/test".utf8))
                    // 숨김 폴더 만들기 → 그 안에 파일 올리기 → 파일·폴더 지우기
                    try conn.makeDir(dir)
                    try conn.store(file, data: Data("ok".utf8))
                    do { try conn.delete(file); try conn.removeDir(dir) } catch {
                        throw FTPError("만들기는 됐지만 지우기는 안 돼요 (\(error.localizedDescription)). 서버에 '.photoviewer-write-test' 폴더가 남았을 수 있어요")
                    }
                }
                msg = "✅ 쓰기 가능 — 폴더 만들기, 파일 올리기·지우기 모두 돼요. 시작 폴더(\(c.path))에서 확인했어요"
            } catch {
                msg = "❌ 쓰기 안 됨 (읽기 전용일 수 있어요)\n\(error.localizedDescription)"
            }
            writeResult = msg
            writeTesting = false
        }
    }

    private func test() {
        let c = normalized()
        let pw = password
        testing = true
        testResult = nil
        Task {
            let started = Date()
            let result: String
            do {
                let items = try await runBlocking { () -> [RemoteItem] in
                    let conn = FTPConnection(config: c, password: pw)
                    defer { conn.close() }
                    try conn.connect()
                    return try conn.list(c.rootPathData)
                }
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                result = "✅ 성공 (\(ms)ms) — 항목 \(items.count)개"
            } catch {
                result = "❌ \(error.localizedDescription)"
            }
            await MainActor.run { testResult = result; testing = false }
        }
    }
}
