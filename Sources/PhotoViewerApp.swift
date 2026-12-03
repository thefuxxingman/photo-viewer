import SwiftUI
import AVFoundation

@main
struct PhotoViewerApp: App {
    @StateObject private var library = PhotoLibrary()

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
        }
    }
}
