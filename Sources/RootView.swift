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
                .overlay(alignment: .bottom) {
                    if viewer.session == nil { ActivityPill().padding(.bottom, 72) }
                }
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


/// 화면 아래 작은 진행 표시: 새 항목 반영, 비슷한 항목 분석 등. 0.5초 넘게 걸리는 일만 보인다
struct ActivityPill: View {
    @EnvironmentObject private var library: PhotoLibrary
    @State private var visible = false
    @State private var expanded = false

    private var lines: [(icon: String, text: String, progress: Double?)] {
        var out: [(String, String, Double?)] = []
        if let p = library.indexProgress { out.append(("list.bullet.rectangle", "목록 색인 만드는 중 (처음 한 번)", p)) }
        if let s = library.syncLabel { out.append(("arrow.triangle.2.circlepath", s, nil)) }
        if library.hashTotal > 0 {
            out.append(("square.on.square", "비슷한 항목 분석 \(library.hashDone)/\(library.hashTotal)",
                        Double(library.hashDone) / Double(max(library.hashTotal, 1))))
        }
        if library.headerRemaining > 0 {
            out.append(("play.square.stack", "움직이는 WEBP 확인 · \(library.headerRemaining)개 남음", nil))
        }
        if let p = library.sizingProgress { out.append(("internaldrive", "용량 읽는 중", p)) }
        return out
    }

    var body: some View {
        let ls = lines
        Group {
            if visible, let first = ls.first {
                Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array((expanded ? ls : [first]).enumerated()), id: \.offset) { _, l in
                            HStack(spacing: 8) {
                                Image(systemName: l.icon).font(.caption.weight(.semibold))
                                    .symbolEffect(.pulse, options: .repeating)
                                Text(l.text).font(.caption.weight(.semibold)).monospacedDigit()
                                if let p = l.progress {
                                    ProgressView(value: p).frame(width: 60)
                                    Text("\(Int(p * 100))%").font(.caption2.weight(.semibold)).monospacedDigit()
                                }
                            }
                        }
                        if !expanded && ls.count > 1 {
                            Text("외 \(ls.count - 1)개 작업 · 눌러서 보기").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 18))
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
}
