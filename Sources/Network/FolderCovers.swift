import SwiftUI
import ImageIO
import UniformTypeIdentifiers

/// FTP 폴더 썸네일.
/// 서버의 '부모 폴더/.photoviewer/covers/<폴더 이름>.jpg'에 둔다 → 다른 기기에서도 같은 썸네일.
/// 폴더 화면을 열 때 covers 폴더 목록을 한 번만 받아 썸네일이 있는 폴더만 그림을 받는다.
enum FolderCovers {
    private static let mem = NSCache<NSString, UIImage>()
    private static let disk: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("folder-covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func coversDir(_ parent: Data) -> Data {
        RemoteItem.childPath(parent: RemoteItem.childPath(parent: parent, nameBytes: Data(LoudnessStore.remoteFolderName.utf8)),
                             nameBytes: Data("covers".utf8))
    }

    /// 폴더 하나의 썸네일 파일 경로 (이름 바이트 그대로 + .jpg)
    static func coverPath(parent: Data, folderNameBytes: Data) -> Data {
        var n = folderNameBytes
        n.append(contentsOf: Array(".jpg".utf8))
        return RemoteItem.childPath(parent: coversDir(parent), nameBytes: n)
    }

    /// 이 폴더 안 하위 폴더들의 썸네일 파일 목록: 폴더 이름 → 썸네일 파일
    static func list(_ c: FTPConnection, parent: Data) -> [String: RemoteItem] {
        guard let files = try? c.list(coversDir(parent)) else { return [:] }
        var out: [String: RemoteItem] = [:]
        for f in files where !f.isDirectory && f.name.lowercased().hasSuffix(".jpg") {
            out[String(f.name.dropLast(4))] = f
        }
        return out
    }

    private static func key(_ server: ServerConfig, _ file: RemoteItem) -> String {
        "\(server.id.uuidString)|\(file.pathData.base64EncodedString())|\(file.size ?? 0)"
    }

    static func cached(_ server: ServerConfig, _ file: RemoteItem) -> UIImage? {
        let k = key(server, file)
        if let m = mem.object(forKey: k as NSString) { return m }
        let url = disk.appendingPathComponent(sha(k) + ".jpg")
        if let d = try? Data(contentsOf: url), let img = UIImage(data: d) {
            mem.setObject(img, forKey: k as NSString)
            return img
        }
        return nil
    }

    static func load(_ c: FTPConnection, _ server: ServerConfig, _ file: RemoteItem) -> UIImage? {
        if let img = cached(server, file) { return img }
        var data = Data()
        _ = try? c.retrieve(file.pathData, offset: 0) { chunk in
            data.append(contentsOf: chunk)
            return data.count < 2 << 20
        }
        guard let img = UIImage(data: data) else { return nil }
        let k = key(server, file)
        mem.setObject(img, forKey: k as NSString)
        try? data.write(to: disk.appendingPathComponent(sha(k) + ".jpg"))
        return img
    }

    static func save(_ c: FTPConnection, parent: Data, folderNameBytes: Data, jpeg: Data) throws {
        let pv = RemoteItem.childPath(parent: parent, nameBytes: Data(LoudnessStore.remoteFolderName.utf8))
        try? c.makeDir(pv)
        try? c.makeDir(coversDir(parent))
        try c.store(coverPath(parent: parent, folderNameBytes: folderNameBytes), data: jpeg)
    }

    static func remove(_ c: FTPConnection, parent: Data, folderNameBytes: Data) {
        try? c.delete(coverPath(parent: parent, folderNameBytes: folderNameBytes))
    }

    /// 폴더 이름이 바뀌거나 옮겨질 때 썸네일도 따라가게
    static func follow(_ c: FTPConnection, from: Data, to: Data) {
        let a = coverPath(parent: FileOps.parent(from), folderNameBytes: FileOps.nameBytes(from))
        let b = coverPath(parent: FileOps.parent(to), folderNameBytes: FileOps.nameBytes(to))
        if (try? c.rename(a, to: b)) != nil { return }
        if FileOps.parent(from) != FileOps.parent(to) {
            let pv = RemoteItem.childPath(parent: FileOps.parent(to), nameBytes: Data(LoudnessStore.remoteFolderName.utf8))
            try? c.makeDir(pv)
            try? c.makeDir(coversDir(FileOps.parent(to)))
            try? c.rename(a, to: b)
        }
    }

    /// 썸네일용으로 줄이기: 3:2로 가운데 잘라 480×320 JPEG
    static func makeJPEG(_ img: UIImage) -> Data? {
        let target = CGSize(width: 480, height: 320)
        let s = img.size
        guard s.width > 0, s.height > 0 else { return nil }
        let scale = max(target.width / s.width, target.height / s.height)
        let drawn = CGSize(width: s.width * scale, height: s.height * scale)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let out = UIGraphicsImageRenderer(size: target, format: fmt).image { _ in
            img.draw(in: CGRect(x: (target.width - drawn.width) / 2, y: (target.height - drawn.height) / 2,
                                width: drawn.width, height: drawn.height))
        }
        return out.jpegData(compressionQuality: 0.8)
    }

    /// 데이터에서 작게 디코딩 (큰 사진도 가볍게)
    static func downsample(_ data: Data, max px: CGFloat) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: px]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    private static func sha(_ s: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 16)
    }
}

/// 썸네일이 있는 폴더 아이콘: 노란 폴더 모양은 그대로 두고, 몸통 안에 그림을 넣는다 (한눈에 폴더로 보이게)
struct FolderCoverIcon: View {
    let image: UIImage
    var body: some View {
        ZStack(alignment: .bottom) {
            Image(systemName: "folder.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.yellow)
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 27)
                .clipShape(RoundedRectangle(cornerRadius: 3.5))
                .padding(.bottom, 4)
        }
        .frame(width: 54, height: 42)
    }
}

// MARK: - 폴더 안(하위 폴더 포함) 이미지에서 고르기

struct FolderImagePicker: View {
    let server: ServerConfig
    let folder: RemoteItem
    let onPick: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var images: [RemoteItem] = []
    @State private var scanning = true
    @State private var picking: RemoteItem?
    private static let limit = 400

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 4)], spacing: 4) {
                    ForEach(images) { it in
                        Button { pick(it) } label: {
                            RemoteThumb(server: server, item: it)
                                .aspectRatio(1, contentMode: .fill)
                                .overlay(alignment: .bottomLeading) {
                                    Text(it.name).font(.system(size: 9)).lineLimit(1)
                                        .padding(.horizontal, 4).padding(.vertical, 2)
                                        .background(.black.opacity(0.5)).foregroundStyle(.white)
                                }
                                .overlay { if picking == it { ZStack { Color.black.opacity(0.4); ProgressView().tint(.white) } } }
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .disabled(picking != nil)
                    }
                }
                .padding(4)
                if scanning {
                    HStack { ProgressView(); Text("이미지 찾는 중 \(images.count)개").font(.footnote) }.padding()
                } else if images.isEmpty {
                    Text("이 폴더 안에 이미지가 없어요").foregroundStyle(.secondary).padding(.top, 60)
                } else if images.count >= Self.limit {
                    Text("앞쪽 \(Self.limit)개만 보여요").font(.footnote).foregroundStyle(.secondary).padding()
                }
            }
            .navigationTitle(folder.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } } }
            .task { await scan() }
        }
    }

    /// 하위 폴더까지 차례로 훑어 이미지 모으기 (가까운 폴더부터)
    private func scan() async {
        var queue = [folder.pathData]
        var depth = [0]
        while !queue.isEmpty, images.count < Self.limit, !Task.isCancelled {
            let dir = queue.removeFirst()
            let d = depth.removeFirst()
            let s = server
            guard let list = try? await runBlocking({ try FTPPool.shared.with(s) { try $0.list(dir) } }) else { continue }
            let sorted = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            images.append(contentsOf: sorted.filter { $0.kind == .image }.prefix(Self.limit - images.count))
            if d < 5 {
                for sub in sorted where sub.isDirectory && !sub.name.hasPrefix(".") {
                    queue.append(sub.pathData); depth.append(d + 1)
                }
            }
        }
        scanning = false
    }

    private func pick(_ it: RemoteItem) {
        picking = it
        Task {
            if let d = try? await RemoteFetch.data(server, it, limit: 30 << 20),
               let img = FolderCovers.downsample(d, max: 1000) {
                onPick(img)
                dismiss()
            }
            picking = nil
        }
    }
}

/// FTP 이미지 작은 미리보기 (고르기 화면용)
private struct RemoteThumb: View {
    let server: ServerConfig
    let item: RemoteItem
    @State private var img: UIImage?
    var body: some View {
        Color.secondary.opacity(0.15)
            .overlay {
                if let img {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .clipped()
            .task {
                if let d = try? await RemoteFetch.data(server, item, limit: 30 << 20) {
                    img = await Task.detached { FolderCovers.downsample(d, max: 240) }.value
                }
            }
    }
}
