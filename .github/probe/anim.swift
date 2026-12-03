import Foundation
import ImageIO

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let data = try! Data(contentsOf: url)
let src = CGImageSourceCreateWithData(data as CFData, nil)!
let n = CGImageSourceGetCount(src)
let p0 = CGImageSourceCopyPropertiesAtIndex(src, 1, nil) as! [CFString: Any]
let w = p0[kCGImagePropertyWebPDictionary] as? [CFString: Any]
print("frames:", n, "delay:", w?[kCGImagePropertyWebPDelayTime] ?? "-", "unclamped:", w?[kCGImagePropertyWebPUnclampedDelayTime] ?? "-")

var count = 0
var t0: Date?
CGAnimateImageDataWithBlock(data as CFData, nil) { _, _, _ in
    if t0 == nil { t0 = Date() }
    count += 1
}
RunLoop.main.run(until: Date().addingTimeInterval(4))
let el = Date().timeIntervalSince(t0 ?? Date())
print(String(format: "CGAnimateImage: %d frames in %.2fs -> %.1f fps (file says %.1f fps)", count, el, Double(count)/el, 1.0 / ((w?[kCGImagePropertyWebPUnclampedDelayTime] as? Double) ?? 1)))

// 같은 머신에서 순차 디코딩 속도 (픽셀까지 실제로 풀기)
let ctx = CGContext(data: nil, width: 540, height: 540, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
let s2 = CGImageSourceCreateWithData(data as CFData, nil)!
let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
let d0 = Date()
for i in 0..<n {
    if let img = CGImageSourceCreateImageAtIndex(s2, i, opts) { ctx.draw(img, in: CGRect(x: 0, y: 0, width: 540, height: 540)) }
}
let dt = Date().timeIntervalSince(d0)
print(String(format: "ImageIO sequential decode: %d frames in %.2fs -> %.0f fps", n, dt, Double(n)/dt))
