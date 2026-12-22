import AVFoundation
import MediaToolbox
import SwiftUI

/// FTP 플레이어 음향 효과. 각각 따로 켜고 끈다.
/// - 공간 음향: 스테레오도 공간화 허용 (지원 이어폰 + 제어센터 공간 음향 설정을 따름)
/// - 이퀄라이저: 프리셋
/// - 소리 크기 평준화: 작은 소리는 키우고 큰 소리는 눌러 고르게 (압축기)
/// - 넓히기: 좌우 차이를 키워 소리가 넓게 퍼지게
/// 이퀄라이저·평준화·넓히기는 재생 중인 소리를 직접 가공하는 처리기(오디오 탭)로 한다. 셋 다 꺼져 있으면 붙이지 않는다
enum AudioFX {
    static let spatialKey = "fxSpatial"
    static let eqKey = "fxEQ"
    static let levelKey = "fxLevel"
    static let widenKey = "fxWidenLevel"   // 0 끄기, 1 약하게, 2 보통, 3 강하게
    static let oneEarKey = "fxOneEar"      // 0 끄기, 1 오른쪽만 착용, 2 왼쪽만 착용
    static let boostKey = "fxBoostP"       // 체감 기준 % (100 = 끄기)
    static let oneEarAmtKey = "fxOneEarAmt" // 반대쪽 소리를 몇 %로 섞을지
    /// 리플레이 게인: 목표 크기 LUFS (0 = 끄기)
    static let rgKey = "fxRG"

    enum EQ: Int, CaseIterable {
        case off, bass, treble, vocal, vshape, bassCut
        var name: String {
            switch self {
            case .off: "끄기"
            case .bass: "저음 강조"
            case .treble: "고음 강조"
            case .vocal: "목소리 강조"
            case .vshape: "저음 + 고음"
            case .bassCut: "저음 줄이기"
            }
        }
        /// 100Hz(저음 선반) · 400 · 1k · 3k(피크) · 8k(고음 선반) 이득(dB)
        var gains: [Float] {
            switch self {
            case .off: [0, 0, 0, 0, 0]
            case .bass: [6, 2, 0, 0, 0]
            case .treble: [0, 0, 0, 2, 5]
            case .vocal: [-2, -1, 2, 4, 1]
            case .vshape: [5, 1, -2, 1, 4]
            case .bassCut: [-6, -2, 0, 0, 0]
            }
        }
    }

    // 오디오 스레드에서 읽는 설정 (단순 값이라 잠금 없이 읽는다)
    nonisolated(unsafe) static var eq: EQ = EQ(rawValue: UserDefaults.standard.integer(forKey: eqKey)) ?? .off
    nonisolated(unsafe) static var level = UserDefaults.standard.bool(forKey: levelKey)
    nonisolated(unsafe) static var widenLevel = UserDefaults.standard.integer(forKey: widenKey)
    static var widen: Bool { widenLevel > 0 }
    nonisolated(unsafe) static var oneEar = UserDefaults.standard.integer(forKey: oneEarKey)
    nonisolated(unsafe) static var oneEarAmt: Float = Float(UserDefaults.standard.object(forKey: oneEarAmtKey) as? Int ?? 50) / 100
    /// 볼륨 키우기: 체감 기준 퍼센트 (200% = 귀로 두 배 = +10dB)
    nonisolated(unsafe) static var boostPercent: Int = max(100, UserDefaults.standard.integer(forKey: boostKey))
    static func boostDB(_ p: Int) -> Float { p <= 100 ? 0 : 10 * log2f(Float(p) / 100) }
    static var boostOn: Bool { boostPercent > 100 }
    /// 좌우 차이를 몇 배로
    static var widenAmount: Float { [1, 1.5, 2.0, 2.8][min(3, max(0, widenLevel))] }
    nonisolated(unsafe) static var version = 0
    static var spatial: Bool { UserDefaults.standard.bool(forKey: spatialKey) }

    // 처리기 상태 (오디오 스레드가 쓰고 메뉴가 읽음)
    nonisolated(unsafe) static var tapSeen: CFTimeInterval = 0
    nonisolated(unsafe) static var tapUnsupported = false
    /// 깨진 소리 때문에 효과 상태를 초기화한 횟수 / 소리가 멎어서 자동으로 다시 붙인 횟수
    nonisolated(unsafe) static var dspResets = 0
    nonisolated(unsafe) static var autoNudges = 0
    nonisolated(unsafe) static var report: (inPeak: Float, outPeak: Float, reduction: Float) = (0, 0, 1)

    /// 한 줄 요약: 아이콘 + 지금 이득(바뀌는 중이면 →) + 눌림 경고
    /// 알약 윗줄: 게인 · (바뀐 양, 오르면 빨강 내리면 파랑) · 최근 3초 최대 · 눌림
    static var compact: (icon: String, text: String, delta: String?, up: Bool, tail: String, warn: String?)? {
        guard needsTap else { return nil }
        if tapUnsupported { return ("exclamationmark.triangle", "효과 안 됨", nil, false, "", nil) }
        guard CACurrentMediaTime() - tapSeen < 1.5 else { return ("pause.circle", "음향 효과 대기 중", nil, false, "", nil) }
        let target = rgGainDB + effBoostDB
        var t: String
        var delta: Float?
        if rgOn && fileLUFS == nil {
            t = "측정 중 \(Int(measuredSeconds))/30초"
        } else if abs(target) > 0.05 || abs(appliedDB - target) > 0.3 {
            t = String(format: "%+.1fdB", target)
            // 방금(5초 안) 바뀌었으면 바뀐 양, 아니면 아직 옮겨 가는 중인 남은 양
            if CACurrentMediaTime() - gainChangedAt < 5 { delta = gainChangeDB }
            else if abs(appliedDB - target) > 0.3 { delta = target - appliedDB }
        } else {
            t = "효과 켜짐"
        }
        // 최근 3초 가장 큰 소리 (나가는 소리 기준)
        let op = report.outPeak
        let tail = op > 0.0001 ? String(format: "· 최대 %.1fdB", 20 * log10(op)) : "· 최대 -∞"
        let red = report.reduction
        let warn: String? = red < 0.89 ? String(format: "눌림 %.1fdB", 20 * log10(red)) : nil
        let d = delta.map { String(format: "(%@%.1f)", $0 >= 0 ? "▲" : "▼", abs($0)) }
        return ("dial.medium", t, d, (delta ?? 0) >= 0, tail, warn)
    }

    /// 자세히: (항목, 내용)
    static var detailRows: [(String, String)] {
        guard needsTap else { return [("상태", "음향 효과 꺼짐")] }
        if tapUnsupported { return [("상태", "이 파일의 소리 형식에서는 효과가 적용되지 않아요")] }
        guard CACurrentMediaTime() - tapSeen < 1.5 else { return [("상태", "재생 중일 때 확인할 수 있어요")] }
        func db(_ v: Float) -> String { v <= 0.0001 ? "-∞" : String(format: "%.1f", 20 * log10(v)) }
        var rows: [(String, String)] = []
        // 파일 형식과 재생 방식 (MP3는 고정·가변)
        if let it = PlayerEngine.shared.current, let sv = PlayerEngine.shared.server {
            let ext = it.ext.uppercased()
            switch it.ext {
            case "mp3":
                if let k = Mp3Probe.kbps(sv, it) {
                    rows.append(("파일", k > 0 ? "MP3 고정 \(k)kbps · 바로 재생" : "MP3 가변 · 받아서 재생"))
                } else { rows.append(("파일", "MP3")) }
            case "flac": rows.append(("파일", "FLAC · 받아서 재생"))
            default: rows.append(("파일", "\(ext) · 바로 재생"))
            }
        }
        var on: [String] = []
        if boostOn { on.append("볼륨 \(boostPercent)%") }
        if rgOn { on.append("리플레이 게인") }
        if eq != .off { on.append("이퀄라이저") }
        if level { on.append("평준화") }
        if widen { on.append("넓히기") }
        if oneEar != 0 { on.append("한쪽 이어폰") }
        rows.append(("켜진 효과", on.joined(separator: ", ")))
        if rgOn {
            if let f = fileLUFS {
                rows.append(("리플레이 게인", String(format: "%+.1fdB · %@ (목표 %.0f LUFS, 리미터 %.0fdB까지)", rgGainDB, stepName, rgTarget, limiterAllowance)))
                let cov = PlayerEngine.shared.loudCoverage
                // 측정 평균은 실시간, 게인 기준은 2dB·3dB 넘게 달라질 때만 바뀐다
                if let live = PlayerEngine.shared.liveLUFS {
                    rows.append(("측정 평균", String(format: "%.1f LUFS · 전체의 %.0f%% 측정 완료", live, cov * 100)))
                }
                rows.append(("게인 기준", String(format: "%.1f LUFS · %@", f, loudSource)))
                if rgGainDB < rgWantDB - 0.5 {
                    var why: [String] = []
                    if let m = maxShortLUFS, -8 - m < rgWantDB - 0.5 { why.append(String(format: "큰 구간 %.0f LUFS", m)) }
                    if let c = peakCapDB, c < rgWantDB - 0.5, let p = peak3 { why.append(String(format: "큰 순간 %.0fdB", 20 * log10(p))) }
                    rows.append(("낮춘 이유", String(format: "%.1fdB 낮춤 · ", rgWantDB - rgGainDB) + why.joined(separator: ", ")))
                }
            } else {
                rows.append(("리플레이 게인", "처음 듣는 파일 · 측정 중 \(Int(measuredSeconds))/30초 (그동안 그대로)"))
            }
        }
        if boostOn {
            let want = boostDB(boostPercent), got = effBoostDB
            rows.append(("볼륨 키우기", got + 0.05 < want ? String(format: "%+.1fdB (원래 큰 소리라 %+.1f까지만)", got, got) : String(format: "%+.1fdB", got)))
        }
        if compOn {
            rows.append(("큰 부분 다듬기", compGR > 0.3 ? String(format: "지금 %.1fdB 줄이는 중 (%.0f:1)", compGR, compRatio) : String(format: "대기 중 (기준 %.0fdB, %.0f:1)", compThresholdDB, compRatio)))
        }
        // 실제 적용: 리플레이 게인 + 볼륨 키우기를 합친 값. 바뀌는 중이거나 둘을 같이 쓸 때만 따로 보여 준다
        let target = rgGainDB + effBoostDB
        if abs(appliedDB - target) > 0.3 {
            rows.append(("실제 적용", String(format: "%+.1f → %+.1fdB로 바뀌는 중", appliedDB, target)))
        } else if rgOn && boostOn {
            rows.append(("실제 적용", String(format: "%+.1fdB (리플레이 게인 %+.1f + 볼륨 %+.1f)", target, rgGainDB, effBoostDB)))
        }
        let r = report
        var p = "\(db(r.inPeak)) → \(db(r.outPeak))dB (최근 3초)"
        if r.reduction < 0.9 { p += "\n넘쳐서 \(db(r.reduction))dB 눌림" }
        rows.append(("가장 큰 소리", p))
        if let st = shortLUFS { rows.append(("지금 크기", String(format: "%.1f LUFS", st))) }
        if dspResets + autoNudges > 0 { rows.append(("자동 복구", "깨진 소리 \(dspResets)회 · 소리 멎음 \(autoNudges)회")) }
        return rows
    }

    /// 상태 표시 (예전 한 덩어리 글. 지금은 compact/detailRows 사용)
    static var statusLine: String {
        guard needsTap else { return "음향 효과 꺼짐" }
        if tapUnsupported { return "⚠️ 이 파일의 소리 형식에서는 효과가 적용되지 않아요" }
        guard CACurrentMediaTime() - tapSeen < 1.5 else { return "⚠️ 효과 처리기가 아직 작동하지 않아요 (재생 중에 확인)" }
        func db(_ v: Float) -> String { v <= 0.0001 ? "-∞" : String(format: "%.1f", 20 * log10(v)) }
        let r = report
        var on: [String] = []
        if boostOn { on.append("볼륨 \(boostPercent)%") }
        if rgOn { on.append("리플레이 게인") }
        if eq != .off { on.append("이퀄라이저") }
        if level { on.append("평준화") }
        if widen { on.append("넓히기") }
        if oneEar != 0 { on.append("한쪽 이어폰") }
        var s = "✓ " + on.joined(separator: " · ")
        var lines: [String] = []
        if rgOn {
            if let f = fileLUFS {
                var t = String(format: "리플레이 게인 %+.1fdB · 평균 %.0f LUFS (%@)", rgGainDB, f, loudSource)
                if rgGainDB < rgWantDB - 0.5, let m = maxShortLUFS {
                    t += String(format: "\n큰 구간(%.0f LUFS) 때문에 %.1fdB 낮춤", m, rgWantDB - rgGainDB)
                }
                lines.append(t)
            } else {
                lines.append("리플레이 게인: 처음 듣는 파일, 측정 중 \(Int(measuredSeconds))/30초")
            }
        }
        if boostOn {
            let want = boostDB(boostPercent), got = effBoostDB
            if got + 0.05 < want {
                lines.append(String(format: "볼륨 %+.1fdB만 (원래 큰 소리라 자동 상한)", got))
            } else {
                lines.append(String(format: "볼륨 %+.1fdB", got))
            }
        }
        // 지금 실제로 주는 이득 (바뀌는 중이면 목표와 함께)
        let target = rgGainDB + effBoostDB
        if abs(appliedDB - target) > 0.3 {
            lines.append(String(format: "지금 %+.1fdB → %+.1fdB로 바뀌는 중", appliedDB, target))
        } else if abs(target) > 0.05 {
            lines.append(String(format: "지금 %+.1fdB", appliedDB))
        }
        var peak = "가장 큰 소리 \(db(r.inPeak)) → \(db(r.outPeak))dB"
        if let st = shortLUFS { peak += String(format: " · 지금 %.0f LUFS", st) }
        if r.reduction < 0.9 { peak += " · \(db(r.reduction))dB 눌림" }
        lines.append(peak)
        s += "\n" + lines.joined(separator: "\n")
        return s
    }

    // MARK: 리플레이 게인 · 자동 상한
    /// 파일 하나에 고정된 만큼만 올리거나 내린다 (파일 안의 크고 작음은 그대로).
    /// 크기 출처: 파일 속 리플레이게인 정보 → 전에 재서 기억해 둔 값 → (처음 듣는 파일) 30초 재고 한 번 맞춤.
    /// 그 뒤에도 계속 재서, 확실히 크게 잡았으면 낮추고(언제든), 확실히 작게 잡았으면 한 번만 올린다
    nonisolated(unsafe) static var rgTarget: Float = Float(UserDefaults.standard.integer(forKey: rgKey))
    static var rgOn: Bool { rgTarget != 0 }
    /// 지금 파일의 원래 크기 (LUFS). nil이면 아직 모름
    nonisolated(unsafe) static var fileLUFS: Float?
    nonisolated(unsafe) static var loudSource = ""
    /// 이득이 바뀔 때 걸리는 시간 (초)
    nonisolated(unsafe) static var rampSeconds: Float = 0.05
    /// 재생하며 잰 값 (오디오 스레드가 씀)
    nonisolated(unsafe) static var measuredLUFS: Float?
    nonisolated(unsafe) static var measuredSeconds: Double = 0
    /// 파일이 바뀌면 올려서 처리기의 측정을 새로 시작시킨다
    nonisolated(unsafe) static var measureGen = 0
    /// 지금 재생 위치 (처리기가 잰 묶음이 파일의 어느 10초 칸인지 알기 위해, 엔진이 계속 알려 줌)
    nonisolated(unsafe) static var mediaTime: Double = 0
    /// 다 잰 10초 칸들 (처리기 → 엔진으로 넘김)
    private static let segLock = NSLock()
    nonisolated(unsafe) private static var doneSegs: [(Int, [Float])] = []
    static func pushSegment(_ i: Int, _ blocks: [Float]) {
        segLock.lock(); doneSegs.append((i, blocks)); segLock.unlock()
    }
    /// 지금 재고 있는 칸의 중간 상태 (파일 끝 자투리 칸을 마지막에 받아 가기 위해)
    nonisolated(unsafe) private static var partial: (Int, [Float])?
    static func setPartial(_ i: Int, _ blocks: [Float]) {
        segLock.lock(); partial = (i, blocks); segLock.unlock()
    }
    static func takePartial() -> (Int, [Float])? {
        segLock.lock(); defer { segLock.unlock() }
        let p = partial; partial = nil; return p
    }
    static func takeSegments() -> [(Int, [Float])] {
        segLock.lock(); defer { segLock.unlock() }
        let s = doneSegs; doneSegs.removeAll(); return s
    }

    /// 지금까지 나온 가장 큰 구간의 크기 (3초 단위 LUFS). 큰 부분이 나오면 올라가고 내려가지 않는다
    nonisolated(unsafe) static var maxShortLUFS: Float?
    /// 지금 3초 크기 (상태 표시용)
    nonisolated(unsafe) static var shortLUFS: Float?
    /// 처리기가 실제로 주고 있는 이득 (상태 표시용, 천천히 바뀌는 중인 값)
    nonisolated(unsafe) static var appliedDB: Float = 0
    /// 마지막으로 게인 목표가 바뀐 때·방향 (알약에 ▲▼ 잠깐 표시)
    nonisolated(unsafe) static var gainChangedAt: CFTimeInterval = 0
    nonisolated(unsafe) static var gainChangeDB: Float = 0

    /// 알약 둘째 줄: 지금 크기 / 파일 평균 / 잰 비율
    static var secondLine: String? {
        guard wantsMeasure, CACurrentMediaTime() - tapSeen < 1.5 else { return nil }
        var parts: [String] = []
        parts.append(shortLUFS.map { String(format: "LUFS %.0f", $0) } ?? "LUFS -")
        parts.append(PlayerEngine.shared.liveLUFS.map { String(format: "평균 %.0f", $0) } ?? "평균 측정 중")
        if loudSource == "파일 정보" { parts.append("파일 정보") }
        else { parts.append(String(format: "%.0f%% 완료", PlayerEngine.shared.loudCoverage * 100)) }
        return parts.joined(separator: " • ")
    }

    /// 평균으로 맞춘 이득
    static var rgWantDB: Float {
        guard rgOn, let f = fileLUFS else { return 0 }
        // 아주 작게 녹음된 파일(ASMR 등)도 올라오게 +30dB까지
        return max(-12, min(30, rgTarget - f))
    }

    /// 지금까지 나온 큰 순간들 중 세 번째로 큰 최대치 (0~1). 한 번 튄 '딱' 소리 하나는 무시하고, 여러 번 나온 큰 소리 기준
    nonisolated(unsafe) static var peak3: Float?
    /// 리미터가 맡아도 되는 양: 큰 순간을 이만큼까지만 누르게 하고, 그 이상은 이득 자체를 낮춘다.
    /// 리플레이 게인 단계와 묶여 있다: 작게 3dB(원음 우선) · 보통 6dB · 크게 12dB(크기 우선)
    static var limiterAllowance: Float {
        switch rgTarget {
        case ...(-18): return 3
        case (-14)...: return rgOn ? 12 : 6
        default: return 6
        }
    }

    // MARK: 큰 부분 다듬기 (리플레이 게인 보통·크게)
    /// 게인을 올린 뒤에도 목표보다 확실히 큰 부분만, 넘은 만큼의 일부를 천천히 줄인다 (속삭임은 건드리지 않음).
    /// 리미터로 몇 초씩 누르면 납작해지는 걸, 부드러운 컴프레서로 대신한다
    static var compOn: Bool { rgOn && rgTarget > -18 }
    /// 기준: 목표 크기보다 보통 +6, 크게 +4 (dBFS RMS 기준)
    static var compThresholdDB: Float { rgTarget + (rgTarget >= -14 ? 4 : 6) }
    /// 넘은 만큼 얼마나 남길지: 보통 2:1, 크게 3:1
    static var compRatio: Float { rgTarget >= -14 ? 3 : 2 }
    /// 다듬기가 맡아 주는 만큼 파일 전체를 덜 낮춰도 된다 (상한 계산에 더함)
    static var compAllowance: Float { compOn ? (rgTarget >= -14 ? 6 : 4) : 0 }
    /// 지금 다듬는 양 (dB, 상태 표시용)
    nonisolated(unsafe) static var compGR: Float = 0
    static var stepName: String {
        switch rgTarget { case ...(-18): "작게"; case (-14)...: "크게"; default: "보통" }
    }

    /// 피크 기준 상한 (dB): 이만큼 넘게 올리면 리미터가 정해 둔 만큼(작게 3·보통 6·크게 12dB) 넘게 눌러야 함.
    /// 큰 부분 다듬기는 3초 단위 크기를 다듬을 뿐 순간 피크는 못 잡으므로 여기엔 더하지 않는다
    static var peakCapDB: Float? {
        guard let p = peak3, p > 0.0001 else { return nil }
        return -20 * log10(p) + limiterAllowance
    }

    /// 실제 리플레이 게인: 평균으로 맞추되
    /// ① 가장 큰 3초 구간이 -8 LUFS를 넘지 않을 만큼, ② 큰 순간들을 리미터가 6dB 넘게 누르지 않을 만큼만
    /// (조용한 파일을 크게 올렸는데 큰 부분이 나오면, 리미터로 계속 누르는 대신 이득 자체를 낮춘다)
    static var rgGainDB: Float {
        guard rgOn, fileLUFS != nil else { return 0 }
        var g = rgWantDB
        if let m = maxShortLUFS { g = min(g, max(-12, -8 + compAllowance / 2 - m)) }
        if let c = peakCapDB { g = min(g, max(-12, c)) }
        return g
    }

    /// 볼륨 키우기 자동 상한: 원래 큰 음원은 결과가 -9 LUFS를 넘지 않을 만큼만 (리미터 혹사 = 음색 뭉개짐 방지)
    static var effBoostDB: Float {
        let want = boostDB(boostPercent)
        guard want > 0, let f = fileLUFS else { return want }
        var g = min(want, -9 - (f + rgGainDB))
        if let m = maxShortLUFS { g = min(g, -5 - (m + rgGainDB)) }
        if let c = peakCapDB { g = min(g, c - rgGainDB) }
        return max(0, g)
    }

    /// 처리기가 줄 전체 이득 (리플레이 게인 + 볼륨 키우기)
    static var totalGainLin: Float { powf(10, (rgGainDB + effBoostDB) / 20) }

    /// 크기를 재야 하는지 (리플레이 게인이나 볼륨 키우기를 쓸 때)
    static var wantsMeasure: Bool { rgOn || boostOn }

    static var needsTap: Bool { eq != .off || level || widen || oneEar != 0 || boostOn || rgOn }

    /// 설정이 바뀌었을 때
    static func reload() {
        let d = UserDefaults.standard
        eq = EQ(rawValue: d.integer(forKey: eqKey)) ?? .off
        level = d.bool(forKey: levelKey)
        widenLevel = d.integer(forKey: widenKey)
        oneEar = d.integer(forKey: oneEarKey)
        oneEarAmt = Float(d.object(forKey: oneEarAmtKey) as? Int ?? 50) / 100
        boostPercent = max(100, d.integer(forKey: boostKey))
        rgTarget = Float(d.integer(forKey: rgKey))
        rampSeconds = 0.3   // 설정을 바꾸면 0.3초에 걸쳐
        version &+= 1
        PlayerEngine.shared.applyAudioFX()
    }

    /// 재생 항목에 적용 (공간 음향 + 필요하면 처리기)
    static func apply(to item: AVPlayerItem) {
        item.allowedAudioSpatializationFormats = spatial ? .monoStereoAndMultichannel : .multichannel
        // 한 번 붙인 처리기는 효과를 다 꺼도 떼지 않는다 (재생 중에 붙였다 뗐다 하면 iOS 미디어 서비스가 꼬일 수 있음).
        // 효과가 모두 꺼져 있으면 처리기는 소리를 건드리지 않고 그냥 통과시킨다
        guard needsTap else { return }
        if item.audioMix != nil { return }   // 이미 붙어 있으면 설정만 바뀐 것 (처리기가 매번 읽는다)
        Task {
            guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first,
                  let tap = makeTap() else { return }
            await MainActor.run {
                guard needsTap, item.audioMix == nil else { return }
                let params = AVMutableAudioMixInputParameters(track: track)
                params.audioTapProcessor = tap
                let mix = AVMutableAudioMix()
                mix.inputParameters = [params]
                item.audioMix = mix
            }
        }
    }

    // MARK: 처리기

    private static func makeTap() -> MTAudioProcessingTap? {
        let ctx = FXContext()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(ctx).toOpaque()),
            init: { _, clientInfo, storageOut in
                storageOut.pointee = clientInfo
            },
            finalize: { tap in
                Unmanaged<FXContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let c = Unmanaged<FXContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                c.prepare(format.pointee)
            },
            unprepare: { _ in },
            process: { tap, frames, _, bufferList, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, bufferList, flagsOut, nil, framesOut) == noErr else { return }
                let c = Unmanaged<FXContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                c.process(UnsafeMutableAudioBufferListPointer(bufferList), frames: Int(framesOut.pointee))
            })
        var tap: MTAudioProcessingTap?
        let st = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        return st == noErr ? tap : nil
    }
}

/// 2차 필터 하나 (계수 + 채널별 상태)
private struct Biquad {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var z1: [Float] = [0, 0], z2: [Float] = [0, 0]
    var active = false

    enum Kind { case lowShelf, peak, highShelf, highPass }

    /// RBJ Audio EQ Cookbook
    mutating func set(_ kind: Kind, freq: Float, gainDB: Float, q: Float, sampleRate: Float) {
        active = kind == .highPass || abs(gainDB) > 0.01
        guard active else { return }
        let A = powf(10, gainDB / 40)
        let w0 = 2 * Float.pi * freq / sampleRate
        let cw = cosf(w0), sw = sinf(w0)
        let alpha = sw / (2 * q)
        var nb0: Float, nb1: Float, nb2: Float, na0: Float, na1: Float, na2: Float
        switch kind {
        case .peak:
            nb0 = 1 + alpha * A; nb1 = -2 * cw; nb2 = 1 - alpha * A
            na0 = 1 + alpha / A; na1 = -2 * cw; na2 = 1 - alpha / A
        case .lowShelf:
            let s = 2 * sqrtf(A) * alpha
            nb0 = A * ((A + 1) - (A - 1) * cw + s)
            nb1 = 2 * A * ((A - 1) - (A + 1) * cw)
            nb2 = A * ((A + 1) - (A - 1) * cw - s)
            na0 = (A + 1) + (A - 1) * cw + s
            na1 = -2 * ((A - 1) + (A + 1) * cw)
            na2 = (A + 1) + (A - 1) * cw - s
        case .highPass:
            nb0 = (1 + cw) / 2; nb1 = -(1 + cw); nb2 = (1 + cw) / 2
            na0 = 1 + alpha; na1 = -2 * cw; na2 = 1 - alpha
        case .highShelf:
            let s = 2 * sqrtf(A) * alpha
            nb0 = A * ((A + 1) + (A - 1) * cw + s)
            nb1 = -2 * A * ((A - 1) + (A + 1) * cw)
            nb2 = A * ((A + 1) + (A - 1) * cw - s)
            na0 = (A + 1) - (A - 1) * cw + s
            na1 = 2 * ((A - 1) - (A + 1) * cw)
            na2 = (A + 1) - (A - 1) * cw - s
        }
        b0 = nb0 / na0; b1 = nb1 / na0; b2 = nb2 / na0; a1 = na1 / na0; a2 = na2 / na0
    }

    @inline(__always) mutating func run(_ x: Float, ch: Int) -> Float {
        let y = b0 * x + z1[ch]
        z1[ch] = b1 * x - a1 * y + z2[ch]
        z2[ch] = b2 * x - a2 * y
        return y
    }
}

/// 처리기 상태 (오디오 스레드 전용)
private final class FXContext {
    var sampleRate: Float = 44100
    var floatFormat = true
    var interleaved = false
    var channels = 2
    var bands = [Biquad](repeating: Biquad(), count: 5)
    var seenVersion = -1
    var lastReport: CFTimeInterval = 0
    var hist: [(Float, Float, Float)] = []
    // 크기 재기 (EBU R128 / ITU-R BS.1770: K-가중 → 400ms 묶음 → 게이트)
    var kShelf = Biquad(), kHP = Biquad()
    var kReady = false
    var subPower: [Float] = []     // 100ms 조각별 평균 제곱
    var subAcc: Float = 0, subN = 0
    var sessHist = [UInt32](repeating: 0, count: 700)   // 이번 재생에서 잰 묶음 크기 분포 (크기 고정 = 메모리 새로 안 잡음)
    var blockCount = 0
    var shortHist: [Float] = []    // 3초 크기용 100ms 조각
    var subPeak: Float = 0         // 이번 100ms 조각의 최대치 (원래 소리)
    var curSeg = -1                // 지금 재고 있는 10초 칸
    var segBlocks: [Float] = []    // 그 칸에서 잰 0.4초 묶음들
    var compEnv: Float = 0         // 큰 부분 다듬기: 최근 30ms 평균 제곱
    var compGain: Float = 1
    var compTarget: Float = 1
    var compMaxGR: Float = 0
    var top3: [Float] = []         // 조각 최대치 중 큰 것 3개
    var measGen = -1
    var gainCur: Float = 1
    // 미리 보고 누르는 리미터: 소리를 5ms 늦게 내보내면서 넘칠 부분을 미리 보고 부드럽게 줄인다
    var ringL: [Float] = [], ringR: [Float] = []
    var ringIdx = 0
    var holdGain: Float = 1, holdLeft = 0, limG: Float = 1
    var envelope: Float = 0
    var gain: Float = 1
    /// 마지막 단 리미터: 넘칠 것 같은 순간에만 빠르게 줄였다가 천천히 되돌린다 (예전의 일괄 깎기보다 소리가 덜 뭉개지고 덜 작아짐)
    var limGain: Float = 1
    var peakIn: Float = 0
    var peakOut: Float = 0
    var reduction: Float = 1

    /// 100ms 조각 하나 끝: 최근 4조각(400ms)으로 묶음 하나, 1초마다 전체 크기 다시 계산
    private func closeSub() {
        subPower.append(subAcc / Float(max(1, subN)))
        subAcc = 0; subN = 0
        if subPower.count >= 4 {
            let n = subPower.count
            let p = (subPower[n - 1] + subPower[n - 2] + subPower[n - 3] + subPower[n - 4]) / 4
            if let b = LoudRecord.bin(p) { sessHist[b] &+= 1 }
            blockCount += 1
            // 파일의 어느 10초 칸인지 기록: 칸을 다 채우면 넘기고, 건너뛰어서 반쯤 잰 칸은 버린다
            let seg = Int(AudioFX.mediaTime / LoudRecord.segSeconds)
            if seg != curSeg {
                if curSeg >= 0, segBlocks.count >= 80 { AudioFX.pushSegment(curSeg, segBlocks) }
                segBlocks.removeAll(keepingCapacity: true)
                curSeg = seg
            }
            segBlocks.append(p)
            // 1초마다 중간 상태를 넘겨 둔다 (파일이 끝나면 마지막 자투리 칸으로 쓰임)
            if segBlocks.count % 10 == 0 { AudioFX.setPartial(curSeg, segBlocks) }
        }
        if subPower.count > 8 { subPower.removeFirst(subPower.count - 4) }
        AudioFX.measuredSeconds += 0.1
        // 큰 순간 3개 기록 (세 번째 것을 기준으로: 한 번 튄 소리는 무시)
        if subPeak > (top3.count < 3 ? 0 : top3[2]) {
            top3.append(subPeak); top3.sort(by: >); if top3.count > 3 { top3.removeLast() }
            if top3.count == 3 { AudioFX.peak3 = max(AudioFX.peak3 ?? 0, top3[2]) }
        }
        subPeak = 0
        // 3초 크기 (최근 30조각)
        shortHist.append(subPower.last ?? 0)
        if shortHist.count > 30 { shortHist.removeFirst() }
        if shortHist.count >= 10 {
            let p = shortHist.reduce(0, +) / Float(shortHist.count)
            let st: Float = -0.691 + 10 * log10f(max(p, 1e-12))
            AudioFX.shortLUFS = st
            // 3초를 다 채운 뒤부터, 지금까지 가장 큰 구간 기록
            if shortHist.count == 30, st > (AudioFX.maxShortLUFS ?? -200) { AudioFX.maxShortLUFS = st }
        }
        if blockCount % 10 == 0 { AudioFX.measuredLUFS = sessHist.withUnsafeBufferPointer { LoudRecord.integrated($0) } }
    }

    /// 게이트를 거친 전체 크기 (LUFS): -70 미만 버림 → 평균보다 10 낮은 것 버림

    func prepare(_ f: AudioStreamBasicDescription) {
        sampleRate = Float(f.mSampleRate > 0 ? f.mSampleRate : 44100)
        floatFormat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0 && f.mBitsPerChannel == 32
        interleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        channels = max(1, min(2, Int(f.mChannelsPerFrame)))
        seenVersion = -1
        kReady = false
        let d = max(16, Int(sampleRate * 0.005))
        ringL = [Float](repeating: 0, count: d); ringR = ringL; ringIdx = 0
        holdGain = 1; holdLeft = 0; limG = 1
    }

    private func updateFilters() {
        let g = AudioFX.eq.gains
        bands[0].set(.lowShelf, freq: 100, gainDB: g[0], q: 0.707, sampleRate: sampleRate)
        bands[1].set(.peak, freq: 400, gainDB: g[1], q: 1.0, sampleRate: sampleRate)
        bands[2].set(.peak, freq: 1000, gainDB: g[2], q: 1.0, sampleRate: sampleRate)
        bands[3].set(.peak, freq: 3000, gainDB: g[3], q: 1.0, sampleRate: sampleRate)
        bands[4].set(.highShelf, freq: 8000, gainDB: g[4], q: 0.707, sampleRate: sampleRate)
        seenVersion = AudioFX.version
    }

    var poisoned = false

    /// 효과 상태 전부 초기화 (필터 기억, 엔벨로프, 리미터)
    private func resetState() {
        for b in 0..<bands.count { bands[b].z1 = [0, 0]; bands[b].z2 = [0, 0] }
        kShelf.z1 = [0, 0]; kShelf.z2 = [0, 0]; kHP.z1 = [0, 0]; kHP.z2 = [0, 0]
        envelope = 0; gain = 1; compEnv = 0; compGain = 1; compTarget = 1
        for i in 0..<ringL.count { ringL[i] = 0; ringR[i] = 0 }
        holdGain = 1; holdLeft = 0; limG = 1
        if !gainCur.isFinite { gainCur = 1 }
        AudioFX.dspResets &+= 1
    }

    func process(_ abl: UnsafeMutableAudioBufferListPointer, frames: Int) {
        AudioFX.tapSeen = CACurrentMediaTime()
        defer { if poisoned { poisoned = false; resetState() } }
        guard floatFormat, frames > 0, abl.count > 0 else { AudioFX.tapUnsupported = true; return }
        AudioFX.tapUnsupported = false
        defer {
            // 1초마다 상태 보고 (음향 메뉴에서 '제대로 작동 중인지' 확인용)
            let now = CACurrentMediaTime()
            if now - lastReport > 1 {
                lastReport = now
                // 최근 3초 중 가장 큰 값 (조용한 구간 한 순간에 -∞로 보이지 않게)
                hist.append((peakIn, peakOut, reduction))
                if hist.count > 3 { hist.removeFirst() }
                AudioFX.report = (hist.map(\.0).max() ?? 0, hist.map(\.1).max() ?? 0, hist.map(\.2).min() ?? 1)
                AudioFX.compGR = compMaxGR; compMaxGR = 0
                peakIn = 0; peakOut = 0; reduction = 1
            }
        }
        if seenVersion != AudioFX.version { updateFilters() }
        // 파일이 바뀌었으면 측정 새로 시작
        if measGen != AudioFX.measureGen {
            measGen = AudioFX.measureGen
            subPower.removeAll(keepingCapacity: true); shortHist.removeAll(keepingCapacity: true); subAcc = 0; subN = 0
            for i in 0..<sessHist.count { sessHist[i] = 0 }
            blockCount = 0
            top3.removeAll(); subPeak = 0
            curSeg = -1; segBlocks.removeAll()
            AudioFX.shortLUFS = nil
            AudioFX.measuredLUFS = nil; AudioFX.measuredSeconds = 0
            gainCur = AudioFX.totalGainLin
        }
        if !kReady {
            kShelf.set(.highShelf, freq: 1681.97, gainDB: 3.99984, q: 0.7071752, sampleRate: sampleRate)
            kHP.set(.highPass, freq: 38.135, gainDB: 0, q: 0.5003270, sampleRate: sampleRate)
            kReady = true
        }
        let gainTarget = AudioFX.totalGainLin
        let gainCoef = 1 - expf(-1 / (max(0.01, AudioFX.rampSeconds) * sampleRate))
        let subLen = Int(sampleRate * 0.1)
        // 재생하는 내내 잰다 (가벼움: 소리 한 점마다 곱셈·덧셈 몇 번)
        let measure = AudioFX.wantsMeasure
        let eqOn = AudioFX.eq != .off
        let levelOn = AudioFX.level
        let widenOn = AudioFX.widen && channels == 2
        let oneEar = channels == 2 ? AudioFX.oneEar : 0
        let earAmt = AudioFX.oneEarAmt
        let earTrim: Float = 1 / (1 + earAmt * 0.4)   // 합쳐서 커진 만큼 살짝 낮춤
        let boostOn = AudioFX.boostOn
        let widenAmt = AudioFX.widenAmount
        // 넓힌 만큼 커지는 소리를 살짝 낮춘다
        let widenTrim: Float = 1 / (1 + (widenAmt - 1) * 0.35)
        guard eqOn || levelOn || widenOn || oneEar != 0 || boostOn || AudioFX.rgOn else { return }

        // 채널별 샘플 위치
        var L: UnsafeMutablePointer<Float>
        var R: UnsafeMutablePointer<Float>?
        let stride: Int
        if interleaved || abl.count == 1 {
            guard let d = abl[0].mData else { return }
            L = d.assumingMemoryBound(to: Float.self)
            let n = Int(abl[0].mNumberChannels)
            stride = max(1, n)
            R = (n >= 2) ? L + 1 : nil
        } else {
            guard let d0 = abl[0].mData else { return }
            L = d0.assumingMemoryBound(to: Float.self)
            R = abl.count > 1 ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil
            stride = 1
        }

        // 평준화: 문턱 -20dB, 3:1, 보정 +6dB. 소리가 커지는 쪽은 빠르게, 줄어드는 쪽은 천천히
        let attack = expf(-1 / (0.005 * sampleRate))
        let release = expf(-1 / (0.200 * sampleRate))
        let threshold: Float = 0.1      // -20 dBFS
        let ratio: Float = 3
        let makeup: Float = 2.0         // +6 dB

        let limRelease = 1 - expf(-1 / (0.15 * sampleRate))
        let compOn = AudioFX.compOn
        let compThr = AudioFX.compThresholdDB, compRatio = AudioFX.compRatio
        let compEnvCoef = 1 - expf(-1 / (0.03 * sampleRate))
        let compAtk = 1 - expf(-1 / (0.01 * sampleRate))
        let compRel = 1 - expf(-1 / (0.3 * sampleRate))
        if ringL.isEmpty { let d = max(16, Int(sampleRate * 0.005)); ringL = [Float](repeating: 0, count: d); ringR = ringL; ringIdx = 0 }
        let D = ringL.count
        let limAttack = 1 - expf(-3 / Float(D))   // 5ms 안에 거의 다 줄어든다
        for i in 0..<frames {
            let k = i * stride
            var l = L[k]
            var r = R?[k] ?? l
            // 깨진 소리 조각(숫자가 아닌 값)이 들어오면 0으로 바꾸고, 효과 상태를 모두 초기화 (안 그러면 필터에 남아 계속 무음)
            if !l.isFinite || !r.isFinite { l = 0; r = 0; poisoned = true }
            peakIn = max(peakIn, abs(l), abs(r))
            if measure {
                // 원래 소리의 크기 재기 (효과 넣기 전)
                let kl = kHP.run(kShelf.run(l, ch: 0), ch: 0)
                let kr = R != nil ? kHP.run(kShelf.run(r, ch: 1), ch: 1) : kl
                subAcc += kl * kl + (R != nil ? kr * kr : 0)
                subPeak = max(subPeak, abs(l), abs(r))
                subN += 1
                if subN >= subLen { closeSub() }
            }
            // 리플레이 게인 + 볼륨 키우기: 파일 하나에 고정된 이득 (바뀔 때만 천천히)
            gainCur += (gainTarget - gainCur) * gainCoef
            if i == 0 { AudioFX.appliedDB = 20 * log10f(max(gainCur, 1e-6)) }
            if abs(gainCur - 1) > 0.0005 { l *= gainCur; r *= gainCur }

            if eqOn {
                for b in 0..<5 where bands[b].active {
                    l = bands[b].run(l, ch: 0)
                    if R != nil { r = bands[b].run(r, ch: 1) }
                }
            }
            if widenOn {
                let m = (l + r) * 0.5
                let s = (l - r) * 0.5 * widenAmt
                l = (m + s) * widenTrim; r = (m - s) * widenTrim
            }
            // 한쪽 이어폰: 끼고 있는 쪽은 그대로, 안 끼는 쪽 소리를 절반 크기로 섞는다 (모노로 합치지 않음)
            if oneEar == 1 { r = (r + l * earAmt) * earTrim } else if oneEar == 2 { l = (l + r * earAmt) * earTrim }
            if levelOn {
                let peak = max(abs(l), abs(r))
                let coef = peak > envelope ? attack : release
                envelope = coef * envelope + (1 - coef) * peak
                var target: Float = makeup
                if envelope > threshold {
                    // 문턱을 넘은 만큼을 1/ratio로 줄인다
                    let over = envelope / threshold
                    target = makeup * powf(over, 1 / ratio - 1)
                }
                gain += (target - gain) * 0.002
                l *= gain; r *= gain
            }
            // 큰 부분 다듬기: 기준을 넘은 만큼만 일부 줄임 (부드러운 무릎 4dB)
            if compOn {
                compEnv += ((l * l + r * r) * 0.5 - compEnv) * compEnvCoef
                if i & 15 == 0 {
                    let lv = 10 * log10f(max(compEnv, 1e-12)) + 3   // 평균 제곱 → 대략 최대치 기준
                    let over = lv - compThr
                    var gr: Float = 0
                    if over > 2 { gr = over * (1 - 1 / compRatio) }
                    else if over > -2 { let x = over + 2; gr = (1 - 1 / compRatio) * x * x / 8 }
                    compTarget = powf(10, -gr / 20)
                    compMaxGR = max(compMaxGR, gr)
                }
                compGain += (compTarget - compGain) * (compTarget < compGain ? compAtk : compRel)
                l *= compGain; r *= compGain
            }
            // 미리 보고 누르는 리미터 (5ms): 들어온 소리가 넘칠 것 같으면 그 소리가 나가기 전에 미리 줄여 둔다
            let pk = max(abs(l), abs(r))
            let need: Float = pk > 0.97 ? 0.97 / pk : 1
            if need < holdGain { holdGain = need; holdLeft = D } else if holdLeft > 0 { holdLeft -= 1 } else { holdGain += (1 - holdGain) * limRelease }
            if holdGain < limG { limG += (holdGain - limG) * limAttack } else { limG = holdGain }
            let outL = ringL[ringIdx] * limG, outR = ringR[ringIdx] * limG
            ringL[ringIdx] = l; ringR[ringIdx] = r
            ringIdx += 1; if ringIdx == D { ringIdx = 0 }
            l = outL; r = outR
            reduction = min(reduction, limG)
            // 그래도 남는 건 마지막 안전장치
            if abs(l) > 0.99 { l = l > 0 ? 0.99 : -0.99 }
            if abs(r) > 0.99 { r = r > 0 ? 0.99 : -0.99 }
            if !l.isFinite || !r.isFinite { l = 0; r = 0; poisoned = true }
            peakOut = max(peakOut, abs(l), abs(r))
            L[k] = l
            if let R { R[k] = r }
        }
    }
}

/// 기본 재생기를 거치지 않는 소리(MKV)에 같은 처리를 한다. 스테레오 L R L R…
final class FXStream {
    private let ctx = FXContext()
    private var rate: Double = 0
    func run(_ p: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double) {
        if rate != sampleRate {
            rate = sampleRate
            ctx.prepare(AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                                                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8,
                                                    mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0))
        }
        var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: UnsafeMutableRawPointer(p)))
        withUnsafeMutablePointer(to: &abl) { ctx.process(UnsafeMutableAudioBufferListPointer($0), frames: frames) }
    }
}

/// 재생 화면 위쪽 음향 메뉴.
/// 각 기능은 켜기/끄기(앞에 체크) 항목이고, 켜져 있으면 바로 아래에 옵션이 펼쳐진다 (하위 메뉴로 들어가지 않으므로 골라도 메뉴가 닫히지 않음)
struct AudioFXMenu: View {
    @AppStorage(AudioFX.spatialKey) private var spatial = false
    @AppStorage(AudioFX.eqKey) private var eq = 0
    @AppStorage(AudioFX.levelKey) private var level = false
    @AppStorage(AudioFX.widenKey) private var widen = 0
    @AppStorage(AudioFX.boostKey) private var boost = 100
    @AppStorage(AudioSettings.ftpMixKey) private var mixOthers = false
    @AppStorage(AudioFX.rgKey) private var rg = 0
    @AppStorage("fxRGLast") private var rgLast = -16
    // 껐다 켤 때 마지막으로 고른 값으로
    @AppStorage("fxEQLast") private var eqLast = 1
    @AppStorage("fxWidenLast") private var widenLast = 2
    @AppStorage("fxBoostPLast") private var boostLast = 150

    private let widenNames = ["끄기", "약하게", "보통", "강하게"]
    @State private var confirmClear = false
    @State private var confirmCache = false
    @State private var cacheSize = ""
    @State private var loudSize = ""
    @AppStorage(AudioCache.limitKey) private var cacheGB = 5.0

    var body: some View {
        Menu {
            // 메뉴에서는 구역 아래 설명이 안 보여서, 항목 둘째 줄로 설명을 붙인다
            Section {
                Toggle(isOn: $mixOthers) {
                    Text("다른 앱 소리와 같이 재생")
                    Text(mixOthers ? "제어센터·잠금 화면 조작은 빠져요" : "켜면 다른 앱 소리를 끊지 않아요")
                }
                .menuActionDismissBehavior(.disabled)
            }
            Section {
                Toggle(isOn: onOff($boost, last: $boostLast, off: 100)) {
                    Label { Text("볼륨 키우기"); Text("귀로 느끼는 크기 기준 (200% = 두 배)") } icon: { Image(systemName: "speaker.wave.3") }
                }
                    .menuActionDismissBehavior(.disabled)
                if boost > 100 {
                    Picker(selection: $boost) {
                        // 고른 것은 ✓ 표시 (검은 미리보기 위에 메뉴가 겹치면 선택 표시가 잘 안 보여서)
                        ForEach([125, 150, 200, 300], id: \.self) { Text(mark($0 == boost) + "\($0)%").tag($0) }
                    } label: { EmptyView() }
                    .pickerStyle(.palette)
                    .menuActionDismissBehavior(.disabled)
                }
            }
            Section {
                Toggle(isOn: onOff($rg, last: $rgLast, off: 0)) {
                    Label {
                        Text("리플레이 게인")
                        Text(rg == -20 ? "작게: 원음 그대로 · 덜 커짐" : rg == -12 ? "크게: 속삭임까지 크게 · 큰 부분은 많이 다듬음" : "보통: 파일끼리 크기 맞춤 · 큰 부분만 살짝 다듬음")
                    } icon: { Image(systemName: "equal.square") }
                }
                .menuActionDismissBehavior(.disabled)
                if rg != 0 {
                    Picker(selection: $rg) {
                        Text(mark(rg == -20) + "작게").tag(-20)
                        Text(mark(rg == -16) + "보통").tag(-16)
                        Text(mark(rg == -12) + "크게").tag(-12)
                    } label: { EmptyView() }
                    .pickerStyle(.palette)
                    .menuActionDismissBehavior(.disabled)
                }
            }
            Section {
                Toggle(isOn: $spatial) { Label("공간 음향", systemImage: "airpods") }
                    .menuActionDismissBehavior(.disabled)
                Toggle(isOn: $level) { Label("소리 크기 평준화", systemImage: "waveform.path") }
                    .menuActionDismissBehavior(.disabled)
                Toggle(isOn: onOff($widen, last: $widenLast, off: 0)) { Label("넓히기", systemImage: "arrow.left.and.right") }
                    .menuActionDismissBehavior(.disabled)
                if widen > 0 {
                    Picker(selection: $widen) {
                        ForEach(1..<4, id: \.self) { Text(mark($0 == widen) + widenNames[$0]).tag($0) }
                    } label: { EmptyView() }
                    .pickerStyle(.palette)
                    .menuActionDismissBehavior(.disabled)
                }
            }
            Section {
                Toggle(isOn: onOff($eq, last: $eqLast, off: 0)) { Label("이퀄라이저", systemImage: "slider.vertical.3") }
                    .menuActionDismissBehavior(.disabled)
                if eq != 0 {
                    Picker(selection: $eq) {
                        ForEach(AudioFX.EQ.allCases.dropFirst(), id: \.rawValue) { Text($0.name).tag($0.rawValue) }
                    } label: { EmptyView() }
                    .pickerStyle(.inline)
                    .menuActionDismissBehavior(.disabled)
                }
            }
            Section {
                // MP3·FLAC은 휴대폰에 받아 두고 재생 (다시 열면 바로)
                Picker(selection: $cacheGB) {
                    Text("✓ 2GB".dropFirst(cacheGB == 2 ? 0 : 2)).tag(2.0)
                    Text("✓ 5GB".dropFirst(cacheGB == 5 ? 0 : 2)).tag(5.0)
                    Text("✓ 10GB".dropFirst(cacheGB == 10 ? 0 : 2)).tag(10.0)
                    Text("✓ 20GB".dropFirst(cacheGB == 20 ? 0 : 2)).tag(20.0)
                } label: {
                    Label("받아 둔 음악 보관 한도", systemImage: "internaldrive")
                }
                .pickerStyle(.menu)
                Button(role: .destructive) {
                    cacheSize = ByteCountFormatter.string(fromByteCount: AudioCache.totalBytes, countStyle: .file)
                    confirmCache = true
                } label: {
                    Label("받아 둔 음악 지우기…", systemImage: "trash")
                }
                Button(role: .destructive) {
                    loudSize = ByteCountFormatter.string(fromByteCount: Int64(LoudnessStore.totalBytes), countStyle: .file)
                    confirmClear = true
                } label: {
                    Label("모든 파일의 잰 값 지우기…", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: (spatial || eq != 0 || level || widen > 0 || boost > 100 || rg != 0) ? "dial.high.fill" : "dial.low")
                .font(.title3)
                .frame(width: 40, height: 40).contentShape(Rectangle())
        }
        .confirmationDialog("모든 파일의 잰 값을 지울까요?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("지우기 (\(loudSize))", role: .destructive) {
                LoudnessStore.removeAll(); PlayerEngine.shared.resetLoudness()
            }
        } message: {
            Text("리플레이 게인이 곡마다 잰 크기 기록이 모두 지워지고, 다음에 들을 때 처음부터 다시 재요.")
        }
        .confirmationDialog("받아 둔 음악 파일을 지울까요?", isPresented: $confirmCache, titleVisibility: .visible) {
            Button("지우기 (\(cacheSize))", role: .destructive) {
                AudioCache.removeAll()
            }
        } message: {
            Text("MP3·FLAC은 처음 열 때 휴대폰에 받아 두고 재생해요. 지우면 다음에 열 때 다시 받아요. (지금 재생 중인 곡은 다음에 열 때부터)")
        }
        .onChange(of: cacheGB) { AudioCache.trim() }
        .onChange(of: spatial) { AudioFX.reload() }
        .onChange(of: eq) { AudioFX.reload() }
        .onChange(of: level) { AudioFX.reload() }
        .onChange(of: widen) { AudioFX.reload() }
        .onChange(of: boost) { old, new in
            AudioFX.reload()
            if old == 100 && new != 100 { PlayerEngine.shared.prepareLoudness(keepMeasuring: true) }
        }
        .onChange(of: rg) { old, new in
            AudioFX.reload()
            // 켤 때만 크기 찾기 시작 (작게·보통·크게만 바꿀 때는 재던 걸 버리지 않는다)
            if old == 0 && new != 0 { PlayerEngine.shared.prepareLoudness(keepMeasuring: true) }
        }
        .onChange(of: mixOthers) {
            // 재생 중에도 바로 적용
            AudioSettings.apply(muted: false)
            if !mixOthers { PlayerEngine.shared.refreshNowPlaying() }
        }
    }
}

/// 가로로 나열된 옵션에서 고른 것 앞에 붙이는 표시
func mark(_ on: Bool) -> String { on ? "✓ " : "" }

/// 켜기/끄기 ↔ 값 (끄면 마지막 값을 기억해 두었다가 켤 때 되살림)
func onOff(_ value: Binding<Int>, last: Binding<Int>, off: Int) -> Binding<Bool> {
    Binding(get: { value.wrappedValue != off },
            set: { on in
                if on { value.wrappedValue = last.wrappedValue }
                else { if value.wrappedValue != off { last.wrappedValue = value.wrappedValue }; value.wrappedValue = off }
            })
}

/// 한쪽 이어폰 (실험 기능): 음향 메뉴 왼쪽 별도 버튼
struct OneEarMenu: View {
    @AppStorage(AudioFX.oneEarKey) private var oneEar = 0
    @AppStorage(AudioFX.oneEarAmtKey) private var amt = 50

    var body: some View {
        Menu {
            Section {
                Toggle("끄기", isOn: Binding(get: { oneEar == 0 }, set: { if $0 { oneEar = 0 } }))
                Toggle("오른쪽만 착용", isOn: Binding(get: { oneEar == 1 }, set: { if $0 { oneEar = 1 } }))
                    .menuActionDismissBehavior(.disabled)
                Toggle("왼쪽만 착용", isOn: Binding(get: { oneEar == 2 }, set: { if $0 { oneEar = 2 } }))
                    .menuActionDismissBehavior(.disabled)
            }
            if oneEar > 0 {
                Picker(selection: $amt) {
                    ForEach([50, 75, 100], id: \.self) { Text((amt == $0 ? "✓ " : "") + "\($0)%").tag($0) }
                } label: { EmptyView() }
                .pickerStyle(.palette)
            }
            Section { Text("한쪽만 낀 이어폰에 반대쪽 소리를 섞어 줘요 (실험 기능)") }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "earbuds").font(.title3)
                    .foregroundStyle(oneEar > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.foreground))
                if oneEar > 0 {
                    Text(oneEar == 1 ? "R" : "L")
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(.white)
                        .padding(2)
                        .background(Color.accentColor, in: Circle())
                        .offset(x: 4, y: 3)
                }
            }
            .frame(width: 40, height: 40).contentShape(Rectangle())
        }
        .onChange(of: oneEar) { AudioFX.reload() }
        .onChange(of: amt) { AudioFX.reload() }
    }
}


/// 음악 재생 화면 오른쪽 아래: 음향 상태를 한 줄 알약으로 (높이 고정이라 화면을 밀지 않음). 누르면 자세히
struct AudioFXStatus: View {
    @State private var show = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let c = AudioFX.compact
            if let c {
                Button { show = true } label: {
                    VStack(alignment: .trailing, spacing: 1) {
                        HStack(spacing: 5) {
                            Image(systemName: c.icon).font(.system(size: 11, weight: .bold))
                            Text(c.text).font(.caption.weight(.semibold).monospacedDigit())
                            if let d = c.delta {
                                Text(d).font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(c.up ? Color.red : Color.blue)
                            }
                            // 눌리는 중이면 '최대' 자리에 주황 '눌림'을 대신 (그땐 최대가 어차피 천장 근처)
                            if let warn = c.warn {
                                Text("· " + warn).font(.caption.weight(.bold).monospacedDigit()).foregroundStyle(.orange)
                            } else if !c.tail.isEmpty {
                                Text(c.tail).font(.caption.weight(.semibold).monospacedDigit())
                            }
                        }
                        // 둘째 줄: 지금 크기 / 평균 / 잰 비율
                        if let l2 = AudioFX.secondLine {
                            Text(l2).font(.caption2.monospacedDigit()).opacity(0.8)
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.horizontal, 12).padding(.vertical, 4)
                    .frame(minHeight: 36)
                    .background(Color.secondary.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .popover(isPresented: $show) {
                    AudioFXDetail().presentationCompactAdaptation(.popover)
                }
            }
        }
    }
}

/// 누르면 뜨는 자세한 상태 (1초마다 갱신)
struct AudioFXDetail: View {
    var body: some View {
        VStack(spacing: 0) { content }
            .environmentObject(PlayerEngine.shared)
    }

    @ViewBuilder private var content: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(AudioFX.detailRows.enumerated()), id: \.offset) { _, r in
                    HStack(alignment: .firstTextBaseline) {
                        Text(r.0).font(.caption).foregroundStyle(.secondary).frame(width: 76, alignment: .leading)
                        Text(r.1).font(.caption.weight(.semibold).monospacedDigit())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(16)
            .frame(width: 290, alignment: .leading)
        }
        // 잰 구간 지도
        if (AudioFX.rgOn || AudioFX.boostOn), AudioFX.loudSource != "파일 정보" {
            CoverageStrip().padding(.horizontal, 16).padding(.bottom, 12)
        }
        // 이 파일 다시 재기: 기억해 둔 크기·큰 구간·큰 순간 값을 지우고 처음부터
        if AudioFX.rgOn || AudioFX.boostOn {
            Button(role: .destructive) { PlayerEngine.shared.resetLoudness() } label: {
                Label("이 파일 크기 다시 재기", systemImage: "arrow.counterclockwise")
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 16)
            Color.clear.frame(height: 16)
        }
    }
}


/// 파일에서 어느 10초 칸을 쟀는지 한 줄 막대로 (채워진 곳 = 잰 곳, 흰 세로선 = 지금 위치).
/// 빈 곳이 두 군데 이하면 시간까지, 그 이상이면 개수만. 누르면 첫 빈 곳으로 이동
struct CoverageStrip: View {
    @EnvironmentObject private var engine: PlayerEngine

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let info = engine.loudMap()
            if let info, info.total > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("잰 구간").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%.0f%%", Double(info.measured.filter { $0 }.count) / Double(info.total) * 100))
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }
                    Canvas { ctx, size in
                        let w = size.width / CGFloat(info.total)
                        ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3), with: .color(.secondary.opacity(0.2)))
                        var i = 0
                        while i < info.total {
                            guard info.measured[i] else { i += 1; continue }
                            var j = i
                            while j + 1 < info.total && info.measured[j + 1] { j += 1 }
                            ctx.fill(Path(CGRect(x: CGFloat(i) * w, y: 0, width: CGFloat(j - i + 1) * w, height: size.height)), with: .color(.accentColor))
                            i = j + 1
                        }
                        let x = size.width * CGFloat(min(1, max(0, info.position)))
                        ctx.fill(Path(CGRect(x: x - 1, y: -2, width: 2, height: size.height + 4)), with: .color(.primary))
                    }
                    .frame(height: 8)
                    let gaps = info.gaps
                    if gaps.isEmpty {
                        Text("전부 잼 · 이 값은 정확해요").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Button { engine.seek(to: Double(gaps[0].0) * LoudRecord.segSeconds) } label: {
                            Text(gaps.count <= 2
                                 ? "빈 곳: " + gaps.map { "\(formatTime(Double($0.0) * LoudRecord.segSeconds))~\(formatTime(min(engine.duration, Double($0.1 + 1) * LoudRecord.segSeconds)))" }.joined(separator: ", ") + " · 눌러서 이동"
                                 : "빈 곳 \(gaps.count)군데 · 눌러서 첫 빈 곳으로")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                    }
                }
            }
        }
    }
}


// 재생 중에는 화면이 자주 다시 그려지는데, 그때마다 메뉴 내용이 새로 만들어져 열려 있는 메뉴가 맨 위로 돌아갔다.
// 메뉴는 자기 설정(@AppStorage)이 바뀔 때만 다시 그리게 한다
extension AudioFXMenu: Equatable { static func == (a: Self, b: Self) -> Bool { true } }
extension OneEarMenu: Equatable { static func == (a: Self, b: Self) -> Bool { true } }
