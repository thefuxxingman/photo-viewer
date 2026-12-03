import SwiftUI
import Photos

struct SelectedIndex: Identifiable {
    let id: Int
}

struct GridScreen: View {
    let title: String
    let assets: PHFetchResult<PHAsset>
    @State private var selected: SelectedIndex?

    private let columns = [GridItem(.adaptive(minimum: 90), spacing: 2)]

    var body: some View {
        NavigationStack {
            Group {
                if assets.count == 0 {
                    ContentUnavailableView("항목 없음", systemImage: "photo")
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 2) {
                            ForEach(0..<assets.count, id: \.self) { i in
                                let asset = assets.object(at: i)
                                Thumbnail(asset: asset)
                                    .id(asset.localIdentifier)
                                    .contentShape(Rectangle())
                                    .onTapGesture { selected = SelectedIndex(id: i) }
                            }
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationSubtitle("\(assets.count)개")
        }
        .fullScreenCover(item: $selected) { sel in
            AssetViewer(assets: assets, start: sel.id)
        }
    }
}

struct Thumbnail: View {
    let asset: PHAsset
    @EnvironmentObject private var library: PhotoLibrary
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if asset.mediaType == .video {
                    Text(Duration.seconds(asset.duration).formatted(.time(pattern: .minuteSecond)))
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(4)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if asset.isFavorite {
                    Image(systemName: "heart.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(4)
                }
            }
            .onAppear(perform: load)
            .onDisappear {
                if let requestID { library.imageManager.cancelImageRequest(requestID) }
            }
    }

    private func load() {
        guard image == nil else { return }
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        requestID = library.imageManager.requestImage(
            for: asset,
            targetSize: CGSize(width: 300, height: 300),
            contentMode: .aspectFill,
            options: options
        ) { img, _ in
            if let img { image = img }
        }
    }
}
