import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct BrowserView: View {
    let target: BrowseTarget
    @Binding var showPlayer: Bool
    @Binding var stack: [BrowseTarget]
    @EnvironmentObject var engine: PlayerEngine

    @State private var items: [RemoteItem] = []
    @State private var loading = false
    @State private var error: String?
    /// 열 수 없는 형식도 목록에 흐리게 보여 준다 (메뉴에서 숨길 수 있음)
    @AppStorage("ftpHideOther") private var hideOther = false
    /// 영상·음악·자막(과 폴더)만 보기
    @AppStorage("ftpMediaOnly") private var mediaOnly = false
    @State private var opened: OpenedFile?
    @State private var cantOpen: RemoteItem?
    @State private var sortByDate = false
    @State private var search = ""
    @State private var unsupported: RemoteItem?
    @State private var infoTarget: MediaInfoSheet.Target?
    // 파일 관리
    @State private var selecting = false
    @State private var selected: Set<Data> = []
    @State private var renaming: RemoteItem?
    @State private var moving: MoveRequest?
    @State private var pendingDelete: [RemoteItem]?
    @State private var deleteMessage = ""
    @State private var askNewFolder = false
    @State private var newFolderName = ""
    @State private var busy: String?
    @State private var opError: String?
    // 폴더 썸네일
    @State private var covers: [String: UIImage] = [:]
    @State private var coverTarget: RemoteItem?
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showFileImporter = false
    @State private var folderPickTarget: RemoteItem?
    // 파일 썸네일
    @AppStorage("ftpThumbs") private var showThumbs = true
    @State private var thumbs: [String: UIImage] = [:]
    @State private var customThumbs: [String: RemoteItem] = [:]
    @State private var framePickTarget: RemoteItem?

    private var shown: [RemoteItem] {
        var list = items.filter { $0.name != LoudnessStore.remoteFolderName }
        if hideOther { list = list.filter { $0.kind != .other } }
        if mediaOnly { list = list.filter { [.folder, .video, .audio, .subtitle].contains($0.kind) } }
        if !search.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(search) } }
        return list.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            if sortByDate, let da = a.modified, let db = b.modified, da != db { return da > db }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    var body: some View {
        List {
            if let error {
                VStack(alignment: .leading, spacing: 8) {
                    Label("불러오기 실패", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("다시 시도") { Task { await load() } }
                    // PC에서 폴더를 옮기거나 지웠을 때
                    if let l = FolderLink(crumbs), FolderShortcuts.shared.favorites.contains(where: { $0.id == l.id }) || FolderShortcuts.shared.recents.contains(where: { $0.id == l.id }) {
                        Button("사이드 탭 바로가기에서 지우기", role: .destructive) { FolderShortcuts.shared.remove(l) }.padding(.top, 6)
                    }
                }
            }
            Section {
            ForEach(shown) { item in
                Group {
                    if selecting {
                        let on = selected.contains(item.pathData)
                        Button { toggle(item) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(on ? Color.accentColor : Color.secondary)
                                FileRow(item: item, isCurrent: engine.current == item, cover: covers[item.name], thumb: showThumbs ? thumbs[item.name] : nil, iconWidth: iconWidth)
                            }
                            .contentShape(Rectangle())
                        }
                        .foregroundStyle(.primary)
                    } else if item.isDirectory {
                        NavigationLink(value: BrowseTarget(server: target.server, pathData: item.pathData, title: item.name)) {
                            FileRow(item: item, isCurrent: false, cover: covers[item.name], iconWidth: iconWidth)
                        }
                    } else {
                        Button { tap(item) } label: {
                            FileRow(item: item, isCurrent: engine.current == item, thumb: showThumbs ? thumbs[item.name] : nil, iconWidth: iconWidth,
                                    note: Mp3Probe.label(target.server, item))
                        }
                        .foregroundStyle(.primary)
                    }
                }
                .task(id: thumbTaskID(item)) { await loadThumb(item) }
                .contextMenu {
                    if !selecting {
                        if item.kind == .text || item.kind == .subtitle {
                            Button { opened = OpenedFile(item: item, siblings: shown, edit: true) } label: { Label("내용 고치기", systemImage: "square.and.pencil") }
                        }
                        if item.isDirectory {
                            let fav = FolderShortcuts.shared.isFavorite(target.server, item.pathData)
                            Button { FolderShortcuts.shared.toggleFavorite(crumbs + [BrowseTarget(server: target.server, pathData: item.pathData, title: item.name)]) } label: {
                                Label(fav ? "즐겨찾기에서 빼기" : "즐겨찾기에 추가", systemImage: fav ? "star.slash" : "star")
                            }
                        }
                        if item.isDirectory || [.audio, .video, .image].contains(item.kind) {
                            Menu {
                                Button { coverTarget = item; showPhotoPicker = true } label: { Label("사진 앨범에서", systemImage: "photo.on.rectangle") }
                                Button { coverTarget = item; showFileImporter = true } label: { Label("파일에서", systemImage: "folder") }
                                Button { folderPickTarget = item } label: { Label("이 폴더 안 이미지에서", systemImage: "photo.stack") }
                                if item.kind == .video && item.isNativePlayable {
                                    Button { framePickTarget = item } label: { Label("영상 장면 고르기", systemImage: "film") }
                                }
                                if item.isDirectory ? covers[item.name] != nil : customThumbs[item.name] != nil {
                                    Button(role: .destructive) { Task { await removeCover(item) } } label: { Label("정한 썸네일 지우기", systemImage: "xmark") }
                                }
                            } label: { Label(item.isDirectory ? "폴더 썸네일" : "썸네일 바꾸기", systemImage: "photo.badge.plus") }
                        }
                        if item.kind == .video {
                            Button { infoTarget = .init(server: target.server, item: item) } label: { Label("코덱 정보", systemImage: "info.circle") }
                        }
                        Button { startRename(item) } label: { Label("이름 바꾸기", systemImage: "pencil") }
                        Button { startMove([item]) } label: { Label("이동", systemImage: "folder") }
                        Button { selecting = true; selected = [item.pathData] } label: { Label("선택", systemImage: "checkmark.circle") }
                        Divider()
                        Button(role: .destructive) { startDelete([item]) } label: { Label("삭제", systemImage: "trash") }
                    }
                }
            }
            } header: {
                // 경로 표시줄: 목록 맨 위에 붙어 있고 스크롤해도 위에 고정
                pathBar.listRowInsets(EdgeInsets())
            }
        }
        .listStyle(.plain)
        .overlay { if loading && items.isEmpty { ProgressView() } }
        .overlay {
            if let busy {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(busy).font(.subheadline)
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .disabled(busy != nil)
        .safeAreaInset(edge: .bottom) { if selecting { selectionBar } }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic))
        .navigationTitle(target.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SidebarButton() }
            ToolbarItem(placement: .topBarLeading) { SectionJumpButton(to: .photos) }
            if selecting {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("완료") { selecting = false; selected = [] }.bold()
                }
            } else {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    let fav = FolderShortcuts.shared.isFavorite(target.server, target.pathData)
                    Button { FolderShortcuts.shared.toggleFavorite(crumbs) } label: { Label(fav ? "이 폴더 즐겨찾기에서 빼기" : "이 폴더 즐겨찾기에 추가", systemImage: fav ? "star.fill" : "star") }
                    Button { selecting = true; selected = [] } label: { Label("선택", systemImage: "checkmark.circle") }
                    Button { newFolderName = ""; askNewFolder = true } label: { Label("새 폴더", systemImage: "folder.badge.plus") }
                    Divider()
                    Toggle("썸네일 보기", isOn: $showThumbs)
                    Toggle("미디어/자막만 보기", isOn: $mediaOnly)
                    Toggle("열 수 없는 파일 숨기기", isOn: $hideOther)
                    Toggle("최신순 정렬", isOn: $sortByDate)
                    Button { Task { await load() } } label: { Label("새로고침", systemImage: "arrow.clockwise") }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
            }
            }
        }
        .sheet(item: $renaming) { item in
            RenameSheet(item: item, siblings: items) { name, subs in
                Task { await doRename(item, name, subs) }
            }
        }
        .sheet(item: $moving) { req in
            MoveSheet(server: target.server, request: req, start: crumbs) { dest, withSubs in
                Task { await doMove(req.items, to: dest, withSubs: withSubs) }
            }
        }
        .confirmationDialog(deleteMessage, isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("삭제", role: .destructive) {
                if let list = pendingDelete { Task { await doDelete(list) } }
                pendingDelete = nil
            }
            Button("취소", role: .cancel) { pendingDelete = nil }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, p in
            guard let p, let f = coverTarget else { return }
            photoItem = nil
            Task {
                if let d = try? await p.loadTransferable(type: Data.self),
                   let img = FolderCovers.downsample(d, max: 1000) {
                    await setCover(f, img)
                }
            }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result, let f = coverTarget else { return }
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            guard let d = try? Data(contentsOf: url), let img = FolderCovers.downsample(d, max: 1000) else {
                opError = "이미지를 열 수 없어요"; return
            }
            Task { await setCover(f, img) }
        }
        .sheet(item: $folderPickTarget) { f in
            // 파일이면 지금 폴더 안 이미지에서
            let root = f.isDirectory ? f : RemoteItem(name: target.title, pathData: target.pathData, isDirectory: true, size: nil, modified: nil)
            FolderImagePicker(server: target.server, folder: root) { img in
                Task { await setCover(f, img) }
            }
        }
        .sheet(item: $infoTarget) { t in
            MediaInfoSheet(target: t).environmentObject(engine).presentationDetents([.medium, .large])
        }
        .sheet(item: $framePickTarget) { f in
            VideoFramePicker(server: target.server, item: f) { img in
                Task { await setCover(f, img) }
            }
        }
        .alert("새 폴더", isPresented: $askNewFolder) {
            TextField("이름", text: $newFolderName)
            Button("만들기") { Task { await doNewFolder() } }
            Button("취소", role: .cancel) {}
        }
        .alert("알림", isPresented: Binding(get: { opError != nil }, set: { if !$0 { opError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: { Text(opError ?? "") }
        .refreshable { await load() }
        .task { if items.isEmpty { await load() } }
        // 받아 온 폴더 썸네일을 사이드 탭 바로가기에도
        .onChange(of: covers) { _, c in
            for i in items where i.isDirectory { if let m = c[i.name] { FolderShortcuts.shared.sawCover(target.server, i.pathData, m) } }
        }
        .fullScreenCover(item: $opened) { f in
            switch f.item.kind {
            case .image:
                RemoteImageViewer(items: f.siblings.filter { $0.kind == .image }, start: f.item, server: target.server)
            case .pdf:
                RemotePDFViewer(item: f.item, server: target.server)
            default:
                RemoteTextViewer(item: f.item, server: target.server, startEditing: f.edit)
                    .environmentObject(engine)
            }
        }
        .alert("이 형식은 열 수 없어요", isPresented: Binding(get: { cantOpen != nil }, set: { if !$0 { cantOpen = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("\(cantOpen?.ext.uppercased() ?? "") 파일은 이 앱에서 보거나 재생할 수 없어요.")
        }
        .alert("이 형식은 아직 재생할 수 없어요", isPresented: Binding(get: { unsupported != nil }, set: { if !$0 { unsupported = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("\(unsupported?.ext.uppercased() ?? "") 파일은 아직 재생할 수 없어요. 영상은 MP4·MOV·MKV·WebM을 틀 수 있어요.")
        }
    }

    /// 파일 탐색기처럼 지금 경로: 🏠 › 서버 › 폴더 › … (누르면 그 단계로 바로)
    private var pathBar: some View {
        let depth = stack.firstIndex(of: target).map { $0 + 1 } ?? stack.count
        let crumbs = Array(stack.prefix(depth))
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    Button { FTPRouter.shared.returnTo = nil; stack = [] } label: {
                        Image(systemName: "house.fill").frame(width: 40, height: 34).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                        Button {
                            if i < crumbs.count - 1 {
                                // 경로 표시줄로 옮기는 건 FTP 안에서 일부러 이동한 것 → 바로 가기 전 화면으로 돌아가지 않음
                                FTPRouter.shared.returnTo = nil
                                stack = Array(stack.prefix(i + 1))
                            }
                        } label: {
                            Text(c.title).lineLimit(1)
                                .fontWeight(i == crumbs.count - 1 ? .semibold : .regular)
                                .foregroundStyle(i == crumbs.count - 1 ? Color.primary : Color.accentColor)
                                .padding(.horizontal, 4)
                                .frame(minHeight: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(i)
                    }
                }
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
            .background(.bar)
            .textCase(nil)
            .onAppear { proxy.scrollTo(crumbs.count - 1, anchor: .trailing) }
        }
    }

    // MARK: 폴더 썸네일

    /// 썸네일이 하나라도 보이면 아이콘 칸을 넓혀 줄을 맞춘다
    private var iconWidth: CGFloat { covers.isEmpty && (thumbs.isEmpty || !showThumbs) ? 30 : 54 }

    private func thumbTaskID(_ item: RemoteItem) -> String {
        guard !item.isDirectory, showThumbs else { return "" }
        return item.name + (customThumbs[item.name].map { "|c\($0.size ?? 0)" } ?? "")
    }

    /// 보이는 줄만: 직접 정한 썸네일 → 없으면 자동 (사진·음악 앨범 그림·영상 장면)
    @MainActor private func loadThumb(_ item: RemoteItem) async {
        guard showThumbs, !item.isDirectory else { return }
        let s = target.server
        if let f = customThumbs[item.name] {
            if let m = FolderCovers.cached(s, f) { thumbs[item.name] = m; return }
            let m = (try? await runBlocking { try FTPPool.shared.with(s, lane: .background) { FolderCovers.load($0, s, f) } }) ?? nil
            if let m { thumbs[item.name] = m }
            return
        }
        guard FileThumbs.wants(item) else { return }
        switch FileThumbs.cached(s, item) {
        case .image(let m): thumbs[item.name] = m
        case .none: return
        case .missing:
            let m = await FileThumbs.request(s, item)
            if Task.isCancelled { return }
            if let m { thumbs[item.name] = m }
        }
    }

    @MainActor private func loadCovers() async {
        let s = target.server, dir = target.pathData
        // 숨김 폴더 .photoviewer가 없으면 썸네일 목록을 찾지 않는다 (없는 폴더를 매번 두 번씩 물어 느려졌다).
        // 숨김 파일을 안 보여 주는 서버면(점으로 시작하는 이름이 하나도 없으면) 한 번만 확인
        let hasPV = items.contains { $0.name == LoudnessStore.remoteFolderName }
        let showsHidden = items.contains { $0.name.hasPrefix(".") }
        if !hasPV && showsHidden { covers = [:]; customThumbs = [:]; return }
        if !hasPV {
            let pv = RemoteItem.childPath(parent: dir, nameBytes: Data(LoudnessStore.remoteFolderName.utf8))
            let exists = (try? await runBlocking { try FTPPool.shared.with(s) { try $0.list(pv) } }) != nil
            if !exists { covers = [:]; customThumbs = [:]; return }
        }
        let (files, custom) = (try? await runBlocking { try FTPPool.shared.with(s) { c in
            (FolderCovers.list(c, parent: dir), FileThumbs.listCustom(c, parent: dir))
        } }) ?? ([:], [:])
        customThumbs = custom
        var imgs: [String: UIImage] = [:]
        for (name, f) in files { if let m = FolderCovers.cached(s, f) { imgs[name] = m } }
        covers = imgs
        for (name, f) in files where imgs[name] == nil {
            let m = (try? await runBlocking { try FTPPool.shared.with(s, lane: .background) { FolderCovers.load($0, s, f) } }) ?? nil
            if let m { covers[name] = m }
        }
    }

    @MainActor private func setCover(_ folder: RemoteItem, _ img: UIImage) async {
        let isDir = folder.isDirectory
        guard let jpeg = isDir ? FolderCovers.makeJPEG(img) : FileThumbs.makeJPEG(img) else { opError = "이미지를 처리하지 못했어요"; return }
        busy = "썸네일 저장 중…"
        let s = target.server, dir = target.pathData, nb = FileOps.nameBytes(folder.pathData), path = folder.pathData
        do {
            try await runBlocking { try FTPPool.shared.with(s) { c in
                if isDir { try FolderCovers.save(c, parent: dir, folderNameBytes: nb, jpeg: jpeg) }
                else { try FileThumbs.saveCustom(c, file: path, jpeg: jpeg) }
            } }
            if let m = UIImage(data: jpeg) { if isDir { covers[folder.name] = m } else { thumbs[folder.name] = m } }
            busy = nil
            if !isDir { await loadCovers() }
        } catch {
            busy = nil
            opError = "썸네일 저장 실패: \(error.localizedDescription)"
        }
    }

    @MainActor private func removeCover(_ folder: RemoteItem) async {
        let s = target.server, dir = target.pathData, nb = FileOps.nameBytes(folder.pathData), path = folder.pathData
        let isDir = folder.isDirectory
        _ = try? await runBlocking { try FTPPool.shared.with(s) { c in
            if isDir { FolderCovers.remove(c, parent: dir, folderNameBytes: nb) } else { FileThumbs.removeCustom(c, file: path) }
        } }
        if isDir { covers[folder.name] = nil; FolderShortcuts.shared.sawCover(s, path, nil) } else {
            thumbs[folder.name] = nil
            customThumbs[folder.name] = nil   // 자동 썸네일로 돌아감
        }
    }

    // MARK: 파일 관리

    private var crumbs: [BrowseTarget] {
        let depth = stack.firstIndex(of: target).map { $0 + 1 } ?? stack.count
        return Array(stack.prefix(depth))
    }

    private var selectedItems: [RemoteItem] { shown.filter { selected.contains($0.pathData) } }

    private var selectionBar: some View {
        let n = selected.count
        let all = !shown.isEmpty && shown.allSatisfy { selected.contains($0.pathData) }
        return HStack(spacing: 4) {
            Button(all ? "선택 해제" : "모두 선택") {
                selected = all ? [] : Set(shown.map(\.pathData))
            }
            Spacer()
            Text("\(n)개").font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Button { if let i = selectedItems.first { startRename(i) } } label: { Image(systemName: "pencil") }
                .frame(width: 44, height: 44).disabled(n != 1)
            Button { startMove(selectedItems) } label: { Image(systemName: "folder") }
                .frame(width: 44, height: 44).disabled(n == 0)
            Button(role: .destructive) { startDelete(selectedItems) } label: { Image(systemName: "trash") }
                .frame(width: 44, height: 44).disabled(n == 0)
                .foregroundStyle(n == 0 ? Color.secondary : Color.red)
        }
        .font(.body.weight(.semibold))
        .padding(.horizontal, 16).padding(.vertical, 4)
        .background(.bar)
    }

    private func toggle(_ item: RemoteItem) {
        if selected.contains(item.pathData) { selected.remove(item.pathData) } else { selected.insert(item.pathData) }
    }

    /// 재생 중인 파일(또는 그게 든 폴더)은 스트리밍이 끊기니 바꾸지 않는다
    private func touchesPlaying(_ list: [RemoteItem]) -> Bool {
        guard let cur = engine.current?.pathData else { return false }
        return list.contains { it in
            if it.pathData == cur { return true }
            guard it.isDirectory else { return false }
            var slash = it.pathData; slash.append(0x2F)
            return cur.starts(with: slash)
        }
    }

    private func checkPlaying(_ list: [RemoteItem]) -> Bool {
        if touchesPlaying(list) {
            opError = "재생 중인 파일(또는 그 파일이 든 폴더)은 바꿀 수 없어요. 재생을 끈 뒤에 해 주세요."
            return true
        }
        return false
    }

    private func startRename(_ item: RemoteItem) {
        guard !checkPlaying([item]) else { return }
        renaming = item
    }

    private func startMove(_ list: [RemoteItem]) {
        guard !list.isEmpty, !checkPlaying(list) else { return }
        let subCount = Set(list.flatMap { FileOps.subs(of: $0, in: items) }.map(\.pathData))
            .subtracting(list.map(\.pathData)).count
        moving = MoveRequest(items: list, subCount: subCount)
    }

    @MainActor private func startDelete(_ list: [RemoteItem]) {
        guard !list.isEmpty, !checkPlaying(list) else { return }
        let tail = "\nPC에서도 바로 지워지고 휴지통에 남지 않아요."
        if !list.contains(where: \.isDirectory) {
            deleteMessage = (list.count == 1 ? "'\(list[0].name)'을(를) 지울까요?" : "파일 \(list.count)개를 지울까요?") + tail
            pendingDelete = list
            return
        }
        busy = "개수 세는 중…"
        let s = target.server
        Task {
            do {
                let (files, folders) = try await runBlocking { try FTPPool.shared.with(s) { try FileOps.count($0, list) } }
                deleteMessage = "폴더 \(folders)개, 파일 \(files)개가 모두 지워져요." + tail
                busy = nil
                pendingDelete = list
            } catch {
                busy = nil
                opError = "폴더 내용을 확인하지 못했어요: \(error.localizedDescription)"
            }
        }
    }

    @MainActor private func finish(_ fails: [String]) async {
        busy = nil
        selecting = false; selected = []
        if !fails.isEmpty { opError = "일부는 못 했어요:\n" + fails.joined(separator: "\n") }
        await load()
    }

    @MainActor private func doRename(_ item: RemoteItem, _ name: String, _ subs: [RemoteItem]) async {
        busy = "이름 바꾸는 중…"
        let s = target.server
        do {
            let fails = try await runBlocking { try FTPPool.shared.with(s) { try FileOps.rename($0, s, item, to: name, subs: subs) } }
            await finish(fails)
        } catch { await finish(["\(item.name): \(error.localizedDescription)"]) }
    }

    @MainActor private func doMove(_ list: [RemoteItem], to dest: Data, withSubs: Bool) async {
        var all = list
        if withSubs {
            for m in list { for sub in FileOps.subs(of: m, in: items) where !all.contains(sub) { all.append(sub) } }
        }
        busy = "옮기는 중…"
        let s = target.server
        let moving = all
        do {
            let fails = try await runBlocking { try FTPPool.shared.with(s) { try FileOps.move($0, s, moving, to: dest) } }
            await finish(fails)
        } catch { await finish([error.localizedDescription]) }
    }

    @MainActor private func doDelete(_ list: [RemoteItem]) async {
        busy = "지우는 중…"
        let s = target.server
        do {
            let fails = try await runBlocking { try FTPPool.shared.with(s) { FileOps.delete($0, s, list) } }
            await finish(fails)
        } catch { await finish([error.localizedDescription]) }
    }

    @MainActor private func doNewFolder() async {
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        guard FileOps.validName(name) else { opError = "폴더 이름이 올바르지 않아요"; return }
        guard !items.contains(where: { $0.name.lowercased() == name.lowercased() }) else { opError = "같은 이름이 이미 있어요"; return }
        busy = "폴더 만드는 중…"
        let s = target.server, dir = target.pathData
        do {
            try await runBlocking { try FTPPool.shared.with(s) { try FileOps.makeFolder($0, s, in: dir, name: name) } }
            await finish([])
        } catch { await finish([error.localizedDescription]) }
    }

    private func tap(_ item: RemoteItem) {
        if item.kind != .other { FolderShortcuts.shared.opened(crumbs) }
        switch item.kind {
        case .video, .audio:
            if engine.current == item { showPlayer = true; return }
            engine.play(item, folder: items, server: target.server)
            let depth = stack.firstIndex(of: target).map { $0 + 1 } ?? stack.count
            FTPRouter.shared.playingStack = Array(stack.prefix(depth))
            showPlayer = true
        case .subtitle:
            // 재생 중인 항목에 자막 수동 적용
            if engine.current != nil { engine.loadSubtitle(item); showPlayer = true }
            else { opened = OpenedFile(item: item, siblings: shown) }
        case .image, .text, .pdf:
            opened = OpenedFile(item: item, siblings: shown)
        case .other:
            cantOpen = item
        default: break
        }
    }

    @MainActor private func load() async {
        loading = true
        defer { loading = false }
        let t = target
        do {
            let list = try await runBlocking { try FTPPool.shared.with(t.server) { try $0.list(t.pathData) } }
            items = list
            error = nil
            // 폴더 썸네일·직접 정한 파일 썸네일 목록 (목록은 먼저 보여 주고 뒤에서)
            Task { await loadCovers() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct FileRow: View {
    let item: RemoteItem
    let isCurrent: Bool
    var cover: UIImage? = nil
    var thumb: UIImage? = nil
    var iconWidth: CGFloat = 30
    /// 크기 옆에 붙는 설명 (MP3 고정·가변 등)
    var note: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let cover, item.isDirectory {
                    FolderCoverIcon(image: cover)
                } else if let thumb, !item.isDirectory {
                    FileThumbIcon(image: thumb, kind: item.kind)
                } else {
                    Image(systemName: icon)
                        .font(.title3)
                        .foregroundStyle(color)
                }
            }
            .frame(width: iconWidth)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color.yellow : Color.primary)
                    .lineLimit(2)
                if !item.isDirectory {
                    HStack(spacing: 6) {
                        Text(formatSize(item.size))
                        if let note { Text("· \(note)") }
                        if item.kind == .video && !item.isPlayable { Text("· 안 될 수 있음") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if isCurrent { Image(systemName: "speaker.wave.2.fill").foregroundStyle(.yellow).font(.caption) }
        }
        .padding(.vertical, 2)
        .opacity(item.kind == .other ? 0.4 : (item.kind == .video && !item.isPlayable) ? 0.5 : 1)
    }

    private var icon: String {
        switch item.kind {
        case .folder: return "folder.fill"
        case .video: return "film"
        case .audio: return "music.note"
        case .subtitle: return "captions.bubble"
        case .image: return item.ext == "gif" || item.ext == "webp" ? "photo.stack" : "photo"
        case .text: return "doc.text"
        case .pdf: return "doc.richtext"
        case .other: return "doc"
        }
    }

    private var color: Color {
        switch item.kind {
        case .folder: return .yellow
        case .video: return .blue
        case .audio: return .pink
        case .subtitle: return .green
        case .image: return .orange
        case .text: return .teal
        case .pdf: return .red
        case .other: return .gray
        }
    }
}


struct OpenedFile: Identifiable {
    let id = UUID()
    let item: RemoteItem
    let siblings: [RemoteItem]
    var edit = false
}
