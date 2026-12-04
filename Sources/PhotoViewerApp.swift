import SwiftUI
import AVFoundation

@main
struct PhotoViewerApp: App {
    @StateObject private var library = PhotoLibrary()
    @State private var viewer = ViewerController()

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .environment(viewer)
        }
    }
}

struct ViewerSession: Identifiable {
    let id = UUID()
    let assets: AssetList
    let start: Int
}

@MainActor @Observable
final class ViewerController {
    var session: ViewerSession?
    var hiddenID: String?
    var selectionActive = false
    @ObservationIgnored var frames: [String: CGRect] = [:]
    @ObservationIgnored let images = NSCache<NSString, UIImage>()

    func open(_ assets: AssetList, at i: Int) {
        hiddenID = assets[i].localIdentifier
        session = ViewerSession(assets: assets, start: i)
    }

    func close() {
        session = nil
        hiddenID = nil
    }
}

@Observable
final class SelectionModel {
    var selecting = false
    var ids = Set<String>()
}

@MainActor
func windowInsets() -> UIEdgeInsets {
    (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.keyWindow?.safeAreaInsets ?? .zero
}

@MainActor
func windowSize() -> CGSize {
    (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.keyWindow?.bounds.size ?? CGSize(width: 390, height: 844)
}
