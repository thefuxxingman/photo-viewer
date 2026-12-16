import SwiftUI
import LocalAuthentication

struct ServerListView: View {
    @EnvironmentObject var store: ServerStore
    @EnvironmentObject var engine: PlayerEngine
    @State private var editing: ServerConfig?
    @State private var path: [BrowseTarget] = []
    @State private var showPlayer = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(store.servers) { s in
                    Button { open(s) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: s.useFTPS ? "lock.shield" : "externaldrive.connected.to.line.below")
                                .font(.title2).foregroundStyle(.yellow).frame(width: 34)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(s.displayTitle).font(.headline).foregroundStyle(.primary)
                                Text("\(s.useFTPS ? "ftps" : "ftp")://\(s.host):\(s.port)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if s.lock != 0 { Image(systemName: ServerLock.needsUnlock(s) ? "lock.fill" : "lock.open").foregroundStyle(.secondary) }
                        }
                        .padding(.vertical, 4)
                    }
                    .swipeActions {
                        Button(role: .destructive) { store.delete(s) } label: { Label("삭제", systemImage: "trash") }
                        Button { editing = s } label: { Label("편집", systemImage: "pencil") }.tint(.gray)
                    }
                    .contextMenu {
                        Button { editing = s } label: { Label("편집", systemImage: "pencil") }
                    }
                }
                .onMove { store.move(from: $0, to: $1) }

                if store.servers.isEmpty {
                    Text("오른쪽 위 + 버튼으로 FTP 서버를 추가하세요")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("FTP")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { SidebarButton() }
                ToolbarItem(placement: .topBarLeading) { SectionJumpButton(to: .photos) }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { editing = ServerConfig() } label: { Image(systemName: "plus") }
                }
            }
            .navigationDestination(for: BrowseTarget.self) { t in
                BrowserView(target: t, showPlayer: $showPlayer, stack: $path)
            }

        }
        .onChange(of: path) { _, p in
            savePath(p)
            SidebarModel.shared.ftpDepth = p.count
            let r = FTPRouter.shared
            r.currentPath = p
            // 바로 가기로 들어온 폴더에서 뒤로 가면 원래 있던 화면으로
            if let back = r.returnTo, p.count < back.depth {
                r.returnTo = nil
                path = back.path
                if back.section == .photos { SidebarModel.shared.go(.photos, tab: back.tab) }
            }
        }
        .onChange(of: FTPRouter.shared.jumpRequest) { _, _ in consumeJump() }
        .onAppear { consumeJump(); restorePath() }
        .onChange(of: FTPRouter.shared.pendingOpen) { _, s in
            guard let s else { return }
            FTPRouter.shared.pendingOpen = nil
            path = []
            open(s)
        }
        .sheet(item: $editing) { s in
            ServerEditView(server: s)
        }
        .onChange(of: showPlayer) { _, v in
            if v { FTPPresenter.shared.showFull(); showPlayer = false }
        }
        .alert("오류", isPresented: Binding(get: { engine.errorMessage != nil && FTPPresenter.shared.mode != .full },
                                          set: { if !$0 { engine.errorMessage = nil } })) {
            Button("확인", role: .cancel) {}
        } message: { Text(engine.errorMessage ?? "") }
    }

    private func consumeJump() {
        guard let req = FTPRouter.shared.jumpRequest else { return }
        FTPRouter.shared.jumpRequest = nil
        let back = FTPRouter.shared.returnTo
        path = req
        FTPRouter.shared.returnTo = back
    }

    // MARK: 마지막 위치 기억 (FTP 화면을 다시 열면 거기서부터)

    private static let lastPathKey = "ftpLastPath"

    private func savePath(_ p: [BrowseTarget]) {
        let arr = p.map { ["s": $0.server.id.uuidString, "p": $0.pathData.base64EncodedString(), "t": $0.title] }
        UserDefaults.standard.set(arr, forKey: Self.lastPathKey)
    }

    private func restorePath() {
        guard path.isEmpty, FTPRouter.shared.jumpRequest == nil, FTPRouter.shared.pendingOpen == nil,
              let arr = UserDefaults.standard.array(forKey: Self.lastPathKey) as? [[String: String]], !arr.isEmpty else { return }
        var out: [BrowseTarget] = []
        for d in arr {
            // 서버 설정은 지금 것으로 (주소·암호 등이 바뀌었을 수 있음). 서버가 지워졌으면 처음 화면
            guard let id = d["s"], let s = store.servers.first(where: { $0.id.uuidString == id }),
                  let p = d["p"].flatMap({ Data(base64Encoded: $0) }) else { return }
            out.append(BrowseTarget(server: s, pathData: p, title: d["t"] ?? ""))
        }
        let s = out[0].server
        guard ServerLock.needsUnlock(s) else { path = out; return }
        // 잠긴 서버면 Face ID를 거친 뒤에
        let ctx = LAContext()
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "\(s.displayTitle) 열기") { ok, _ in
            if ok { DispatchQueue.main.async { ServerLock.passed(s); if path.isEmpty { path = out } } }
        }
    }

    private func open(_ s: ServerConfig) {
        let target = BrowseTarget(server: s, pathData: s.rootPathData, title: s.displayTitle)
        guard ServerLock.needsUnlock(s) else { path.append(target); return }
        // Face ID, 안 되면 아이폰 암호로
        let ctx = LAContext()
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "\(s.displayTitle) 열기") { ok, _ in
            if ok { DispatchQueue.main.async { ServerLock.passed(s); path.append(target) } }
        }
    }
}

struct BrowseTarget: Hashable {
    let server: ServerConfig
    let pathData: Data
    let title: String
}

struct MiniPlayerBar: View {
    @EnvironmentObject var engine: PlayerEngine
    @Binding var showPlayer: Bool

    var body: some View {
        HStack(spacing: 12) {
            if !engine.isVideo && engine.subtitle != nil {
                // 자막 있는 오디오: PiP 소스 레이어를 여기서 들고 있어야 홈으로 나갈 때 PiP가 뜸
                LyricLayerView(controller: engine.lyricPiP, active: !showPlayer)
                    .frame(width: 64, height: 36)
            } else {
                Image(systemName: engine.isVideo ? "film" : "music.note")
                    .frame(width: 36, height: 36)
                    .background(Color.yellow.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(engine.metaTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(engine.subtitleText.isEmpty ? "\(formatTime(Double(PlaybackClock.shared.second))) / \(formatTime(engine.duration))"
                                                 : engine.subtitleText.replacingOccurrences(of: "\n", with: " "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { engine.togglePlay() } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill").font(.title3)
            }
            Button { engine.next() } label: { Image(systemName: "forward.fill") }
                .disabled(engine.index + 1 >= engine.playlist.count)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 10).padding(.bottom, 4)
        .contentShape(Rectangle())
        .onTapGesture { showPlayer = true }
    }
}
