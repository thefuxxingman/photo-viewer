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
