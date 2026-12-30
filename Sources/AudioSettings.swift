import AVFoundation

/// 동영상 소리 방식
/// - 기본(독점): 소리를 켜고 재생하면 다른 앱 소리가 멈춘다. 음소거 재생일 때는 다른 앱 소리를 끊지 않는다
/// - 함께 재생: 다른 앱 소리와 섞어서 재생. 소리 크기 조절을 고를 수 있다
enum AudioSettings {
    static let mixKey = "audioMix"        // Bool
    static let balanceKey = "audioBalance" // 0: 그대로, 1: 다른 앱 소리 낮추기, 2: 이 영상 소리 낮추기

    static var mix: Bool { UserDefaults.standard.bool(forKey: mixKey) }
    /// FTP 재생을 다른 앱 소리와 같이 (켜면 제어센터·잠금 화면 조작은 빠진다)
    static let ftpMixKey = "ftpMix"
    static var ftpMix: Bool { UserDefaults.standard.bool(forKey: ftpMixKey) }
    static var balance: Int { UserDefaults.standard.integer(forKey: balanceKey) }

    /// '소리 낮추기'로 줄이는 정도 (약 -7dB, 예전 0.3~0.35보다 조금 크게)
    static let lowered: Float = 0.45

    /// 이 앱 동영상의 볼륨.
    /// 다른 앱 설정과 FTP 설정이 둘 다 '이 영상 소리 낮추기'여도 곱해서 두 번 줄이지 않고, 더 작은 쪽 하나만 쓴다.
    /// 다른 앱 설정은 FTP가 재생 중일 땐 실제로 다른 앱 소리가 날 때만 적용 (FTP는 '다른 앱'이 아님)
    static var videoVolume: Float {
        var other: Float = 1
        if mix && balance == 2 && (!MixPolicy.ftpActive || AVAudioSession.sharedInstance().isOtherAudioPlaying) {
            other = lowered
        }
        return min(other, MixPolicy.photoVolumeFactor)
    }

    static func apply(muted: Bool) {
        let s = AVAudioSession.sharedInstance()
        if PlayerEngine.shared.hasItem && ftpMix {
            // FTP 재생 중 + 같이 재생: 다른 앱 소리를 끊지 않고 섞는다
            try? s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        } else if mix && !PlayerEngine.shared.hasItem {
            var opts: AVAudioSession.CategoryOptions = [.mixWithOthers]
            if balance == 1 { opts.insert(.duckOthers) }
            try? s.setCategory(.playback, mode: .moviePlayback, options: opts)
        } else if muted && !PlayerEngine.shared.hasItem && (ClockPiP.shared.isOn || KeepAwake.on) {
            // 시계 PIP가 떠 있거나 백업 중이면 재생용으로 두어야 앱을 내려도 시계가 계속 간다 (다른 앱 소리는 그대로)
            try? s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        } else if muted && !PlayerEngine.shared.hasItem {
            // 소리가 안 나는 재생은 다른 앱 소리를 끊지 않는다
            try? s.setCategory(.ambient, mode: .default, options: [])
        } else {
            let music = PlayerEngine.shared.hasItem && !PlayerEngine.shared.isVideo
            try? s.setCategory(.playback, mode: music ? .default : .moviePlayback, options: [])
        }
        if !muted { try? s.setActive(true) }
    }
}
