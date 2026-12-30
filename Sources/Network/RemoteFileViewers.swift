import SwiftUI
import UIKit
import PDFKit
import Photos
import ImageIO

// MARK: - FTP 파일 받아오기

enum RemoteFetch {
    /// 받은 파일 잠깐 기억 (사진 넘겨 보다 돌아올 때 다시 받지 않게). 메모리가 모자라면 iOS가 알아서 비운다
    private static let cache: NSCache<NSData, NSData> = {
        let c = NSCache<NSData, NSData>()
        c.totalCostLimit = 200 * 1024 * 1024
        return c
    }()

    /// limit: 이만큼만 받고 멈춤 (아주 큰 텍스트용)
    static func data(_ server: ServerConfig, _ item: RemoteItem, limit: Int? = nil) async throws -> Data {
        let key = item.pathData as NSData
        if limit == nil, let d = cache.object(forKey: key) { return d as Data }
        let d = try await runBlocking { () -> Data in
            var out = Data()
            if let s = item.size, s > 0, s < 512 * 1024 * 1024 { out.reserveCapacity(Int(min(s, Int64(limit ?? Int.max)))) }
            try FTPPool.shared.with(server) { ftp in
                _ = try ftp.retrieve(item.pathData, offset: 0) { chunk in
                    out.append(chunk.baseAddress!, count: chunk.count)
                    if let limit, out.count >= limit { return false }
                    return true
                }
            }
            if let limit, out.count > limit { out = out.prefix(limit) }
            return out
        }
        if limit == nil { cache.setObject(d as NSData, forKey: key, cost: d.count) }
        return d
    }

    static func cached(_ item: RemoteItem) -> Data? { cache.object(forKey: item.pathData as NSData) as Data? }
    static func forget(_ item: RemoteItem) { cache.removeObject(forKey: item.pathData as NSData) }
}

/// 위쪽 닫기 줄 (사진·텍스트·PDF 공용)
private struct ViewerTopBar<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var dark = false
    /// 닫기 전에 확인할 게 있으면 (고친 내용이 저장 안 됨 등)
    var onClose: (() -> Void)? = nil
    @ViewBuilder var trailing: () -> Trailing
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 8) {
            Button { if let onClose { onClose() } else { dismiss() } } label: {
                Image(systemName: "xmark").font(.headline)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                if let subtitle { Text(subtitle).font(.caption2.monospacedDigit()).opacity(0.65) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .padding(.horizontal, 8)
        .foregroundStyle(dark ? Color.white : Color.primary)
    }
}

// MARK: - 사진

/// FTP 사진 보기: 좌우로 같은 폴더 사진 넘기기, 두 손가락 확대, 움직이는 GIF·WEBP 재생, 사진 앱에 저장
struct RemoteImageViewer: View {
    let items: [RemoteItem]
    let start: RemoteItem
    let server: ServerConfig
    @State private var current: RemoteItem?
    @State private var chrome = true
    @State private var zoomed = false
    @State private var toast: String?
    @State private var saving = false
    @State private var dragY: CGFloat = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let cur = current ?? start
        let idx = items.firstIndex(of: cur) ?? 0
        ZStack {
            Color.black.opacity(1 - min(0.6, Double(dragY) / 400)).ignoresSafeArea()
            TabView(selection: Binding(get: { current ?? start }, set: { current = $0 })) {
                ForEach(items) { it in
                    RemoteImagePage(item: it, server: server, isCurrent: it == cur,
                                    onTap: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } },
                                    onZoom: { zoomed = $0 })
                        .tag(it)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .offset(y: dragY)
            .simultaneousGesture(
                // 확대하지 않았을 때 아래로 쓸어 닫기
                DragGesture(minimumDistance: 20)
                    .onChanged { v in
                        guard !zoomed, v.translation.height > 0, abs(v.translation.height) > abs(v.translation.width) * 1.4 else { return }
                        dragY = v.translation.height
                    }
                    .onEnded { _ in
                        if dragY > 120 { dismiss() } else { withAnimation(.snappy) { dragY = 0 } }
                    }
            )

            if chrome {
                VStack {
                    ViewerTopBar(title: cur.name, subtitle: "\(idx + 1) / \(items.count)", dark: true) {
                        Button { save(cur) } label: {
                            Group {
                                if saving { ProgressView().tint(.white) } else { Image(systemName: "square.and.arrow.down").font(.title3) }
                            }
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .disabled(saving)
                    }
                    .padding(.top, 4)
                    .background(LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
                    Spacer()
                }
                .transition(.opacity)
            }

            if let toast {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.black.opacity(0.7), in: .capsule)
                    .foregroundStyle(.white)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .statusBarHidden(!chrome)
        .onAppear { current = start }
        .onChange(of: current) { _, c in prefetch(around: c ?? start) }
    }

    private func prefetch(around it: RemoteItem) {
        guard let i = items.firstIndex(of: it) else { return }
        for j in [i + 1, i - 1] where items.indices.contains(j) {
            let n = items[j]
            if RemoteFetch.cached(n) == nil { Task { _ = try? await RemoteFetch.data(server, n) } }
        }
    }

    /// 원본 파일 그대로 사진 앱에 저장 (GIF·WEBP도 움직이는 그대로)
    private func save(_ it: RemoteItem) {
        saving = true
        Task {
            do {
                let data = try await RemoteFetch.data(server, it)
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    let opt = PHAssetResourceCreationOptions()
                    opt.originalFilename = it.name
                    req.addResource(with: .photo, data: data, options: opt)
                }
                show("사진 앱에 저장했어요")
            } catch {
                show("저장 실패: \(error.localizedDescription)")
            }
            saving = false
        }
    }

    private func show(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { withAnimation { if toast == s { toast = nil } } }
    }
}

struct RemoteImagePage: View {
    let item: RemoteItem
    let server: ServerConfig
    let isCurrent: Bool
    var onTap: () -> Void
    var onZoom: (Bool) -> Void
    /// 원본을 받는 동안 보여 줄 작은 그림
    var placeholder: UIImage? = nil
    var speed: Double = 1
    var onStats: ((Double, Double, Int, AnimDiag) -> Void)? = nil
    @State private var image: UIImage?
    @State private var anim: NSData?
    @State private var error: String?

    var body: some View {
        ZStack {
            if let shown = image ?? (error == nil ? placeholder : nil) {
                ZoomableImage(image: shown, animatedData: anim, playing: isCurrent && anim != nil,
                              resetZoom: !isCurrent, onTap: onTap, onZoomChange: { if isCurrent { onZoom($0) } }, speed: speed, onStats: onStats)
                if image == nil { ProgressView().tint(.white).padding(10).background(.black.opacity(0.35), in: .circle) }
            } else if let error {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").font(.title)
                    Text(error).font(.footnote).multilineTextAlignment(.center)
                }
                .foregroundStyle(.white.opacity(0.8)).padding()
            } else {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(formatSize(item.size)).font(.caption).foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { onTap() }
            }
        }
        .task(id: item) {
            guard image == nil else { return }
            do {
                let d = try await RemoteFetch.data(server, item)
                let decoded = await Task.detached(priority: .userInitiated) { () -> (UIImage?, Bool) in
                    guard let src = CGImageSourceCreateWithData(d as CFData, nil) else { return (UIImage(data: d), false) }
                    let frames = CGImageSourceGetCount(src)
                    // 큰 사진은 화면에 맞는 크기로 줄여서 (메모리 절약). 확대해도 충분한 해상도
                    let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                 kCGImageSourceCreateThumbnailWithTransform: true,
                                                 kCGImageSourceThumbnailMaxPixelSize: 4096]
                    let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                    return (cg.map { UIImage(cgImage: $0) } ?? UIImage(data: d), frames > 1)
                }.value
                if let img = decoded.0 {
                    image = img
                    if decoded.1 { anim = d as NSData }
                } else {
                    error = "이 사진을 열 수 없어요"
                }
            } catch {
                self.error = "받아오기 실패: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 텍스트

/// 텍스트 보기: 한국어 옛 인코딩(CP949)도 자동으로, 글씨 크기, 찾기
struct RemoteTextViewer: View {
    let item: RemoteItem
    let server: ServerConfig
    var startEditing = false
    @AppStorage("ftpTextFont") private var fontSize = 15.0
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var engine: PlayerEngine
    @State private var text: String?
    @State private var original: Data?
    @State private var format: TextDecoding.Format = .utf8
    @State private var crlf = false
    @State private var truncated = false
    @State private var error: String?
    @State private var findTick = 0
    // 편집
    @State private var editing = false
    @State private var draft = ""
    @State private var saving = false
    @State private var notice: String?
    @State private var askDiscard = false
    @State private var askUTF8 = false
    private static let limit = 5 * 1024 * 1024

    private var dirty: Bool { editing && draft != (text ?? "") }

    var body: some View {
        VStack(spacing: 0) {
            ViewerTopBar(title: item.name, subtitle: subtitleLine, onClose: { dirty ? (askDiscard = true) : dismiss() }) {
                HStack(spacing: 0) {
                    Button { findTick += 1 } label: { icon("magnifyingglass") }
                    if editing {
                        Button { if dirty { askDiscard = true } else { editing = false } } label: { Text("취소").padding(.horizontal, 6).frame(height: 44) }
                        Button { save(format) } label: {
                            Group { if saving { ProgressView() } else { Text("저장").bold() } }
                                .padding(.horizontal, 6).frame(height: 44)
                        }
                        .disabled(!dirty || saving)
                    } else {
                        // 글자가 깨져 보이면 글자 방식을 직접 고른다 (저장도 그 방식으로)
                        if original != nil {
                            Menu {
                                Picker("글자 방식", selection: Binding(get: { format }, set: { reinterpret($0) })) {
                                    ForEach(TextDecoding.Format.allCases, id: \.self) { f in Text(TextDecoding.name(f)).tag(f) }
                                }
                            } label: { icon("character.textbox") }
                        }
                        Button { fontSize = max(10, fontSize - 1) } label: { icon("textformat.size.smaller") }
                        Button { fontSize = min(32, fontSize + 1) } label: { icon("textformat.size.larger") }
                        if text != nil && !truncated {
                            Button { draft = text ?? ""; editing = true } label: { icon("square.and.pencil") }
                        }
                    }
                }
            }
            Divider()
            if let notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 4).background(.quaternary)
            }
            if let text {
                if truncated {
                    Text("파일이 커서 앞 5MB만 보여요 (고칠 수 없어요)").font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 4).background(.quaternary)
                }
                FTPTextView(text: editing ? $draft : .constant(text), editable: editing, fontSize: fontSize, findTick: findTick)
            } else if let error {
                Spacer()
                Text(error).foregroundStyle(.secondary).padding()
                Spacer()
            } else {
                Spacer(); ProgressView(); Spacer()
            }
        }
        .interactiveDismissDisabled(dirty)
        .confirmationDialog("고친 내용을 저장하지 않았어요", isPresented: $askDiscard, titleVisibility: .visible) {
            Button("저장하지 않고 버리기", role: .destructive) { draft = text ?? ""; editing = false }
            Button("계속 고치기", role: .cancel) {}
        }
        .alert("\(TextDecoding.name(format))로 담을 수 없는 글자가 있어요", isPresented: $askUTF8) {
            Button("UTF-8로 바꿔 저장") { save(.utf8) }
            Button("취소", role: .cancel) {}
        } message: {
            Text("이모지 같은 글자는 원래 방식(\(TextDecoding.name(format)))으로 저장할 수 없어요. UTF-8로 바꾸면 대부분의 앱에서 그대로 열려요.")
        }
        .task {
            do {
                let d = try await RemoteFetch.data(server, item, limit: Self.limit)
                truncated = (item.size ?? 0) > Int64(Self.limit)
                original = d
                let fmt = await Task.detached { TextDecoding.detect(d) }.value
                format = fmt
                let t = await Task.detached { TextDecoding.decode(d, as: fmt) }.value
                crlf = t.contains("\r\n")
                text = t
                if startEditing && !truncated { draft = t; editing = true }
            } catch {
                self.error = "받아오기 실패: \(error.localizedDescription)"
            }
        }
    }

    private func reinterpret(_ f: TextDecoding.Format) {
        guard let d = original else { return }
        format = f
        let t = TextDecoding.decode(d, as: f)
        crlf = t.contains("\r\n")
        text = t
    }

    private var subtitleLine: String {
        var s = formatSize(item.size)
        if text != nil { s += " · \(TextDecoding.name(format))" + (crlf ? " · CRLF" : "") }
        if editing { s += " · 고치는 중" }
        return s
    }

    /// 저장: 처음 한 번은 원본을 .photoviewer 폴더에 백업해 두고, 원래 글자 방식·줄바꿈 그대로 덮어쓴다
    private func save(_ fmt: TextDecoding.Format) {
        var out = draft.replacingOccurrences(of: "\r\n", with: "\n")
        if crlf { out = out.replacingOccurrences(of: "\n", with: "\r\n") }
        guard let data = TextDecoding.encode(out, as: fmt) else { askUTF8 = true; return }
        guard let orig = original else { return }
        saving = true
        let s = server, it = item
        Task {
            do {
                try await runBlocking {
                    try FTPPool.shared.with(s) { c in
                        if let rp = LoudnessStore.remotePaths(it.pathData) {
                            var bak = rp.file
                            bak.removeLast(5)   // ".loud" 대신 ".bak"
                            bak.append(contentsOf: Array(".bak".utf8))
                            if ((try? c.size(bak)) ?? nil) == nil {
                                try? c.makeDir(rp.dir)
                                try? c.store(bak, data: orig)
                            }
                        }
                        try c.store(it.pathData, data: data)
                    }
                }
                RemoteFetch.forget(it)
                original = data
                format = fmt
                text = draft
                editing = false
                notice = "저장했어요 · 처음 원본은 .photoviewer 폴더에 \(it.name).bak 으로 남아 있어요"
                // 지금 재생 중인 곡에 붙은 자막이면 바로 다시 읽기
                if engine.subtitleFile?.pathData == it.pathData { engine.loadSubtitle(it) }
            } catch {
                notice = "저장 실패: \(error.localizedDescription)"
            }
            saving = false
        }
    }

    private func icon(_ n: String) -> some View {
        Image(systemName: n).font(.body.weight(.semibold))
            .frame(width: 40, height: 44).contentShape(Rectangle())
    }
}

/// 글 상자 (긴 글도 가볍게, 길게 눌러 선택·복사, iOS 기본 찾기 막대). 편집 모드면 고칠 수 있음
private struct FTPTextView: UIViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let fontSize: Double
    let findTick: Int

    final class Coordinator: NSObject, UITextViewDelegate {
        var lastFind = 0
        var lastText = ""
        var onChange: ((String) -> Void)?
        func textViewDidChange(_ v: UITextView) {
            lastText = v.text
            onChange?(v.text)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let v = UITextView()
        v.isEditable = false
        v.isSelectable = true
        v.isFindInteractionEnabled = true
        v.alwaysBounceVertical = true
        v.autocorrectionType = .no
        v.autocapitalizationType = .none
        v.smartQuotesType = .no
        v.smartDashesType = .no
        v.keyboardDismissMode = .interactive
        v.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 40, right: 10)
        v.backgroundColor = .systemBackground
        v.delegate = context.coordinator
        return v
    }

    func updateUIView(_ v: UITextView, context: Context) {
        context.coordinator.onChange = { t in text = t }
        if context.coordinator.lastText != text {
            context.coordinator.lastText = text
            v.text = text
        }
        if v.isEditable != editable {
            v.isEditable = editable
            if editable { v.becomeFirstResponder() } else { v.resignFirstResponder() }
        }
        let f = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        if v.font != f { v.font = f }
        if findTick != context.coordinator.lastFind {
            context.coordinator.lastFind = findTick
            v.findInteraction?.presentFindNavigator(showingReplace: editable)
        }
    }
}

// MARK: - PDF

struct RemotePDFViewer: View {
    let item: RemoteItem
    let server: ServerConfig
    @State private var doc: PDFDocument?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            ViewerTopBar(title: item.name, subtitle: formatSize(item.size)) { EmptyView() }
            Divider()
            if let doc {
                PDFKitView(document: doc).ignoresSafeArea(edges: .bottom)
            } else if let error {
                Spacer(); Text(error).foregroundStyle(.secondary).padding(); Spacer()
            } else {
                Spacer(); ProgressView(); Spacer()
            }
        }
        .task {
            do {
                let d = try await RemoteFetch.data(server, item)
                if let doc = PDFDocument(data: d) { self.doc = doc } else { error = "이 PDF를 열 수 없어요" }
            } catch {
                self.error = "받아오기 실패: \(error.localizedDescription)"
            }
        }
    }
}

private struct PDFKitView: UIViewRepresentable {
    let document: PDFDocument
    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displayDirection = .vertical
        v.document = document
        return v
    }
    func updateUIView(_ v: PDFView, context: Context) {
        if v.document !== document { v.document = document }
    }
}
