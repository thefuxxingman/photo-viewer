import SwiftUI
import Photos

struct RootView: View {
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(ViewerController.self) private var viewer
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Bindable private var side = SidebarModel.shared
    @StateObject private var servers = ServerStore()
    /// 지켜보지 않는다 (재생 상태가 바뀔 때마다 앱 전체가 다시 그려지지 않게). 필요한 곳만 각자 지켜본다
    private let ftpEngine = PlayerEngine.shared
    @State private var ftpLoaded = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            switch status {
            case .authorized, .limited:
                ZStack {
                TabView(selection: $side.tab) {
                    Tab("보관함", systemImage: "photo.on.rectangle", value: 0) {
                        NavigationStack { GridContent(title: "보관함", source: .all) }.modifier(TabSwipe(tab: $side.tab))
                    }
                    Tab("즐겨찾기", systemImage: "heart.fill", value: 1) {
                        NavigationStack { FavoritesScreen() }.modifier(TabSwipe(tab: $side.tab))
                    }
                    Tab("동영상", systemImage: "video", value: 2) {
                        NavigationStack { GridContent(title: "동영상", source: .videos) }.modifier(TabSwipe(tab: $side.tab))
                    }
                    Tab("움직이는 항목", systemImage: "square.stack.3d.forward.dottedline", value: 3) {
                        NavigationStack { GridContent(title: "움직이는 항목", source: .animated) }.modifier(TabSwipe(tab: $side.tab))
                    }
                    Tab("앨범", systemImage: "rectangle.stack", value: 4) {
                        // 앨범은 칩을 가로로 많이 넘기므로 스와이프 탭 전환을 쓰지 않는다
                        NavigationStack { AlbumsScreen() }
                    }
                }
                .opacity(side.section == .photos ? 1 : 0)
                .allowsHitTesting(side.section == .photos)
                // FTP: 한 번 열면 계속 살려 둔다 (사진 ↔ FTP를 오가도 위치 유지)
                if ftpLoaded || side.section == .ftp {
                    FTPRoot()
                        .opacity(side.section == .ftp ? 1 : 0)
                        .allowsHitTesting(side.section == .ftp)
                        .onAppear { ftpLoaded = true }
                }
                }
                .onAppear { library.start(); MiniWindow.shared.update() }
                #if targetEnvironment(simulator)
                .task {
                    let args = ProcessInfo.processInfo.arguments
                    if args.contains("demoBackup") { await BackupDemo.run(library, servers) }
                    if args.contains("demoChars") || args.contains("demoBoxPop") { side.tab = 4 }
                    guard args.contains("demoFolder") || args.contains("demoFolderIn") else { return }
                    await library.demoFolder()
                    side.tab = 4
                }
                .overlay {
                    let args = ProcessInfo.processInfo.arguments
                    let inside = ["demoBoxPick", "demoBoxView", "demoBoxVideo", "demoBoxFilter"].contains { args.contains($0) }
                    if args.contains("demoBox") || inside, let t = BackupTarget.load(), let s = servers.servers.first(where: { $0.id == t.server }) {
                        let nai = ["NAI Studio 프리셋"] + (inside ? ["이름표 있는 프리셋"] : [])
                        BackupBoxScreen(route: (1...nai.count).map { BoxRoute(dir: BackupTarget.path(t.root(s), Array(nai.prefix($0)), s), path: Array(nai.prefix($0))) })
                            .background(Color(.systemBackground))
                    }
                    if args.contains("demoGive") { GiveBackSheet(album: nil) }
                    if args.contains("demoPurge"), let f = library.folders.first(where: { $0.title == NAILabels.folderTitle }), let a = f.albums.first(where: { $0.localizedTitle == "이름표 있는 프리셋" }) { PurgeSheet(request: library.backupRequest(album: a)) }
                    if args.contains("demoBackupSheet"), let f = library.folders.first { BackupSheet(request: library.backupRequest(folder: f)) }
                }
                .overlay {
                    if ProcessInfo.processInfo.arguments.contains("demoSettings") {
                        VStack(spacing: 0) {
                            Text(SettingsTransfer.selfTest()).font(.callout).frame(maxWidth: .infinity).padding(.top, 60).padding(.bottom, 12)
                            SettingsTransferSheet()
                        }
                        .background(Color(.systemBackground)).ignoresSafeArea()
                    }
                }
                .overlay {
                    if ProcessInfo.processInfo.arguments.contains("demoMini") {
                        VStack(spacing: 14) {
                            ForEach(["한 줄 자막", "한 줄인데 길어서 저절로 두 줄로 넘어가는 자막은 이렇게 보여요",
                                     "- 어디 가는 거야?\n- 집에 가는 길이야", "- 짧은 줄\n- 이쪽 줄은 꽤 길어서 폭을 넘어가는데 어떻게 나오는지 보려는 아주 아주 긴 대사예요 정말로요",
                                     "첫 줄\n둘째 줄\n셋째 줄"], id: \.self) { t in
                                SubtitleLines(current: t, next: "- 다음 자막\n- 한 줄로").frame(width: 250).background(Color.gray.opacity(0.2))
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.systemBackground))
                    }
                }
                .onAppear {
                    guard ProcessInfo.processInfo.arguments.contains("demoSidebar") else { return }
                    var s = ServerConfig(); s.title = "집 PC"; s.host = "192.0.2.1"
                    if servers.servers.isEmpty { servers.upsert(s, password: "") }
                    FolderShortcuts.shared.demo(servers.servers[0])
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { SidebarModel.shared.open() }
                }
                #endif
                // 사진 뷰어는 FTP 전체 화면 아래에 (사진 동영상을 보다가 FTP 미니플레이어를 키우면 그 위로 떠야 함)
                .overlay {
                    if let session = viewer.session {
                        ViewerHost(session: session).id(session.id)
                            .opacity(side.section == .photos ? 1 : 0)
                            .allowsHitTesting(side.section == .photos)
                    }
                }
                .overlay {
                    // FTP 재생: 전체 화면 / 미니 플레이어 (앱 전체 위)
                    switch FTPPresenter.shared.mode {
                    case .full: FTPFullPlayerOverlay()
                    default: EmptyView()
                    }
                }
                .overlay { SidebarOverlay() }
                .background(alignment: .topLeading) {
                    // 음악 자막 PIP의 원본 레이어: 앱 전체에 하나만 붙여 둔다 (어느 화면에서 홈으로 나가도 PIP가 뜨게)
                    LyricPiPAnchor()
                }
                .background(alignment: .topLeading) {
                    // 시계 PIP의 원본 레이어
                    ClockLayerView().frame(width: 4, height: 4).allowsHitTesting(false)
                }
                .gesture(SidebarEdgePan(enabled: viewer.session == nil && !viewer.selectionActive))
                .environmentObject(servers)
                .environmentObject(ftpEngine)
                .onChange(of: phase) { _, p in
                    // 오래 백그라운드에 있다 돌아오면 스트리밍용 로컬 서버가 죽어 있을 수 있음
                    if p == .active { try? LocalStreamServer.shared.ensureRunning() }
                }
            case .notDetermined:
                ProgressView()
            default:
                ContentUnavailableView(
                    "사진 접근 권한 필요",
                    systemImage: "photo",
                    description: Text("설정에서 사진 접근을 허용해 주세요.")
                )
            }
        }
        .task {
            if status == .notDetermined {
                status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
        }
    }
}

/// 탭 좌우 스와이프. 세로 스크롤과 헷갈리지 않게 가로로 확실히(80pt 이상, 세로의 2.5배 이상) 밀었을 때만 넘어간다.
struct TabSwipe: ViewModifier {
    @Binding var tab: Int
    @Environment(ViewerController.self) private var viewer

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 40)
                .onEnded { v in
                    guard !viewer.selectionActive, viewer.session == nil else { return }
                    guard v.startLocation.x > 30 else { return }   // 왼쪽 끝은 사이드 탭
                    let dx = v.translation.width, dy = v.translation.height
                    let pdx = v.predictedEndTranslation.width
                    guard abs(dx) > abs(dy) * 2.5, abs(dx) > 80 || abs(pdx) > 220 else { return }
                    let next = tab + (dx < 0 ? 1 : -1)
                    guard (0...4).contains(next) else { return }
                    withAnimation(.easeInOut(duration: 0.2)) { tab = next }
                },
            including: viewer.selectionActive ? .subviews : .all
        )
    }
}


/// 음악 자막 PIP의 원본 레이어 (재생 상태는 여기서만 지켜본다)
private struct LyricPiPAnchor: View {
    @EnvironmentObject private var engine: PlayerEngine
    var body: some View {
        if engine.hasItem && !engine.isVideo {
            LyricLayerView(controller: engine.lyricPiP, active: true)
                .frame(width: 4, height: 4)
                .allowsHitTesting(false)
        }
    }
}
