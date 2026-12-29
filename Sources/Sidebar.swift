import SwiftUI
import UIKit

/// 사이드 탭: 사진(보관함·즐겨찾기·동영상·움직이는 항목·앨범) ↔ 네트워크(FTP) 전환
@Observable
final class SidebarModel {
    static let shared = SidebarModel()
    enum Section: Equatable { case photos, ftp }

    var section: Section = .photos
    var tab = 0                 // 사진 쪽 하단 탭
    var isOpen = false
    var dragX: CGFloat? = nil   // 왼쪽 끝에서 끌어 여는 중 (열린 너비)
    var ftpDepth = 0            // FTP 화면이 몇 단계 들어가 있는지

    static let width: CGFloat = 290

    func open() { withAnimation(.snappy(duration: 0.28)) { isOpen = true; dragX = nil } }
    func close() { withAnimation(.snappy(duration: 0.25)) { isOpen = false; dragX = nil } }

    func go(_ s: Section, tab t: Int? = nil) {
        FTPRouter.shared.returnTo = nil
        withAnimation(.easeInOut(duration: 0.2)) {
            section = s
            if let t { tab = t }
        }
        close()
    }
}

/// 왼쪽 위 메뉴 버튼 (들어간 화면에서도 사이드 탭을 열 수 있게)
struct SidebarButton: View {
    var body: some View {
        Button { SidebarModel.shared.open() } label: { Image(systemName: "sidebar.left") }
    }
}

/// 사진 ↔ FTP 바로 가기 (왼쪽 위, 사이드 탭 버튼 옆)
struct SectionJumpButton: View {
    let to: SidebarModel.Section
    var body: some View {
        Button { SidebarModel.shared.go(to) } label: {
            Image(systemName: to == .ftp ? "externaldrive.connected.to.line.below" : "photo.on.rectangle")
        }
    }
}

/// 사이드 탭 화면
struct SidebarOverlay: View {
    @Bindable var model = SidebarModel.shared
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var engine: PlayerEngine

    private var openWidth: CGFloat {
        if let d = model.dragX { return min(SidebarModel.width, max(0, d)) }
        return model.isOpen ? SidebarModel.width : 0
    }

    var body: some View {
        let w = openWidth
        ZStack(alignment: .leading) {
            if w > 0 {
                Color.black.opacity(0.35 * Double(w / SidebarModel.width))
                    .ignoresSafeArea()
                    .onTapGesture { model.close() }
                    .gesture(DragGesture().onEnded { v in if v.translation.width < -40 { model.close() } })
            }
            panel
                .frame(width: SidebarModel.width)
                .offset(x: w - SidebarModel.width)
                .gesture(DragGesture().onChanged { v in
                    if v.translation.width < 0 { model.dragX = SidebarModel.width + v.translation.width }
                }.onEnded { v in
                    if v.translation.width < -60 || v.predictedEndTranslation.width < -150 { model.close() } else { model.open() }
                })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .opacity(w > 0 ? 1 : 0)
        .allowsHitTesting(w > 0)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if engine.hasItem && FTPPresenter.shared.mode != .full {
                        Button {
                            model.close()
                            FTPPresenter.shared.minimize()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: engine.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("재생 중").font(.caption2.weight(.bold)).foregroundStyle(SideColor.dim)
                                    Text(engine.metaTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(10)
                            .background(Color.accentColor.opacity(0.12), in: .rect(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 10)
                    }
                    // 사진: 아이콘 한 줄 (누르면 바로 이동)
                    HStack(spacing: 0) {
                        photo("보관함", "photo.on.rectangle", 0)
                        photo("즐겨찾기", "heart.fill", 1)
                        photo("동영상", "video", 2)
                        photo("움짤", "square.stack.3d.forward.dottedline", 3)
                        photo("앨범", "rectangle.stack", 4)
                    }
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 14))
                    .padding(.bottom, 12)
                    row("FTP", "externaldrive.connected.to.line.below", on: model.section == .ftp) { model.go(.ftp) }
                        .padding(.bottom, 10)
                    VStack(spacing: 10) {
                        FolderShortcutList()
                        if !servers.servers.isEmpty {
                            SideGroup("서버", icon: "server.rack", tint: SideColor.dim, count: servers.servers.count, key: "sideSrvOpen") {
                                ForEach(servers.servers) { s in
                                    Button { FTPRouter.shared.pendingOpen = s; model.go(.ftp) } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: s.useFTPS ? "lock.shield" : "externaldrive").foregroundStyle(SideColor.dim).frame(width: 36)
                                            Text(s.displayTitle).font(.subheadline.weight(.medium)).foregroundStyle(Color.primary).lineLimit(1)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8).padding(.vertical, 9)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 60)
                .padding(.bottom, 12)
            }
            // 도구: 아이콘만 작게
            Divider()
            HStack(spacing: 8) {
                ClockPiPButton()
                Spacer()
                SettingsTransferButton()
            }
            .padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 30)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        // 그림자는 배경 오른쪽 가장자리에만 (판 전체에 주면 안의 글자·아이콘마다 그림자가 번지고 흐린 글자가 사라졌다)
        .background(.regularMaterial)
        .overlay(alignment: .trailing) {
            LinearGradient(colors: [.black.opacity(0.18), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: 10).offset(x: 10).allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }

    private func photo(_ title: String, _ icon: String, _ tab: Int) -> some View {
        let on = model.section == .photos && model.tab == tab
        return Button { model.go(.photos, tab: tab) } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 18)).frame(height: 22)
                Text(title).font(.system(size: 10, weight: on ? .bold : .medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 7)
            .background(on ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 12))
            .foregroundStyle(on ? Color.accentColor : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func row(_ title: String, _ icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).frame(width: 24)
                Text(title).font(.body.weight(on ? .semibold : .regular))
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 11)
            .background(on ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 12))
            .foregroundStyle(on ? Color.accentColor : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 사이드 탭에서 서버를 바로 고르면 FTP 화면이 그 서버를 연다
@Observable
final class FTPRouter {
    static let shared = FTPRouter()
    var pendingOpen: ServerConfig?
    /// 재생 중인 파일이 있는 폴더까지의 경로
    var playingStack: [BrowseTarget] = []
    /// FTP 화면이 이 경로로 이동해야 함
    var jumpRequest: [BrowseTarget]?
    /// FTP 화면의 지금 경로 (ServerListView가 알려 줌)
    @ObservationIgnored var currentPath: [BrowseTarget] = []

    /// 폴더로 바로 가기 전에 있던 곳: 그 폴더에서 뒤로 가면 여기로 돌아온다
    struct Return { let section: SidebarModel.Section; let tab: Int; let path: [BrowseTarget]; let depth: Int }
    @ObservationIgnored var returnTo: Return?

    func jumpToPlayingFolder() {
        let target = playingStack
        guard !target.isEmpty else { return }
        let m = SidebarModel.shared
        let back = Return(section: m.section, tab: m.tab, path: currentPath, depth: target.count)
        FTPPresenter.shared.minimize()
        m.go(.ftp)
        // 이미 그 폴더에 있었다면 돌아갈 곳이 따로 없다
        returnTo = (back.section == .ftp && back.path == target) ? nil : back
        jumpRequest = target
    }
}

/// 화면 왼쪽 끝에서 오른쪽으로 밀면 사이드 탭. 들어간 화면(뒤로 가기가 있는 곳)에서는 동작하지 않는다
struct SidebarEdgePan: UIGestureRecognizerRepresentable {
    var enabled: Bool

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var enabled = true
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard enabled else { return false }
            let m = SidebarModel.shared
            if m.section == .ftp { return m.ftpDepth == 0 && !NavProbe.somethingPresented() }
            return NavProbe.photosAtRoot()
        }
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { false }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIScreenEdgePanGestureRecognizer {
        let g = UIScreenEdgePanGestureRecognizer()
        g.edges = .left
        g.delegate = context.coordinator
        return g
    }

    func updateUIGestureRecognizer(_ g: UIScreenEdgePanGestureRecognizer, context: Context) {
        context.coordinator.enabled = enabled
    }

    func handleUIGestureRecognizerAction(_ g: UIScreenEdgePanGestureRecognizer, context: Context) {
        let m = SidebarModel.shared
        let x = g.translation(in: g.view).x
        switch g.state {
        case .began, .changed:
            m.dragX = x
        case .ended:
            let v = g.velocity(in: g.view).x
            if x > SidebarModel.width * 0.35 || v > 500 { m.open() } else { m.close() }
        case .cancelled, .failed:
            m.close()
        default: break
        }
    }
}

/// 지금 보이는 사진 탭이 맨 위 화면인지 (UIKit 계층에서 확인)
enum NavProbe {
    static func somethingPresented() -> Bool {
        guard let root = keyWindow()?.rootViewController else { return false }
        return root.presentedViewController != nil
    }

    static func photosAtRoot() -> Bool {
        guard let root = keyWindow()?.rootViewController else { return true }
        if root.presentedViewController != nil { return false }
        guard let tabs = find(UITabBarController.self, in: root),
              let sel = tabs.selectedViewController else { return true }
        if let nav = find(UINavigationController.self, in: sel) { return nav.viewControllers.count <= 1 }
        return true
    }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    private static func find<T: UIViewController>(_ type: T.Type, in vc: UIViewController) -> T? {
        if let t = vc as? T { return t }
        for c in vc.children { if let t = find(type, in: c) { return t } }
        return nil
    }
}


/// 사이드 탭의 FTP 화면
struct FTPRoot: View {
    var body: some View { ServerListView() }
}
