import SwiftUI
import Photos
import AVKit

struct AssetViewer: View {
    @State private var assets: PHFetchResult<PHAsset>
    private let start: Int
    @State private var position: Int?
    @State private var showChrome = true
    @State private var favoriteOverrides: [String: Bool] = [:]
    @Environment(\.dismiss) private var dismiss

    init(assets: PHFetchResult<PHAsset>, start: Int) {
        _assets = State(initialValue: assets)
        self.start = start
        _position = State(initialValue: start)
    }

    private var current: PHAsset? {
        guard let position, position < assets.count else { return nil }
        return assets.object(at: position)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(0..<assets.count, id: \.self) { i in
                        AssetPage(
                            asset: assets.object(at: i),
                            isCurrent: position == i,
                            onTap: { withAnimation { showChrome.toggle() } }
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
            .onAppear { proxy.scrollTo(start) }
        }
        .background(.black)
        .ignoresSafeArea()
        .statusBarHidden(!showChrome)
        .overlay(alignment: .top) {
            if showChrome { topBar }
        }
        .overlay(alignment: .bottom) {
            if showChrome { bottomBar }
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
        HStack {
            if let asset = current {
                let fav = favoriteOverrides[asset.localIdentifier] ?? asset.isFavorite
                Button { toggleFavorite(asset, to: !fav) } label: {
                    Image(systemName: fav ? "heart.fill" : "heart")
                        .font(.title2)
                        .foregroundStyle(fav ? .pink : .primary)
                        .padding(12)
                }
                .buttonStyle(.glass)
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
    let onTap: () -> Void

    var body: some View {
        if asset.mediaType == .video {
            VideoPage(asset: asset, isCurrent: isCurrent)
        } else {
            PhotoPage(asset: asset, isCurrent: isCurrent, onTap: onTap)
        }
    }
}

struct PhotoPage: View {
    let asset: PHAsset
    let isCurrent: Bool
    let onTap: () -> Void
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        ZoomableImage(image: image, resetZoom: !isCurrent, onTap: onTap)
            .onAppear(perform: load)
            .onDisappear {
                if let requestID { PHImageManager.default().cancelImageRequest(requestID) }
            }
    }

    private func load() {
        guard image == nil else { return }
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        let side = 3000.0
        requestID = PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: side, height: side),
            contentMode: .aspectFit,
            options: options
        ) { img, _ in
            if let img { image = img }
        }
    }
}

struct VideoPage: View {
    let asset: PHAsset
    let isCurrent: Bool
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            } else {
                ProgressView().tint(.white)
            }
        }
        .task(id: asset.localIdentifier) {
            guard player == nil else { return }
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            let item: AVPlayerItem? = await withCheckedContinuation { cont in
                PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                    cont.resume(returning: item)
                }
            }
            if let item {
                let p = AVPlayer(playerItem: item)
                player = p
                if isCurrent { p.play() }
            }
        }
        .onChange(of: isCurrent) { _, cur in
            if cur { player?.play() } else { player?.pause() }
        }
        .onDisappear { player?.pause() }
    }
}
