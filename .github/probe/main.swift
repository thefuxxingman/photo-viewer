import Foundation
import AVFoundation

@MainActor func test(_ label: String, _ files: [String], vc: Bool?, loop: Bool = false) async {
    let avs = files.map { AVURLAsset(url: URL(fileURLWithPath: $0)) as AVAsset }
    guard let run = await RunBuilder.build(avAssets: avs, repeatToFill: loop, useVideoComposition: vc) else { print("\(label): build nil"); return }
    let item = AVPlayerItem(asset: run.composition)
    item.videoComposition = run.videoComposition
    let out = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
    item.add(out)
    let p = AVQueuePlayer()
    var looper: AVPlayerLooper?
    if loop { looper = AVPlayerLooper(player: p, templateItem: item) } else { p.insert(item, after: nil) }
    p.isMuted = true
    try? await Task.sleep(for: .milliseconds(300))
    let cur = { p.currentItem ?? item }
    for _ in 0..<50 { if cur().status != .unknown { break }; try? await Task.sleep(for: .milliseconds(100)) }
    var frames: [String] = []
    let live = cur()
    if loop, !live.outputs.contains(where: { $0 is AVPlayerItemVideoOutput }) { live.add(out) }
    if live.status == .readyToPlay {
        p.play()
        for sec in [1.0, 4.0, 7.0, 10.0] {
            let deadline = Date().addingTimeInterval(12)
            while p.currentTime().seconds < sec && Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            let t = cur().currentTime()
            frames.append(out.hasNewPixelBuffer(forItemTime: t) || out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) != nil ? "✓\(Int(sec))s" : "✗\(Int(sec))s")
        }
    }
    _ = looper
    print("\(label): looperStatus=\(looper.map { "\($0.status.rawValue) \($0.error?.localizedDescription ?? "")" } ?? "-") status=\(cur().status.rawValue) err=\(cur().error?.localizedDescription ?? "-") vc=\(run.videoComposition != nil) len=\(String(format: "%.1f", run.length)) frames=\(frames)")
}
@main struct Main { static func main() async {
let a = CommandLine.arguments
await test("LOOP same-size auto", [a[1], a[2]], vc: nil, loop: true)
await test("LOOP same-size forced VC", [a[1], a[2]], vc: true, loop: true)
await test("LOOP mixed(VC)", [a[1], a[3]], vc: nil, loop: true)
} }
