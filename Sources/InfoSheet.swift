import SwiftUI
import Photos
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

struct InfoSheet: View {
    let asset: PHAsset
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var caption = ""
    @State private var original = ""
    @State private var filename = ""
    @State private var format = ""
    @State private var fileSize: Int64?
    @State private var fps: Double?
    @State private var frames: Int?
    @State private var animDuration: Double?
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                Section("메모") {
                    TextField("메모 추가", text: $caption, axis: .vertical)
                        .lineLimit(3...12)
                }
                Section("정보") {
                    if let d = asset.creationDate {
                        LabeledContent("날짜", value: d.formatted(date: .long, time: .shortened))
                    }
                    if !filename.isEmpty { LabeledContent("파일", value: filename) }
                    if !format.isEmpty { LabeledContent("형식", value: format) }
                    LabeledContent("해상도", value: "\(asset.pixelWidth) × \(asset.pixelHeight)")
                    LabeledContent("용량") {
                        if let fileSize {
                            Text(fileSize.formatted(.byteCount(style: .file)))
                        } else {
                            ProgressView()
                        }
                    }
                    if asset.mediaType == .video {
                        LabeledContent("길이", value: fmt(asset.duration))
                    } else if let animDuration {
                        LabeledContent("길이", value: String(format: "%.2f초", animDuration))
                    }
                    if let frames { LabeledContent("프레임 수", value: "\(frames)") }
                    if let fps { LabeledContent("FPS", value: String(format: "%.2f", fps)) }
                }
            }
            .navigationTitle("정보")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") { save() }.disabled(saving || caption == original)
                }
            }
            .alert("메모를 저장하지 못했어요", isPresented: $failed) { Button("확인") {} }
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
    }

    private func fmt(_ s: Double) -> String {
        Duration.seconds(s).formatted(.time(pattern: .minuteSecond))
    }

    private func load() async {
        let m = asset.extendedMetadata
        caption = m.caption ?? ""
        original = caption
        filename = m.originalFilename ?? ""
        if let r = PhotoLibrary.originalResource(asset) {
            if let t = UTType(r.uniformTypeIdentifier) {
                format = t.preferredFilenameExtension?.uppercased() ?? t.localizedDescription ?? ""
            }
            if let n = r.value(forKey: "fileSize") as? NSNumber { fileSize = n.int64Value }
        }
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            let av: AVAsset? = await withCheckedContinuation { cont in
                PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { a, _, _ in
                    cont.resume(returning: a)
                }
            }
            if let track = try? await av?.loadTracks(withMediaType: .video).first,
               let rate = try? await track.load(.nominalFrameRate), rate > 0 {
                fps = Double(rate)
            }
        } else if library.isAnimated(asset) || PhotoLibrary.mayAnimate(asset),
                  let data = await PhotoLibrary.originalData(asset) {
            if fileSize == nil { fileSize = Int64(data.count) }
            let info = await Task.detached { Self.animationInfo(data) }.value
            library.record(asset, animated: info != nil)
            if let info {
                frames = info.frames
                animDuration = info.duration
                if info.duration > 0 { fps = Double(info.frames) / info.duration }
            }
        }
        if fileSize == nil { fileSize = 0 }
    }

    nonisolated static func frameCount(_ data: Data) -> Int {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return 0 }
        return CGImageSourceGetCount(src)
    }

    nonisolated static func animationInfo(_ data: Data) -> (frames: Int, duration: Double)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let n = CGImageSourceGetCount(src)
        guard n > 1 else { return nil }
        var total = 0.0
        for i in 0..<n {
            let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
            let dict = (props?[kCGImagePropertyWebPDictionary]
                        ?? props?[kCGImagePropertyGIFDictionary]
                        ?? props?[kCGImagePropertyPNGDictionary]) as? [CFString: Any]
            var d = (dict?[kCGImagePropertyWebPUnclampedDelayTime]
                     ?? dict?[kCGImagePropertyGIFUnclampedDelayTime]
                     ?? dict?[kCGImagePropertyAPNGUnclampedDelayTime]) as? Double ?? 0
            if d <= 0 {
                d = (dict?[kCGImagePropertyWebPDelayTime]
                     ?? dict?[kCGImagePropertyGIFDelayTime]
                     ?? dict?[kCGImagePropertyAPNGDelayTime]) as? Double ?? 0.1
            }
            total += d
        }
        return (n, total)
    }

    private func save() {
        saving = true
        Task {
            if await library.setCaption(asset, caption) { original = caption; dismiss() } else { failed = true }
            saving = false
        }
    }
}
