import Foundation
import AVFoundation

/// 재생기 전체를 실제 시간으로 돌려 본다 (시계 진행, 이동, 멈춤, 끝 알림)
func testPlayer(_ path: String) {
    print("== 재생기 \((path as NSString).lastPathComponent)")
    var ready = false, ended = false, failed: String?, state = (false, false), time = 0.0
    var samples = 0, lastT = -1.0, back = 0
    let p = MKVPlayer(start: 0, play: true, rate: 1) { FileSource(path) }
    p.volume = 0
    p.onReady = { _ in ready = true }
    p.onState = { state = ($0, $1) }
    p.onTime = { time = $0 }
    p.onEnd = { ended = true }
    p.onFail = { failed = $0 }
    let lock = NSLock()
    p.processAudio = { _, n, _, t in lock.lock(); samples += n; if t < lastT { back += 1 }; lastT = t; lock.unlock() }
    func run(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    func wait(_ s: Double, _ f: () -> Bool) -> Double { let a = Date(); while !f() && Date().timeIntervalSince(a) < s { run(0.02) }; return Date().timeIntervalSince(a) }
    let t0 = wait(8) { time > 0.05 && state.0 && !state.1 }
    check(ready && failed == nil && time > 0.05, "재생 시작 (\(String(format: "%.2f", t0))초) \(failed ?? "")")
    let a = time, ta = Date(); run(2)
    let adv = time - a, real = Date().timeIntervalSince(ta)
    check(abs(adv - real) < 0.3, String(format: "시계 진행 %.2f / %.2f초", adv, real))
    var st = p.readStats()
    print("  화면 \(st.frames) 늦음 \(st.late) 오류 \(st.errors) 준비안됨 \(st.notReady) 소리표본 \(samples) 화면크기 \(p.videoSize)")
    check(st.frames > 40 && st.late < 5, "화면이 제때 풀림")
    var done = false
    let opens = FileSource.opens
    p.seek(to: 7) { done = true }
    var d = wait(5) { done }
    check(done && abs(time - 7) < 0.3, String(format: "7초로 앞 이동 %.2f초 (다시 접속 \(FileSource.opens - opens)번)", d)); run(0.6)
    check(time > 7.2 && time < 8.2, "이동 뒤 이어서 재생 \(String(format: "%.2f", time))")
    p.pause(); run(0.3); let q = time; run(0.5)
    check(abs(time - q) < 0.02 && !state.0, "멈춤")
    done = false; p.seek(to: 2.2) { done = true }; d = wait(5) { done }
    check(done && abs(time - 2.2) < 0.05, String(format: "멈춘 채 뒤로 이동 %.2f초", d))
    // 빠르게 연달아 이동
    for x in [5.0, 12, 3, 16, 9] { p.seek(to: x); run(0.03) }
    done = false; p.seek(to: 17.5) { done = true }; d = wait(6) { done }
    check(done && abs(time - 17.5) < 0.05, String(format: "연달아 이동 %.2f초", d))
    p.setRate(2); p.play()
    let e = wait(8) { ended }
    check(ended && e < 3.2, String(format: "2배속으로 끝까지, 끝 알림 %.2f초", e))
    st = p.readStats()
    print("  화면 \(st.frames) 늦음 \(st.late) 오류 \(st.errors)")
    p.stop(); run(0.3)
}
