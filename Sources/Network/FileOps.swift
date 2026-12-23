import SwiftUI

/// FTP 서버(= PC의 공유 폴더)에서 이름 바꾸기·이동·삭제·새 폴더.
/// 곡을 바꾸면 같은 이름의 자막, 서버의 측정 기록(.photoviewer), 이 기기의 측정 기록·이어 보기 위치도 따라간다
enum FileOps {
    // MARK: 경로 도우미

    static func parent(_ p: Data) -> Data {
        guard let i = p.lastIndex(of: 0x2F) else { return Data("/".utf8) }
        let d = Data(p[p.startIndex..<i])
        return d.isEmpty ? Data("/".utf8) : d
    }

    static func nameBytes(_ p: Data) -> Data {
        guard let i = p.lastIndex(of: 0x2F) else { return p }
        return Data(p[p.index(after: i)...])
    }

    /// 새 이름 → 서버에 보낼 바이트 (서버가 쓰는 인코딩에 맞춤)
    static func encode(_ name: String, sample: Data, _ enc: FTPEncoding) -> Data {
        switch enc {
        case .utf8: return Data(name.utf8)
        case .cp949: return name.data(using: TextDecoding.cp949) ?? Data(name.utf8)
        case .auto:
            if String(data: sample, encoding: .utf8) != nil { return Data(name.utf8) }
            return name.data(using: TextDecoding.cp949) ?? Data(name.utf8)
        }
    }

    static func validName(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && t != "." && t != ".." && !t.contains("/") && !t.contains("\\")
    }

    static func isMedia(_ i: RemoteItem) -> Bool { i.kind == .audio || i.kind == .video }

    /// 곡과 짝인 자막 (곡.lrc, 곡.ko.srt …) — 재생할 때 자막을 찾는 규칙과 같다
    static func subs(of m: RemoteItem, in items: [RemoteItem]) -> [RemoteItem] {
        guard isMedia(m) else { return [] }
        let base = m.baseName.lowercased()
        return items.filter {
            guard $0.kind == .subtitle else { return false }
            let b = $0.baseName.lowercased()
            return b == base || b.hasPrefix(base + ".")
        }
    }

    /// 자막 새 이름: 곡 이름 부분만 바꾸고 뒤(.ko.srt 등)는 그대로
    static func subName(_ sub: RemoteItem, oldBase: String, newBase: String) -> String {
        newBase + String(sub.name.dropFirst(oldBase.count))
    }

    // MARK: 기록 따라가기

    private static func followLocal(_ server: ServerConfig, _ item: RemoteItem, to new: Data) {
        if item.isDirectory {
            PositionStore.moveFolder(server, from: item.pathData, to: new)
            FolderShortcuts.follow(server, from: item.pathData, to: new)
        } else {
            LoudnessStore.rename(PlayerEngine.loudKey(server, item.pathData), PlayerEngine.loudKey(server, new))
            PositionStore.move(server, from: item.pathData, to: new)
        }
    }

    /// 서버의 측정 기록(.photoviewer/<곡>.loud)을 새 이름·새 폴더로 (없으면 그냥 넘어감)
    private static func followSidecar(_ c: FTPConnection, from: Data, to: Data) {
        guard let a = LoudnessStore.remotePaths(from), let b = LoudnessStore.remotePaths(to) else { return }
        if (try? c.rename(a.file, to: b.file)) != nil { return }
        if a.dir != b.dir {
            try? c.makeDir(b.dir)
            try? c.rename(a.file, to: b.file)
        }
    }

    // MARK: 작업 (모두 백그라운드에서 연결 하나로)

    /// 이름 바꾸기. 돌려주는 값 = 실패한 것들 설명
    static func rename(_ c: FTPConnection, _ server: ServerConfig, _ item: RemoteItem,
                       to newName: String, subs: [RemoteItem]) throws -> [String] {
        let dir = parent(item.pathData)
        let newPath = RemoteItem.childPath(parent: dir, nameBytes: encode(newName, sample: nameBytes(item.pathData), server.encoding))
        try c.rename(item.pathData, to: newPath)
        followLocal(server, item, to: newPath)
        if isMedia(item) { followSidecar(c, from: item.pathData, to: newPath) }
        if item.isDirectory { FolderCovers.follow(c, from: item.pathData, to: newPath) }
        else { FileThumbs.follow(c, from: item.pathData, to: newPath) }
        var fails: [String] = []
        let newBase = (newName as NSString).deletingPathExtension
        for s in subs {
            let sn = subName(s, oldBase: item.baseName, newBase: newBase)
            let sp = RemoteItem.childPath(parent: dir, nameBytes: encode(sn, sample: nameBytes(s.pathData), server.encoding))
            do { try c.rename(s.pathData, to: sp) } catch { fails.append("\(s.name): \(error.localizedDescription)") }
        }
        return fails
    }

    /// 다른 폴더로 옮기기 (이름 바이트는 그대로). 옮길 폴더에 같은 이름이 있으면 건너뜀
    static func move(_ c: FTPConnection, _ server: ServerConfig, _ items: [RemoteItem], to dest: Data) throws -> [String] {
        let existing = Set(try c.list(dest).map { $0.name.lowercased() })
        var fails: [String] = []
        for it in items {
            if existing.contains(it.name.lowercased()) { fails.append("\(it.name): 옮길 폴더에 같은 이름이 있어요"); continue }
            let np = RemoteItem.childPath(parent: dest, nameBytes: nameBytes(it.pathData))
            do {
                try c.rename(it.pathData, to: np)
                followLocal(server, it, to: np)
                if isMedia(it) { followSidecar(c, from: it.pathData, to: np) }
                if it.isDirectory { FolderCovers.follow(c, from: it.pathData, to: np) }
                else { FileThumbs.follow(c, from: it.pathData, to: np) }
            } catch { fails.append("\(it.name): \(error.localizedDescription)") }
        }
        return fails
    }

    static func delete(_ c: FTPConnection, _ server: ServerConfig, _ items: [RemoteItem]) -> [String] {
        var fails: [String] = []
        for it in items {
            do {
                if it.isDirectory {
                    try deleteTree(c, it.pathData)
                    FolderShortcuts.deleted(server, it.pathData)
                    FolderCovers.remove(c, parent: parent(it.pathData), folderNameBytes: nameBytes(it.pathData))
                } else {
                    try c.delete(it.pathData)
                    FileThumbs.removeCustom(c, file: it.pathData)
                    if isMedia(it) {
                        if let rp = LoudnessStore.remotePaths(it.pathData) { try? c.delete(rp.file) }
                        LoudnessStore.remove(PlayerEngine.loudKey(server, it.pathData))
                        PositionStore.remove(server, it.pathData)
                    }
                }
            } catch { fails.append("\(it.name): \(error.localizedDescription)") }
        }
        return fails
    }

    /// FTP는 빈 폴더만 지울 수 있어서 안쪽부터 차례로
    private static func deleteTree(_ c: FTPConnection, _ dir: Data) throws {
        let kids = try c.list(dir)
        for k in kids {
            if k.isDirectory { try deleteTree(c, k.pathData) } else { try c.delete(k.pathData) }
        }
        // 숨김 파일을 목록에 안 보여 주는 서버: 측정 기록 폴더를 따로 지움
        if !kids.contains(where: { $0.name == LoudnessStore.remoteFolderName }) {
            let pv = RemoteItem.childPath(parent: dir, nameBytes: Data(LoudnessStore.remoteFolderName.utf8))
            if let inner = try? c.list(pv) {
                for f in inner where !f.isDirectory { try? c.delete(f.pathData) }
                try? c.removeDir(pv)
            }
        }
        try c.removeDir(dir)
    }

    /// 지우기 전에 보여 줄 개수: (파일, 폴더)
    static func count(_ c: FTPConnection, _ items: [RemoteItem]) throws -> (Int, Int) {
        var files = 0, folders = 0
        func walk(_ d: Data) throws {
            for k in try c.list(d) where k.name != LoudnessStore.remoteFolderName {
                if k.isDirectory { folders += 1; try walk(k.pathData) } else { files += 1 }
            }
        }
        for it in items {
            if it.isDirectory { folders += 1; try walk(it.pathData) } else { files += 1 }
        }
        return (files, folders)
    }

    static func makeFolder(_ c: FTPConnection, _ server: ServerConfig, in dir: Data, name: String) throws {
        let p = RemoteItem.childPath(parent: dir, nameBytes: encode(name, sample: dir, server.encoding))
        try c.makeDir(p)
    }
}

// MARK: - 이름 바꾸기 창

struct RenameSheet: View {
    let item: RemoteItem
    let siblings: [RemoteItem]
    let onSave: (String, [RemoteItem]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var withSubs = true
    @FocusState private var focused: Bool

    init(item: RemoteItem, siblings: [RemoteItem], onSave: @escaping (String, [RemoteItem]) -> Void) {
        self.item = item; self.siblings = siblings; self.onSave = onSave
        _name = State(initialValue: item.name)
    }

    private var subs: [RemoteItem] { FileOps.subs(of: item, in: siblings) }
    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    private var conflict: Bool {
        siblings.contains { $0 != item && $0.name.lowercased() == trimmed.lowercased() }
    }
    private var canSave: Bool { FileOps.validName(trimmed) && trimmed != item.name && !conflict }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("이름", text: $name)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit { if canSave { save() } }
                } footer: {
                    if conflict { Text("이 폴더에 같은 이름이 이미 있어요").foregroundStyle(.red) }
                    else if !trimmed.isEmpty && !FileOps.validName(trimmed) { Text("이름에 / 나 \\ 는 쓸 수 없어요").foregroundStyle(.red) }
                }
                if !subs.isEmpty {
                    Section {
                        Toggle("같은 이름의 자막도 함께 바꾸기", isOn: $withSubs)
                        ForEach(subs) { s in
                            Text(s.name).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                if item.kind == .subtitle {
                    let media = siblings.filter(FileOps.isMedia)
                    if !media.isEmpty {
                        Section("곡 이름에 맞추기") {
                            ForEach(media) { m in
                                Button {
                                    name = m.baseName + "." + item.ext
                                } label: {
                                    Label(m.name, systemImage: m.kind == .audio ? "music.note" : "film")
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("이름 바꾸기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("저장") { save() }.bold().disabled(!canSave) }
            }
            .onAppear { focused = true }
        }
    }

    private func save() {
        onSave(trimmed, withSubs ? subs : [])
        dismiss()
    }
}

// MARK: - 이동할 폴더 고르기

struct MoveRequest: Identifiable {
    let id = UUID()
    let items: [RemoteItem]
    let subCount: Int
}

struct MoveSheet: View {
    let server: ServerConfig
    let request: MoveRequest
    let start: [BrowseTarget]
    let onMove: (Data, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path: [BrowseTarget]
    @State private var withSubs = true

    init(server: ServerConfig, request: MoveRequest, start: [BrowseTarget], onMove: @escaping (Data, Bool) -> Void) {
        self.server = server; self.request = request; self.start = start; self.onMove = onMove
        _path = State(initialValue: Array(start.dropFirst()))
    }

    private var root: BrowseTarget {
        start.first ?? BrowseTarget(server: server, pathData: server.rootPathData, title: server.displayTitle)
    }

    var body: some View {
        NavigationStack(path: $path) {
            picker(root)
                .navigationDestination(for: BrowseTarget.self) { t in picker(t) }
        }
    }

    private func picker(_ t: BrowseTarget) -> some View {
        FolderPickerList(target: t, request: request, withSubs: $withSubs) { dest in
            onMove(dest, withSubs)
            dismiss()
        } cancel: { dismiss() }
    }
}

private struct FolderPickerList: View {
    let target: BrowseTarget
    let request: MoveRequest
    @Binding var withSubs: Bool
    let choose: (Data) -> Void
    let cancel: () -> Void
    @State private var folders: [RemoteItem] = []
    @State private var loading = true
    @State private var error: String?

    /// 지금 들어 있는 폴더이거나, 옮기려는 폴더 자기 자신(또는 그 안)이면 옮길 수 없음
    private var blocked: Bool {
        let d = target.pathData
        return request.items.contains { it in
            if FileOps.parent(it.pathData) == d { return true }
            guard it.isDirectory else { return false }
            var slash = it.pathData; slash.append(0x2F)
            return d == it.pathData || d.starts(with: slash)
        }
    }

    var body: some View {
        List {
            if request.subCount > 0 {
                Toggle("같은 이름의 자막도 함께 옮기기 (\(request.subCount)개)", isOn: $withSubs)
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
            ForEach(folders) { f in
                NavigationLink(value: BrowseTarget(server: target.server, pathData: f.pathData, title: f.name)) {
                    Label(f.name, systemImage: "folder.fill").foregroundStyle(.primary)
                }
            }
            if !loading && folders.isEmpty && error == nil {
                Text("하위 폴더 없음").foregroundStyle(.secondary)
            }
        }
        .overlay { if loading { ProgressView() } }
        .navigationTitle(target.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("취소") { cancel() } }
        }
        .safeAreaInset(edge: .bottom) {
            Button { choose(target.pathData) } label: {
                Text(blocked ? "여기로는 옮길 수 없어요" : "여기로 옮기기 (\(request.items.count)개)")
                    .bold().frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(blocked)
            .padding()
            .background(.bar)
        }
        .task {
            let t = target
            do {
                let list = try await runBlocking { try FTPPool.shared.with(t.server) { try $0.list(t.pathData) } }
                folders = list.filter { $0.isDirectory && $0.name != LoudnessStore.remoteFolderName }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            } catch { self.error = error.localizedDescription }
            loading = false
        }
    }
}
