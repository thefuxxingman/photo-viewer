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
    /// 자막을 끄는 중: 화면 내리기를 하지 않는다
    @ObservationIgnored var holdDismiss = false

    var mode2: Mode { mode }
    func showFull() {
        // 사진 쪽 동영상을 보다가 FTP 재생 화면으로 넘어가면 사진 동영상은 멈춘다
        NotificationCenter.default.post(name: .ftpFullOpened, object: nil)
        withAnimation(.snappy(duration: 0.3)) { mode = .full; dragY = 0 }
        MiniWindow.shared.update()
    }
    func minimize() {
        // 가로로 보다가 내리면 앱 화면은 세로로 (유튜브처럼)
        if Orientation.isLandscape { Orientation.set(landscape: false) }
        withAnimation(.snappy(duration: 0.3)) { mode = .mini; dragY = 0 }
        MiniWindow.shared.update()
    }

    /// ㅡ: 미니 플레이어만 숨기고 소리는 계속 (영상도 소리만 계속 재생). 맨 위에 한 줄 표시
    func collapse() {
        if mode == .full && Orientation.isLandscape { Orientation.set(landscape: false) }
        withAnimation(.snappy(duration: 0.28)) { mode = .hidden }
        MiniWindow.shared.update()
    }

    /// ✕: 재생까지 완전히 종료
    func close() {
        PlayerEngine.shared.stop()
        FTPRouter.shared.playingStack = []
        withAnimation(.snappy) { mode = .none }
        MiniWindow.shared.update()
    }
}

// MARK: - 전체 화면 (아래로 쓸어내리면 미니 플레이어로)

struct FTPFullPlayerOverlay: View {
    @Bindable private var p = FTPPresenter.shared

    var body: some View {
        PlayerScreen()
            .background(Color(.systemBackground).ignoresSafeArea())
            .offset(y: max(0, p.dragY))
            .modifier(MiniDismissDrag(enabled: PlayerEngine.shared.isVideo))
            .transition(.move(edge: .bottom))
    }
}

/// 아래로 쓸어내리면 미니 플레이어로 (음악 화면은 가사 목록 바깥에서만)
struct MiniDismissDrag: ViewModifier {
    var enabled = true
    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onChanged { v in
                    // 재생바·좌우 밀기로 탐색 중이면 내리기는 무시 (세로로 조금 흔들려도 화면이 내려가지 않게)
                    // 자막을 옮기는 중에도 무시
                    guard PlaybackClock.shared.scrub == nil, !FTPPresenter.shared.holdDismiss else {
                        if FTPPresenter.shared.dragY != 0 { withAnimation(.snappy) { FTPPresenter.shared.dragY = 0 } }
                        return
                    }
                    guard v.translation.height > 0, abs(v.translation.height) > abs(v.translation.width) * 1.3 else { return }
                    FTPPresenter.shared.dragY = v.translation.height
                }
                .onEnded { v in
                    let p = FTPPresenter.shared
                    guard p.dragY > 0 else { return }
                    if p.dragY > 120 || v.predictedEndTranslation.height > 300 { p.minimize() }
                    else { withAnimation(.snappy) { p.dragY = 0 } }
                },
            including: enabled ? .all : .subviews
        )
    }
}

// MARK: - 미니 플레이어 (앱 전체 위에 떠 있음)

struct FTPMiniPlayer: View {
    @EnvironmentObject private var engine: PlayerEngine
    @AppStorage("ftpMiniWidth") private var width = 340.0
    @AppStorage("ftpMiniX") private var posX = 0.0
    @AppStorage("ftpMiniY") private var posY = -90.0
    @AppStorage("ftpMiniFont") private var fontSize = 16.0
    @AppStorage("ftpMiniOpacity") private var bgOpacity = 1.0
    @AppStorage("ftpMiniInvert") private var invert = false
    @State private var drag: CGSize = .zero
    @State private var resize: CGFloat = 0
    @State private var panelH: CGFloat = 120
    @State private var dragging = false
    @State private var dragH: CGFloat = 120

    private func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
        guard lo <= hi else { return (lo + hi) / 2 }
        return min(hi, max(lo, v))
    }

    var body: some View {
        GeometryReader { geo in
            let maxW = geo.size.width - 16
            let w = min(maxW, max(220, width + resize))
            // 판 가운데 기준으로 놓되, 펼쳐져도 화면 밖으로 나가지 않게
            // 가로·세로 모두 화면 안쪽으로 (끄는 중에 벗어나면 고무줄처럼 저항)
            let halfW = w / 2
            let minX = halfW + 8 - geo.size.width / 2, maxX = geo.size.width / 2 - halfW - 8
            // 끄는 동안은 높이 기준을 고정 (끄는 중 높이 값이 흔들려 끝까지 튀는 것 방지)
            let h = dragging ? dragH : panelH
            let minY = h / 2 + 4, maxY = max(minY, geo.size.height - h / 2 - 4)
            let x = clamp(geo.size.width / 2 + posX + drag.width, geo.size.width / 2 + minX, geo.size.width / 2 + maxX)
            let y = clamp(geo.size.height + posY + drag.height - 60, minY, maxY)
            panel(width: w)
                .frame(width: w)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    PassthroughWindow.miniRect = $0
                    if $0.height > 20 { panelH = $0.height }
                }
                .scaleEffect(dragging ? 1.03 : 1)
                .shadow(color: .black.opacity(dragging ? 0.25 : 0.12), radius: dragging ? 18 : 8, y: dragging ? 8 : 3)
                .position(x: x, y: y)
                .gesture(
                    DragGesture(minimumDistance: 4, coordinateSpace: .global)
                        .onChanged { v in
                            if !dragging {
                                dragH = panelH
                                // 지금 보이는 자리(화면 안으로 맞춰진 자리)를 기준으로 삼는다
                                posX = x - geo.size.width / 2
                                posY = y - geo.size.height + 60
                                withAnimation(.snappy(duration: 0.18)) { dragging = true }
                            }
                            drag = v.translation
                            if showControls { poke() }
                        }
                        .onEnded { v in
                            // 놓은 자리에 멈춘다 (화면 밖으로 끌었으면 안쪽으로 부드럽게)
                            let endX = geo.size.width / 2 + posX + v.translation.width
                            let endY = geo.size.height + posY + v.translation.height - 60
                            let cx = min(geo.size.width / 2 + maxX, max(geo.size.width / 2 + minX, endX))
                            let cy = min(maxY, max(minY, endY))
                            withAnimation(.snappy(duration: 0.2)) {
                                posX = cx - geo.size.width / 2
                                posY = cy - geo.size.height + 60
                                drag = .zero
                                dragging = false
                            }
                        }
                )
                // 폭 조절 제스처는 이동과 같은 높이에 나란히 (안쪽에 두면 한 손가락 이동을 끝날 때까지 막아 버림)
                .simultaneousGesture(
                    MagnifyGesture()
                        .onChanged { v in resize = width * (v.magnification - 1); if showControls { poke() } }
                        .onEnded { _ in width = max(220, width + resize); resize = 0 }
                )
        }
    }

    @State private var showControls = false
    @State private var showSettings = false
    @State private var nextRect: CGRect = .zero
    @State private var lastTap = Date.distantPast
    @State private var hideWork: DispatchWorkItem?

    /// 3초 뒤 조작 줄 접기 (설정을 열어 둔 동안은 접지 않음)
    private func poke() {
        hideWork?.cancel()
        guard !showSettings else { return }
        let w = DispatchWorkItem { withAnimation(.easeOut(duration: 0.2)) { showControls = false } }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    private func toggleControls() {
        withAnimation(.snappy(duration: 0.22)) {
            showControls.toggle()
            if !showControls { showSettings = false }
        }
        if showControls { poke() } else { hideWork?.cancel() }
    }

    private func panel(width w: Double) -> some View {
        let fg: Color = invert ? .white : .primary
        return VStack(spacing: 6) {
            // 탭하면 위로 덧붙는 줄: 펼치기 · 설정 · 최소화 · 닫기 (+ 설정 펼침)
            if showControls {
                VStack(spacing: 6) {
                    if showSettings { settings(fg) }
                    topRow(fg)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // 내용: 영상 창 또는 세 줄 자막. 탭 = 조작 줄 열고 닫기, 두 번 탭 = 전체 화면
            Group {
                if engine.isVideo {
                    EngineVideoView()
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .overlay(alignment: .bottom) {
                            // 작은 창에도 자막 (설정한 글자 색·배경·테두리 그대로, 작게)
                            if !engine.subtitleText.isEmpty {
                                SubtitleStyle.text(engine.subtitleText, size: 12,
                                                   color: SubtitleStyle.colors[UserDefaults.standard.integer(forKey: SubtitleStyle.colorKey)],
                                                   bg: SubtitleStyle.bgs[UserDefaults.standard.object(forKey: SubtitleStyle.bgKey) as? Int ?? 1],
                                                   edge: UserDefaults.standard.integer(forKey: SubtitleStyle.edgeKey))
                                    .lineLimit(2)
                                    .padding(.horizontal, 6).padding(.bottom, 5)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    SubtitleLines(current: engine.subtitleText,
                                  next: engine.nextSubtitleText,
                                  previous: engine.prevSubtitleText,
                                  preview: PlaybackClock.shared.scrub.flatMap { engine.scrubPreview(at: $0) },
                                  title: engine.subtitle == nil ? engine.metaTitle : nil,
                                  fontSize: fontSize,
                                  color: fg,
                                  darkBG: invert ? true : nil,
                                  nextRect: $nextRect)
                        .frame(height: fontSize * 4.2)
                }
            }
            .contentShape(Rectangle())
            .coordinateSpace(name: "miniContent")
            .onTapGesture(count: 1, coordinateSpace: .named("miniContent")) { p in
                // 한 번 탭은 기다리지 않고 바로 반응. 0.3초 안에 한 번 더 탭하면 전체 화면
                if Date().timeIntervalSince(lastTap) < 0.3 { lastTap = .distantPast; FTPPresenter.shared.showFull(); return }
                lastTap = Date()
                // 다음 자막 글자 위 = 그 자막으로 이동, 나머지 = 조작 줄 열고 닫기
                if !engine.isVideo && !engine.nextSubtitleText.isEmpty && nextRect.insetBy(dx: -6, dy: -4).contains(p) {
                    engine.seekToNextSubtitle()
                    if showControls { poke() }
                    return
                }
                toggleControls()
            }

            // 얇은 진행 막대 + 시간. 탭 = 조작 줄, 꾹 누르면 부풀고 좌우로 밀어 위치 이동
            MiniProgress(fg: fg, showButtons: !showControls, onTap: toggleControls) { active in
                if active { hideWork?.cancel() } else if showControls { poke() }
            }

            // 탭하면 아래로 덧붙는 재생 조작 줄
            if showControls {
                transportRow(fg).transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .background {
            if invert {
                RoundedRectangle(cornerRadius: 20).fill(.black.opacity(bgOpacity))
            } else {
                RoundedRectangle(cornerRadius: 20).fill(.clear)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .opacity(bgOpacity)
            }
        }
    }

    @ViewBuilder
    private func icon(_ name: String, w: CGFloat = 46, font: Font? = nil) -> some View {
        if let font {
            Image(systemName: name).font(font).frame(width: w, height: 38).contentShape(Rectangle())
        } else {
            Image(systemName: name)
            .frame(width: w, height: 38)
            .contentShape(Rectangle())   // 투명한 여백까지 눌리게
        }
    }

    /// 위 줄: [⤢]  …  [⋯] [ㅡ] [✕]
    private func topRow(_ fg: Color) -> some View {
        HStack(spacing: 0) {
            Button { FTPPresenter.shared.showFull() } label: { icon("arrow.up.left.and.arrow.down.right") }
            Spacer(minLength: 8)
            Button {
                withAnimation(.snappy(duration: 0.22)) { showSettings.toggle() }
                poke()
            } label: { icon(showSettings ? "ellipsis.circle.fill" : "ellipsis") }
            Button { FTPPresenter.shared.collapse() } label: { icon("minus") }
            Button { FTPPresenter.shared.close() } label: { icon("xmark") }
        }
        .font(.subheadline.weight(.bold))
        .buttonStyle(.plain)
        .foregroundStyle(fg)
    }

    /// 아래 줄: ⏮ -10 ⏯ +10 ⏭
    private func transportRow(_ fg: Color) -> some View {
        HStack {
            Spacer(minLength: 0)
            Button { engine.previous(); poke() } label: { icon("backward.end.fill") }
            Spacer(minLength: 0)
            Button { engine.seek(by: -10); poke() } label: { icon("gobackward.10") }
            Spacer(minLength: 0)
            Button { engine.togglePlay(); poke() } label: {
                icon(engine.isPlaying ? "pause.fill" : "play.fill", w: 52, font: .title2)
            }
            Spacer(minLength: 0)
            Button { engine.seek(by: 10); poke() } label: { icon("goforward.10") }
            Spacer(minLength: 0)
            Button { engine.next(); poke() } label: { icon("forward.end.fill") }
                .disabled(engine.index + 1 >= engine.playlist.count)
            Spacer(minLength: 0)
        }
        .font(.title3)
        .buttonStyle(.plain)
        .foregroundStyle(fg)
    }

    /// ⋯ 설정: 판 안에서 위로 펼쳐진다 (열려 있는 동안은 자동으로 접히지 않음)
    private func settings(_ fg: Color) -> some View {
        VStack(spacing: 8) {
            HStack {
                Text("배경").font(.caption.weight(.semibold)).foregroundStyle(fg.opacity(0.7)).frame(width: 34, alignment: .leading)
                Picker("배경 투명도", selection: $bgOpacity) {
                    Text("100").tag(1.0); Text("80").tag(0.8); Text("60").tag(0.6); Text("40").tag(0.4); Text("20").tag(0.2)
                }
                .pickerStyle(.segmented)
            }
            HStack {
                Text("글씨").font(.caption.weight(.semibold)).foregroundStyle(fg.opacity(0.7)).frame(width: 34, alignment: .leading)
                Button { fontSize = max(12, fontSize - 1) } label: { icon("textformat.size.smaller", w: 40) }
                Text("\(Int(fontSize))").font(.caption.monospacedDigit()).frame(width: 24)
                Button { fontSize = min(30, fontSize + 1) } label: { icon("textformat.size.larger", w: 40) }
                Spacer(minLength: 4)
                Button { invert.toggle() } label: {
                    Label("검은 배경", systemImage: invert ? "checkmark.square.fill" : "square")
                        .font(.caption.weight(.semibold))
                        .frame(height: 38)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(fg)
        }
        .padding(.horizontal, 4)
    }
}

/// 미니 플레이어 진행 막대: 탭하면 조작 줄, 꾹 누르면(햅틱) 막대가 부풀고 그대로 좌우로 밀어 재생 위치 이동
struct MiniProgress: View {
    @EnvironmentObject private var engine: PlayerEngine
    let fg: Color
    /// 조작 줄이 닫혀 있을 때만 양옆 ⏯ · ㅡ (열리면 사라지고 막대가 늘어난다)
    var showButtons = true
    var onTap: () -> Void
    var onScrub: (Bool) -> Void
    @State private var sc = Scrubber()
    @State private var width: CGFloat = 1

    var body: some View {
        HStack(alignment: .barLine, spacing: 2) {
            if showButtons {
                Button { engine.togglePlay() } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 30, height: 26)
                        .contentShape(Rectangle())
                }
                .alignmentGuide(.barLine) { $0[VerticalAlignment.center] }
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
            bar
            if showButtons {
                Button { FTPPresenter.shared.collapse() } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 30, height: 26)
                        .contentShape(Rectangle())
                }
                .alignmentGuide(.barLine) { $0[VerticalAlignment.center] }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(fg)
    }

    private var bar: some View {
        let clock = PlaybackClock.shared
        let d = engine.duration
        let shown = sc.active ? sc.value : clock.time
        let f = d > 0 ? min(1, max(0, shown / d)) : 0
        return VStack(spacing: 3) {
            ZStack(alignment: .leading) {
                Capsule().fill(fg.opacity(sc.active ? 0.25 : 0.18))
                Capsule().fill(sc.active ? Color.blue : fg.opacity(0.75)).frame(width: width * f)
            }
            .frame(height: sc.active ? (sc.fine ? 12 : 9) : 3)
            .alignmentGuide(.barLine) { $0[VerticalAlignment.center] }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
            HStack {
                // 탐색 중: 2:33 (-0:08), 세밀 조정 중이면 ×¼
                Text(sc.active ? sc.label : formatTime(Double(clock.second)))
                    .fontWeight(sc.active ? .bold : .medium)
                    .foregroundStyle(sc.active ? Color.blue : fg.opacity(0.6))
                Spacer()
                if (engine.isBuffering || engine.isLoading) && !sc.active { LoadingBadge(compact: true).foregroundStyle(fg.opacity(0.7)) }
                else if engine.preparingPrecise, !sc.active { PreciseBadge(compact: true).foregroundStyle(fg.opacity(0.7)) }
                Spacer()
                Text(formatTime(d)).foregroundStyle(fg.opacity(0.6))
            }
            .font(.system(size: 10, weight: .medium).monospacedDigit())
        }
        .animation(.spring(duration: 0.28, bounce: 0.45), value: sc.active)
        .animation(.spring(duration: 0.25, bounce: 0.5), value: sc.fine)
        .padding(.top, 6)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
        .highPriorityGesture(
            LongPressGesture(minimumDuration: 0.3)
                .sequenced(before: DragGesture(minimumDistance: 0))
                .onChanged { v in
                    guard case .second(true, let drag) = v else { return }
                    if !sc.active {
                        sc.begin(at: clock.time)
                        onScrub(true)
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                    if let drag { sc.moveAbsolute(x: drag.location.x, width: width, total: d, engine: engine) }
                }
                .onEnded { _ in
                    guard sc.active else { return }
                    onScrub(false)
                    sc.end(engine: engine)
                }
        )
    }
}

/// 재생바 탐색 (미니 플레이어·재생 화면 공용)
/// - 누른 자리에서부터 상대적으로 움직인다 (막대 전체 폭 = 전체 길이)
/// - 1초 멈추면 그 지점 자막 줄 시작에 자석처럼 붙는다
/// - 붙고 나서 1초 더 멈추면 세밀 조정(¼ 속도)으로 바뀌고, 자석에 붙기 전 원래 지점으로 돌아간다
/// - 붙을 자막이 없으면(영상 등) 1초 멈추면 바로 세밀 조정
/// - 세밀 조정 중에는 자석이 붙지 않는다
@Observable
final class Scrubber {
    var active = false
    var value = 0.0
    var origin = 0.0
    var fine = false
    static let fineFactor = 0.25

    @ObservationIgnored private var anchorValue = 0.0
    @ObservationIgnored private var anchorTx: CGFloat = 0
    @ObservationIgnored private var lastTx: CGFloat = 0
    @ObservationIgnored private var preSnap: Double?
    @ObservationIgnored private var fineWork: DispatchWorkItem?
    @ObservationIgnored private var snapWork: DispatchWorkItem?
    @ObservationIgnored private var gen = 0

    var label: String {
        "\(formatTime(value)) (\(signedTime(value - origin)))" + (fine ? " ×¼" : "")
    }

    // 손가락 따라가기 모드 (재생바): 처음엔 누른 자리 기준으로 움직이다가, 움직일수록 막대 끝이 손가락 위치로 모인다.
    // 그래서 누를 때 튀지 않으면서도, 손가락이 막대 끝에 닿으면 끝까지 간다
    @ObservationIgnored private var absolute = false
    @ObservationIgnored private var offBase: CGFloat = 0
    @ObservationIgnored private var moved: CGFloat = 0
    @ObservationIgnored private var absWidth: CGFloat = 1
    @ObservationIgnored private var absTotal: Double = 1

    func begin(at t: Double, startTx: CGFloat = 0) {
        gen += 1
        absolute = false
        active = true; fine = false; preSnap = nil
        value = t; origin = t; anchorValue = t; anchorTx = startTx; lastTx = startTx
        PlaybackClock.shared.scrub = t
    }

    func move(tx: CGFloat, width: CGFloat, duration d: Double, engine: PlayerEngine) {
        move(tx: tx, width: width, span: d, total: d, engine: engine)
    }

    /// span: 폭 전체를 밀었을 때 움직이는 시간, total: 전체 길이
    func move(tx: CGFloat, width: CGFloat, span: Double, total d: Double, engine: PlayerEngine) {
        guard active, d > 0 else { return }
        lastTx = tx
        let k = fine ? Self.fineFactor : 1
        value = min(max(0, anchorValue + Double((tx - anchorTx) / max(1, width)) * span * k), max(0, d - 0.5))
        PlaybackClock.shared.scrub = value
        preSnap = nil
        arm(engine)
    }

    private func arm(_ engine: PlayerEngine) {
        fineWork?.cancel(); snapWork?.cancel()
        guard !fine else { return }
        let toFine = DispatchWorkItem { [weak self] in
            guard let self, self.active, !self.fine else { return }
            if let p = self.preSnap { self.set(p); self.preSnap = nil }   // 자석 전 원래 지점으로
            self.anchorValue = self.value; self.anchorTx = self.lastTx
            self.fine = true
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }
        fineWork = toFine
        let snap = DispatchWorkItem { [weak self] in
            guard let self, self.active, !self.fine else { return }
            if let s = engine.cueStart(atTime: self.value), abs(s - self.value) > 0.05 {
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.8)
                self.preSnap = self.value
                self.set(s)
                // 붙고 나서 1초 더 멈추면 세밀 조정
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: toFine)
            } else {
                // 붙을 자막이 없으면 멈춘 지 1초에 바로 세밀 조정
                toFine.perform()
            }
        }
        snapWork = snap
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: snap)
    }

    private func set(_ v: Double) {
        value = v; anchorValue = v; anchorTx = lastTx
        if absolute { offBase = CGFloat(v / absTotal) * absWidth - lastTx; moved = 0 }
        PlaybackClock.shared.scrub = v
    }

    /// 손가락 따라가기 모드로 전환 (x: 막대 왼쪽 끝 기준 손가락 위치)
    func attachAbsolute(x: CGFloat, width: CGFloat, total: Double) {
        absolute = true
        absWidth = max(1, width); absTotal = max(0.001, total)
        offBase = CGFloat(value / absTotal) * absWidth - x
        moved = 0; lastTx = x; anchorTx = x
    }

    func moveAbsolute(x: CGFloat, width: CGFloat, total d: Double, engine: PlayerEngine) {
        guard active, d > 0 else { return }
        if !absolute { attachAbsolute(x: x, width: width, total: d) }
        absWidth = max(1, width); absTotal = d
        if fine {
            value = anchorValue + Double((x - anchorTx) / absWidth) * d * Self.fineFactor
        } else {
            moved += abs(x - lastTx)
            let off = offBase * CGFloat(exp(-Double(moved) / 140))
            value = Double((x + off) / absWidth) * d
        }
        value = min(max(0, value), max(0, d - 0.5))
        lastTx = x
        PlaybackClock.shared.scrub = value
        preSnap = nil
        arm(engine)
    }

    func end(engine: PlayerEngine) {
        fineWork?.cancel(); snapWork?.cancel()
        guard active else { return }
        gen += 1
        let g = gen
        let finish = { [weak self] in
            guard let self, self.gen == g else { return }
            self.active = false; self.fine = false
            PlaybackClock.shared.scrub = nil
        }
        // 이동이 끝나면 미리보기를 거두고 정상 표시로 (늦어지면 2초 뒤)
        engine.seek(to: value) { finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish() }
    }
}

extension VerticalAlignment {
    /// 미니 플레이어 재생바 줄: 양옆 버튼을 막대 높이에 맞춘다
    private enum BarLine: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] }
    }
    static let barLine = VerticalAlignment(BarLine.self)
}

/// +0:08 / -1:05
func signedTime(_ d: Double) -> String {
    let s = d < 0 ? "-" : "+"
    return s + formatTime(abs(d))
}

/// 자막 세 줄 영역: 위 두 줄분 = 지금 자막(자막 파일의 줄바꿈 그대로, 한 줄이면 가운데, 길면 두 줄 + 자동 축소), 아래 한 줄 = 다음 자막(…생략)
struct SubtitleLines: View {
    let current: String
    let next: String
    /// 자막 빈 구간이면 바로 앞 줄 (첫 줄에 작고 흐리게)
    var previous: String = ""
    /// 재생바 탐색 중이면 그 지점 자막 (다음 자막 자리에 파란색, 빈 구간이면 바로 앞 줄을 옅은 파란색으로)
    var preview: ScrubPreview? = nil
    var title: String? = nil
    var fontSize: Double = 16
    var color: Color = .primary
    /// 배경이 어두운지 (nil이면 화면 모드로)
    var darkBG: Bool? = nil
    /// 다음 자막 글자가 차지하는 영역 (탭 위치 판별용, "miniContent" 좌표)
    var nextRect: Binding<CGRect>? = nil

    /// 줄바꿈이 있는 자막(화자 둘 등)은 그 줄 수 + 한 줄까지 (아주 긴 줄이 …로 잘리지 않게). 칸 높이는 그대로라 글씨가 줄어서 맞는다
    private var currentLines: Int {
        let n = current.split(separator: "\n").count
        return n > 1 ? n + 1 : 2
    }

    var body: some View {
        VStack(spacing: 2) {
            ZStack(alignment: .top) {
                if title == nil && current.isEmpty && !previous.isEmpty {
                    // 빈 구간: 지난 줄을 첫 줄에 작게
                    SubtitleText(plain: previous, oneLine: true, darkBG: darkBG)
                        .font(.system(size: fontSize * 0.8, weight: .medium))
                        .foregroundStyle(color.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity)
                        .transition(.opacity)
                } else {
                    Group {
                        if let title { Text(title) } else { SubtitleText(plain: current, darkBG: darkBG) }
                    }
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundStyle(color)
                        .multilineTextAlignment(.center)
                        .lineLimit(currentLines)
                        .minimumScaleFactor(0.45)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.18), value: current.isEmpty)
            .frame(height: fontSize * 2.6)
            SubtitleText(plain: preview.map { $0.text } ?? (title == nil ? next : ""), oneLine: true, darkBG: darkBG)
                .font(.system(size: fontSize * 0.8, weight: preview == nil ? .medium : .bold))
                .foregroundStyle(preview.map { Color.blue.opacity($0.inGap ? 0.45 : 1) } ?? color.opacity(0.5))
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("miniContent")) } action: { nextRect?.wrappedValue = $0 }
                .frame(maxWidth: .infinity)
                .frame(height: fontSize * 1.2)
        }
    }
}

// MARK: - 최소화 상태 표시 (화면 맨 위, 다이나믹 아일랜드 바로 아래 한 줄. 앱 어디서나 보임)

/// 한 줄 표시 위치: 상단 버튼 줄(44pt) 바로 아래 틈. 화면을 밀어내지 않고 그 틈에 걸쳐 놓는다
let islandHeight: CGFloat = 22

struct NowPlayingIsland: View {
    @EnvironmentObject private var engine: PlayerEngine
    @Environment(\.verticalSizeClass) private var vClass
    @State private var dragX: CGFloat = 0
    /// 맨 위 별도 창에 뜬 것인지 (평소엔 앱 화면 안에 떠서 사이드바·팝업 메뉴에 자연스럽게 가려진다)
    var inTopWindow = false

    var body: some View {
        let sub = engine.subtitleText.replacingOccurrences(of: "\n", with: " ")
        let hasLyrics = engine.subtitle != nil
        HStack(spacing: 6) {
            Image(systemName: engine.isPlaying ? "waveform" : "pause.fill")
                .font(.system(size: 10, weight: .bold))
                .symbolEffect(.variableColor.iterative, isActive: engine.isPlaying)
                .foregroundStyle(.tint)
            if hasLyrics {
                Text(sub.isEmpty ? engine.metaTitle : sub)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                // 가사 없는 파일: 이름 + 0:00 / 3:00
                Text(engine.metaTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(formatTime(Double(PlaybackClock.shared.second))) / \(formatTime(engine.duration))")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, 11)
        .frame(height: islandHeight)
        .background(.black, in: .capsule)
        .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.5))   // 검은 화면 위에서도 보이게
        .foregroundStyle(.white)
        .contentShape(Capsule())
        .offset(x: dragX * 0.35)
        // 한 번 탭 = 재생/일시정지, 두 번 = 미니 플레이어 (재생 화면은 아래로 당기기)
        .onTapGesture(count: 2) { FTPPresenter.shared.minimize() }
        .onTapGesture { engine.togglePlay() }
        // 좌우로 밀기 = 다음/이전 가사 줄, 아래로 당기기 = 재생 화면
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { v in if abs(v.translation.width) > abs(v.translation.height) { dragX = v.translation.width } }
                .onEnded { v in
                    let t = v.translation
                    withAnimation(.snappy(duration: 0.2)) { dragX = 0 }
                    if abs(t.width) > abs(t.height) {
                        guard abs(t.width) > 30 else { return }
                        if hasLyrics {
                            if t.width < 0 { engine.seekToNextSubtitle() } else { engine.seekToPreviousSubtitle() }
                        } else {
                            engine.seek(by: t.width < 0 ? 10 : -10)
                        }
                    } else if t.height > 24 {
                        FTPPresenter.shared.showFull()
                    }
                }
        )
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { if inTopWindow { PassthroughWindow.islandRect = $0 } }
        .onDisappear { if inTopWindow { PassthroughWindow.islandRect = .zero } }
        .padding(.horizontal, 24)
        .padding(.top, vClass == .compact ? 30 : 41)   // 버튼 줄 높이: 세로 44, 가로 32
    }
}

/// 위쪽 별도 창의 내용: 미니 플레이어 또는 한 줄 표시
struct TopLayer: View {
    private var p = FTPPresenter.shared
    private var side = SidebarModel.shared
    private var activity = LibraryActivity.shared
    @State private var menuOpen = false

    var body: some View {
        // 사이드바·팝업 메뉴가 열리면 한 줄 표시는 잠시 사라지고 터치도 받지 않는다
        let covered = side.isOpen || side.dragX != nil || menuOpen
        let showTasks = p.mode != .hidden && p.mode != .full && activity.hasWork
        let anyIsland = p.mode == .hidden || showTasks
        ZStack(alignment: .top) {
            if p.mode == .mini {
                FTPMiniPlayer().transition(.scale(scale: 0.9).combined(with: .opacity))
            }
            if p.mode == .hidden {
                NowPlayingIsland(inTopWindow: true)
                    .opacity(covered ? 0 : 1)
                    .animation(.easeOut(duration: 0.15), value: covered)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if showTasks {
                // 재생 중이 아닐 때: 앱 뒷작업(색인·분석 등) 진행을 같은 자리에 한 줄로
                TaskIsland()
                    .opacity(covered ? 0 : 1)
                    .animation(.easeOut(duration: 0.15), value: covered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: covered || !anyIsland, initial: true) { _, c in PassthroughWindow.islandActive = !c }
        .task(id: anyIsland) {
            guard anyIsland else { menuOpen = false; return }
            while !Task.isCancelled {
                let open = PopupMenuProbe.isOpen()
                if open != menuOpen { menuOpen = open }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }
}

/// 앱 뒷작업 한 줄 표시. 0.5초 넘게 걸리는 일만 보이고, 누르면 무슨 작업인지 설명이 펼쳐진다
struct TaskIsland: View {
    @Environment(\.verticalSizeClass) private var vClass
    @State private var visible = false
    @State private var expanded = false

    var body: some View {
        let ls = ActivityLines.current()
        Group {
            if visible, let first = ls.first {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: first.icon)
                            .font(.system(size: 10, weight: .bold))
                            .symbolEffect(.pulse, options: .repeating)
                            .foregroundStyle(.tint)
                        Text(first.title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                        if let pr = first.progress {
                            Text("\(Int(pr * 100))%").font(.system(size: 11, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        if ls.count > 1 {
                            Text("+\(ls.count - 1)").font(.system(size: 10, weight: .heavy))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(.white.opacity(0.2), in: .capsule)
                        }
                    }
                    if expanded {
                        ForEach(Array(ls.enumerated()), id: \.offset) { i, l in
                            VStack(alignment: .leading, spacing: 3) {
                                if i > 0 {
                                    Text(l.title + (l.progress.map { "  \(Int($0 * 100))%" } ?? ""))
                                        .font(.system(size: 11.5, weight: .semibold))
                                }
                                Text(l.detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                                    .fixedSize(horizontal: false, vertical: true)
                                if let pr = l.progress { ProgressView(value: pr).tint(.accentColor) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, expanded ? 9 : 0)
                .frame(minHeight: islandHeight)
                .frame(maxWidth: expanded ? 320 : nil)
                .background(.black, in: RoundedRectangle(cornerRadius: expanded ? 14 : islandHeight / 2))
                .overlay(RoundedRectangle(cornerRadius: expanded ? 14 : islandHeight / 2).stroke(.white.opacity(0.18), lineWidth: 0.5))
                .foregroundStyle(.white)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.snappy(duration: 0.25)) { expanded.toggle() } }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { PassthroughWindow.islandRect = $0 }
                .onDisappear { PassthroughWindow.islandRect = .zero }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, vClass == .compact ? 30 : 41)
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

/// 지금 뒤에서 하는 작업들 (제목 + 설명 + 진행률)
enum ActivityLines {
    struct Line {
        let icon: String
        let title: String
        let detail: String
        let progress: Double?
    }

    static func current() -> [Line] {
        let a = LibraryActivity.shared
        var out: [Line] = []
        if let p = a.indexProgress {
            out.append(Line(icon: "list.bullet.rectangle", title: "보관함 목록 색인 만드는 중",
                            detail: "처음 한 번만 해요. 끝나면 필터·정렬이 바로 열려요", progress: p))
        }
        if let s = a.syncLabel {
            let detail: String
            if s.hasPrefix("새 항목") { detail = "사진 앱에 새로 들어온 항목의 메모·형식·정리함 정보를 맞추고 있어요" }
            else if s.hasPrefix("변경") { detail = "사진 앱에서 바뀐 항목(즐겨찾기·별점·삭제 등)을 반영하고 있어요" }
            else if s.contains("전체") { detail = "변경 기록이 너무 오래돼서 메모·형식 정보를 처음부터 다시 읽어요" }
            else { detail = "앱을 켜고 지난번 이후 바뀐 것을 확인하고 있어요" }
            out.append(Line(icon: "arrow.triangle.2.circlepath", title: s, detail: detail, progress: nil))
        }
        if a.hashTotal > 0 {
            out.append(Line(icon: "square.on.square", title: "비슷한 항목 찾는 중",
                            detail: "동영상·움짤의 첫 화면을 비교하고 있어요 · \(a.hashDone.formatted())/\(a.hashTotal.formatted())개",
                            progress: Double(a.hashDone) / Double(max(a.hashTotal, 1))))
        }
        if a.headerRemaining > 0 {
            out.append(Line(icon: "play.square.stack", title: "움직이는 WEBP 확인 중",
                            detail: "WEBP 파일이 움직이는지 확인해서 움직이는 항목에 넣어요 · \(a.headerRemaining.formatted())개 남음",
                            progress: nil))
        }
        if let p = a.sizingProgress {
            out.append(Line(icon: "internaldrive", title: "파일 용량 읽는 중",
                            detail: "용량순 정렬에 필요한 파일 크기를 읽고 있어요", progress: p))
        }
        return out
    }
}

/// 앱 화면에 팝업 메뉴(⋯ 메뉴, 길게 누르기 메뉴)가 떠 있는지
enum PopupMenuProbe {
    /// 앱 화면 위에 전체 화면(연속재생·시트 등)이 떠 있는지
    @MainActor static func mainHasPresentation() -> Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return false }
        for w in scene.windows where !(w is PassthroughWindow) && !w.isHidden {
            if let p = w.rootViewController?.presentedViewController, !p.isBeingDismissed { return true }
        }
        return false
    }

    @MainActor static func isOpen() -> Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return false }
        for w in scene.windows where !(w is PassthroughWindow) && !w.isHidden {
            for v in w.subviews {
                if isMenu(v) { return true }
                for c in v.subviews where isMenu(c) { return true }
            }
        }
        return false
    }
    private static func isMenu(_ v: UIView) -> Bool {
        guard !v.isHidden, v.alpha > 0.01 else { return false }
        let n = NSStringFromClass(type(of: v))
        return n.contains("ContextMenu") || n.contains("MenuContainer")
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
        switch value { case 1: return AudioSettings.lowered; case 3: return 0; default: return 1 }
    }

    static func photoVideoStarted() {
        guard ftpActive else { return }
        switch value {
        case 2: PlayerEngine.shared.setVolume(AudioSettings.lowered)
        case 4: PlayerEngine.shared.pause()
        default: break
        }
    }

    static func photoVideoStopped() {
        PlayerEngine.shared.setVolume(1)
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

/// 재생 중인 파일이 있는 폴더로 바로 가기 (거기서 뒤로 가면 원래 있던 화면으로)
struct FolderJumpButton: View {
    var body: some View {
        if !FTPRouter.shared.playingStack.isEmpty {
            Button { FTPRouter.shared.jumpToPlayingFolder() } label: {
                Image(systemName: "folder").frame(width: 40, height: 40).contentShape(Rectangle())
            }
        }
    }
}

struct LandscapeButton: View {
    var body: some View {
        Button { Orientation.toggle() } label: {
            Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                .frame(width: 40, height: 40).contentShape(Rectangle())
        }
    }
}

// MARK: - 영상 확대·축소 (두 손가락으로 확대, 확대 중 두 손가락으로 이동, 원래 크기 아래로는 축소 안 함)

struct ZoomPan: ViewModifier {
    var state: ZoomState? = nil
    var doubleTapResets = true
    /// false면 보여 주기만 (제스처는 위에 덮인 터치 층에서 TwoFingerZoom으로 받는다)
    var gestures = true
    @State private var own = ZoomState()

    func body(content: Content) -> some View {
        let z = state ?? own
        GeometryReader { g in
            content
                .scaleEffect(z.scale)
                .offset(z.offset)
                .frame(width: g.size.width, height: g.size.height)
                .clipped()
                .onAppear { z.size = g.size }
                .onChange(of: g.size) { _, s in z.size = s }
                .modifier(ZoomGestureIf(enabled: gestures, z: z))
                .simultaneousGesture(TapGesture(count: 2).onEnded { if doubleTapResets && z.isZoomed { z.reset() } },
                                     including: gestures ? .all : .none)
                .overlay(alignment: .topTrailing) {
                    if z.isZoomed {
                        Text("\(Int((z.scale * 100).rounded()))%")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(.black.opacity(0.45), in: .capsule)
                            .padding(.top, 54).padding(.trailing, 12)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

}

private struct ZoomGestureIf: ViewModifier {
    let enabled: Bool
    let z: ZoomState
    func body(content: Content) -> some View {
        if enabled {
            content.gesture(TwoFingerZoom(onPinch: { z.pinch($0) }, onPan: { z.pan($0) }, onEnd: { z.end() }))
        } else {
            content
        }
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


/// 미니 플레이어는 별도 창(맨 위)에 띄운다: 사진 열람·연속재생 같은 전체 화면 위에서도 보이게.
/// 창 배경은 터치를 그대로 아래로 넘긴다
final class MiniWindow {
    static let shared = MiniWindow()
    private var window: PassthroughWindow?

    func update() {
        let mode = FTPPresenter.shared.mode
        let show = mode == .mini || mode == .hidden || (mode != .full && LibraryActivity.shared.hasWork)
        if show {
            if let w = window {
                // 사라지는 중이었으면 되살린다
                w.layer.removeAllAnimations()
                UIView.animate(withDuration: 0.18) { w.alpha = 1; w.transform = .identity }
                return
            }
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
            let w = PassthroughWindow(windowScene: scene)
            w.windowLevel = .alert + 1
            w.backgroundColor = .clear
            let host = UIHostingController(rootView: TopLayer().environmentObject(PlayerEngine.shared))
            host.view.backgroundColor = .clear
            w.rootViewController = host
            w.alpha = 0
            w.isHidden = false
            window = w
            UIView.animate(withDuration: 0.2) { w.alpha = 1 }
        } else if let w = window {
            // 가볍게 줄어들며 사라지기 (창 전체를 한 번에 애니메이션 → 가벼움)
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
                w.alpha = 0
                w.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
            } completion: { [weak self] _ in
                let m = FTPPresenter.shared.mode
                guard let self, m != .mini, m != .hidden, !(m != .full && LibraryActivity.shared.hasWork), self.window === w else { return }
                w.isHidden = true
                self.window = nil
            }
        }
    }
}

final class PassthroughWindow: UIWindow {
    /// 미니 플레이어 판(또는 한 줄 표시)이 있는 영역만 터치를 받는다
    nonisolated(unsafe) static var miniRect: CGRect = .zero
    nonisolated(unsafe) static var islandRect: CGRect = .zero
    nonisolated(unsafe) static var islandActive = false
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let mode = FTPPresenter.shared.mode
        if mode == .mini && Self.miniRect.insetBy(dx: -12, dy: -12).contains(point) { return super.hitTest(point, with: event) }
        if Self.islandActive && Self.islandRect != .zero && Self.islandRect.insetBy(dx: -6, dy: -4).contains(point) {
            return super.hitTest(point, with: event)
        }
        return nil
    }
}

/// 확대 상태 (몇 %인지 표시하고, 두 번 탭으로 원래 크기로)
@Observable
final class ZoomState {
    var scale: CGFloat = 1
    var base: CGFloat = 1
    var offset: CGSize = .zero
    var baseOffset: CGSize = .zero
    var isZoomed: Bool { scale > 1.01 }
    /// 화면 크기 (이동 범위 계산용)
    @ObservationIgnored var size: CGSize = .zero

    func pinch(_ s: CGFloat) {
        scale = max(1, min(6, base * s))
        offset = clamp(offset)
    }
    func pan(_ t: CGSize) {
        guard scale > 1 else { return }
        offset = clamp(CGSize(width: baseOffset.width + t.width, height: baseOffset.height + t.height))
    }
    func end() {
        base = scale
        baseOffset = offset
        if scale <= 1.03 { reset() }
    }
    private func clamp(_ o: CGSize) -> CGSize {
        let mx = size.width * (scale - 1) / 2, my = size.height * (scale - 1) / 2
        return CGSize(width: min(mx, max(-mx, o.width)), height: min(my, max(-my, o.height)))
    }

    func reset() {
        withAnimation(.snappy) { scale = 1; base = 1; offset = .zero; baseOffset = .zero }
    }
}


extension Notification.Name {
    /// FTP 재생 화면이 열림 (사진 동영상·연속 재생은 멈춤)
    static let ftpFullOpened = Notification.Name("ftpFullOpened")
}
