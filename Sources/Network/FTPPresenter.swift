import SwiftUI
import AVKit
import UIKit

/// FTP 재생 화면 상태: 전체 화면 / 미니 플레이어 / 숨김(음악은 계속 재생)
@Observable
final class FTPPresenter {
    static let shared = FTPPresenter()
    enum Mode { case none, full, mini, hidden }
    var mode: Mode = .none
    var dragY: CGFloat = 0

    func showFull() { withAnimation(.snappy(duration: 0.3)) { mode = .full; dragY = 0 } }
    func minimize() { withAnimation(.snappy(duration: 0.3)) { mode = .mini; dragY = 0 } }

    /// ㅡ: 영상은 종료, 음악은 미니 플레이어만 숨기고 계속 재생
    func collapse() {
        let e = PlayerEngine.shared
        if e.isVideo { close() } else { withAnimation(.snappy) { mode = .hidden } }
    }

    /// ✕: 재생까지 완전히 종료
    func close() {
        PlayerEngine.shared.stop()
        withAnimation(.snappy) { mode = .none }
    }
}

// MARK: - 전체 화면 (아래로 쓸어내리면 미니 플레이어로)

struct FTPFullPlayerOverlay: View {
    @Bindable private var p = FTPPresenter.shared

    var body: some View {
        PlayerScreen()
            .background(Color(.systemBackground).ignoresSafeArea())
            .offset(y: max(0, p.dragY))
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { v in
                        guard v.translation.height > 0, abs(v.translation.height) > abs(v.translation.width) * 1.3 else { return }
                        p.dragY = v.translation.height
                    }
                    .onEnded { v in
                        if p.dragY > 120 || v.predictedEndTranslation.height > 300 { p.minimize() }
                        else { withAnimation(.snappy) { p.dragY = 0 } }
                    }
            )
            .transition(.move(edge: .bottom))
    }
}

// MARK: - 미니 플레이어 (앱 전체 위에 떠 있음)

struct FTPMiniPlayer: View {
    @EnvironmentObject private var engine: PlayerEngine
    @AppStorage("ftpMiniWidth") private var width = 340.0
    @AppStorage("ftpMiniX") private var posX = 0.0
    @AppStorage("ftpMiniY") private var posY = -90.0
    @AppStorage("ftpMiniFont") private var fontSize = 16.0
    @State private var drag: CGSize = .zero
    @State private var resize: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let maxW = geo.size.width - 16
            let w = min(maxW, max(220, width + resize))
            panel(width: w)
                .frame(width: w)
                .position(x: geo.size.width / 2 + posX + drag.width,
                          y: geo.size.height + posY + drag.height - 60)
                .gesture(
                    DragGesture()
                        .onChanged { drag = $0.translation }
                        .onEnded { v in
                            posX += v.translation.width
                            posY = min(-40, max(-geo.size.height + 140, posY + v.translation.height))
                            posX = min(geo.size.width / 2 - w / 2, max(-geo.size.width / 2 + w / 2, posX))
                            drag = .zero
                        }
                )
        }
    }

    private func panel(width w: Double) -> some View {
        VStack(spacing: 8) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if engine.isVideo {
                        VideoLayerView(player: engine.player)
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        ZStack {
                            // PIP용 가사 화면 (홈으로 나가면 이 화면이 PIP로 뜬다)
                            LyricLayerView(controller: engine.lyricPiP, active: true)
                                .opacity(0.02)
                            SubtitleLines(current: engine.subtitleText,
                                          next: engine.nextSubtitleText,
                                          title: engine.subtitle == nil ? engine.metaTitle : nil,
                                          fontSize: fontSize)
                        }
                        .frame(height: fontSize * 4.2)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { FTPPresenter.shared.showFull() }

                HStack(spacing: 6) {
                    Button { FTPPresenter.shared.collapse() } label: { Image(systemName: "minus") }
                    Button { FTPPresenter.shared.close() } label: { Image(systemName: "xmark") }
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.glass)
                .controlSize(.mini)
                .padding(4)
            }

            HStack(spacing: 0) {
                Text(formatTime(engine.currentTime)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Group {
                    Button { engine.previous() } label: { Image(systemName: "backward.end.fill") }
                    Button { engine.seek(by: -10) } label: { Image(systemName: "gobackward.10") }
                    Button { engine.togglePlay() } label: {
                        Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill").font(.title3)
                    }
                    Button { engine.seek(by: 10) } label: { Image(systemName: "goforward.10") }
                    Button { engine.next() } label: { Image(systemName: "forward.end.fill") }
                        .disabled(engine.index + 1 >= engine.playlist.count)
                }
                .buttonStyle(.plain)
                .frame(minWidth: 34, minHeight: 30)
                Spacer(minLength: 6)
                Text(formatTime(engine.duration)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .font(.body)
        }
        .padding(10)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        // 오른쪽 아래 모서리를 끌어 크기 조절
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .padding(6)
                .contentShape(Rectangle().inset(by: -10))
                .gesture(
                    DragGesture()
                        .onChanged { resize = $0.translation.width * 2 }
                        .onEnded { _ in width = max(220, width + resize); resize = 0 }
                )
        }
    }
}

/// 자막 세 줄 영역: 위 두 줄분 = 지금 자막(한 줄이면 가운데, 길면 두 줄 + 자동 축소), 아래 한 줄 = 다음 자막(…생략)
struct SubtitleLines: View {
    let current: String
    let next: String
    var title: String? = nil
    var fontSize: Double = 16
    var color: Color = .primary

    var body: some View {
        VStack(spacing: 2) {
            Text(title ?? current.replacingOccurrences(of: "\n", with: " "))
                .font(.system(size: fontSize, weight: .bold))
                .foregroundStyle(color)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity)
                .frame(height: fontSize * 2.6)
            Text(title == nil ? next.replacingOccurrences(of: "\n", with: " ") : "")
                .font(.system(size: fontSize * 0.8, weight: .medium))
                .foregroundStyle(color.opacity(0.5))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity)
                .frame(height: fontSize * 1.2)
        }
    }
}

// MARK: - 사진 영상과 FTP 동시 재생

enum MixPolicy {
    static let key = "photoVideoWithFTP"
    /// 0 둘 다 그대로, 1 사진 영상 소리 줄이기(기본), 2 FTP 소리 줄이기, 3 사진 영상 소리 끄기, 4 FTP 일시정지
    static var value: Int { UserDefaults.standard.object(forKey: key) as? Int ?? 1 }
    static var ftpActive: Bool { PlayerEngine.shared.hasItem && PlayerEngine.shared.isPlaying }

    /// 사진 영상 볼륨 배율
    static var photoVolumeFactor: Float {
        guard ftpActive else { return 1 }
        switch value { case 1: return 0.3; case 3: return 0; default: return 1 }
    }

    static func photoVideoStarted() {
        guard ftpActive else { return }
        switch value {
        case 2: PlayerEngine.shared.player.volume = 0.3
        case 4: PlayerEngine.shared.pause()
        default: break
        }
    }

    static func photoVideoStopped() {
        PlayerEngine.shared.player.volume = 1
    }
}

// MARK: - 가로 전체화면 (세로 잠금 상태에서도)

enum Orientation {
    static var isLandscape: Bool {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.effectiveGeometry.interfaceOrientation.isLandscape ?? false
    }

    static func toggle() { set(landscape: !isLandscape) }

    static func set(landscape: Bool) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait)) { _ in }
    }
}

struct LandscapeButton: View {
    var body: some View {
        Button { Orientation.toggle() } label: {
            Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
        }
    }
}

// MARK: - 영상 확대·축소 (두 손가락으로 확대, 확대 중 두 손가락으로 이동, 원래 크기 아래로는 축소 안 함)

struct ZoomPan: ViewModifier {
    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero

    func body(content: Content) -> some View {
        GeometryReader { g in
            content
                .scaleEffect(scale)
                .offset(offset)
                .frame(width: g.size.width, height: g.size.height)
                .clipped()
                .gesture(TwoFingerZoom(
                    onPinch: { s in
                        scale = max(1, min(6, base * s))
                        offset = clamp(offset, size: g.size)
                    },
                    onPan: { t in
                        guard scale > 1 else { return }
                        offset = clamp(CGSize(width: baseOffset.width + t.width, height: baseOffset.height + t.height), size: g.size)
                    },
                    onEnd: {
                        base = scale
                        baseOffset = offset
                        if scale <= 1.01 { withAnimation(.snappy) { scale = 1; base = 1; offset = .zero; baseOffset = .zero } }
                    }))
        }
    }

    private func clamp(_ o: CGSize, size: CGSize) -> CGSize {
        let mx = size.width * (scale - 1) / 2, my = size.height * (scale - 1) / 2
        return CGSize(width: min(mx, max(-mx, o.width)), height: min(my, max(-my, o.height)))
    }
}

/// 두 손가락 핀치 + 두 손가락 이동 (한 손가락 탭·스와이프는 그대로 아래로 전달)
struct TwoFingerZoom: UIGestureRecognizerRepresentable {
    var onPinch: (CGFloat) -> Void
    var onPan: (CGSize) -> Void
    var onEnd: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: TwoFingerZoom
        let pan = UIPanGestureRecognizer()
        init(_ p: TwoFingerZoom) { parent = p }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other === pan || g === pan
        }
        @objc func panned(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            switch g.state {
            case .changed: parent.onPan(CGSize(width: t.x, height: t.y))
            case .ended, .cancelled: parent.onEnd()
            default: break
            }
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(self) }

    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
        let g = UIPinchGestureRecognizer()
        g.delegate = context.coordinator
        let pan = context.coordinator.pan
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = context.coordinator
        pan.addTarget(context.coordinator, action: #selector(Coordinator.panned(_:)))
        DispatchQueue.main.async { g.view?.addGestureRecognizer(pan) }
        return g
    }

    func updateUIGestureRecognizer(_ g: UIPinchGestureRecognizer, context: Context) {
        context.coordinator.parent = self
    }

    func handleUIGestureRecognizerAction(_ g: UIPinchGestureRecognizer, context: Context) {
        switch g.state {
        case .changed: onPinch(g.scale)
        case .ended, .cancelled: onEnd()
        default: break
        }
    }
}
