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
                .onAppear { library.start() }
                .overlay(alignment: .bottom) {
                    if viewer.session == nil && side.section == .photos { ActivityPill().padding(.bottom, 72) }
                }
                .overlay {
                    // FTP 재생: 전체 화면 / 미니 플레이어 (앱 전체 위)
                    switch FTPPresenter.shared.mode {
                    case .full: FTPFullPlayerOverlay()
                    default: EmptyView()
                    }
                }
                .overlay(alignment: .top) { if viewer.session == nil { IslandHost() } }
                .overlay { SidebarOverlay() }
                .background(alignment: .topLeading) {
                    // 음악 자막 PIP의 원본 레이어: 앱 전체에 하나만 붙여 둔다 (어느 화면에서 홈으로 나가도 PIP가 뜨게)
                    LyricPiPAnchor()
                }
                .gesture(SidebarEdgePan(enabled: viewer.session == nil && !viewer.selectionActive))
                .environmentObject(servers)
                .environmentObject(ftpEngine)
                .onChange(of: phase) { _, p in
                    // 오래 백그라운드에 있다 돌아오면 스트리밍용 로컬 서버가 죽어 있을 수 있음
                    if p == .active { try? LocalStreamServer.shared.ensureRunning() }
                }
                .overlay {
                    if let session = viewer.session {
                        ViewerHost(session: session).id(session.id)
                            .overlay(alignment: .top) { IslandHost().environmentObject(ftpEngine) }
                            .opacity(side.section == .photos ? 1 : 0)
                            .allowsHitTesting(side.section == .photos)
                    }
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


/// 화면 아래 진행 표시: 지금 뒤에서 무슨 일을 하는지 제목 + 설명으로. 0.5초 넘게 걸리는 일만 보인다
struct ActivityPill: View {
    @EnvironmentObject private var library: PhotoLibrary
    @State private var visible = false
    @State private var expanded = false

    struct Line {
        let icon: String
        let title: String
        let detail: String
        let progress: Double?
    }

    private var lines: [Line] {
        var out: [Line] = []
        if let p = library.indexProgress {
            out.append(Line(icon: "list.bullet.rectangle", title: "보관함 목록 색인 만드는 중",
                            detail: "처음 한 번만 해요. 끝나면 필터·정렬이 바로 열려요", progress: p))
        }
        if let s = library.syncLabel {
            let detail: String
            if s.hasPrefix("새 항목") { detail = "사진 앱에 새로 들어온 항목의 메모·형식·정리함 정보를 맞추고 있어요" }
            else if s.hasPrefix("변경") { detail = "사진 앱에서 바뀐 항목(즐겨찾기·별점·삭제 등)을 반영하고 있어요" }
            else if s.contains("전체") { detail = "변경 기록이 너무 오래돼서 메모·형식 정보를 처음부터 다시 읽어요" }
            else { detail = "앱을 켜고 지난번 이후 바뀐 것을 확인하고 있어요" }
            out.append(Line(icon: "arrow.triangle.2.circlepath", title: s, detail: detail, progress: nil))
        }
        if library.hashTotal > 0 {
            out.append(Line(icon: "square.on.square", title: "비슷한 항목 찾는 중",
                            detail: "동영상·움짤의 첫 화면을 비교하고 있어요 · \(library.hashDone.formatted())/\(library.hashTotal.formatted())개",
                            progress: Double(library.hashDone) / Double(max(library.hashTotal, 1))))
        }
        if library.headerRemaining > 0 {
            out.append(Line(icon: "play.square.stack", title: "움직이는 WEBP 확인 중",
                            detail: "WEBP 파일이 움직이는지 확인해서 움직이는 항목에 넣어요 · \(library.headerRemaining.formatted())개 남음",
                            progress: nil))
        }
        if let p = library.sizingProgress {
            out.append(Line(icon: "internaldrive", title: "파일 용량 읽는 중",
                            detail: "용량순 정렬에 필요한 파일 크기를 읽고 있어요", progress: p))
        }
        return out
    }

    var body: some View {
        let ls = lines
        Group {
            if visible, let first = ls.first {
                Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array((expanded ? ls : [first]).enumerated()), id: \.offset) { _, l in
                            row(l)
                        }
                        if ls.count > 1 {
                            Text(expanded ? "접기" : "외 \(ls.count - 1)개 작업 진행 중 · 눌러서 모두 보기")
                                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .frame(maxWidth: 360, alignment: .leading)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 20))
                .padding(.horizontal, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .task(id: ls.isEmpty) {
            if ls.isEmpty {
                withAnimation { visible = false; expanded = false }
            } else {
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { withAnimation(.snappy) { visible = true } }
            }
        }
    }

    private func row(_ l: Line) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: l.icon)
                .font(.subheadline.weight(.semibold))
                .symbolEffect(.pulse, options: .repeating)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(l.title).font(.subheadline.weight(.semibold))
                    Spacer(minLength: 6)
                    if let p = l.progress {
                        Text("\(Int(p * 100))%").font(.caption.weight(.bold)).monospacedDigit()
                    }
                }
                Text(l.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let p = l.progress { ProgressView(value: p).tint(.accentColor) }
            }
        }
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
