import SwiftUI
import LocalAuthentication
import CryptoKit

/// 사이드 탭에 보여 줄 FTP 폴더 하나 (서버 처음 폴더부터의 길을 통째로 기억해서, 들어간 뒤 뒤로 가기가 자연스럽게)
struct FolderLink: Codable, Hashable, Identifiable {
    struct Step: Codable, Hashable { var p: Data; var t: String }
    var server: UUID
    var steps: [Step]

    var path: Data { steps.last?.p ?? Data() }
    var title: String { steps.last?.t ?? "" }
    /// 이름이 같은 폴더를 구분하려고 옆에 붙이는 위 폴더 이름
    var parentTitle: String { steps.count > 1 ? steps[steps.count - 2].t : "" }
    var id: String { server.uuidString + "|" + path.base64EncodedString() }

    init?(_ stack: [BrowseTarget]) {
        guard let s = stack.first?.server else { return nil }
        server = s.id
        steps = stack.map { Step(p: $0.pathData, t: $0.title) }
    }

    func stack(_ s: ServerConfig) -> [BrowseTarget] { steps.map { BrowseTarget(server: s, pathData: $0.p, title: $0.t) } }
}

/// 즐겨찾기 폴더와 최근 폴더. 기기에 저장해 두므로 사이드 탭을 열 때 서버에 접속하지 않는다
@Observable
final class FolderShortcuts {
    static let shared = FolderShortcuts()
    private(set) var favorites: [FolderLink] = []
    private(set) var recents: [FolderLink] = []
    /// 폴더 썸네일 (있는 것만)
    private(set) var covers: [String: UIImage] = [:]
    @ObservationIgnored private var seenCovers: [String: UIImage] = [:]

    private static let favKey = "ftpFavFolders", recKey = "ftpRecentFolders"
    private static let coverDir: URL = {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("shortcut-covers")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    private init() {
        favorites = Self.read(Self.favKey); recents = Self.read(Self.recKey)
        for l in favorites + recents { if let m = UIImage(contentsOfFile: Self.coverFile(l.id).path) { covers[l.id] = m } }
    }

    private static func read(_ k: String) -> [FolderLink] {
        UserDefaults.standard.data(forKey: k).flatMap { try? JSONDecoder().decode([FolderLink].self, from: $0) } ?? []
    }
    private func save() {
        let e = JSONEncoder()
        UserDefaults.standard.set(try? e.encode(favorites), forKey: Self.favKey)
        UserDefaults.standard.set(try? e.encode(recents), forKey: Self.recKey)
    }

    // MARK: 즐겨찾기·최근

    static func id(_ server: ServerConfig, _ path: Data) -> String { server.id.uuidString + "|" + path.base64EncodedString() }
    func isFavorite(_ server: ServerConfig, _ path: Data) -> Bool { let i = Self.id(server, path); return favorites.contains { $0.id == i } }

    func toggleFavorite(_ stack: [BrowseTarget]) {
        guard let l = FolderLink(stack) else { return }
        if favorites.contains(where: { $0.id == l.id }) { favorites.removeAll { $0.id == l.id } }
        else { favorites.append(l); keepCover(l.id) }
        save()
    }

    /// 이 폴더의 파일을 재생하거나 열었을 때. 열 때마다 암호를 묻는 서버는 아예 남기지 않는다
    func opened(_ stack: [BrowseTarget]) {
        guard let s = stack.first?.server, s.lock != 3, stack.count > 1, let l = FolderLink(stack), recents.first?.id != l.id else { return }
        recents.removeAll { $0.id == l.id }
        recents.insert(l, at: 0)
        if recents.count > 20 { recents.removeLast(recents.count - 20) }
        keepCover(l.id)
        save()
    }

    func remove(_ l: FolderLink) { favorites.removeAll { $0.id == l.id }; recents.removeAll { $0.id == l.id }; save() }
    func removeRecent(_ l: FolderLink) { recents.removeAll { $0.id == l.id }; save() }
    func clearRecents() { recents = []; save() }

    /// 끌어다 놓기: from을 to 자리로
    func move(_ from: String, to: String) {
        guard from != to, let a = favorites.firstIndex(where: { $0.id == from }), let b = favorites.firstIndex(where: { $0.id == to }) else { return }
        let l = favorites.remove(at: a)
        favorites.insert(l, at: min(b, favorites.count))
        save()
    }

    // MARK: 앱에서 폴더를 바꾸면 따라가기 (백그라운드에서 불릴 수 있음)

    static func follow(_ server: ServerConfig, from: Data, to: Data) {
        DispatchQueue.main.async { shared.follow(server, from, to) }
    }
    static func deleted(_ server: ServerConfig, _ path: Data) {
        DispatchQueue.main.async {
            let me = shared
            let gone = { (l: FolderLink) in l.server == server.id && l.steps.contains { $0.p == path } }
            guard me.favorites.contains(where: gone) || me.recents.contains(where: gone) else { return }
            me.favorites.removeAll(where: gone); me.recents.removeAll(where: gone)
            me.save()
        }
    }

    private func follow(_ server: ServerConfig, _ from: Data, _ to: Data) {
        var changed = false
        func fix(_ l: FolderLink) -> FolderLink {
            guard l.server == server.id, let k = l.steps.firstIndex(where: { $0.p == from }), let root = l.steps.first else { return l }
            changed = true
            var n = l
            // 바뀐 폴더까지의 길을 새 경로에서 다시 만들고, 그 아래는 앞부분만 바꾼다
            var steps = [root]
            var rest = to.dropFirst(root.p.count)
            while rest.first == 0x2F { rest = rest.dropFirst() }
            var cur = root.p
            for part in rest.split(separator: 0x2F) {
                cur = RemoteItem.childPath(parent: cur, nameBytes: Data(part))
                steps.append(.init(p: cur, t: Self.name(Data(part), server)))
            }
            for s in l.steps.dropFirst(k + 1) { steps.append(.init(p: to + s.p.dropFirst(from.count), t: s.t)) }
            n.steps = steps
            if let m = covers[l.id] { covers[n.id] = m; Self.write(m, n.id) }
            return n
        }
        let f = favorites.map(fix), r = recents.map(fix)
        if changed { favorites = f; recents = r; save() }
    }

    private static func name(_ d: Data, _ s: ServerConfig) -> String {
        if s.encoding != .cp949, let u = String(data: d, encoding: .utf8) { return u }
        return String(data: d, encoding: TextDecoding.cp949) ?? String(decoding: d, as: UTF8.self)
    }

    // MARK: 썸네일

    /// 폴더 화면이 받아 온 썸네일을 알려 준다
    func sawCover(_ server: ServerConfig, _ path: Data, _ img: UIImage?) {
        let i = Self.id(server, path)
        seenCovers[i] = img
        if covers[i] !== img, favorites.contains(where: { $0.id == i }) || recents.contains(where: { $0.id == i }) {
            covers[i] = img
            if let img { Self.write(img, i) } else { try? FileManager.default.removeItem(at: Self.coverFile(i)) }
        }
    }
    private func keepCover(_ i: String) {
        guard let m = seenCovers[i], covers[i] !== m else { return }
        covers[i] = m; Self.write(m, i)
    }
    private static func write(_ m: UIImage, _ i: String) {
        let u = coverFile(i)
        DispatchQueue.global(qos: .utility).async { try? m.preparingThumbnail(of: CGSize(width: 120, height: 80))?.jpegData(compressionQuality: 0.8)?.write(to: u) }
    }
    private static func coverFile(_ i: String) -> URL {
        coverDir.appendingPathComponent(SHA256.hash(data: Data(i.utf8)).map { String(format: "%02x", $0) }.joined() + ".jpg")
    }

    // MARK: 들어가기

    /// 잠긴 서버면 Face ID를 거친 뒤 그 폴더로
    static func open(_ l: FolderLink, _ s: ServerConfig) {
        let go = {
            if FTPPresenter.shared.mode == .full { FTPPresenter.shared.minimize() }
            SidebarModel.shared.go(.ftp)
            FTPRouter.shared.jumpRequest = l.stack(s)
        }
        guard ServerLock.needsUnlock(s) else { go(); return }
        LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "\(s.displayTitle) 열기") { ok, _ in
            if ok { DispatchQueue.main.async { ServerLock.passed(s); go() } }
        }
    }
}

// MARK: - 사이드 탭에 들어가는 목록

struct FolderShortcutList: View {
    @EnvironmentObject private var servers: ServerStore
    private var model = FolderShortcuts.shared
    @AppStorage("sideRecentsHidden") private var recentsHidden = false
    @State private var over: String?

    private func server(_ l: FolderLink) -> ServerConfig? { servers.servers.first { $0.id == l.server } }

    /// 최근: 즐겨찾기에 있는 것과, 지금 암호를 풀어야 하는 서버의 폴더는 뺀다
    private var recents: [FolderLink] {
        let fav = Set(model.favorites.map(\.id))
        return Array(model.recents.filter { l in !fav.contains(l.id) && server(l).map { !ServerLock.needsUnlock($0) } == true }.prefix(5))
    }

    var body: some View {
        let favs = model.favorites.filter { server($0) != nil }
        VStack(alignment: .leading, spacing: 2) {
            title("즐겨찾기 폴더")
            if favs.isEmpty {
                Text("FTP에서 폴더를 꾹 눌러 추가하세요").font(.caption).foregroundStyle(.tertiary).padding(.horizontal, 10).padding(.vertical, 6)
            }
            ForEach(favs) { l in
                row(l, favorite: true)
                    .overlay(alignment: .top) { if over == l.id { Capsule().fill(Color.accentColor).frame(height: 3) } }
                    .draggable(l.id)
                    .dropDestination(for: String.self) { ids, _ in
                        guard let f = ids.first else { return false }
                        withAnimation(.snappy) { model.move(f, to: l.id) }
                        return true
                    } isTargeted: { on in if on { over = l.id } else if over == l.id { over = nil } }
            }
            if !recents.isEmpty {
                Button { withAnimation(.snappy) { recentsHidden.toggle() } } label: {
                    HStack { title("최근 폴더"); Spacer(); Image(systemName: recentsHidden ? "chevron.right" : "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.tertiary).padding(.trailing, 12) }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.top, 12)
                if !recentsHidden { ForEach(recents) { row($0, favorite: false) } }
            }
        }
    }

    private func title(_ t: String) -> some View {
        Text(t).font(.caption.weight(.bold)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 3)
    }

    @ViewBuilder private func row(_ l: FolderLink, favorite: Bool) -> some View {
        if let s = server(l) {
            Button { FolderShortcuts.open(l, s) } label: {
                HStack(spacing: 10) {
                    if let m = model.covers[l.id] {
                        Image(uiImage: m).resizable().scaledToFill().frame(width: 34, height: 26).clipShape(.rect(cornerRadius: 5))
                    } else {
                        Image(systemName: "folder.fill").foregroundStyle(.yellow).frame(width: 34)
                    }
                    Text(l.title).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if ServerLock.needsUnlock(s) { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary) }
                    if !l.parentTitle.isEmpty {
                        Text(l.parentTitle).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).frame(maxWidth: 70, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button { model.toggleFavorite(l.stack(s)) } label: { Label(favorite ? "즐겨찾기에서 빼기" : "즐겨찾기에 추가", systemImage: favorite ? "star.slash" : "star") }
                if !favorite {
                    Button { model.removeRecent(l) } label: { Label("최근에서 지우기", systemImage: "xmark") }
                    Button(role: .destructive) { model.clearRecents() } label: { Label("최근 폴더 모두 지우기", systemImage: "trash") }
                }
            }
        }
    }
}
