import UIKit

/// 첫 화면 썸네일을 작은 그림 파일로 저장해 두고, 앱을 켤 때 사진 앱보다 먼저 보여준다.
/// 탭·앨범마다 앞쪽 48개만 기억하고, 어느 화면에도 안 쓰이는 그림은 지운다 (전체 몇 MB 이내).
enum ThumbCache {
    static let perScreen = 48
    private static let lock = NSLock()
    nonisolated(unsafe) private static var manifest: [String: [String]] = [:]
    nonisolated(unsafe) private static var wanted: Set<String> = []
    nonisolated(unsafe) private static var writtenThisRun: Set<String> = []
    nonisolated(unsafe) private static var loaded = false
    nonisolated(unsafe) private static var savePending = false

    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("thumbs")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static func file(_ id: String) -> URL {
        dir.appendingPathComponent(id.replacingOccurrences(of: "/", with: "_") + ".jpg")
    }
    private static var manifestURL: URL { dir.appendingPathComponent("manifest.json") }

    private static func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let d = try? Data(contentsOf: manifestURL),
           let m = try? JSONDecoder().decode([String: [String]].self, from: d) {
            manifest = m
            wanted = Set(m.values.joined())
        }
    }

    /// 저장된 그림 (없으면 nil). 작은 파일이라 바로 읽는다
    static func read(_ id: String) -> UIImage? {
        lock.lock(); loadIfNeeded(); let ok = wanted.contains(id); lock.unlock()
        guard ok, let d = try? Data(contentsOf: file(id)) else { return nil }
        return UIImage(data: d)
    }

    /// 이 화면의 앞쪽 항목들을 기억 대상으로
    static func note(key: String, ids: [String]) {
        let first = Array(ids.prefix(perScreen))
        lock.lock()
        loadIfNeeded()
        guard manifest[key] != first else { lock.unlock(); return }
        manifest[key] = first
        wanted = Set(manifest.values.joined())
        let schedule = !savePending
        savePending = true
        lock.unlock()
        if schedule {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { saveAndClean() }
        }
    }

    /// 사진 앱에서 받은 썸네일을 (기억 대상이면) 작게 줄여 저장
    static func store(_ id: String, _ image: UIImage) {
        lock.lock()
        loadIfNeeded()
        guard wanted.contains(id), !writtenThisRun.contains(id) else { lock.unlock(); return }
        writtenThisRun.insert(id)
        lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            let side: CGFloat = 200
            let s = image.size
            let scale = min(1, side / max(1, min(s.width, s.height)))
            let size = CGSize(width: s.width * scale, height: s.height * scale)
            let fmt = UIGraphicsImageRendererFormat.default()
            fmt.scale = 1
            let small = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            if let d = small.jpegData(compressionQuality: 0.72) { try? d.write(to: file(id), options: .atomic) }
        }
    }

    private static func saveAndClean() {
        lock.lock()
        savePending = false
        let m = manifest, keep = wanted
        lock.unlock()
        if let d = try? JSONEncoder().encode(m) { try? d.write(to: manifestURL, options: .atomic) }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        let keepNames = Set(keep.map { $0.replacingOccurrences(of: "/", with: "_") + ".jpg" })
        for f in files where f.pathExtension == "jpg" && !keepNames.contains(f.lastPathComponent) {
            try? fm.removeItem(at: f)
        }
    }
}
