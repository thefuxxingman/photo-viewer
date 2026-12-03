import SwiftUI
import Photos

struct AlbumRoute: Hashable {
    let id: String
    let title: String
}

struct AlbumsScreen: View {
    @EnvironmentObject private var library: PhotoLibrary
    @State private var showNew = false
    @State private var name = ""
    @State private var renaming: PHAssetCollection?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 20) {
                ForEach(library.albums, id: \.localIdentifier) { album in
                    NavigationLink(value: AlbumRoute(id: album.localIdentifier, title: album.localizedTitle ?? "")) {
                        AlbumCell(album: album)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("이름 변경", systemImage: "pencil") {
                            name = album.localizedTitle ?? ""
                            renaming = album
                        }
                        Button("앨범 삭제", systemImage: "trash", role: .destructive) {
                            Task { await library.deleteAlbum(album) }
                        }
                    }
                }
            }
            .padding()
        }
        .overlay {
            if library.albums.isEmpty {
                ContentUnavailableView("앨범 없음", systemImage: "rectangle.stack",
                                       description: Text("오른쪽 위 ＋로 앨범을 만드세요."))
            }
        }
        .navigationTitle("앨범")
        .toolbar {
            Button { name = ""; showNew = true } label: { Image(systemName: "plus") }
        }
        .navigationDestination(for: AlbumRoute.self) { r in
            GridContent(title: r.title, source: .album(r.id))
        }
        .alert("새 앨범", isPresented: $showNew) {
            TextField("이름", text: $name)
            Button("만들기") {
                let n = name
                Task { _ = await library.createAlbum(n) }
            }
            Button("취소", role: .cancel) {}
        }
        .alert("이름 변경", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("이름", text: $name)
            Button("변경") {
                if let album = renaming {
                    let n = name
                    Task { await library.renameAlbum(album, n) }
                }
            }
            Button("취소", role: .cancel) {}
        }
    }
}

struct AlbumCell: View {
    let album: PHAssetCollection
    var compact = false
    @EnvironmentObject private var library: PhotoLibrary
    @State private var cover: PHAsset?
    @State private var count = 0

    var body: some View {
        let thumb = Group {
            if let cover {
                Thumbnail(asset: cover).id(cover.localIdentifier)
            } else {
                Color(.secondarySystemBackground)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { Image(systemName: "photo.on.rectangle").foregroundStyle(.secondary) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: compact ? 8 : 12))

        Group {
            if compact {
                HStack(spacing: 12) {
                    thumb.frame(width: 56, height: 56)
                    VStack(alignment: .leading) {
                        Text(album.localizedTitle ?? "").font(.body)
                        Text("\(count)개").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    thumb
                    Text(album.localizedTitle ?? "").font(.subheadline.bold()).lineLimit(1)
                    Text("\(count)개").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: library.version) {
            let o = PHFetchOptions()
            o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let r = PHAsset.fetchAssets(in: album, options: o)
            count = r.count
            cover = r.firstObject
        }
    }
}

struct AlbumPicker: View {
    let title: String
    let excluding: String?
    let onPick: (PHAssetCollection) -> Void

    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var showNew = false
    @State private var name = ""

    var body: some View {
        NavigationStack {
            List {
                Button { name = ""; showNew = true } label: {
                    Label("새 앨범", systemImage: "plus")
                }
                ForEach(library.albums.filter { $0.localIdentifier != excluding && $0.canPerform(.addContent) },
                        id: \.localIdentifier) { album in
                    Button {
                        onPick(album)
                        dismiss()
                    } label: {
                        AlbumCell(album: album, compact: true)
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
            }
            .alert("새 앨범", isPresented: $showNew) {
                TextField("이름", text: $name)
                Button("만들기") {
                    let n = name
                    Task {
                        if let album = await library.createAlbum(n) {
                            onPick(album)
                            dismiss()
                        }
                    }
                }
                Button("취소", role: .cancel) {}
            }
        }
    }
}
