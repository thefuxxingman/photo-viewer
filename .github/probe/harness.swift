import Foundation
import QuartzCore

// 실제 화면처럼 초당 60번 step()을 호출해 재생기 로직을 그대로 돌린다
let data = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let p = AnimatedImagePlayer(data: data)!
var shown: [Int] = []
var lastDropped = 0
p.onStats = { fps, target, dropped in
    if dropped != lastDropped { print(String(format: "  t=%.2fs DROPPED total=%d (fps %.0f/%.0f)", CACurrentMediaTime() - t0, dropped, fps, target)); lastDropped = dropped }
}
let t0 = CACurrentMediaTime()
p.start()
let period = 1.0 / 60
var ts = t0
let end = t0 + Double(CommandLine.arguments[2])!
while ts < end {
    ts += period
    let wait = ts - CACurrentMediaTime()
    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    p.step(at: ts)
}
print("  final dropped:", lastDropped)
