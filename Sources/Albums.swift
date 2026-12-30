import SwiftUI
import Photos

struct AlbumRoute: Hashable {
    let id: String
    let title: String
}

struct FolderRoute: Hashable {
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
    static func ordered(_ items: [AlbumItem], order: [String]) -> [AlbumItem] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return items.enumerated().sorted {
            let ra = rank[$0.element.id] ?? (order.count + $0.offset)
            let rb = rank[$1.element.id] ?? (order.count + $1.offset)
            return ra < rb
        }.map(\.element)
    }
}

struct AlbumSettings: View {
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @AppStorage("albumOrder") private var orderJSON = "[]"
    @AppStorage("hiddenAlbums") private var hiddenJSON = "[]"
    @State private var items: [AlbumItem] = []
    @State private var hidden = Set<String>()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(items) { item in
                        let id = item.id
                        Button {
                            if hidden.contains(id) { hidden.remove(id) } else { hidden.insert(id) }
                        } label: {
                            HStack {
                                Image(systemName: hidden.contains(id) ? "circle" : "checkmark.circle.fill")
                                    .foregroundStyle(hidden.contains(id) ? Color.secondary : Color.accentColor)
                                    .font(.title3)
                                if case .folder = item { Image(systemName: "folder.fill").foregroundStyle(.yellow) }
                                Text(item.title)
                                    .foregroundStyle(hidden.contains(id) ? .secondary : .primary)
                            }
                        }
                    }
                    .onMove { items.move(fromOffsets: $0, toOffset: $1) }
                } footer: {
                    Text("체크한 앨범과 폴더만 앨범 탭에 보여요. 오른쪽 손잡이를 끌어 순서를 바꿔요.")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("앨범 표시 설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") {
                        orderJSON = AlbumPrefs.encode(items.map(\.id))
                        hiddenJSON = AlbumPrefs.encode(Array(hidden))
                        dismiss()
                    }
                }
            }
            .onAppear {
                items = AlbumPrefs.ordered(library.topItems, order: AlbumPrefs.decode(orderJSON))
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
    @State private var showBox = false
    @State private var name = ""
    #if targetEnvironment(simulator)
    @State private var demoIn = false
    #endif

    var body: some View {
        ScrollView {
            AlbumItemGrid(items: visibleItems)
        }
        .overlay {
            if visibleItems.isEmpty {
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
                Button { showBox = true } label: { Image(systemName: "archivebox") }.accessibilityLabel("백업함")
                Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                Button { name = ""; showNew = true } label: { Image(systemName: "plus") }
            }
        }
        .sheet(isPresented: $showSettings) { AlbumSettings() }
        .fullScreenCover(isPresented: $showBox) { BackupBoxScreen() }
        #if targetEnvironment(simulator)
        .onAppear { if ProcessInfo.processInfo.arguments.contains("demoBoxPop") { showBox = true } }
        #endif
        .navigationDestination(for: AlbumRoute.self) { r in
            GridContent(title: r.title, source: .album(r.id))
        }
        .navigationDestination(for: FolderRoute.self) { r in FolderScreen(route: r) }
        #if targetEnvironment(simulator)
        .navigationDestination(isPresented: $demoIn) {
            if ProcessInfo.processInfo.arguments.contains("demoChars"),
               let a = library.folders.first?.albums.first(where: { $0.localizedTitle == "이름표 있는 프리셋" }) {
                GridContent(title: a.localizedTitle ?? "", source: .album(a.localIdentifier))
            } else if let f = library.folders.first { FolderScreen(route: FolderRoute(id: f.id, title: f.title)) }
        }
        .onChange(of: library.folders.count, initial: true) { _, n in
            let args = ProcessInfo.processInfo.arguments
            if n > 0, args.contains("demoFolderIn") || args.contains("demoChars") { demoIn = true }
        }
        #endif
        .alert("새 앨범", isPresented: $showNew) {
            TextField("이름", text: $name)
            Button("만들기") {
                let n = name
                Task { _ = await library.createAlbum(n) }
            }
            Button("취소", role: .cancel) {}
        }
    }
}

extension AlbumsScreen {
    var visibleItems: [AlbumItem] {
        let hidden = Set(AlbumPrefs.decode(hiddenJSON))
        return AlbumPrefs.ordered(library.topItems, order: AlbumPrefs.decode(orderJSON))
            .filter { !hidden.contains($0.id) }
    }
}

/// 폴더 안 화면: 하위 폴더와 앨범을 사진 앱 순서대로
struct FolderScreen: View {
    let route: FolderRoute
    @EnvironmentObject private var library: PhotoLibrary
    @State private var giving = false
    @State private var backup: BackupRequest?

    var body: some View {
        let f = library.folder(route.id)
        let items = (f?.folders ?? []).map(AlbumItem.folder) + (f?.albums ?? []).map(AlbumItem.album)
        ScrollView { AlbumItemGrid(items: items) }
            .overlay {
                if items.isEmpty { ContentUnavailableView("빈 폴더", systemImage: "folder") }
            }
            .navigationTitle(f?.title ?? route.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let f {
                    ToolbarItem(placement: .topBarTrailing) {
                        if f.title == BoxCheckout.folderTitle { Button("다 썼어요") { giving = true } }
                        else { BackupButton { backup = library.backupRequest(folder: f) } }
                    }
                }
            }
            .sheet(item: $backup) { BackupSheet(request: $0) }
            .sheet(isPresented: $giving) { GiveBackSheet(album: nil) }
    }
}

/// 앨범·폴더 칸 모음
struct AlbumItemGrid: View {
    let items: [AlbumItem]
    @EnvironmentObject private var library: PhotoLibrary
    @State private var name = ""
    @State private var renaming: PHAssetCollection?
    @State private var backup: BackupRequest?
    @State private var purge: BackupRequest?
    @State private var giving: Giving?
    struct Giving: Identifiable { let id = UUID(); let album: String? }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 20) {
            ForEach(items) { item in
                switch item {
                case .folder(let f):
                    NavigationLink(value: FolderRoute(id: f.id, title: f.title)) { FolderCell(folder: f) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if f.title == BoxCheckout.folderTitle {
                                Button("다 썼어요 (모두 정리)", systemImage: "checkmark.circle") { giving = Giving(album: nil) }
                            } else {
                                Button("외장하드에 백업", systemImage: "externaldrive.badge.plus") { backup = library.backupRequest(folder: f) }
                                Button("백업된 사진 지우기", systemImage: "externaldrive.badge.checkmark") { purge = library.backupRequest(folder: f) }
                            }
                        }
                case .album(let album):
                    NavigationLink(value: AlbumRoute(id: album.localIdentifier, title: album.localizedTitle ?? "")) {
                        AlbumCell(album: album)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if library.folderPath(album.localIdentifier).last?.title == BoxCheckout.folderTitle {
                            Button("다 썼어요", systemImage: "checkmark.circle") { giving = Giving(album: album.localIdentifier) }
                        } else {
                            Button("외장하드에 백업", systemImage: "externaldrive.badge.plus") { backup = library.backupRequest(album: album) }
                            Button("백업된 사진 지우기", systemImage: "externaldrive.badge.checkmark") { purge = library.backupRequest(album: album) }
                        }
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
        }
        .padding()
        .sheet(item: $backup) { BackupSheet(request: $0) }
        .sheet(item: $purge) { PurgeSheet(request: $0) }
        .sheet(item: $giving) { GiveBackSheet(album: $0.album) }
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

/// 폴더 칸: 안에 든 앨범 네 개의 표지
struct FolderCell: View {
    let folder: AlbumFolder
    @EnvironmentObject private var library: PhotoLibrary
    @State private var covers: [PHAsset] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Color(.secondarySystemBackground)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(0..<2, id: \.self) { r in
                            GridRow { ForEach(0..<2, id: \.self) { c in cover(r * 2 + c) } }
                        }
                    }
                    .padding(8)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Label(folder.title, systemImage: "folder.fill").labelStyle(FolderLabel())
                .font(.subheadline.bold()).lineLimit(1)
            Text("앨범 \(folder.allAlbums.count)개").font(.caption).foregroundStyle(.secondary)
        }
        .task(id: library.version) {
            var out: [PHAsset] = []
            for a in folder.allAlbums where out.count < 4 {
                let o = PHFetchOptions()
                o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                o.fetchLimit = 1
                if let f = PHAsset.fetchAssets(in: a, options: o).firstObject { out.append(f) }
            }
            covers = out
        }
    }

    @ViewBuilder private func cover(_ i: Int) -> some View {
        if i < covers.count {
            Thumbnail(asset: covers[i], showsBadges: false).id(covers[i].localIdentifier).clipShape(RoundedRectangle(cornerRadius: 7))
        } else {
            RoundedRectangle(cornerRadius: 7).fill(Color(.tertiarySystemFill)).aspectRatio(1, contentMode: .fit)
        }
    }
}

private struct FolderLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.icon.foregroundStyle(.yellow); configuration.title }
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
            // 이름표 사진은 세지 않는다 (날짜가 옛날이라 표지로는 나오지 않음)
            let labels = NAILabels.all
            var n = r.count
            if !labels.isEmpty, NAILabels.grouped(library.folderPath(album.localIdentifier).last?.title) {
                r.enumerateObjects { a, _, _ in if labels[a.localIdentifier] != nil { n -= 1 } }
            }
            count = n
            cover = n > 0 ? r.firstObject : nil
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
        let item: AlbumItem
        let depth: Int
        var id: String { item.id }
    }

    /// 펼친 폴더·앨범의 안쪽까지 한 줄씩
    private var rows: [Row] {
        var out: [Row] = []
        func add(_ a: PHAssetCollection, _ d: Int) {
            out.append(Row(item: .album(a), depth: d))
            if expanded.contains(a.localIdentifier) {
                for k in library.tree.children[a.localIdentifier] ?? [] { add(k, d + 1) }
            }
        }
        func addFolder(_ f: AlbumFolder, _ d: Int) {
            out.append(Row(item: .folder(f), depth: d))
            guard expanded.contains(f.id) else { return }
            for s in f.folders { addFolder(s, d + 1) }
            for a in f.albums where a.canPerform(.addContent) { add(a, d + 1) }
        }
        for a in library.topAlbums where a.canPerform(.addContent) { add(a, 0) }
        for f in library.folders { addFolder(f, 0) }
        return out
    }

    private func pathTitle(_ id: String) -> String { library.pathTitle(id) }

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
                        switch row.item {
                        case .album(let a): rowView(a, depth: row.depth)
                        case .folder(let f): folderRow(f, depth: row.depth)
                        }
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
                if let ex = excluding { expanded.formUnion(library.tree.ancestors(ex)); expanded.insert(ex)
                    expanded.formUnion(library.folderPath(library.tree.path(ex).first ?? ex).map(\.id)) }
            }
            .alert(newParent == nil ? "새 앨범" : "'\(newParent?.localizedTitle ?? "")' 안에 새 하위 앨범",
                   isPresented: $showNew) {
                TextField("이름", text: $name)
                Button("만들고 넣기") { createAndPick() }
                Button("취소", role: .cancel) {}
            }
        }
    }

    private func folderRow(_ f: AlbumFolder, depth: Int) -> some View {
        Button {
            withAnimation { if expanded.contains(f.id) { expanded.remove(f.id) } else { expanded.insert(f.id) } }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill").font(.title2).foregroundStyle(.yellow).frame(width: 56, height: 44)
                VStack(alignment: .leading) {
                    Text(f.title).font(.body)
                    Text("앨범 \(f.allAlbums.count)개").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: expanded.contains(f.id) ? "chevron.down" : "chevron.right").foregroundStyle(Color.accentColor)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, CGFloat(depth) * 22)
    }

    private func rowView(_ album: PHAssetCollection, depth: Int) -> some View {
        let id = album.localIdentifier
        let kids = library.tree.children[id] ?? []
        return HStack(spacing: 8) {
            Button { pick(album) } label: {
                AlbumCell(album: album, compact: true)
            }
            .buttonStyle(.plain)
            .disabled(id == excluding)
            .opacity(id == excluding ? 0.4 : 1)
            Button {
                name = ""; newParent = album; showNew = true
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
        .padding(.leading, CGFloat(depth) * 22)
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
