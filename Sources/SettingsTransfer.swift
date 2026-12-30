import SwiftUI
import Photos
import UniformTypeIdentifiers

/// 설정 내보내기·가져오기. 앱을 지웠다 다시 깔거나 다른 기기로 옮길 때 쓴다.
/// 담는 것: 앱 설정 전부(서버 목록, 즐겨찾기·최근 폴더, 이어 보기, 필터·정렬, 자막·소리·PIP 등)와 직접 정한 사진 순서, 정리함.
/// 담지 않는 것: 비밀번호(키체인에만 있음), 다시 만들 수 있는 분석·썸네일·음악 캐시.
enum SettingsTransfer {
    struct Bundle: Codable {
        var format = 1
        var app = "PhotoViewer"
        var date = Date()
        /// UserDefaults 값 (종류가 여러 가지라 통째로 plist로)
        var defaults: Data
        /// 파일 이름 → 내용
        var files: [String: Data]
        /// 파일을 만든 기기의 사진 보관함과 달라서 사진 순서 등을 뺄지 (가져올 때 정한다)
        var skipPhotos: Bool?
    }

    struct Summary {
        var date: Date
        var servers: [String]
        var favorites: Int
        var orders: Int
        var samePhotos: Bool
        var data: Data
    }

    static let serversKey = "servers.v1"
    /// 사진 보관함의 식별자가 들어 있어 다른 기기에서는 뜻이 없는 것
    private static let photoKeys: Set<String> = ["albumOrder", "hiddenAlbums", "recentAlbums"]
    /// 옮길 필요가 없는 것 (다시 찾거나 다시 재는 값)
    private static let skipKeys: Set<String> = [AlbumTree.rootKey, "mp3Kind", "appTrash", "naiLabels", "charColors"]
    private static let systemPrefixes = ["Apple", "NS", "AK", "PK", "INNext", "WebKit", "com.apple", "MetalForceHUD", "UI", "_", "AddingEmoji", "TV"]

    private static func ours(_ key: String) -> Bool {
        !skipKeys.contains(key) && !systemPrefixes.contains { key.hasPrefix($0) }
    }

    private static var support: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static var pending: URL { support.appendingPathComponent("pending-settings.plist") }

    private static func ourFile(_ n: String) -> Bool {
        !n.contains("/") && (n == "inbox.json" || n == "backup-index.json" || (n.hasPrefix("order-") && n.hasSuffix(".json")))
    }

    // MARK: 내보내기

    static func makeData() throws -> Data {
        let d = UserDefaults.standard
        var all = Foundation.Bundle.main.bundleIdentifier.flatMap { d.persistentDomain(forName: $0) } ?? [:]
        if all[serversKey] == nil { all = d.dictionaryRepresentation() }
        let mine = all.filter { ours($0.key) }
        var files: [String: Data] = [:]
        for u in (try? FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? [] where ourFile(u.lastPathComponent) {
            files[u.lastPathComponent] = try? Data(contentsOf: u)
        }
        let b = Bundle(defaults: try PropertyListSerialization.data(fromPropertyList: mine, format: .binary, options: 0), files: files)
        let e = PropertyListEncoder(); e.outputFormat = .binary
        return try e.encode(b)
    }

    static func export() throws -> URL {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HHmm"
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoViewer 설정 \(f.string(from: Date())).plist")
        try makeData().write(to: u, options: .atomic)
        return u
    }

    // MARK: 가져오기

    static func inspect(_ data: Data) throws -> Summary {
        guard var b = try? PropertyListDecoder().decode(Bundle.self, from: data), b.app == "PhotoViewer", let dict = values(b) else {
            throw FTPError("PhotoViewer 설정 파일이 아니에요")
        }
        guard b.format == 1 else { throw FTPError("더 새 버전의 앱에서 만든 파일이에요. 앱을 먼저 업데이트해 주세요") }
        let same = samePhotos(b, dict)
        b.skipPhotos = !same
        let favs = (dict["ftpFavFolders"] as? Data).flatMap { try? JSONDecoder().decode([FolderLink].self, from: $0) } ?? []
        return Summary(date: b.date, servers: servers(dict[serversKey]).map(\.displayTitle), favorites: favs.count,
                       orders: b.files.keys.filter { $0.hasPrefix("order-") }.count, samePhotos: same,
                       data: try PropertyListEncoder().encode(b))
    }

    /// 지금 쓰고 있는 값들과 섞이지 않게, 저장만 해 두고 앱을 다시 켤 때 맨 먼저 적용한다
    static func stage(_ s: Summary) throws { try s.data.write(to: pending, options: .atomic) }

    /// 앱이 켜질 때 다른 것보다 먼저 부른다
    static func applyPending() {
        guard let data = try? Data(contentsOf: pending) else { return }
        try? FileManager.default.removeItem(at: pending)
        guard let b = try? PropertyListDecoder().decode(Bundle.self, from: data), let dict = values(b) else { return }
        let d = UserDefaults.standard
        let skip = b.skipPhotos ?? false
        for (k, v) in dict where ours(k) && k != serversKey {
            if skip && photoKeys.contains(k) { continue }
            d.set(v, forKey: k)
        }
        // 서버는 합친다: 파일에 있는 서버를 쓰고, 이 기기에만 있던 서버는 뒤에 남긴다
        let new = servers(dict[serversKey])
        var merged = new
        for old in servers(d.data(forKey: serversKey)) where !new.contains(where: { $0.id == old.id }) {
            if let twin = new.first(where: { $0.host == old.host && $0.port == old.port && $0.user == old.user && $0.path == old.path }) {
                // 같은 서버를 이 기기에서 따로 등록해 둔 경우: 비밀번호만 이어받는다
                if twin.password.isEmpty { Keychain.set(old.password, for: twin.id.uuidString) }
            } else { merged.append(old) }
        }
        if !merged.isEmpty, let e = try? JSONEncoder().encode(merged) { d.set(e, forKey: serversKey) }
        if !skip {
            for (n, c) in b.files where ourFile(n) { try? c.write(to: support.appendingPathComponent(n), options: .atomic) }
        }
    }

    private static func values(_ b: Bundle) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: b.defaults, options: [], format: nil)) as? [String: Any]
    }

    private static func servers(_ v: Any?) -> [ServerConfig] {
        (v as? Data).flatMap { try? JSONDecoder().decode([ServerConfig].self, from: $0) } ?? []
    }

    /// 파일에 적힌 사진·앨범이 이 기기에 있는지 (몇 개만 찾아본다). 하나도 없으면 다른 기기의 보관함
    private static func samePhotos(_ b: Bundle, _ dict: [String: Any]) -> Bool {
        var assets: [String] = [], albums: [String] = []
        for (n, c) in b.files where n.hasPrefix("order-") {
            assets += ((try? JSONDecoder().decode([String].self, from: c)) ?? []).prefix(100)
        }
        for k in photoKeys {
            if let a = dict[k] as? [String] { albums += a }
            else if let s = dict[k] as? String { albums += AlbumPrefs.decode(s) }
        }
        if assets.isEmpty && albums.isEmpty { return true }
        if !assets.isEmpty, PHAsset.fetchAssets(withLocalIdentifiers: assets, options: nil).count > 0 { return true }
        return !albums.isEmpty && (PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: albums, options: nil).count > 0
                                   || PHCollectionList.fetchCollectionLists(withLocalIdentifiers: albums, options: nil).count > 0)
    }

    #if targetEnvironment(simulator)
    /// 내보내기 → 값 바꾸기 → 가져오기 → 되돌아오는지 (시뮬레이터에서만)
    static func selfTest() -> String {
        let d = UserDefaults.standard
        var out: [String] = []
        func check(_ n: String, _ ok: Bool) { out.append((ok ? "통과 " : "실패 ") + n) }
        let before = d.data(forKey: serversKey)
        var a = ServerConfig(); a.title = "집 PC"; a.host = "192.0.2.1"; a.user = "u"
        d.set(try? JSONEncoder().encode([a]), forKey: serversKey)
        d.set(1.25, forKey: "pos.test"); d.set(Data([1, 2, 3]), forKey: "prefs.test"); d.set("[\"없는 앨범\"]", forKey: "albumOrder")
        let order = support.appendingPathComponent("order-selftest.json")
        try? Data("[\"없는 사진\"]".utf8).write(to: order)
        Keychain.set("hunter2-secret", for: a.id.uuidString)
        guard let data = try? makeData() else { return "실패 내보내기" }
        check("비밀번호가 파일에 없음", data.range(of: Data("hunter2".utf8)) == nil)
        var twin = a; twin.id = UUID()
        var other = ServerConfig(); other.title = "다른 서버"; other.host = "192.0.2.9"
        d.set(try? JSONEncoder().encode([twin, other]), forKey: serversKey)
        Keychain.set("", for: a.id.uuidString); Keychain.set("pw2", for: twin.id.uuidString)
        d.removeObject(forKey: "pos.test"); d.removeObject(forKey: "prefs.test"); d.set("[]", forKey: "albumOrder")
        try? FileManager.default.removeItem(at: order)
        guard let s = try? inspect(data) else { return "실패 파일 읽기" }
        check("다른 보관함으로 판정", !s.samePhotos)
        check("서버 이름 읽기", s.servers == ["집 PC"])
        try? stage(s); applyPending()
        let got = servers(d.data(forKey: serversKey))
        check("서버 합치기", got.map(\.displayTitle) == ["집 PC", "다른 서버"] && got.first?.id == a.id)
        check("같은 서버 비밀번호 이어받기", a.password == "pw2")
        check("이어 보기·보기 설정", d.double(forKey: "pos.test") == 1.25 && d.data(forKey: "prefs.test") == Data([1, 2, 3]))
        check("다른 기기면 사진 순서 뺌", d.string(forKey: "albumOrder") == "[]" && !FileManager.default.fileExists(atPath: order.path))
        check("한 번만 적용", !FileManager.default.fileExists(atPath: pending.path))
        check("엉뚱한 파일 거르기", (try? inspect(Data("hello".utf8))) == nil)
        for k in ["pos.test", "prefs.test", "albumOrder"] { d.removeObject(forKey: k) }
        d.set(before, forKey: serversKey)
        for x in [a, twin] { Keychain.set("", for: x.id.uuidString) }
        return out.joined(separator: "\n")
    }
    #endif
}

struct SettingsTransferSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var file: URL?
    @State private var picking = false
    @State private var found: SettingsTransfer.Summary?
    @State private var done = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let file {
                        ShareLink(item: file) { Label("설정 파일 내보내기", systemImage: "square.and.arrow.up") }
                    } else {
                        Label("준비 중", systemImage: "square.and.arrow.up").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("서버 목록, 즐겨찾기 폴더, 이어 보기, 각종 설정과 직접 정한 사진 순서가 담겨요. 앱을 지우면 앱 안의 파일도 사라지니 '파일에 저장'에서 iCloud Drive처럼 앱 밖에 두세요.\n\n비밀번호는 담지 않아요. 서버 주소와 아이디는 들어 있으니 다른 사람에게 보내지 마세요.")
                }
                Section {
                    Button { picking = true } label: { Label("설정 파일 가져오기", systemImage: "square.and.arrow.down") }
                } footer: {
                    Text("서버는 지금 있는 것과 합치고, 나머지 설정은 파일의 값으로 바뀌어요.")
                }
            }
            .navigationTitle("설정 백업")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } } }
            .onAppear {
                guard file == nil else { return }
                do { file = try SettingsTransfer.export() } catch { self.error = error.localizedDescription }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.propertyList, .data]) { r in
                do {
                    let u = try r.get()
                    let access = u.startAccessingSecurityScopedResource()
                    defer { if access { u.stopAccessingSecurityScopedResource() } }
                    found = try SettingsTransfer.inspect(Data(contentsOf: u))
                } catch { self.error = error.localizedDescription }
            }
            .alert("이 설정을 가져올까요?", isPresented: Binding(get: { found != nil }, set: { if !$0 { found = nil } }), presenting: found) { s in
                Button("가져오기") {
                    do { try SettingsTransfer.stage(s); DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { done = true } } catch { self.error = error.localizedDescription }
                }
                Button("취소", role: .cancel) {}
            } message: { s in
                Text(describe(s))
            }
            .alert("앱을 다시 켜면 적용돼요", isPresented: $done) {
                Button("지금 앱 닫기") { exit(0) }
            } message: {
                Text("닫힌 뒤 앱을 다시 열어 주세요. 서버 비밀번호는 비어 있으면 다시 입력해야 해요.")
            }
            .alert("오류", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("확인", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
    }

    private func describe(_ s: SettingsTransfer.Summary) -> String {
        var t = "\(s.date.formatted(date: .abbreviated, time: .shortened))에 만든 파일\n서버 \(s.servers.count)개 · 즐겨찾기 폴더 \(s.favorites)개"
        if s.orders > 0 && s.samePhotos { t += " · 사진 순서 \(s.orders)개" }
        if !s.samePhotos { t += "\n\n이 기기의 사진과 맞지 않아 사진·앨범 순서는 빼고 가져와요." }
        return t
    }
}

/// 사이드 탭 아래 도구 줄의 버튼
struct SettingsTransferButton: View {
    @State private var show = false
    var body: some View {
        Button { show = true } label: {
            Image(systemName: "gearshape.arrow.trianglehead.2.clockwise.rotate.90")
                .font(.title3).frame(width: 44, height: 44)
                .foregroundStyle(SideColor.dim)
                .background(Color.primary.opacity(0.06), in: .circle)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("설정 백업")
        .sheet(isPresented: $show) { SettingsTransferSheet() }
    }
}
