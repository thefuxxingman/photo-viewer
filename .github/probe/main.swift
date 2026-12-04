import Foundation
import AVFoundation

func test(_ label: String, _ files: [String], vc: Bool?) async {
    let avs = files.map { AVURLAsset(url: URL(fileURLWithPath: $0)) as AVAsset }
    guard let run = await RunBuilder.build(avAssets: avs, repeatToFill: false, useVideoComposition: vc) else { print("\(label): build nil"); return }
    let item = AVPlayerItem(asset: run.composition)
    item.videoComposition = run.videoComposition
    let out = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
    item.add(out)
    let p = AVPlayer(playerItem: item)
    p.isMuted = true
    for _ in 0..<50 { if item.status != .unknown { break }; try? await Task.sleep(for: .milliseconds(100)) }
    var frames: [String] = []
    if item.status == .readyToPlay {
        p.play()
        for sec in [1.0, 4.0, 7.0, 10.0] {
            let deadline = Date().addingTimeInterval(12)
            while p.currentTime().seconds < sec && Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            let t = item.currentTime()
            frames.append(out.hasNewPixelBuffer(forItemTime: t) || out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) != nil ? "✓\(Int(sec))s" : "✗\(Int(sec))s")
        }
    }
    print("\(label): status=\(item.status.rawValue) err=\(item.error?.localizedDescription ?? "-") vc=\(run.videoComposition != nil) len=\(String(format: "%.1f", run.length)) frames=\(frames)")
}
let a = CommandLine.arguments
await test("same-size auto", [a[1], a[2]], vc: nil)
await test("same-size forced VC", [a[1], a[2]], vc: true)
await test("mixed auto(VC)", [a[1], a[3]], vc: nil)
