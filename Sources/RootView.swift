import SwiftUI
import Photos

struct RootView: View {
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(ViewerController.self) private var viewer
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var tab = 0

    var body: some View {
        Group {
            switch status {
            case .authorized, .limited:
                TabView(selection: $tab) {
                    Tab("보관함", systemImage: "photo.on.rectangle", value: 0) {
                        NavigationStack { GridContent(title: "보관함", source: .all) }.modifier(TabSwipe(tab: $tab))
                    }
                    Tab("즐겨찾기", systemImage: "heart.fill", value: 1) {
                        NavigationStack { FavoritesScreen() }.modifier(TabSwipe(tab: $tab))
                    }
                    Tab("동영상", systemImage: "video", value: 2) {
                        NavigationStack { GridContent(title: "동영상", source: .videos) }.modifier(TabSwipe(tab: $tab))
                    }
                    Tab("움직이는 항목", systemImage: "square.stack.3d.forward.dottedline", value: 3) {
                        NavigationStack { GridContent(title: "움직이는 항목", source: .animated) }.modifier(TabSwipe(tab: $tab))
                    }
                    Tab("앨범", systemImage: "rectangle.stack", value: 4) {
                        // 앨범은 칩을 가로로 많이 넘기므로 스와이프 탭 전환을 쓰지 않는다
                        NavigationStack { AlbumsScreen() }
                    }
                }
                .onAppear { library.start() }
                .overlay {
                    if let session = viewer.session {
                        ViewerHost(session: session).id(session.id)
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
