import SwiftUI
import Photos
import AVKit

struct AssetViewer: View {
    let assets: AssetList
    let start: Int
    let ns: Namespace.ID

    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var position: Int?
    @State private var showChrome = true
    @State private var zoomed = false
    @State private var showInfo = false
    @State private var favoriteOverrides: [String: Bool] = [:]

    init(assets: AssetList, start: Int, ns: Namespace.ID) {
        self.assets = assets
        self.start = start
        self.ns = ns
        _position = State(initialValue: start)
    }

    private var current: PHAsset? {
        guard let position, position >= 0, position < assets.count else { return nil }
        return assets[position]
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(0..<assets.count, id: \.self) { i in
                        AssetPage(
                            asset: assets[i],
                            isCurrent: position == i,
                            showChrome: showChrome,
                            onTap: { withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() } },
                            onZoom: { z in if position == i { zoomed = z } }
                        )
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(i)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $position)
            .scrollIndicators(.hidden)
            .scrollDisabled(zoomed)
            .onAppear { proxy.scrollTo(start) }
        }
        .background(.black)
        .ignoresSafeArea()
        .statusBarHidden(!showChrome)
        .overlay(alignment: .top) { if showChrome { topBar } }
        .overlay(alignment: .bottom) { if showChrome { bottomBar } }
        .onChange(of: position) { zoomed = false }
        .navigationTransition(.zoom(sourceID: current?.localIdentifier ?? "", in: ns))
        .interactiveDismissDisabled(zoomed)
        .sheet(isPresented: $showInfo) {
            if let current { InfoSheet(asset: current) }
        }
    }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.title3.bold()).padding(10)
            }
            .buttonStyle(.glass)
            Spacer()
            if let date = current?.creationDate {
                Text(date.formatted(date: .abbreviated, time: .shortened))
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .shadow(radius: 3)
            }
            Spacer()
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal)
    }

    private var bottomBar: some View {
        VStack(spacing: 12) {
            if let asset = current, let caption = library.captions[asset.localIdentifier] {
                Text(caption)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .shadow(radius: 3)
                    .padding(.horizontal, 24)
                    .onTapGesture { showInfo = true }
            }
            if let asset = current {
                let fav = favoriteOverrides[asset.localIdentifier] ?? asset.isFavorite
                HStack(spacing: 20) {
                    Button { toggleFavorite(asset, to: !fav) } label: {
                        Image(systemName: fav ? "heart.fill" : "heart")
                            .font(.title2)
                            .foregroundStyle(fav ? .pink : .primary)
                            .padding(12)
                    }
                    .buttonStyle(.glass)
                    Button { showInfo = true } label: {
                        Image(systemName: "info.circle").font(.title2).padding(12)
                    }
                    .buttonStyle(.glass)
                }
            }
        }
        .padding(.bottom, 24)
    }

    private func toggleFavorite(_ asset: PHAsset, to value: Bool) {
        let id = asset.localIdentifier
        favoriteOverrides[id] = value
        PhotoLibrary.setFavorite(asset, value) { ok in
            if !ok { favoriteOverrides[id] = !value }
        }
    }
}

struct AssetPage: View {
    let asset: PHAsset
    let isCurrent: Bool
    let showChrome: Bool
    let onTap: () -> Void
    let onZoom: (Bool) -> Void

    var body: some View {
        if asset.mediaType == .video {
            VideoPage(asset: asset, isCurrent: isCurrent, showChrome: showChrome, onTap: onTap)
        } else {
            PhotoPage(asset: asset, isCurrent: isCurrent, onTap: onTap, onZoom: onZoom)
        }
    }
}

struct PhotoPage: View {
    let asset: PHAsset
    let isCurrent: Bool
    let onTap: () -> Void
    let onZoom: (Bool) -> Void
    @State private var image: UIImage?
    @State private var animatedData: NSData?
    @State private var requestID: PHImageRequestID?

    private var isAnimated: Bool { asset.playbackStyle == .imageAnimated }

    var body: some View {
        ZoomableImage(image: image, animatedData: animatedData, playing: isCurrent,
                      resetZoom: !isCurrent, onTap: onTap, onZoomChange: onZoom)
            .onAppear(perform: load)
            .onDisappear {
                if let requestID { PHImageManager.default().cancelImageRequest(requestID) }
            }
    }

    private func load() {
        guard image == nil else { return }
        if isAnimated {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .original
            requestID = PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                guard let data else { return }
                image = UIImage(data: data)
                animatedData = data as NSData
            }
        } else {
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.isNetworkAccessAllowed = true
            requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 3000, height: 3000),
                contentMode: .aspectFit,
                options: options
            ) { img, _ in
                if let img { image = img }
            }
        }
    }
}

struct InfoSheet: View {
    let asset: PHAsset
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var caption = ""
    @State private var original = ""
    @State private var filename = ""
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                Section("메모") {
                    TextField("메모 추가", text: $caption, axis: .vertical)
                        .lineLimit(3...12)
                }
                Section("정보") {
                    if let d = asset.creationDate {
                        LabeledContent("날짜", value: d.formatted(date: .long, time: .shortened))
                    }
                    if !filename.isEmpty { LabeledContent("파일", value: filename) }
                    LabeledContent("크기", value: "\(asset.pixelWidth) × \(asset.pixelHeight)")
                    if asset.mediaType == .video {
                        LabeledContent("길이", value: Duration.seconds(asset.duration).formatted(.time(pattern: .minuteSecond)))
                    }
                }
            }
            .navigationTitle("정보")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") { save() }.disabled(saving || caption == original)
                }
            }
            .alert("메모를 저장하지 못했어요", isPresented: $failed) { Button("확인") {} }
        }
        .presentationDetents([.medium, .large])
        .task {
            let m = asset.extendedMetadata
            caption = m.caption ?? ""
            original = caption
            filename = m.originalFilename ?? ""
        }
    }

    private func save() {
        saving = true
        Task {
            if await library.setCaption(asset, caption) { dismiss() } else { failed = true }
            saving = false
        }
    }
}
