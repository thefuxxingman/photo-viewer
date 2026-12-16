import SwiftUI
import Photos

struct AlbumRoute: Hashable {
    let id: String
    let title: String
}

/// 앨범 탭 표시 설정 (앱 안에서만 적용, 사진 앱 순서는 그대로)
enum AlbumPrefs {
    static func decode(_ s: String) -> [String] {
        (try? JSONDecoder().decode([String].self, from: Data(s.utf8))) ?? []
    }
    static func encode(_ a: [String]) -> String {
        String(data: (try? JSONEncoder().encode(a)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
    }
    static func ordered(_ albums: [PHAssetCollection], order: [String]) -> [PHAssetCollection] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return albums.enumerated().sorted {
            let ra = rank[$0.element.localIdentifier] ?? (order.count + $0.offset)
            let rb = rank[$1.element.localIdentifier] ?? (order.count + $1.offset)
            return ra < rb
        }.map(\.element)
    }
}

struct AlbumSettings: View {
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @AppStorage("albumOrder") private var orderJSON = "[]"
    @AppStorage("hiddenAlbums") private var hiddenJSON = "[]"
    @State private var items: [PHAssetCollection] = []
    @State private var hidden = Set<String>()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(items, id: \.localIdentifier) { album in
                        let id = album.localIdentifier
                        Button {
                            if hidden.contains(id) { hidden.remove(id) } else { hidden.insert(id) }
                        } label: {
                            HStack {
                                Image(systemName: hidden.contains(id) ? "circle" : "checkmark.circle.fill")
                                    .foregroundStyle(hidden.contains(id) ? Color.secondary : Color.accentColor)
                                    .font(.title3)
                                Text(album.localizedTitle ?? "")
                                    .foregroundStyle(hidden.contains(id) ? .secondary : .primary)
                            }
                        }
                    }
                    .onMove { items.move(fromOffsets: $0, toOffset: $1) }
                } footer: {
                    Text("체크한 앨범만 앨범 탭에 보여요. 오른쪽 손잡이를 끌어 순서를 바꿔요.")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("앨범 표시 설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") {
                        orderJSON = AlbumPrefs.encode(items.map(\.localIdentifier))
                        hiddenJSON = AlbumPrefs.encode(Array(hidden))
                        dismiss()
                    }
                }
            }
            .onAppear {
                items = AlbumPrefs.ordered(library.topAlbums, order: AlbumPrefs.decode(orderJSON))
                hidden = Set(AlbumPrefs.decode(hiddenJSON))
            }
        }
    }
}

struct AlbumsScreen: View {
    @EnvironmentObject private var library: PhotoLibrary
    @AppStorage("albumOrder") private var orderJSON = "[]"
    @AppStorage("hiddenAlbums") private var hiddenJSON = "[]"
    @State private var showSettings = false
    @State private var showNew = false
    @State private var name = ""
    @State private var renaming: PHAssetCollection?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 20) {
                ForEach(visibleAlbums, id: \.localIdentifier) { album in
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
            if visibleAlbums.isEmpty {
                ContentUnavailableView("앨범 없음", systemImage: "rectangle.stack",
                                       description: Text("오른쪽 위 ＋로 앨범을 만드세요."))
            }
        }
        .navigationTitle("앨범")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SidebarButton() }
            ToolbarItem(placement: .topBarLeading) { SectionJumpButton(to: .ftp) }
            ToolbarItem(placement: .topBarLeading) {
                // 최근 삭제된 항목은 사진 앱에서만 열 수 있어 사진 앱으로 보낸다
                Button {
                    if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
                } label: {
                    Image(systemName: "trash")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                Button { name = ""; showNew = true } label: { Image(systemName: "plus") }
            }
        }
        .sheet(isPresented: $showSettings) { AlbumSettings() }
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

extension AlbumsScreen {
    var visibleAlbums: [PHAssetCollection] {
        let hidden = Set(AlbumPrefs.decode(hiddenJSON))
        return AlbumPrefs.ordered(library.topAlbums, order: AlbumPrefs.decode(orderJSON))
            .filter { !hidden.contains($0.localIdentifier) }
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
                Thumbnail(asset: cover, showsBadges: false).id(cover.localIdentifier)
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
                    let subs = library.tree.children[album.localIdentifier]?.count ?? 0
                    Text(subs > 0 ? "\(count)개 · 하위 앨범 \(subs)개" : "\(count)개")
                        .font(.caption).foregroundStyle(.secondary)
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
    @State private var newParent: PHAssetCollection?
    @State private var name = ""
    @State private var expanded = Set<String>()

    private struct Row: Identifiable {
        let album: PHAssetCollection
        let depth: Int
        var id: String { album.localIdentifier }
    }

    /// 펼친 앨범의 하위 앨범까지 한 줄씩
    private var rows: [Row] {
        var out: [Row] = []
        func add(_ a: PHAssetCollection, _ d: Int) {
            out.append(Row(album: a, depth: d))
            if expanded.contains(a.localIdentifier) {
                for k in library.tree.children[a.localIdentifier] ?? [] { add(k, d + 1) }
            }
        }
        for a in library.topAlbums where a.canPerform(.addContent) { add(a, 0) }
        return out
    }

    private func pathTitle(_ id: String) -> String {
        library.tree.path(id).compactMap { PhotoLibrary.album($0)?.localizedTitle }.joined(separator: " › ")
    }

    private var recents: [PHAssetCollection] {
        Array(AlbumTree.recent().filter { $0 != excluding }.prefix(4).compactMap(PhotoLibrary.album))
    }

    var body: some View {
        NavigationStack {
            List {
                Button { name = ""; newParent = nil; showNew = true } label: {
                    Label("새 앨범", systemImage: "plus")
                }
                if !recents.isEmpty {
                    Section("최근 보낸 곳") {
                        ForEach(recents, id: \.localIdentifier) { a in
                            Button { pick(a) } label: {
                                Label(pathTitle(a.localIdentifier), systemImage: "clock.arrow.circlepath")
                            }
                            .tint(.primary)
                        }
                    }
                }
                Section("앨범") {
                    ForEach(rows) { row in
                        rowView(row)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
            }
            .onAppear {
                // 지금 보던 앨범의 위 앨범들은 펼쳐 둔다
                if let ex = excluding { expanded.formUnion(library.tree.ancestors(ex)); expanded.insert(ex) }
            }
            .alert(newParent == nil ? "새 앨범" : "'\(newParent?.localizedTitle ?? "")' 안에 새 하위 앨범",
                   isPresented: $showNew) {
                TextField("이름", text: $name)
                Button("만들고 넣기") { createAndPick() }
                Button("취소", role: .cancel) {}
            }
        }
    }

    private func rowView(_ row: Row) -> some View {
        let id = row.id
        let kids = library.tree.children[id] ?? []
        return HStack(spacing: 8) {
            Button { pick(row.album) } label: {
                AlbumCell(album: row.album, compact: true)
            }
            .buttonStyle(.plain)
            .disabled(id == excluding)
            .opacity(id == excluding ? 0.4 : 1)
            Button {
                name = ""; newParent = row.album; showNew = true
            } label: {
                Image(systemName: "plus.circle").foregroundStyle(.secondary)
                    .frame(minWidth: 32, minHeight: 40)
            }
            .buttonStyle(.plain)
            if !kids.isEmpty {
                Button {
                    withAnimation {
                        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text("\(kids.count)").font(.caption.weight(.semibold))
                        Image(systemName: expanded.contains(id) ? "chevron.down" : "chevron.right")
                    }
                    .foregroundStyle(Color.accentColor)
                    .frame(minWidth: 40, minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, CGFloat(row.depth) * 22)
    }

    private func createAndPick() {
        let n = name, parent = newParent
        Task {
            let made: PHAssetCollection?
            if let parent { made = await library.createSubAlbum(n, under: parent) }
            else { made = await library.createAlbum(n) }
            if let made { pick(made) }
        }
    }

    private func pick(_ a: PHAssetCollection) {
        onPick(a)
        dismiss()
    }
}
