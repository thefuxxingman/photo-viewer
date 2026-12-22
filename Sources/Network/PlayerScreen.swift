import SwiftUI

struct PlayerScreen: View {
    @EnvironmentObject var engine: PlayerEngine

    var body: some View {
        Group {
            if engine.isVideo { VideoPlayerScreen() } else { AudioPlayerScreen() }
        }
        .alert("오류", isPresented: Binding(get: { engine.errorMessage != nil },
                                          set: { if !$0 { engine.errorMessage = nil } })) {
            Button("확인", role: .cancel) {}
        } message: { Text(engine.errorMessage ?? "") }
    }
}

// MARK: - 비디오

/// 재생 화면 왼쪽 위 '내리기': 누르는 영역을 넉넉하게 (아이콘 그림만 눌리던 문제)
struct MinimizeButton: View {
    var body: some View {
        Button { FTPPresenter.shared.minimize() } label: {
            Image(systemName: "chevron.down")
                .font(.title2.weight(.semibold))
                .frame(width: 48, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, -12)
    }
}

struct VideoPlayerScreen: View {
    @EnvironmentObject var engine: PlayerEngine
    @ObservedObject private var pip = VideoPiPHolder.shared
    @State private var showControls = true
    @AppStorage("subOffsetY") private var subOffsetY = 0.0     // 자막 위치 (위로 끌면 음수)
    @State private var subDrag: CGFloat = 0
    @State private var subEditing = false
    @State private var subEditWork: DispatchWorkItem?
    @State private var zoom = ZoomState()
    @State private var hideWork: DispatchWorkItem?
    @State private var swipe = Scrubber()
    @AppStorage("subFontSize") private var subFontSize = 22.0
    /// 가운데 버튼 위치: 0 = 영상 가운데, 1 = 영상 아래 빈 공간 (자리가 없으면 가운데)
    @AppStorage("transportPlacement") private var transportPlacement = 0
    @State private var showInfo = false
    @AppStorage(LoadMonitor.badgeKey) private var loadBadge = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // 안전 영역 무시는 확대 틀 바깥에 (안쪽에 두면 틀이 안전 영역 크기로 잡혀, 가로 화면에서 영상 위아래가 잘렸다)
            EngineVideoView()
                .modifier(ZoomPan(state: zoom, doubleTapResets: false, gestures: false))
                .ignoresSafeArea()

            // 제스처 층: 좌/우 두 번 탭 = ∓10초, 탭 = 컨트롤, 두 손가락 = 확대·이동, 한 손가락 좌우로 밀기 = 그만큼 이동
            HStack(spacing: 0) {
                Color.clear.contentShape(Rectangle()).onTapGesture { tapped(side: -1) }
                Color.clear.contentShape(Rectangle()).onTapGesture { tapped(side: 1) }
            }
            .ignoresSafeArea()
            .gesture(TwoFingerZoom(onPinch: { zoom.pinch($0) }, onPan: { zoom.pan($0) }, onEnd: { zoom.end() }))
            .simultaneousGesture(
                DragGesture(minimumDistance: 18)
                    .onChanged { v in
                        // 가로로 민 경우만 (세로는 내리기·자막 옮기기)
                        if !swipe.active {
                            guard abs(v.translation.width) > abs(v.translation.height) * 1.5 else { return }
                            swipe.begin(at: PlaybackClock.shared.time, startTx: v.translation.width)
                        }
                        let d = engine.duration
                        // 화면 폭만큼 밀면 90초 (짧은 영상은 전체 길이의 절반까지). 2초 멈추면 세밀 조정
                        let span = d > 0 ? min(90, d / 2) : 90
                        swipe.move(tx: v.translation.width, width: max(1, windowSize().width), span: span, total: d, engine: engine)
                    }
                    .onEnded { _ in swipe.end(engine: engine) }
            )

            if swipe.active {
                // 밀어서 이동 중: 아래에 재생바 (지금 어디쯤인지)
                VStack {
                    Spacer()
                    SwipeSeekBar(value: swipe.value, origin: swipe.origin, total: engine.duration)
                        .padding(.horizontal, 24)
                        .padding(.bottom, showControls ? 120 : 36)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if swipe.active {
                // 밀어서 이동 중: 목표 시각과 차이
                VStack(spacing: 4) {
                    Text(formatTime(swipe.value)).font(.system(size: 34, weight: .bold).monospacedDigit())
                    Text(signedTime(swipe.value - swipe.origin) + (swipe.fine ? "  ×¼ 세밀" : ""))
                        .font(.headline.monospacedDigit()).foregroundStyle(.white.opacity(0.75))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 22).padding(.vertical, 14)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
                .allowsHitTesting(false)
            }

            VideoSubtitleOverlay(showControls: showControls)

            if engine.isBuffering { ProgressView().tint(.white).scaleEffect(1.5) }
            if let issue = engine.videoIssue {
                // 소리는 나는데 화면이 검은 경우: 아이폰이 못 푸는 영상 형식
                VStack(spacing: 8) {
                    Image(systemName: "eye.slash").font(.title)
                    Text(issue).font(.subheadline).multilineTextAlignment(.center)
                }
                .foregroundStyle(.white.opacity(0.85))
                .padding(20)
                .allowsHitTesting(false)
            }
            if showControls { controls.transition(.opacity) }
            if loadBadge {
                // 발열·CPU 계속 보기 (코덱 정보 창에서 켬)
                VStack { LoadBadge().padding(.top, showControls ? 64 : 6); Spacer() }
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showInfo) { MediaInfoSheet().environmentObject(engine).presentationDetents([.medium, .large]) }
        .onChange(of: PlaybackClock.shared.scrub == nil) { _, done in if done && showControls { scheduleHide() } }
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(showControls ? .automatic : .hidden)
        .onAppear { scheduleHide() }
    }

    private var controls: some View {
        ZStack {
            LinearGradient(colors: [.black.opacity(0.6), .clear, .clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            // 가운데 버튼: 화면(=영상) 한가운데, 또는 영상 아래 빈 공간 가운데
            GeometryReader { geo in
                VideoTransport(onInteract: scheduleHide)
                    .contextMenu {
                        Picker("버튼 위치", selection: $transportPlacement) {
                            Label("영상 가운데", systemImage: "rectangle.center.inset.filled").tag(0)
                            Label("영상 아래 빈 공간", systemImage: "rectangle.bottomhalf.inset.filled").tag(1)
                        }
                    }
                    .position(transportCenter(geo.size))
                    // 좌우로 밀어 이동하는 동안은 가운데 버튼을 감춘다 (시간 표시와 겹치지 않게)
                    .opacity(swipe.active ? 0 : 1)
                    .animation(.easeOut(duration: 0.15), value: swipe.active)
                    .animation(.snappy(duration: 0.25), value: transportPlacement)
            }
            .ignoresSafeArea()
            VStack {
                // 위: 내리기 · 제목(두 줄까지) · PIP
                HStack(alignment: .top, spacing: 10) {
                    MinimizeButton()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(engine.metaTitle.isEmpty ? (engine.current?.name ?? "") : engine.metaTitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        HStack(spacing: 8) {
                            if engine.playlist.count > 1 { Text("\(engine.index + 1) / \(engine.playlist.count)") }
                            // 코덱 (누르면 자세히)
                            Button { showInfo = true } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "info.circle")
                                    Text(engine.mediaInfo?.short ?? "코덱 정보").lineLimit(1)
                                }
                                .padding(.vertical, 5).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 10)
                    PlaylistButton()
                    FolderJumpButton().font(.title3).frame(width: 40, height: 44).contentShape(Rectangle())
                    LandscapeButton().font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .padding(.horizontal).padding(.top, 4)

                Spacer()

                VStack(spacing: 6) {
                    SeekBar()
                    // 아래: 속도 · 구간 반복 · 도구들 · 몇 번째.
                    // 폭이 모자라면 덜 쓰는 것(한쪽 이어폰·PIP·몇 번째)은 빼서 한 줄에 맞춘다.
                    // (넘치면 화면 전체가 옆으로 밀려 확대된 것처럼 보이던 문제)
                    ViewThatFits(in: .horizontal) {
                        bottomRow(level: 0)
                        bottomRow(level: 1)
                    }
                }
                .padding(.horizontal).padding(.bottom, 8)
            }
            .foregroundStyle(.white)
        }
        .simultaneousGesture(TapGesture().onEnded { scheduleHide() })
    }

    /// 가운데 버튼 자리 (화면 전체 좌표). 영상은 화면 전체에 맞춰 가운데 놓이므로 화면 가운데 = 영상 가운데
    private func transportCenter(_ size: CGSize) -> CGPoint {
        let mid = CGPoint(x: size.width / 2, y: size.height / 2)
        guard transportPlacement == 1 else { return mid }
        let vs = engine.videoSize
        guard vs.width > 0, vs.height > 0 else { return mid }
        let scale = min(size.width / vs.width, size.height / vs.height)
        let videoBottom = (size.height + vs.height * scale) / 2
        // 아래 조작부(재생바 + 버튼 줄 + 홈 표시줄)를 뺀 빈 공간
        let safeBottom = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.safeAreaInsets.bottom ?? 0
        let controlsTop = size.height - safeBottom - 110
        let room = controlsTop - videoBottom
        guard room >= 90 else { return mid }
        return CGPoint(x: mid.x, y: videoBottom + room / 2)
    }

    /// level 0: 다 보임, 1: 한쪽 이어폰·PIP 빼기 (몇 번째는 제목 아래에)
    private func bottomRow(level: Int) -> some View {
        let compact = level >= 1
        return HStack(spacing: 6) {
            SpeedMenu()
            ABRepeatButton()
            Spacer(minLength: 4)
            if !compact { OneEarMenu().equatable() }
            AudioFXMenu().equatable()
            SubtitleMenu(showFontSize: true)
            if !compact {
                Button { pip.toggle() } label: {
                    Image(systemName: pip.isActive ? "pip.exit" : "pip.enter").font(.title3)
                        .frame(width: 38, height: 40).contentShape(Rectangle())
                }
                .disabled(!pip.isPossible)
                .opacity(pip.isPossible ? 1 : 0.4)
            }

        }
    }

    private func keepEditing() {
        subEditWork?.cancel()
        let w = DispatchWorkItem { withAnimation { subEditing = false } }
        subEditWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    /// 한 번 탭은 기다리지 않고 바로 조작 패널을 열고 닫는다.
    /// 0.3초 안에 같은 쪽을 한 번 더 탭하면 두 번 탭: 패널은 원래대로 되돌리고 ∓10초 (확대 중이면 원래 크기로)
    @State private var lastTap: (Date, Int) = (.distantPast, 0)
    private func tapped(side: Int) {
        let now = Date()
        if now.timeIntervalSince(lastTap.0) < 0.3 && lastTap.1 == side {
            lastTap = (.distantPast, 0)
            withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }   // 첫 탭에서 바꾼 것 되돌리기
            if zoom.isZoomed { zoom.reset() } else { engine.seek(by: Double(10 * side)); flash() }
            return
        }
        lastTap = (now, side)
        toggleControls()
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.25)) { showControls.toggle() }
        if showControls { scheduleHide() }
    }

    private func flash() { scheduleHide() }

    private func scheduleHide() {
        hideWork?.cancel()
        let w = DispatchWorkItem {
            // 재생바를 끄는 중이면 숨기지 않고 미룬다
            if PlaybackClock.shared.scrub != nil { scheduleHide(); return }
            withAnimation(.easeInOut(duration: 0.5)) { showControls = false }
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: w)
    }
}

// MARK: - 오디오

struct AudioPlayerScreen: View {
    @EnvironmentObject var engine: PlayerEngine
    @State private var recenter = 0
    @State private var showPiPSettings = false
    @AppStorage(LyricPiPController.aspectKey) private var pipAspect = 3.0
    @ObservedObject private var pip = PlayerEngine.shared.lyricPiP

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                MinimizeButton()
                Spacer()
                if engine.playlist.count > 1 {
                    Text("\(engine.index + 1) / \(engine.playlist.count)").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).fixedSize()
                }
                Spacer()
                HStack(spacing: 2) {
                    PlaylistButton()
                    FolderJumpButton().font(.title3)
                    OneEarMenu().equatable()
                    AudioFXMenu().equatable()
                    SubtitleMenu(showFontSize: false)
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            .modifier(MiniDismissDrag())

            if let sub = engine.subtitle {
                LyricPreview(controller: engine.lyricPiP)
                    .aspectRatio(pipAspect, contentMode: .fit)
                    .modifier(MiniDismissDrag())
                    .overlay(alignment: .bottomLeading) {
                        // PIP 글씨 크기·높이 설정 (위 미리보기가 그대로 PIP 모습)
                        Button { withAnimation(.snappy(duration: 0.22)) { showPiPSettings.toggle() } } label: {
                            Image(systemName: showPiPSettings ? "textformat.size.larger" : "textformat.size")
                                .font(.footnote.weight(.semibold))
                                .padding(7).background(.ultraThinMaterial, in: Circle())
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        // 오른쪽 아래: 지금 가사(위 두 줄)를 가리지 않게. 아래 다음 가사 줄은 작아서 거의 안 겹침
                        if pip.isPossible {
                            Button { pip.toggle() } label: {
                                Image(systemName: pip.isActive ? "pip.exit" : "pip.enter")
                                    .font(.footnote.weight(.semibold))
                                    .padding(7).background(.ultraThinMaterial, in: Circle())
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                if showPiPSettings { PiPSettingsPanel(controller: engine.lyricPiP).transition(.move(edge: .top).combined(with: .opacity)) }
                LyricList(track: sub, recenter: recenter)
            } else {
                Spacer()
                artwork
                Spacer()
            }

            VStack(spacing: 4) {
                if engine.isBuffering || engine.isLoading { LoadingBadge(compact: false).foregroundStyle(.secondary) }
                else if engine.preparingPrecise { PreciseBadge(compact: false).foregroundStyle(.secondary) }
                // 제목을 탭하면 가사가 지금 줄로 돌아온다
                Text(engine.metaTitle).font(.title3.weight(.bold)).lineLimit(2).multilineTextAlignment(.center)
                    .onTapGesture { recenter += 1 }
                if !engine.metaArtist.isEmpty {
                    Text(engine.metaArtist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal)

            SeekBar().padding(.horizontal)
            TransportButtons(large: false)
                .modifier(MiniDismissDrag())
            HStack(spacing: 10) {
                SpeedMenu()
                ABRepeatButton()
                Spacer(minLength: 8)
                // 음향 효과 상태 (1초마다 갱신)
                AudioFXStatus()
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }

    private var artwork: some View {
        Group {
            if let art = engine.artwork {
                Image(uiImage: art).resizable().scaledToFit()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 20).fill(Color.pink.opacity(0.15))
                    Image(systemName: "music.note").font(.system(size: 80)).foregroundStyle(.pink)
                }
                .aspectRatio(1, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 40)
        .shadow(radius: 20)
    }
}

/// 음악 자막 PIP 설정: 글씨 크기, 높이(납작한 정도). 바꾸면 위 미리보기와 떠 있는 PIP에 바로 반영
struct PiPSettingsPanel: View {
    let controller: LyricPiPController
    @AppStorage(LyricPiPController.fontKey) private var font = 64.0
    @AppStorage(LyricPiPController.aspectKey) private var aspect = 3.0

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("PIP 글씨").font(.subheadline.weight(.semibold)).frame(width: 70, alignment: .leading)
                Button { font = max(40, font - 4) } label: { Image(systemName: "minus").frame(width: 40, height: 32).contentShape(Rectangle()) }
                Text("\(Int(font))").font(.subheadline.monospacedDigit()).frame(width: 34)
                Button { font = min(100, font + 4) } label: { Image(systemName: "plus").frame(width: 40, height: 32).contentShape(Rectangle()) }
                Spacer()
            }
            HStack {
                Text("PIP 높이").font(.subheadline.weight(.semibold)).frame(width: 70, alignment: .leading)
                Picker("PIP 높이", selection: $aspect) {
                    Text("보통").tag(3.0); Text("낮게").tag(3.6); Text("더 낮게").tag(4.3); Text("최저").tag(5.2)
                }
                .pickerStyle(.segmented)
            }
        }
        .buttonStyle(.bordered)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal)
        .onChange(of: font) { controller.redraw() }
        .onChange(of: aspect) { controller.redraw() }
    }
}

struct LyricList: View {
    @EnvironmentObject var engine: PlayerEngine
    let track: SubtitleTrack
    /// 값이 바뀌면 현재 줄로 돌아간다 (제목 탭)
    var recenter = 0
    /// 손으로 스크롤한 뒤엔 잠시 따라가지 않는다
    @State private var followPausedUntil = Date.distantPast

    var body: some View {
        // 재생바를 끌어 탐색 중이면 그 지점 줄을 파란색으로 보여 준다 (빈 구간이면 평소처럼)
        let pv = PlaybackClock.shared.scrub.flatMap { engine.scrubPreview(at: $0) }
        let preview = pv?.index
        let shownIndex = preview ?? engine.lyricIndex
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(Array(track.cues.enumerated()), id: \.offset) { i, cue in
                        SubtitleText(plain: cue.text)
                            .font(.system(size: 18, weight: i == shownIndex ? .bold : .regular))
                            .foregroundStyle(i == shownIndex ? (pv.map { Color.blue.opacity($0.inGap ? 0.45 : 1) } ?? Color.primary) : Color.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())   // 글자 사이 빈 곳까지 눌리게
                            .id(i)
                            .onTapGesture { engine.seek(to: cue.start + engine.subtitleOffset + 0.02) }
                    }
                }
                .padding(.vertical, 40)
                .padding(.horizontal)
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting || phase == .decelerating { followPausedUntil = Date().addingTimeInterval(8) }
            }
            .onAppear {
                // 다시 들어왔을 때 맨 위가 아니라 지금 줄이 보이게
                guard let idx = engine.lyricIndex else { return }
                DispatchQueue.main.async { proxy.scrollTo(idx, anchor: .center) }
            }
            .onChange(of: engine.lyricIndex) { _, idx in
                guard PlaybackClock.shared.scrub == nil, Date() > followPausedUntil, let idx else { return }
                withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(idx, anchor: .center) }
            }
            .onChange(of: preview) { _, idx in
                guard let idx else { return }
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(idx, anchor: .center) }
            }
            .onChange(of: recenter) { _, _ in
                followPausedUntil = .distantPast
                guard let idx = engine.lyricIndex else { return }
                withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(idx, anchor: .center) }
            }
        }
        .mask(LinearGradient(colors: [.clear, .black, .black, .clear], startPoint: .top, endPoint: .bottom))
    }
}

// MARK: - 공용 컨트롤

/// 눌렀을 때 확실히 보이는 반응: 살짝 줄었다가 튕겨 돌아오고, 가벼운 진동
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .brightness(configuration.isPressed ? 0.15 : 0)
            .animation(.spring(duration: 0.22, bounce: 0.55), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, p in
                if p { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
    }
}

/// 영상 화면 가운데 조작: 유리 원 버튼.
/// 10초 이동은 연달아 누르면 누적(-10 → -20 → -30)되고 버튼 옆에 그 값이 떠오른다.
/// 이전·다음 파일은 바뀐 파일 이름을 잠깐 보여 준다
struct VideoTransport: View {
    @EnvironmentObject var engine: PlayerEngine
    var onInteract: () -> Void
    @State private var skip = 0            // 누적 초 (음수 = 뒤로)
    @State private var skipTick = 0
    @State private var backTick = 0
    @State private var fwdTick = 0
    @State private var skipReset: DispatchWorkItem?
    @State private var toast: String?
    @State private var toastWork: DispatchWorkItem?

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 18) {
                round("backward.end.fill", size: 50, icon: 18) { change(next: false) }

                skipButton(-10)
                Button { engine.togglePlay(); onInteract() } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 34, weight: .bold))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 88, height: 88)
                        .glassEffect(.clear.interactive(), in: .circle)
                        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
                        .contentShape(Circle())
                }
                skipButton(10)
                round("forward.end.fill", size: 50, icon: 18) { change(next: true) }
                    .disabled(engine.index + 1 >= engine.playlist.count)
            }
            .buttonStyle(PressStyle())

            // 이전·다음으로 바꾼 파일 이름
            Text(toast ?? " ")
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(.black.opacity(toast == nil ? 0 : 0.45), in: .capsule)
                .opacity(toast == nil ? 0 : 1)
                .animation(.easeOut(duration: 0.2), value: toast)
                .padding(.horizontal, 30)
        }
        .foregroundStyle(.white)
    }

    private func round(_ name: String, size: CGFloat, icon: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: icon, weight: .bold))
                .frame(width: size, height: size)
                .glassEffect(.clear.interactive(), in: .circle)
                .shadow(color: .black.opacity(0.2), radius: 5, y: 2)
                .contentShape(Circle())
        }
    }

    private func skipButton(_ by: Int) -> some View {
        Button {
            engine.seek(by: Double(by))
            // 같은 방향으로 연달아 누르면 누적
            skip = (skip != 0 && (skip > 0) == (by > 0)) ? skip + by : by
            skipTick += 1
            if by < 0 { backTick += 1 } else { fwdTick += 1 }
            skipReset?.cancel()
            let w = DispatchWorkItem { withAnimation(.easeOut(duration: 0.25)) { skip = 0 } }
            skipReset = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: w)
            onInteract()
        } label: {
            Image(systemName: by < 0 ? "gobackward.10" : "goforward.10")
                .font(.system(size: 24, weight: .semibold))
                .symbolEffect(.bounce, value: by < 0 ? backTick : fwdTick)   // 누른 쪽만 튄다
                .frame(width: 64, height: 64)
                .glassEffect(.clear.interactive(), in: .circle)
                .shadow(color: .black.opacity(0.22), radius: 6, y: 3)
                .contentShape(Circle())
        }
        .overlay(alignment: .top) {
            // 누적 값이 버튼 위로 떠오른다
            if skip != 0 && (skip > 0) == (by > 0) {
                Text(by < 0 ? "-\(abs(skip))초" : "+\(skip)초")
                    .font(.caption.weight(.heavy).monospacedDigit())
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.5), in: .capsule)
                    .offset(y: -30)
                    .id(skipTick)
                    .transition(.asymmetric(insertion: .scale(scale: 0.6).combined(with: .opacity),
                                            removal: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.spring(duration: 0.25, bounce: 0.5), value: by < 0 ? backTick : fwdTick)
    }

    private func change(next: Bool) {
        let before = engine.index
        if next { engine.next() } else { engine.previous() }
        onInteract()
        let name = engine.current?.name ?? ""
        toast = engine.index == before ? "처음부터" : (next ? "다음 · " : "이전 · ") + name
        toastWork?.cancel()
        let w = DispatchWorkItem { toast = nil }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: w)
    }
}

struct TransportButtons: View {
    @EnvironmentObject var engine: PlayerEngine
    let large: Bool

    private func hit(_ i: Image) -> some View {
        i.frame(width: 56, height: 56).contentShape(Rectangle())
    }

    var body: some View {
        // 아이콘 그림만이 아니라 넉넉한 칸 전체가 눌리게
        HStack(spacing: large ? 20 : 8) {
            Button { engine.previous() } label: { hit(Image(systemName: "backward.end.fill")) }
            Button { engine.seek(by: -10) } label: { hit(Image(systemName: "gobackward.10")) }
            Button { engine.togglePlay() } label: {
                Image(systemName: engine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: large ? 64 : 60))
                    .frame(width: 76, height: 76)
                    .contentShape(Circle())
            }
            Button { engine.seek(by: 10) } label: { hit(Image(systemName: "goforward.10")) }
            Button { engine.next() } label: { hit(Image(systemName: "forward.end.fill")) }
                .disabled(engine.index + 1 >= engine.playlist.count)
        }
        .font(.title2)
        .buttonStyle(PressStyle())
    }
}

struct SeekBar: View {
    @EnvironmentObject var engine: PlayerEngine
    @State private var sc = Scrubber()
    @State private var width: CGFloat = 1
    /// 막대를 양옆으로 조금 들여서 손가락이 끝까지 닿게 (들인 자리도 누르는 영역에는 포함)
    private let inset: CGFloat = 14

    var body: some View {
        let d = engine.duration
        let shown = sc.active ? sc.value : PlaybackClock.shared.time
        let f = d > 0 ? min(1, max(0, shown / d)) : 0
        VStack(spacing: 6) {
            ZStack(alignment: .leading) {
                Capsule().fill(.tertiary)
                Capsule().fill(sc.active ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.primary)).frame(width: width * f)
                // 구간 반복 표시
                if d > 0, let a = engine.loopA {
                    loopMark(at: a / d, label: "A")
                    if let b = engine.loopB {
                        Rectangle().fill(Color.orange.opacity(0.35))
                            .frame(width: max(2, width * (b - a) / d))
                            .offset(x: width * a / d)
                        loopMark(at: b / d, label: "B")
                    }
                }
            }
            .frame(height: sc.active ? (sc.fine ? 14 : 10) : 5)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
            .frame(height: 16)
            HStack {
                Text(sc.active ? sc.label : formatTime(shown))
                    .foregroundStyle(sc.active ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.secondary))
                Spacer()
                Text("-" + formatTime(max(0, d - shown)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, inset)
        // 막대·시간 줄·막대 위 여백까지 넉넉히 잡는다
        .padding(.top, 18)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 1)
                .onChanged { v in
                    if !sc.active {
                        sc.begin(at: PlaybackClock.shared.time)
                        sc.attachAbsolute(x: v.startLocation.x - inset, width: width, total: d)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    sc.moveAbsolute(x: v.location.x - inset, width: width, total: d, engine: engine)
                }
                .onEnded { _ in sc.end(engine: engine) }
        )
        .padding(.top, -18)
        .animation(.spring(duration: 0.28, bounce: 0.45), value: sc.active)
        .animation(.spring(duration: 0.25, bounce: 0.5), value: sc.fine)
    }

    /// 구간 반복 표시: 주황 세로선 + 위에 A·B 글자 (글자가 선 폭에 눌려 잘리던 문제 수정)
    private func loopMark(at f: Double, label: String) -> some View {
        Capsule().fill(Color.orange)
            .frame(width: 3, height: 14)
            .overlay(alignment: .top) {
                Text(label).font(.system(size: 9, weight: .heavy)).foregroundStyle(.orange)
                    .fixedSize()
                    .offset(y: -13)
            }
            .offset(x: width * min(1, max(0, f)) - 1.5)
    }
}

/// 구간 반복: 누를 때마다 A 지정 → B 지정(반복 시작) → 해제
struct ABRepeatButton: View {
    @EnvironmentObject var engine: PlayerEngine
    var body: some View {
        let on = engine.loopA != nil
        let looping = engine.loopB != nil
        Button { engine.abTap() } label: {
            HStack(spacing: 2) {
                Image(systemName: "repeat").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(looping ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.primary))
                Text("A").foregroundStyle(engine.loopA != nil ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.primary))
                Text("–").foregroundStyle(looping ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                Text("B").foregroundStyle(engine.loopB != nil ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.primary))
            }
            .font(.caption.weight(.heavy))
            .padding(.horizontal, 12).padding(.vertical, 5)
            .frame(minHeight: 36)
            .background(on ? AnyShapeStyle(Color.orange.opacity(0.25)) : AnyShapeStyle(Color.secondary.opacity(0.25)), in: Capsule())
            .overlay(Capsule().stroke(Color.orange.opacity(engine.loopB != nil ? 0.9 : 0), lineWidth: 1.5))
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
    }
}

/// 지금 폴더의 재생할 수 있는 파일 목록 (눌러서 바로 이동)
struct PlaylistButton: View {
    @State private var show = false
    var body: some View {
        Button { show = true } label: {
            Image(systemName: "list.bullet").font(.title3)
                .frame(width: 40, height: 40).contentShape(Rectangle())
        }
        .sheet(isPresented: $show) { PlaylistSheet().presentationDetents([.medium, .large]) }
    }
}

struct PlaylistSheet: View {
    @EnvironmentObject var engine: PlayerEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let items = engine.siblings.filter { ($0.kind == .video || $0.kind == .audio) && $0.isPlayable }
        NavigationStack {
            ScrollViewReader { proxy in
                List(items, id: \.self) { it in
                    Button {
                        if it != engine.current, let s = engine.server { engine.play(it, folder: engine.siblings, server: s) }
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: it == engine.current ? "speaker.wave.2.fill" : (it.kind == .video ? "film" : "music.note"))
                                .foregroundStyle(it == engine.current ? Color.accentColor : Color.secondary)
                                .frame(width: 24)
                            Text(it.name)
                                .font(.subheadline.weight(it == engine.current ? .bold : .regular))
                                .foregroundStyle(it == engine.current ? Color.accentColor : Color.primary)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id(it)
                }
                .listStyle(.plain)
                .onAppear { if let c = engine.current { proxy.scrollTo(c, anchor: .center) } }
            }
            .navigationTitle("이 폴더")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

struct SpeedMenu: View {
    @EnvironmentObject var engine: PlayerEngine
    private let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        Menu {
            ForEach(speeds, id: \.self) { s in
                Button { engine.rate = s } label: {
                    if s == engine.rate { Label(label(s), systemImage: "checkmark") } else { Text(label(s)) }
                }
            }
        } label: {
            // 구간 반복 버튼과 같은 크기
            Text(label(engine.rate))
                .font(.caption.weight(.heavy))
                .padding(.horizontal, 12).padding(.vertical, 5)
                .frame(minWidth: 44, minHeight: 36)
                .background(Color.secondary.opacity(0.25), in: Capsule())
                .contentShape(Capsule())
        }
    }

    private func label(_ s: Float) -> String { String(format: s == Float(Int(s)) ? "%.0fx" : "%gx", s) }
}

struct SubtitleMenu: View {
    @EnvironmentObject var engine: PlayerEngine
    let showFontSize: Bool
    @AppStorage("subFontSize") private var subFontSize = 22.0
    @AppStorage(SubtitleStyle.colorKey) private var subColor = 0
    @AppStorage(SubtitleStyle.bgKey) private var subBG = 1
    @AppStorage(SubtitleStyle.edgeKey) private var subEdge = 0
    @AppStorage(SubtitleMarkup.enabledKey) private var fileStyle = true

    var body: some View {
        Menu {
            Section("자막 파일") {
                Button { engine.loadSubtitle(nil) } label: {
                    if engine.subtitle == nil { Label("자막 끄기", systemImage: "checkmark") } else { Text("자막 끄기") }
                }
                ForEach(engine.subtitleFiles) { f in
                    Button { engine.loadSubtitle(f) } label: {
                        if engine.subtitle?.name == f.name { Label(f.name, systemImage: "checkmark") } else { Text(f.name) }
                    }
                }
            }
            Section("싱크 \(String(format: "%+.1f", engine.subtitleOffset))초") {
                Button { engine.subtitleOffset -= 0.5 } label: { Label("0.5초 빠르게", systemImage: "minus") }
                Button { engine.subtitleOffset += 0.5 } label: { Label("0.5초 느리게", systemImage: "plus") }
                Button { engine.subtitleOffset = 0 } label: { Label("초기화", systemImage: "arrow.counterclockwise") }
            }
            if showFontSize {
                Section("자막 모양") {
                    Toggle(isOn: $fileStyle) {
                        Text("자막 파일의 꾸밈 사용")
                        Text("굵게·기울임·밑줄·글자 색")
                    }
                    Picker(selection: $subColor) {
                        ForEach(0..<SubtitleStyle.colorNames.count, id: \.self) { i in Text(SubtitleStyle.colorNames[i]).tag(i) }
                    } label: { Label("글자 색", systemImage: "paintpalette") }
                    .pickerStyle(.menu)
                    Picker(selection: $subBG) {
                        ForEach(0..<SubtitleStyle.bgNames.count, id: \.self) { i in Text(SubtitleStyle.bgNames[i]).tag(i) }
                    } label: { Label("배경", systemImage: "rectangle.fill") }
                    .pickerStyle(.menu)
                    Picker(selection: $subEdge) {
                        ForEach(0..<SubtitleStyle.edgeNames.count, id: \.self) { i in Text(SubtitleStyle.edgeNames[i]).tag(i) }
                    } label: { Label("글자 테두리", systemImage: "character") }
                    .pickerStyle(.menu)
                }
                Section("글자 크기 \(Int(subFontSize))") {
                    Button { subFontSize = min(48, subFontSize + 2) } label: { Label("크게", systemImage: "textformat.size.larger") }
                    Button { subFontSize = max(12, subFontSize - 2) } label: { Label("작게", systemImage: "textformat.size.smaller") }
                }
            }
        } label: {
            Image(systemName: engine.subtitle == nil ? "captions.bubble" : "captions.bubble.fill").font(.title3)
                .frame(width: 40, height: 40).contentShape(Rectangle())
        }
    }
}


/// 불러오는 중 표시 (아이폰이 파일을 어디까지 읽었는지 %로)
struct LoadingBadge: View {
    var compact: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.3)) { _ in
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                if PlayerEngine.shared.mkv == nil, let p = PlayerEngine.shared.downloadProgress ?? LocalStreamServer.shared.loadProgress, p < 0.995 {
                    Text(String(format: "불러오는 중 %.0f%%", p * 100))
                } else {
                    Text("불러오는 중")
                }
            }
            .font(compact ? .system(size: 10, weight: .medium).monospacedDigit() : .caption.weight(.medium).monospacedDigit())
        }
    }
}


/// 화면을 좌우로 밀어 이동할 때 아래에 잠깐 뜨는 재생바: 밀기 시작한 곳(흰 눈금)과 옮겨 갈 곳(파란 점)
struct SwipeSeekBar: View {
    let value: Double
    let origin: Double
    let total: Double
    var body: some View {
        let f = total > 0 ? min(1, max(0, value / total)) : 0
        let o = total > 0 ? min(1, max(0, origin / total)) : 0
        VStack(spacing: 4) {
            GeometryReader { g in
                let w = g.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25)).frame(height: 5)
                    Capsule().fill(Color.blue).frame(width: max(5, w * f), height: 5)
                    Rectangle().fill(.white.opacity(0.9)).frame(width: 2, height: 12).offset(x: w * o - 1)
                    Circle().fill(Color.blue).frame(width: 14, height: 14)
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                        .offset(x: w * f - 7)
                }
                .frame(height: 14)
            }
            .frame(height: 14)
            HStack {
                Text(formatTime(value))
                Spacer()
                Text(formatTime(total))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white.opacity(0.8))
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
    }
}


/// FLAC 정확한 위치를 준비하는 동안 위치를 옮겼을 때: 준비되면 그 자리로 간다고 알려 줌
struct PreciseBadge: View {
    @EnvironmentObject private var engine: PlayerEngine
    var compact: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                let p = LocalStreamServer.shared.loadProgress.map { String(format: " %.0f%%", min(99, $0 * 100)) } ?? ""
                if let t = engine.preciseSeekTarget {
                    Text("위치 계산 중\(p) · \(formatTime(t))로 이동 예정")
                } else {
                    Text("정확한 위치 준비 중\(p)")
                }
            }
            .font(compact ? .system(size: 10, weight: .medium).monospacedDigit() : .caption.weight(.medium).monospacedDigit())
        }
    }
}


/// 영상 자막: 위아래로 끌어 위치 옮기기, 좌우로 밀어 이전·다음 자막으로, 탭하면 크기 버튼.
/// 따로 떼어 둔 이유: 끄는 동안 이 부분만 다시 그려서 손가락을 바로 따라오게 (전체 화면을 다시 그리면 버벅였다)
struct VideoSubtitleOverlay: View {
    @EnvironmentObject var engine: PlayerEngine
    let showControls: Bool
    @AppStorage("subOffsetY") private var subOffsetY = 0.0     // 자막 위치 (위로 끌면 음수)
    @AppStorage("subFontSize") private var subFontSize = 22.0
    @AppStorage(SubtitleStyle.colorKey) private var colorIdx = 0
    @AppStorage(SubtitleStyle.bgKey) private var bgIdx = 1
    @AppStorage(SubtitleStyle.edgeKey) private var edgeIdx = 0
    @State private var subDrag: CGFloat = 0
    @GestureState private var touching = false
    @State private var axis = 0          // 0 아직, 1 세로(위치), 2 가로(자막 넘기기)
    @State private var editing = false
    @State private var editWork: DispatchWorkItem?

    /// 조작 패널(아래 약 110pt)에 가릴 때만 그만큼 올린다
    private var lift: CGFloat {
        guard showControls else { return 0 }
        let fromBottom = 28 - (subOffsetY + subDrag)
        return max(0, 110 - fromBottom)
    }

    var body: some View {
        VStack {
            Spacer()
            let pv = PlaybackClock.shared.scrub.flatMap { engine.scrubPreview(at: $0) }
            let subText = pv?.text ?? engine.subtitleText
            if !subText.isEmpty || editing {
                VStack(spacing: 6) {
                    if editing {
                        HStack(spacing: 10) {
                            Button { subFontSize = max(12, subFontSize - 2); keep() } label: { Image(systemName: "textformat.size.smaller").frame(width: 36, height: 32).contentShape(Rectangle()) }
                            Text("\(Int(subFontSize))").font(.caption.monospacedDigit())
                            Button { subFontSize = min(56, subFontSize + 2); keep() } label: { Image(systemName: "textformat.size.larger").frame(width: 36, height: 32).contentShape(Rectangle()) }
                            Button { subOffsetY = 0; keep() } label: { Image(systemName: "arrow.counterclockwise").frame(width: 36, height: 32).contentShape(Rectangle()) }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    SubtitleStyle.text(subText.isEmpty ? "자막 위치" : subText, size: subFontSize,
                                       color: pv.map { Color.blue.opacity($0.inGap ? 0.55 : 1) } ?? SubtitleStyle.colors[colorIdx],
                                       bg: editing ? max(0.5, SubtitleStyle.bgs[bgIdx]) : SubtitleStyle.bgs[bgIdx], edge: edgeIdx)
                        .overlay { if editing { RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [4])) } }
                        .onTapGesture { editing.toggle(); if editing { keep() } }
                        // 화면 좌표로 재야 자막이 움직여도 손가락 이동량이 그대로 (자기 좌표로 재면 움직일수록 어긋났다)
                        .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                            .updating($touching) { _, s, _ in s = true }
                            .onChanged { v in
                                // 자막을 끄는 동안은 '아래로 쓸어 미니 플레이어로'를 막는다
                                FTPPresenter.shared.holdDismiss = true
                                if axis == 0 { axis = abs(v.translation.width) > abs(v.translation.height) * 1.3 ? 2 : 1 }
                                if axis == 1 {
                                    if !editing { editing = true }
                                    subDrag = v.translation.height
                                }
                            }
                            .onEnded { v in
                                if axis == 1 {
                                    subOffsetY += subDrag; subDrag = 0; keep()
                                } else if axis == 2 {
                                    // 왼쪽으로 밀면 다음 자막, 오른쪽으로 밀면 이전 자막
                                    if v.translation.width < -40 { engine.seekToNextSubtitle() }
                                    else if v.translation.width > 40 { engine.seekToPreviousSubtitle() }
                                }
                                axis = 0
                            })
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 28)
                .offset(y: subOffsetY + subDrag - lift)
            }
        }
        .animation(.easeOut(duration: 0.3), value: showControls)
        // 손을 떼거나 끌기가 취소되면 풀어 준다 (취소되면 onEnded가 안 불려서 여기서)
        .onChange(of: touching) { _, on in
            guard !on else { return }
            DispatchQueue.main.async {
                FTPPresenter.shared.holdDismiss = false
                if axis != 0 { subOffsetY += subDrag; subDrag = 0; axis = 0 }
            }
        }
        .onDisappear { FTPPresenter.shared.holdDismiss = false }
    }

    private func keep() {
        editWork?.cancel()
        let w = DispatchWorkItem { withAnimation { editing = false } }
        editWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }
}

/// 자막 모양 (글자 색·배경·테두리)
enum SubtitleStyle {
    static let colorKey = "subColor", bgKey = "subBG", edgeKey = "subEdge"
    static let colors: [Color] = [.white, .yellow, Color(red: 0.55, green: 0.95, blue: 1), Color(red: 0.6, green: 1, blue: 0.6)]
    static let colorNames = ["흰색", "노란색", "하늘색", "연두색"]
    static let bgs: [Double] = [0, 0.3, 0.6, 0.85]
    static let bgNames = ["배경 없음", "옅은 배경", "진한 배경", "검은 상자"]
    static let edgeNames = ["그림자", "테두리", "없음"]

    @ViewBuilder
    static func text(_ s: String, size: Double, color: Color, bg: Double, edge: Int) -> some View {
        let t = Text(subtitle: s)
            .font(.system(size: size, weight: .semibold))
            .foregroundColor(color)
            .multilineTextAlignment(.center)
        Group {
            switch edge {
            case 1:
                // 테두리: 여러 방향 그림자를 겹쳐 글자 둘레를 감싼다
                t.shadow(color: .black, radius: 0, x: 1.2, y: 1.2)
                    .shadow(color: .black, radius: 0, x: -1.2, y: -1.2)
                    .shadow(color: .black, radius: 0, x: 1.2, y: -1.2)
                    .shadow(color: .black, radius: 0, x: -1.2, y: 1.2)
            case 2: t
            default: t.shadow(color: .black, radius: 1, x: 1, y: 1).shadow(color: .black, radius: 3)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color.black.opacity(bg), in: RoundedRectangle(cornerRadius: 6))
    }
}
