import Foundation
import ImageIO
import Darwin

func mem() -> Double {
    var info = task_vm_info_data_t(); var c = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &c) } }
    return Double(info.phys_footprint) / 1_048_576
}
let data = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
func run(_ label: String, cache: Bool) {
    let m0 = mem()
    let src = CGImageSourceCreateWithData(data as CFData, nil)!
    let n = CGImageSourceGetCount(src)
    let opts = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: cache] as CFDictionary
    var times: [Double] = []
    var memAt: [Double] = []
    for s in 0..<(n * 2 + 5) {
        let t = Date()
        _ = CGImageSourceCreateImageAtIndex(src, s % n, opts)
        times.append(Date().timeIntervalSince(t) * 1000)
        if s == n - 1 || s == 2 * n - 1 { memAt.append(mem() - m0) }
    }
    let l1 = times[1..<n]
    print("== \(label)  frames=\(n)")
    print(String(format: "  loop1 avg %.1fms max %.1fms | mem after loop1 +%.0fMB", l1.reduce(0,+)/Double(l1.count), l1.max()!, memAt[0]))
    print(String(format: "  WRAP frame0 %.1fms, then %.1f %.1f %.1f", times[n], times[n+1], times[n+2], times[n+3]))
    print(String(format: "  mem after loop2 +%.0fMB, 2nd wrap %.1fms", memAt[1], times[2*n]))
}
run("cache ON (앱 현재)", cache: true)
run("cache OFF", cache: false)
