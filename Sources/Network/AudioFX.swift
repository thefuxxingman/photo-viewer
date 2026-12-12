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
    static let boostKey = "fxBoost"        // 100, 125, 150, 175, 200 (%)

    enum EQ: Int, CaseIterable {
        case off, bass, treble, vocal, vshape, bassCut, night
        var name: String {
            switch self {
            case .off: "끄기"
            case .bass: "저음 강조"
            case .treble: "고음 강조"
            case .vocal: "목소리 강조"
            case .vshape: "저음 + 고음"
            case .bassCut: "저음 줄이기"
            case .night: "작게 들을 때"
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
            case .night: [4, 1, 0, 2, 3]
            }
        }
    }

    // 오디오 스레드에서 읽는 설정 (단순 값이라 잠금 없이 읽는다)
    nonisolated(unsafe) static var eq: EQ = EQ(rawValue: UserDefaults.standard.integer(forKey: eqKey)) ?? .off
    nonisolated(unsafe) static var level = UserDefaults.standard.bool(forKey: levelKey)
    nonisolated(unsafe) static var widenLevel = UserDefaults.standard.integer(forKey: widenKey)
    static var widen: Bool { widenLevel > 0 }
    nonisolated(unsafe) static var oneEar = UserDefaults.standard.integer(forKey: oneEarKey)
    nonisolated(unsafe) static var boost: Float = Float(max(100, UserDefaults.standard.integer(forKey: boostKey))) / 100
    /// 좌우 차이를 몇 배로
    static var widenAmount: Float { [1, 1.5, 2.0, 2.8][min(3, max(0, widenLevel))] }
    nonisolated(unsafe) static var version = 0
    static var spatial: Bool { UserDefaults.standard.bool(forKey: spatialKey) }

    static var needsTap: Bool { eq != .off || level || widen || oneEar != 0 || boost > 1.001 }

    /// 설정이 바뀌었을 때
    static func reload() {
        let d = UserDefaults.standard
        eq = EQ(rawValue: d.integer(forKey: eqKey)) ?? .off
        level = d.bool(forKey: levelKey)
        widenLevel = d.integer(forKey: widenKey)
        oneEar = d.integer(forKey: oneEarKey)
        boost = Float(max(100, d.integer(forKey: boostKey))) / 100
        version &+= 1
        PlayerEngine.shared.applyAudioFX()
    }

    /// 재생 항목에 적용 (공간 음향 + 필요하면 처리기)
    static func apply(to item: AVPlayerItem) {
        item.allowedAudioSpatializationFormats = spatial ? .monoStereoAndMultichannel : .multichannel
        guard needsTap else { item.audioMix = nil; return }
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

    enum Kind { case lowShelf, peak, highShelf }

    /// RBJ Audio EQ Cookbook
    mutating func set(_ kind: Kind, freq: Float, gainDB: Float, q: Float, sampleRate: Float) {
        active = abs(gainDB) > 0.01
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
    var envelope: Float = 0
    var gain: Float = 1

    func prepare(_ f: AudioStreamBasicDescription) {
        sampleRate = Float(f.mSampleRate > 0 ? f.mSampleRate : 44100)
        floatFormat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0 && f.mBitsPerChannel == 32
        interleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        channels = max(1, min(2, Int(f.mChannelsPerFrame)))
        seenVersion = -1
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

    func process(_ abl: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard floatFormat, frames > 0, abl.count > 0 else { return }
        if seenVersion != AudioFX.version { updateFilters() }
        let eqOn = AudioFX.eq != .off
        let levelOn = AudioFX.level
        let widenOn = AudioFX.widen && channels == 2
        let oneEar = channels == 2 ? AudioFX.oneEar : 0
        let boost = AudioFX.boost
        let boostOn = boost > 1.001
        let widenAmt = AudioFX.widenAmount
        // 넓힌 만큼 커지는 소리를 살짝 낮춘다
        let widenTrim: Float = 1 / (1 + (widenAmt - 1) * 0.35)
        guard eqOn || levelOn || widenOn || oneEar != 0 || boostOn else { return }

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

        for i in 0..<frames {
            let k = i * stride
            var l = L[k]
            var r = R?[k] ?? l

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
            if oneEar == 1 { r += l * 0.5 } else if oneEar == 2 { l += r * 0.5 }
            if boostOn { l *= boost; r *= boost }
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
            // 넘치는 소리는 부드럽게 눌러 찢어지지 않게
            if eqOn || levelOn || widenOn || oneEar != 0 || boostOn {
                if abs(l) > 0.9 { l = l > 0 ? 0.9 + 0.1 * tanhf((l - 0.9) * 10) : -0.9 + 0.1 * tanhf((l + 0.9) * 10) }
                if abs(r) > 0.9 { r = r > 0 ? 0.9 + 0.1 * tanhf((r - 0.9) * 10) : -0.9 + 0.1 * tanhf((r + 0.9) * 10) }
            }
            L[k] = l
            if let R { R[k] = r }
        }
    }
}

/// 재생 화면 위쪽 음향 메뉴. 켜져 있는(끄기가 아닌) 항목은 앞에 체크 표시
struct AudioFXMenu: View {
    @AppStorage(AudioFX.spatialKey) private var spatial = false
    @AppStorage(AudioFX.eqKey) private var eq = 0
    @AppStorage(AudioFX.levelKey) private var level = false
    @AppStorage(AudioFX.widenKey) private var widen = 0
    @AppStorage(AudioFX.oneEarKey) private var oneEar = 0
    @AppStorage(AudioFX.boostKey) private var boost = 100

    private let widenNames = ["끄기", "약하게", "보통", "강하게"]
    private let earNames = ["끄기", "오른쪽만 착용", "왼쪽만 착용"]

    var body: some View {
        Menu {
            Section {
                Picker(selection: $boost) {
                    ForEach([100, 125, 150, 175, 200], id: \.self) { Text("\($0)%").tag($0) }
                } label: {
                    Label("볼륨 \(boost)%", systemImage: boost > 100 ? "checkmark" : "speaker.wave.3")
                }
                .pickerStyle(.menu)
            }
            Section {
                Toggle(isOn: $spatial) { Label("공간 음향", systemImage: "airpods") }
                Picker(selection: $eq) {
                    ForEach(AudioFX.EQ.allCases, id: \.rawValue) { Text($0.name).tag($0.rawValue) }
                } label: {
                    Label("이퀄라이저 · \(AudioFX.EQ(rawValue: eq)?.name ?? "끄기")", systemImage: eq != 0 ? "checkmark" : "slider.vertical.3")
                }
                .pickerStyle(.menu)
                Toggle(isOn: $level) { Label("소리 크기 평준화", systemImage: "waveform.path") }
                Picker(selection: $widen) {
                    ForEach(0..<4, id: \.self) { Text(widenNames[$0]).tag($0) }
                } label: {
                    Label("넓히기 · \(widenNames[min(3, max(0, widen))])", systemImage: widen > 0 ? "checkmark" : "arrow.left.and.right")
                }
                .pickerStyle(.menu)
            }
            Section("실험 기능") {
                Picker(selection: $oneEar) {
                    ForEach(0..<3, id: \.self) { Text(earNames[$0]).tag($0) }
                } label: {
                    Label("한쪽 이어폰 · \(earNames[min(2, max(0, oneEar))])", systemImage: oneEar > 0 ? "checkmark" : "earbuds")
                }
                .pickerStyle(.menu)
            }
        } label: {
            Image(systemName: (spatial || eq != 0 || level || widen > 0 || oneEar > 0 || boost > 100) ? "dial.high.fill" : "dial.low")
                .font(.title3)
        }
        .onChange(of: spatial) { AudioFX.reload() }
        .onChange(of: eq) { AudioFX.reload() }
        .onChange(of: level) { AudioFX.reload() }
        .onChange(of: widen) { AudioFX.reload() }
        .onChange(of: oneEar) { AudioFX.reload() }
        .onChange(of: boost) { AudioFX.reload() }
    }
}
