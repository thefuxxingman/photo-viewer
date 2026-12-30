import SwiftUI
import Photos
import AVFoundation
import ImageIO

/// 백업함 동영상: 짧은 것은 받아 두고(이음새 없는 반복), 큰 것은 서버에서 바로 이어 받으며 튼다
enum BoxMedia {
    private static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("box-media", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static let small: Int64 = 60 << 20, keep: Int64 = 600 << 20

    static func open(_ it: RemoteItem, server: ServerConfig) async throws -> (url: URL, whole: Bool) {
        guard let size = it.size, size <= small else {
            try LocalStreamServer.shared.ensureRunning()
            return (LocalStreamServer.shared.register(it, server: server), false)
        }
        let out = dir.appendingPathComponent((BackupName.hash(it.name) ?? String(it.pathData.hashValue, radix: 36)) + "-\(size)." + it.ext)
        if FileManager.default.fileExists(atPath: out.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: out.path)
            return (out, true)
        }
        let flag = StopFlag()
        return try await withTaskCancellationHandler {
            try await runBlocking {
                let tmp = dir.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: tmp) }
                try FTPPool.shared.with(server, lane: .stream) { c in
                    if flag.stopped { throw BackupStopped() }
                    FileManager.default.createFile(atPath: tmp.path, contents: nil)
                    let h = try FileHandle(forWritingTo: tmp)
                    defer { try? h.close() }
                    var bad: Error?
                    let ok = try c.retrieve(it.pathData, offset: 0) { b in
                        do { try h.write(contentsOf: Data(buffer: b)) } catch { bad = error; return false }
                        return !flag.stopped
                    }
                    if let bad { throw bad }
                    if !ok { throw BackupStopped() }
                }
                try? FileManager.default.removeItem(at: out)
                try FileManager.default.moveItem(at: tmp, to: out)
                trim()
                return (out, true)
            }
        } onCancel: { flag.stop() }
    }

    /// 오래 안 본 것부터 비운다
    private static func trim() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let all = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? []).compactMap { u -> (URL, Date, Int64)? in
            guard let v = try? u.resourceValues(forKeys: keys) else { return nil }
            return (u, v.contentModificationDate ?? .distantPast, Int64(v.fileSize ?? 0))
        }.sorted { $0.1 > $1.1 }
        var sum: Int64 = 0
        // 방금 받은 것은 연속 재생에서 쓰고 있을 수 있어 남긴다
        for (u, d, n) in all { sum += n; if sum > keep, Date().timeIntervalSince(d) > 3600 { try? FileManager.default.removeItem(at: u) } }
    }
}

struct BoxVideoPage: View {
    let item: RemoteItem
    let server: ServerConfig
    let isCurrent: Bool
    let onTap: () -> Void
    @Environment(PlaybackHub.self) private var hub
    @State private var model: VideoModel?
    @State private var error: String?

    var body: some View {
        ZStack {
            if let model, model.ready { PlayerLayerView(player: model.player).modifier(ZoomPan()) }
            else if let t = BackupThumbs.cached(item.name) { Image(uiImage: t).resizable().scaledToFit() }
            if let error {
                Text(error).font(.footnote).multilineTextAlignment(.center).padding(12).glassEffect(.regular, in: .rect(cornerRadius: 14)).padding(30)
            } else if model?.ready != true {
                VStack(spacing: 8) { ProgressView(); Text(formatSize(item.size)).font(.caption).foregroundStyle(.secondary) }
                    .padding(14).glassEffect(.regular, in: .rect(cornerRadius: 14))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .task(id: isCurrent) {
            // 넘겨 지나가는 동영상까지 받지 않게, 보고 있는 것만 연다
            guard isCurrent else { return }
            if let model, model.ready { activate(model); return }
            guard item.isNativePlayable else { error = "이 형식의 동영상은 FTP 화면에서 열어 주세요"; return }
            do {
                let (u, whole) = try await BoxMedia.open(item, server: server)
                try Task.checkCancellation()
                let m = VideoModel()
                await m.load(url: u, compose: whole)
                guard !Task.isCancelled else { return }
                if m.ready { model = m; error = nil; activate(m) } else { error = "이 동영상을 열 수 없어요" }
            } catch { if !Task.isCancelled, !(error is BackupStopped) { self.error = "받아오기 실패: \(error.localizedDescription)" } }
        }
        .onChange(of: isCurrent) { _, cur in if !cur, let model { deactivate(model) } }
        .onDisappear { if let model { deactivate(model) } }
        .onChange(of: hub.speed) { _, v in model?.setSpeed(v) }
    }

    private func activate(_ m: VideoModel) { m.setMuted(hub.muted); m.setSpeed(hub.speed); m.play(); hub.active = m }
    private func deactivate(_ m: VideoModel) { m.pause(); m.closed(); if hub.active === m { hub.active = nil } }
}

/// 백업함 보기 화면: 사진 보관함과 같은 모양과 기능
struct BoxViewer: View {
    let start: RemoteItem
    let place: BoxPlace
    let phone: [String: [String]]
    let chars: [String: String]
    let inTrash: Bool
    /// 갤러리로 불러오기. 결과를 알리는 글을 돌려준다
    let onRestore: (RemoteItem) async -> String
    /// 휴지통으로(또는 휴지통에서 원래 자리로) 옮기기. 실패하면 이유
    let onMove: (RemoteItem) async -> String?

    @State private var items: [RemoteItem]
    @State private var position: Data?
    @State private var showChrome = true
    @State private var drag: CGSize = .zero
    @State private var zoomed = false
    @State private var hub = PlaybackHub()
    @State private var info: RemoteItem?
    @State private var sharing: [URL]?
    @State private var busy = false
    @State private var notice: String?
    @State private var confirming = false
    @State private var base: [RemoteItem]?
    @State private var filter = ViewPrefs()
    @State private var filterShown = false
    @State private var rmNotice: String?
    @AppStorage("fpsMode") private var fpsMode = 0
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    private var marks: BoxMarks { .shared }

    init(items: [RemoteItem], start: RemoteItem, place: BoxPlace, phone: [String: [String]], chars: [String: String], inTrash: Bool,
         onRestore: @escaping (RemoteItem) async -> String, onMove: @escaping (RemoteItem) async -> String?) {
        self.start = start; self.place = place; self.phone = phone; self.chars = chars; self.inTrash = inTrash
        self.onRestore = onRestore; self.onMove = onMove
        _items = State(initialValue: items)
        _position = State(initialValue: start.id)
    }

    private var index: Int { items.firstIndex { $0.id == position } ?? 0 }
    private var current: RemoteItem? { items.isEmpty ? nil : items[min(index, items.count - 1)] }
    private var ratingMode: Bool { base != nil }
    private var chrome: Bool { showChrome && drag == .zero }

    var body: some View {
        NavigationStack {
            ZStack {
                (showChrome ? Color(.systemBackground) : .black).opacity(1 - min(1, max(0, drag.height) / 350))
                pager
                    .scaleEffect(max(0.55, 1 - max(0, drag.height) / 900))
                    .offset(drag)
            }
            .ignoresSafeArea()
            .gesture(DismissPan(enabled: !zoomed, onChanged: { drag = $0 }, onEnded: { t, v in
                if t.height > 110 || v.y > 700 { dismiss() } else { withAnimation(.spring(duration: 0.3, bounce: 0.15)) { drag = .zero } }
            }))
            .overlay(alignment: .bottom) { bottom }
            .overlay(alignment: .topLeading) {
                if fpsMode > 0, chrome, let c = current { FPSBadge(id: c.name, detailed: fpsMode == 2).padding(.top, 4) }
            }
            .overlay(alignment: .topTrailing) { top }
            .overlay { if let notice { toast(notice) } }
            .toolbar { toolbar }
            .toolbar(chrome ? .visible : .hidden, for: .navigationBar, .bottomBar)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar, .bottomBar)
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
        }
        .presentationBackground(.clear)
        .environment(hub)
        .statusBarHidden(!chrome)
        .animation(.easeInOut(duration: 0.22), value: showChrome)
        .onChange(of: position) { zoomed = false; prefetch() }
        .onAppear { prefetch() }
        .onChange(of: filter) { applyFilter() }
        .sheet(item: $info) { BoxInfoSheet(item: $0, place: place, phone: phone, char: chars[$0.name]).environmentObject(library) }
        .sheet(isPresented: Binding(get: { sharing != nil }, set: { if !$0 { sharing = nil } })) {
            if let sharing { ShareSheet(urls: sharing).presentationDetents([.medium, .large]) }
        }
        .sheet(isPresented: $filterShown) {
            FilterPanel(prefs: $filter, resultCount: items.count, showUnalbumed: false, filterOnly: true, media: [.photo, .video, .animated]).environmentObject(library)
        }
        .confirmationDialog(inTrash ? "원래 폴더로 되돌릴까요?" : "외장하드의 휴지통으로 옮길까요?", isPresented: $confirming, titleVisibility: .visible) {
            Button(inTrash ? "되돌리기" : "휴지통으로 옮기기", role: inTrash ? nil : .destructive) { move() }
            Button("취소", role: .cancel) {}
        } message: { if !inTrash, let c = current, onPhone(c) { Text("아이폰에도 있는 사진이라 다음 백업 때 다시 올라가요.") } }
    }

    private func onPhone(_ it: RemoteItem) -> Bool { BackupName.hash(it.name).map { phone[$0] != nil } ?? false }

    private var pager: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(items) { it in
                        ZStack {
                            if it.kind == .video {
                                BoxVideoPage(item: it, server: place.server, isCurrent: it.id == position, onTap: { showChrome.toggle() })
                            } else {
                                RemoteImagePage(item: it, server: place.server, isCurrent: it.id == position, onTap: { showChrome.toggle() },
                                                onZoom: { z in if it.id == position { zoomed = z } }, placeholder: BackupThumbs.cached(it.name), speed: hub.speed,
                                                onStats: { fps, target, dropped, diag in
                                                    if it.id == position { hub.animStats = AnimStats(id: it.name, fps: fps, target: target, dropped: dropped, diag: diag) }
                                                })
                            }
                        }
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(it.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $position)
            .scrollIndicators(.hidden)
            .scrollDisabled(zoomed || drag != .zero)
            .onAppear { proxy.scrollTo(start.id) }
        }
    }

    @ViewBuilder private var bottom: some View {
        if drag == .zero {
            VStack(spacing: 10) {
                if chrome, current?.kind == .video, let m = hub.active { VideoBar(model: m) }
                if ratingMode {
                    RatingModeBar(level: current.map { marks.mark(place, $0.name).rating } ?? 0, notice: rmNotice,
                                  canBack: index > 0, canNext: index < items.count - 1, onStep: step, onRate: rate)
                } else if chrome {
                    BoxStrip(items: items, server: place.server, position: $position)
                }
            }
            .padding(.bottom, 6)
        }
    }

    @ViewBuilder private var top: some View {
        if ratingMode, drag == .zero {
            RatingModeHeader(position: index, count: items.count, filtering: filter.filter.isActive, onFilter: { filterShown = true }, onEnd: endRating)
                .padding(.trailing, 14).padding(.top, 4)
        } else if chrome, let c = current {
            RatingControl(rating: marks.mark(place, c.name).rating, onSet: { set(c, BoxEdit(rating: $0)) }, onLongPress: startRating)
                .id(c.id)
                .padding(.trailing, 14).padding(.top, 4)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { Button { dismiss() } label: { Image(systemName: "chevron.left") } }
        ToolbarItem(placement: .principal) {
            if let c = current {
                VStack(spacing: 0) {
                    Text(BackupName.date(c.name)?.formatted(date: .abbreviated, time: .shortened) ?? c.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text("\(index + 1) / \(items.count)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { Orientation.toggle() } label: { Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90") }
        }
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker(selection: Binding(get: { hub.speed }, set: { hub.speed = $0 })) {
                    ForEach([2.0, 1.5, 1.25, 1.0, 0.75, 0.5], id: \.self) { v in Text(v == 1 ? "보통 (1×)" : String(format: "%g×", v)).tag(v) }
                } label: { Label(hub.speed == 1 ? "재생 속도" : String(format: "재생 속도 %g×", hub.speed), systemImage: "gauge.with.dots.needle.50percent") }
                .pickerStyle(.menu)
                Button("갤러리로 불러오기", systemImage: "square.and.arrow.down") {
                    guard let c = current else { return }
                    run { flash(await onRestore(c)) }
                }
                Button("메모 · 정보", systemImage: "info.circle") { info = current }
                Picker(selection: $fpsMode) { Text("끔").tag(0); Text("기본").tag(1); Text("상세").tag(2) } label: { Label("FPS 표시", systemImage: "speedometer") }
                    .pickerStyle(.menu)
            } label: { Image(systemName: "ellipsis") }
        }
        ToolbarItem(placement: .bottomBar) {
            Button {
                guard let c = current else { return }
                run {
                    do { sharing = try await BackupFetch.shared.files([c], server: place.server) } catch { flash(error.localizedDescription) }
                }
            } label: { if busy { ProgressView() } else { Image(systemName: "square.and.arrow.up") } }
            .disabled(busy)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItemGroup(placement: .bottomBar) {
            if let c = current {
                let fav = marks.mark(place, c.name).favorite
                Button { set(c, BoxEdit(favorite: !fav)) } label: {
                    Image(systemName: fav ? "heart.fill" : "heart").foregroundStyle(fav ? Color.pink : Color.primary)
                }
                VStack(spacing: 0) {
                    let fps = hub.animStats.flatMap { $0.id == c.name ? Int($0.target.rounded()) : nil }
                    Text(BoxFilter.label(c) + (fps.map { " \($0)fps" } ?? "")).font(.caption2.weight(.semibold))
                    Text(formatSize(c.size)).font(.caption2).foregroundStyle(.secondary)
                }
                .monospacedDigit().lineLimit(1).fixedSize().padding(.horizontal, 4)
            }
            Button { info = current } label: { Image(systemName: "info.circle") }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button { confirming = true } label: { Image(systemName: inTrash ? "arrow.uturn.backward" : "trash") }.disabled(busy || current == nil)
        }
    }

    private func toast(_ s: String) -> some View {
        Text(s).font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .glassEffect(.regular, in: .rect(cornerRadius: 18)).padding(30)
            .allowsHitTesting(false).transition(.opacity)
    }

    // MARK: 동작

    private func set(_ it: RemoteItem, _ e: BoxEdit) { marks.set([it], in: place, e, phone: phone, library: library) }

    private func run(_ f: @escaping () async -> Void) {
        guard !busy else { return }
        busy = true
        Task { await f(); busy = false }
    }

    private func flash(_ s: String) {
        withAnimation { notice = s }
        Task { try? await Task.sleep(for: .seconds(2)); withAnimation { if notice == s { notice = nil } } }
    }

    /// 양옆 사진을 미리 받아 둔다 (동영상은 용량이 커서 볼 때만)
    private func prefetch() {
        let i = index
        for j in [i + 1, i - 1, i + 2] where items.indices.contains(j) {
            let n = items[j]
            if n.kind == .image, RemoteFetch.cached(n) == nil { Task { _ = try? await RemoteFetch.data(place.server, n) } }
        }
    }

    private func move() {
        guard let c = current else { return }
        run {
            if let e = await onMove(c) { flash(e); return }
            let i = index
            base?.removeAll { $0.id == c.id }
            withAnimation { items.removeAll { $0.id == c.id } }
            if items.isEmpty { if !ratingMode { dismiss() } } else { position = items[min(i, items.count - 1)].id }
        }
    }

    private func step(_ d: Int) {
        let t = index + d
        guard items.indices.contains(t) else { return }
        withAnimation(.easeInOut(duration: 0.35)) { position = items[t].id }
    }

    private func rate(_ n: Int) {
        guard let c = current else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        set(c, BoxEdit(rating: n))
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard ratingMode, position == c.id else { return }
            if index < items.count - 1 { step(1) } else { say("마지막 항목이에요") }
        }
    }

    private func say(_ s: String) {
        rmNotice = s
        Task { try? await Task.sleep(for: .seconds(2)); if rmNotice == s { rmNotice = nil } }
    }

    private func startRating() {
        guard !ratingMode else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        base = items
        var p = ViewPrefs(); p.filter.ratings = [0]     // 처음엔 별점 없는 것만
        filter = p
        applyFilter(entering: true)
    }

    private func endRating() {
        guard let b = base else { return }
        let id = position
        base = nil; rmNotice = nil
        items = b
        position = b.contains { $0.id == id } ? id : b.first?.id
        if b.isEmpty { dismiss() }
    }

    private func applyFilter(entering: Bool = false) {
        guard let b = base else { return }
        let at = b.firstIndex { $0.id == position } ?? 0, cur = position
        // 보던 항목은 갑자기 빠지지 않게 남긴다
        let list = b.enumerated().filter { BoxFilter.match($0.element, marks.mark(place, $0.element.name), filter.filter) || (!entering && $0.element.id == cur) }
        items = list.map(\.element)
        position = (list.first { $0.offset >= at } ?? list.last)?.element.id
        if list.isEmpty { say("조건에 맞는 항목이 없어요") }
    }
}

/// 아래 작은 그림 줄
private struct BoxStrip: View {
    let items: [RemoteItem]
    let server: ServerConfig
    @Binding var position: Data?

    var body: some View {
        GeometryReader { g in
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 2) {
                        ForEach(items) { it in
                            let cur = it.id == position
                            BoxStripThumb(item: it, server: server)
                                .frame(width: cur ? 48 : 30, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: cur ? 4 : 2))
                                .padding(.horizontal, cur ? 6 : 0)
                                .id(it.id)
                                .onTapGesture { position = it.id }
                        }
                    }
                    .padding(.horizontal, g.size.width / 2)
                }
                .scrollIndicators(.hidden)
                .onAppear { if let position { proxy.scrollTo(position, anchor: .center) } }
                .onChange(of: position) { _, p in if let p { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(p, anchor: .center) } } }
            }
        }
        .frame(height: 44)
        .animation(.easeOut(duration: 0.2), value: position)
    }
}

private struct BoxStripThumb: View {
    let item: RemoteItem
    let server: ServerConfig
    @State private var image: UIImage?
    var body: some View {
        Color(.secondarySystemBackground)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .task { if image == nil { image = await BoxThumbLoader.load(item, server: server) } }
    }
}

/// 메모·정보
struct BoxInfoSheet: View {
    let item: RemoteItem
    let place: BoxPlace
    let phone: [String: [String]]
    let char: String?
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var caption = ""
    @State private var original = ""
    @State private var pixels: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("메모") { TextField("메모 추가", text: $caption, axis: .vertical).lineLimit(3...12) }
                Section("정보") {
                    if let d = BackupName.date(item.name) { LabeledContent("날짜", value: d.formatted(date: .long, time: .shortened)) }
                    if let char, !char.isEmpty { LabeledContent("캐릭터", value: char) }
                    LabeledContent("파일", value: item.name)
                    LabeledContent("형식", value: BoxFilter.label(item))
                    if let pixels { LabeledContent("해상도", value: pixels) }
                    LabeledContent("용량", value: formatSize(item.size))
                    LabeledContent("아이폰", value: BackupName.hash(item.name).map { phone[$0] != nil } == true ? "아이폰에도 있음" : "외장하드에만 있음")
                }
            }
            .navigationTitle("정보")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        BoxMarks.shared.set([item], in: place, BoxEdit(caption: caption.trimmingCharacters(in: .whitespacesAndNewlines)), phone: phone, library: library)
                        dismiss()
                    }
                    .disabled(caption == original)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task {
            original = BoxMarks.shared.mark(place, item.name).caption
            caption = original
            guard item.kind == .image, let d = try? await RemoteFetch.data(place.server, item), let s = CGImageSourceCreateWithData(d as CFData, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any], let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return }
            pixels = "\(w) × \(h)"
        }
    }
}
