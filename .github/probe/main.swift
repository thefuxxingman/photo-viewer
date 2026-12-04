import Foundation
import QuartzCore

let datas = CommandLine.arguments.dropFirst(2).map { try! Data(contentsOf: URL(fileURLWithPath: $0)) }
let loops = CommandLine.arguments[1] == "loop"
let p = AnimatedImagePlayer(datas: Array(datas))!
p.loops = loops
var dropped = 0, items: [Int] = [], finishedAt: Double?
let t0 = CACurrentMediaTime()
p.onStats = { _, _, d, _ in dropped = d }
p.onItem = { i in items.append(i); print(String(format: "  t=%.2fs item %d", CACurrentMediaTime() - t0, i)) }
p.onFinish = { finishedAt = CACurrentMediaTime() - t0 }
p.start()
var ts = t0
while ts < t0 + 14 && finishedAt == nil {
    ts += 1.0 / 60
    let w = ts - CACurrentMediaTime(); if w > 0 { Thread.sleep(forTimeInterval: w) }
    p.step(at: ts)
}
print("  mode=\(loops ? "loop" : "once") dropped=\(dropped) finished=\(finishedAt.map { String(format: "%.2fs", $0) } ?? "no")")
