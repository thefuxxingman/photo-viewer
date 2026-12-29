import SwiftUI
import AVFoundation

@main
struct PhotoViewerApp: App {
    @StateObject private var library = PhotoLibrary()
    @State private var viewer = ViewerController()

    init() {
        SettingsTransfer.applyPending()   // 가져온 설정은 다른 것이 읽기 전에 맨 먼저
        AudioSettings.apply(muted: true)
        NowPlayingHub.setup()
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
    var inbox = false     // 정리함에서 열었는지 ('완료' 버튼 표시)
}

@MainActor @Observable
final class ViewerController {
    var session: ViewerSession?
    var hiddenID: String?
    var selectionActive = false
    @ObservationIgnored var frames: [String: CGRect] = [:]
    /// 같은 항목 칸이 잠깐 두 개 겹칠 때(새 칸 등록 → 옛 칸 사라짐) 위치 정보가 지워지지 않게 개수를 센다
    @ObservationIgnored private var frameRefs: [String: Int] = [:]
    func cellAppeared(_ id: String) { frameRefs[id, default: 0] += 1 }
    func cellDisappeared(_ id: String) {
        let n = (frameRefs[id] ?? 1) - 1
        if n <= 0 { frameRefs[id] = nil; frames[id] = nil } else { frameRefs[id] = n }
    }
    @ObservationIgnored let images = NSCache<NSString, UIImage>()

    func open(_ assets: AssetList, at i: Int, inbox: Bool = false) {
        hiddenID = assets[i].localIdentifier
        session = ViewerSession(assets: assets, start: i, inbox: inbox)
    }

    func close() {
        session = nil
        hiddenID = nil
    }
}

@Observable
final class SelectionModel {
    var selecting = false
    /// 선택된 항목. 바뀔 때 선택 순서(order)도 맞춘다
    var ids = Set<String>() {
        didSet {
            syncOrder()
            // 한 번이라도 선택하면 새 항목 표시(레드닷)를 끈다
            if ids.count > oldValue.count { Inbox.shared.markRead(ids.subtracting(oldValue)) }
        }
    }
    /// 선택한 순서 (번호 표시·연속 재생 순서)
    private(set) var order: [String] = []
    private(set) var rank: [String: Int] = [:]
    @ObservationIgnored private var pendingOrder: [String] = []

    /// 여러 개를 한 번에 바꿀 때, 새로 추가되는 것들의 순서를 알려준다
    func set(_ newIDs: Set<String>, addingInOrder: [String]) {
        pendingOrder = addingInOrder
        ids = newIDs
        pendingOrder = []
    }

    private func syncOrder() {
        var kept = order.filter { ids.contains($0) }
        var seen = Set(kept)
        for id in pendingOrder where ids.contains(id) && !seen.contains(id) {
            kept.append(id); seen.insert(id)
        }
        for id in ids where !seen.contains(id) { kept.append(id) }
        order = kept
        rank = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($1, $0 + 1) })
    }
}

@MainActor
func windowInsets() -> UIEdgeInsets {
    (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.keyWindow?.safeAreaInsets ?? .zero
}

@MainActor
func windowSize() -> CGSize {
    (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.keyWindow?.bounds.size ?? CGSize(width: 390, height: 844)
}
