import SwiftUI
import AVFoundation
import ImageIO

/// FTP 파일 썸네일.
/// - 직접 정한 썸네일: 서버의 '폴더/.photoviewer/thumbs/<파일 이름>.jpg' (다른 기기에서도 같음)
/// - 자동 썸네일: 사진은 사진에서, 음악은 파일 속 앨범 그림, 영상은 한 장면. 휴대폰에만 보관
enum FileThumbs {
    static func thumbsDir(_ parent: Data) -> Data {
        RemoteItem.childPath(parent: RemoteItem.childPath(parent: parent, nameBytes: Data(LoudnessStore.remoteFolderName.utf8)),
                             nameBytes: Data("thumbs".utf8))
    }

    static func customPath(_ file: Data) -> Data {
        var n = FileOps.nameBytes(file)
        n.append(contentsOf: Array(".jpg".utf8))
        return RemoteItem.childPath(parent: thumbsDir(FileOps.parent(file)), nameBytes: n)
    }

    /// 이 폴더 파일들의 직접 정한 썸네일 목록: 파일 이름 → 썸네일 파일
    static func listCustom(_ c: FTPConnection, parent: Data) -> [String: RemoteItem] {
        guard let files = try? c.list(thumbsDir(parent)) else { return [:] }
        var out: [String: RemoteItem] = [:]
        for f in files where !f.isDirectory && f.name.lowercased().hasSuffix(".jpg") {
            out[String(f.name.dropLast(4))] = f
        }
        return out
    }

    static func saveCustom(_ c: FTPConnection, file: Data, jpeg: Data) throws {
        let parent = FileOps.parent(file)
        try? c.makeDir(RemoteItem.childPath(parent: parent, nameBytes: Data(LoudnessStore.remoteFolderName.utf8)))
        try? c.makeDir(thumbsDir(parent))
        try c.store(customPath(file), data: jpeg)
    }

    static func removeCustom(_ c: FTPConnection, file: Data) { try? c.delete(customPath(file)) }

    /// 직접 정한 썸네일: 가운데를 정사각형으로 잘라 300×300
    static func makeJPEG(_ img: UIImage) -> Data? {
        let side: CGFloat = 300
        let s = img.size
        guard s.width > 0, s.height > 0 else { return nil }
        let scale = max(side / s.width, side / s.height)
        let w = s.width * scale, h = s.height * scale
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: fmt).image { _ in
            img.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        }.jpegData(compressionQuality: 0.8)
    }

    /// 파일 이름이 바뀌거나 옮겨질 때 직접 정한 썸네일도 따라가게
    static func follow(_ c: FTPConnection, from: Data, to: Data) {
        let a = customPath(from), b = customPath(to)
        if (try? c.rename(a, to: b)) != nil { return }
        if FileOps.parent(from) != FileOps.parent(to) {
            let p = FileOps.parent(to)
            try? c.makeDir(RemoteItem.childPath(parent: p, nameBytes: Data(LoudnessStore.remoteFolderName.utf8)))
            try? c.makeDir(thumbsDir(p))
            try? c.rename(a, to: b)
        }
    }

    // MARK: 자동 썸네일

    static func wants(_ item: RemoteItem) -> Bool {
        switch item.kind {
        case .image, .audio: return true
        case .video: return item.isNativePlayable
        default: return false
        }
    }

    private static let mem = NSCache<NSString, UIImage>()
    private static let disk: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("file-thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    /// 썸네일 만들기 줄: 한 번에 하나씩. 기다리는 동안은 스레드를 붙잡지 않고,
    /// 차례가 왔을 때 그 줄이 더 이상 화면에 없으면 건너뛴다.
    /// (예전엔 줄마다 스레드가 막혀 기다리다 앱 전체의 비동기 작업이 멈춰 폴더가 계속 '불러오는 중'이었다)
    private static let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        return q
    }()

    final class Want: @unchecked Sendable { var on = true }

    /// 화면에 보이는 줄에서 부른다. 줄이 사라지면(작업 취소) 차례가 와도 만들지 않음
    static func request(_ server: ServerConfig, _ item: RemoteItem) async -> UIImage? {
        let want = Want()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
                queue.addOperation {
                    guard want.on else { cont.resume(returning: nil); return }
                    cont.resume(returning: make(server, item))
                }
            }
        } onCancel: { want.on = false }
    }

    private static func key(_ server: ServerConfig, _ item: RemoteItem) -> String {
        "\(server.id.uuidString)|\(item.pathData.base64EncodedString())|\(item.size ?? -1)|\(item.modified?.timeIntervalSince1970 ?? 0)"
    }
    private static func file(_ k: String) -> URL {
        var h: UInt64 = 1469598103934665603
        for b in k.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return disk.appendingPathComponent(String(h, radix: 16))
    }

    /// 이미 만들어 둔 것 (없으면 nil, 만들 수 없는 파일이었으면 .none)
    enum Cached { case image(UIImage), none, missing }
    static func cached(_ server: ServerConfig, _ item: RemoteItem) -> Cached {
        let k = key(server, item)
        if let m = mem.object(forKey: k as NSString) { return .image(m) }
        let f = file(k)
        if FileManager.default.fileExists(atPath: f.path + ".none") { return .none }
        if let d = try? Data(contentsOf: f.appendingPathExtension("jpg")), let img = UIImage(data: d) {
            mem.setObject(img, forKey: k as NSString)
            return .image(img)
        }
        return .missing
    }

    /// 만들기 (오래 걸릴 수 있음: 백그라운드에서 부를 것)
    static func make(_ server: ServerConfig, _ item: RemoteItem) -> UIImage? {
        if case .image(let m) = cached(server, item) { return m }
        var img: UIImage?
        switch item.kind {
        case .image: img = imageThumb(server, item)
        case .audio: img = audioArt(server, item)
        case .video: img = videoFrame(server, item)
        default: break
        }
        let k = key(server, item)
        let f = file(k)
        if let img, let jpeg = img.jpegData(compressionQuality: 0.8) {
            mem.setObject(img, forKey: k as NSString)
            try? jpeg.write(to: f.appendingPathExtension("jpg"))
        } else {
            FileManager.default.createFile(atPath: f.path + ".none", contents: nil)
        }
        return img
    }

    private static func head(_ server: ServerConfig, _ item: RemoteItem, bytes: Int) -> Data? {
        var data = Data()
        _ = try? FTPPool.shared.with(server, lane: .background) { c in
            try c.retrieve(item.pathData, offset: 0) { chunk in
                data.append(contentsOf: chunk.prefix(bytes - data.count))
                return data.count < bytes
            }
        }
        return data.isEmpty ? nil : data
    }

    /// 사진: 앞부분만 받아 사진 속 작은 미리보기를 먼저 쓰고, 없으면 전체를 받아 줄인다
    private static func imageThumb(_ server: ServerConfig, _ item: RemoteItem) -> UIImage? {
        if let d = head(server, item, bytes: 256 * 1024), let src = CGImageSourceCreateWithData(d as CFData, nil) {
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 200]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) { return UIImage(cgImage: cg) }
            if (item.size ?? 0) <= 256 * 1024 { return FolderCovers.downsample(d, max: 200) }
        }
        guard (item.size ?? 0) < 40 << 20, let d = head(server, item, bytes: 40 << 20) else { return nil }
        return FolderCovers.downsample(d, max: 200)
    }

    /// 음악: 파일 앞쪽의 태그(ID3·FLAC)에서 앨범 그림만 꺼낸다. 그 밖의 형식은 아이폰에 맡김
    private static func audioArt(_ server: ServerConfig, _ item: RemoteItem) -> UIImage? {
        if item.ext == "mp3" || item.ext == "flac" {
            guard let first = head(server, item, bytes: 64 * 1024) else { return nil }
            var data = first
            let need = item.ext == "mp3" ? id3Size(first).map { $0 + 16 * 1024 } : flacMetaSize(first)
            if let need, need > data.count, need < 12 << 20 { data = head(server, item, bytes: need) ?? data }
            // MP3면 고정·가변도 같이 알아 둔다 (목록에 표시)
            Mp3Probe.note(server, item, head: data)
            let pic = item.ext == "mp3" ? id3Picture(data) : flacPicture(data)
            return pic.flatMap { FolderCovers.downsample($0, max: 200) }
        }
        let url = LocalStreamServer.shared.register(item, server: server, lane: .background)
        let asset = AVURLAsset(url: url)
        let sem = DispatchSemaphore(value: 0)
        var out: UIImage?
        Task.detached {
            if let meta = try? await asset.load(.commonMetadata) {
                for m in meta where m.commonKey == .commonKeyArtwork {
                    if let d = try? await m.load(.dataValue) { out = FolderCovers.downsample(d, max: 200); break }
                }
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 15)
        return out
    }

    /// 영상: 앞 10% 지점(최대 30초)의 한 장면
    private static func videoFrame(_ server: ServerConfig, _ item: RemoteItem) -> UIImage? {
        let url = LocalStreamServer.shared.register(item, server: server, lane: .background)
        return frame(AVURLAsset(url: url), at: nil, max: 240)
    }

    /// 영상 한 장면 (at이 nil이면 앞 10% 지점, 최대 30초)
    static func frame(_ asset: AVAsset, at: Double?, max px: CGFloat) -> UIImage? {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        if at != nil { gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero }
        gen.maximumSize = CGSize(width: px, height: px)
        let sem = DispatchSemaphore(value: 0)
        var out: UIImage?
        Task.detached {
            var t = at ?? 0
            if at == nil, let d = try? await asset.load(.duration), d.seconds.isFinite { t = min(30, d.seconds * 0.1) }
            if let (cg, _) = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)) { out = UIImage(cgImage: cg) }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 20)
        return out
    }

    // MARK: 태그 읽기 (앨범 그림만)

    private static func synchsafe(_ b: [UInt8]) -> Int { (Int(b[0]) << 21) | (Int(b[1]) << 14) | (Int(b[2]) << 7) | Int(b[3]) }

    static func id3Size(_ d: Data) -> Int? {
        let b = [UInt8](d.prefix(10))
        guard b.count == 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 else { return nil }
        return 10 + synchsafe(Array(b[6..<10]))
    }

    static func id3Picture(_ d: Data) -> Data? {
        let b = [UInt8](d)
        guard b.count > 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 else { return nil }
        let ver = Int(b[3])
        let end = min(b.count, 10 + synchsafe(Array(b[6..<10])))
        var p = 10
        if b[5] & 0x40 != 0, p + 4 <= end {   // 확장 헤더 건너뛰기
            let n = ver >= 4 ? synchsafe(Array(b[p..<p + 4])) : (Int(b[p]) << 24 | Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])) + 4
            p += n
        }
        while p + (ver == 2 ? 6 : 10) <= end {
            let id: String, size: Int, hdr: Int
            if ver == 2 {
                id = String(bytes: b[p..<p + 3], encoding: .ascii) ?? ""
                size = Int(b[p + 3]) << 16 | Int(b[p + 4]) << 8 | Int(b[p + 5]); hdr = 6
            } else {
                id = String(bytes: b[p..<p + 4], encoding: .ascii) ?? ""
                let s = Array(b[p + 4..<p + 8])
                size = ver >= 4 ? synchsafe(s) : (Int(s[0]) << 24 | Int(s[1]) << 16 | Int(s[2]) << 8 | Int(s[3])); hdr = 10
            }
            if size <= 0 || id.first == "\0" { break }
            let body = p + hdr, stop = min(end, body + size)
            if (id == "APIC" || id == "PIC"), body < stop {
                var q = body
                let enc = b[q]; q += 1
                if id == "PIC" { q += 3 } else { while q < stop && b[q] != 0 { q += 1 }; q += 1 }   // 형식
                q += 1   // 그림 종류
                if enc == 1 || enc == 2 {   // UTF-16 설명: 0 0 으로 끝
                    while q + 1 < stop && !(b[q] == 0 && b[q + 1] == 0) { q += 2 }; q += 2
                } else {
                    while q < stop && b[q] != 0 { q += 1 }; q += 1
                }
                if q < stop { return Data(b[q..<stop]) }
            }
            p = body + size
        }
        return nil
    }

    static func flacMetaSize(_ d: Data) -> Int? {
        let b = [UInt8](d)
        guard b.count > 8, b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 else { return nil }
        var p = 4
        while p + 4 <= b.count {
            let last = b[p] & 0x80 != 0
            let len = Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])
            p += 4 + len
            if last { return p }
        }
        return p + 4 * 1024 * 1024   // 아직 끝을 못 봤으면 넉넉히
    }

    static func flacPicture(_ d: Data) -> Data? {
        let b = [UInt8](d)
        guard b.count > 8, b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 else { return nil }
        func u32(_ i: Int) -> Int { Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) }
        var p = 4
        while p + 4 <= b.count {
            let last = b[p] & 0x80 != 0
            let type = b[p] & 0x7F
            let len = Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])
            let body = p + 4
            if type == 6, body + len <= b.count {
                var q = body + 4
                q += 4 + u32(q)          // MIME
                q += 4 + u32(q)          // 설명
                q += 16                  // 가로·세로·색 깊이·색 수
                let n = u32(q); q += 4
                if q + n <= b.count { return Data(b[q..<q + n]) }
            }
            p = body + len
            if last { break }
        }
        return nil
    }
}

/// 썸네일이 있는 파일 아이콘: 사진 위에 종류 표시(영상·음악)를 작게 얹어 무슨 파일인지 보이게
struct FileThumbIcon: View {
    let image: UIImage
    let kind: MediaKind
    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .bottomTrailing) {
                if kind == .video || kind == .audio {
                    Image(systemName: kind == .video ? "play.fill" : "music.note")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 17, height: 17)
                        .background(Color.black.opacity(0.6), in: Circle())
                        .offset(x: 3, y: 3)
                }
            }
            .frame(width: 54, height: 46)
    }
}

// MARK: - 영상 장면 골라 썸네일로

struct VideoFramePicker: View {
    let server: ServerConfig
    let item: RemoteItem
    let onPick: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var asset: AVURLAsset?
    @State private var duration: Double = 0
    @State private var t: Double = 0
    @State private var preview: UIImage?
    @State private var busy = false
    @State private var job = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ZStack {
                    Color.black
                    if let preview { Image(uiImage: preview).resizable().scaledToFit() }
                    if busy { ProgressView().tint(.white) }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                Text(formatTime(t)).font(.headline.monospacedDigit())
                Slider(value: $t, in: 0...max(1, duration)) { editing in if !editing { render() } }
                    .disabled(duration == 0)
                HStack {
                    Button { t = max(0, t - 1); render() } label: { Label("1초 앞", systemImage: "gobackward") }
                    Spacer()
                    Button { t = min(duration, t + 1); render() } label: { Label("1초 뒤", systemImage: "goforward") }
                }
                .font(.subheadline)
                Spacer()
            }
            .padding()
            .navigationTitle("장면 고르기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("이 장면으로") { pick() }.bold().disabled(preview == nil || busy)
                }
            }
            .task {
                let a = AVURLAsset(url: LocalStreamServer.shared.register(item, server: server))
                asset = a
                if let d = try? await a.load(.duration), d.seconds.isFinite { duration = d.seconds }
                t = min(30, duration * 0.1)
                render()
            }
        }
    }

    private func render() {
        guard let a = asset else { return }
        job += 1
        let my = job, at = t
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let img = FileThumbs.frame(a, at: at, max: 1000)
            DispatchQueue.main.async {
                guard my == job else { return }
                preview = img
                busy = false
            }
        }
    }

    private func pick() {
        guard let preview else { return }
        onPick(preview)
        dismiss()
    }
}
