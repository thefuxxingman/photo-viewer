import SwiftUI
import Photos

struct RootView: View {
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(ViewerController.self) private var viewer
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    var body: some View {
        Group {
            switch status {
            case .authorized, .limited:
                TabView {
                    Tab("보관함", systemImage: "photo.on.rectangle") {
                        NavigationStack { GridContent(title: "보관함", source: .all, searchable: true) }
                    }
                    Tab("즐겨찾기", systemImage: "heart.fill") {
                        NavigationStack { GridContent(title: "즐겨찾기", source: .favorites) }
                    }
                    Tab("동영상", systemImage: "video") {
                        NavigationStack { GridContent(title: "동영상", source: .videos) }
                    }
                    Tab("움직이는 항목", systemImage: "square.stack.3d.forward.dottedline") {
                        NavigationStack { GridContent(title: "움직이는 항목", source: .animated) }
                    }
                    Tab("앨범", systemImage: "rectangle.stack") {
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
