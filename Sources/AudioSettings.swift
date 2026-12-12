import AVFoundation

/// 동영상 소리 방식
/// - 기본(독점): 소리를 켜고 재생하면 다른 앱 소리가 멈춘다. 음소거 재생일 때는 다른 앱 소리를 끊지 않는다
/// - 함께 재생: 다른 앱 소리와 섞어서 재생. 소리 크기 조절을 고를 수 있다
enum AudioSettings {
    static let mixKey = "audioMix"        // Bool
    static let balanceKey = "audioBalance" // 0: 그대로, 1: 다른 앱 소리 낮추기, 2: 이 영상 소리 낮추기

    static var mix: Bool { UserDefaults.standard.bool(forKey: mixKey) }
    static var balance: Int { UserDefaults.standard.integer(forKey: balanceKey) }

    /// 이 앱 동영상의 볼륨 (함께 재생 + '이 영상 소리 낮추기'일 때만 줄임)
    static var videoVolume: Float { (mix && balance == 2 ? 0.35 : 1.0) * MixPolicy.photoVolumeFactor }

    static func apply(muted: Bool) {
        let s = AVAudioSession.sharedInstance()
        if mix && !PlayerEngine.shared.hasItem {
            var opts: AVAudioSession.CategoryOptions = [.mixWithOthers]
            if balance == 1 { opts.insert(.duckOthers) }
            try? s.setCategory(.playback, mode: .moviePlayback, options: opts)
        } else if muted && !PlayerEngine.shared.hasItem {
            // 소리가 안 나는 재생은 다른 앱 소리를 끊지 않는다
            try? s.setCategory(.ambient, mode: .default, options: [])
        } else {
            try? s.setCategory(.playback, mode: .moviePlayback, options: [])
        }
        if !muted { try? s.setActive(true) }
    }
}
