import Foundation
import ImageIO

let data = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
func run(_ label: String, cache: Bool) {
    let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: cache] as CFDictionary)!
    let n = CGImageSourceGetCount(src)
    let opts = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: cache] as CFDictionary
    var times: [Double] = []
    for s in 0..<(n * 3) {
        let t = Date()
        _ = CGImageSourceCreateImageAtIndex(src, s % n, opts)
        times.append(Date().timeIntervalSince(t) * 1000)
    }
    func stat(_ r: Range<Int>) -> String {
        let a = Array(times[r]); return String(format: "avg %.1fms max %.1fms", a.reduce(0,+)/Double(a.count), a.max()!)
    }
    print("== \(label)")
    print(" loop1 (1..\(n-1)):", stat(1..<n))
    print(String(format: " wrap 1→2 frame0: %.1fms, next 3: %.1f %.1f %.1f", times[n], times[n+1], times[n+2], times[n+3]))
    print(" loop2:", stat(n+1..<2*n))
    print(String(format: " wrap 2→3 frame0: %.1fms", times[2*n]))
    print(" loop3:", stat(2*n+1..<3*n))
}
run("cache ON (현재 설정)", cache: true)
run("cache OFF", cache: false)
