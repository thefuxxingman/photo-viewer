import SwiftUI
import Photos

struct RootView: View {
    @EnvironmentObject private var library: PhotoLibrary
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    var body: some View {
        Group {
            switch status {
            case .authorized, .limited:
                TabView {
                    Tab("보관함", systemImage: "photo.on.rectangle") {
                        GridScreen(title: "보관함", assets: library.all)
                    }
                    Tab("즐겨찾기", systemImage: "heart.fill") {
                        GridScreen(title: "즐겨찾기", assets: library.favorites)
                    }
                    Tab("동영상", systemImage: "video") {
                        GridScreen(title: "동영상", assets: library.videos)
                    }
                }
                .onAppear { library.load() }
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
