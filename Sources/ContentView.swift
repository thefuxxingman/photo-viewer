import SwiftUI
import Photos

struct ContentView: View {
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    var body: some View {
        NavigationStack {
            Group {
                switch status {
                case .authorized, .limited:
                    List {
                        LabeledContent("사진", value: "\(count(.image))")
                        LabeledContent("동영상", value: "\(count(.video))")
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
            .navigationTitle("PhotoViewer")
        }
        .task {
            if status == .notDetermined {
                status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
        }
    }

    private func count(_ type: PHAssetMediaType) -> Int {
        PHAsset.fetchAssets(with: type, options: nil).count
    }
}
