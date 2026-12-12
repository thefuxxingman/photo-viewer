import MediaPlayer
import UIKit

/// 제어센터·잠금화면 '지금 재생 중' 주인 정하기.
/// 사진 동영상을 소리 켜고 재생하는 동안은 사진 동영상이, 그 외에는 FTP 플레이어가 차지한다
@MainActor
enum NowPlayingHub {
    private(set) static weak var photo: VideoModel?

    static func setup() {
        UIApplication.shared.beginReceivingRemoteControlEvents()
    }

    static func photoStarted(_ m: VideoModel) {
        guard !m.isMuted else { photoStopped(m); return }
        photo = m
        publishPhoto()
    }

    static func photoStopped(_ m: VideoModel) {
        guard photo === m else { return }
        if PlayerEngine.shared.hasItem {
            photo = nil
            PlayerEngine.shared.refreshNowPlaying()
        } else {
            publishPhoto()   // 일시정지 상태로 남겨 두면 제어센터에서 다시 재생할 수 있다
        }
    }

    static func photoClosed(_ m: VideoModel) {
        guard photo === m else { return }
        photo = nil
        if PlayerEngine.shared.hasItem { PlayerEngine.shared.refreshNowPlaying() }
        else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
    }

    static func publishPhoto() {
        guard let m = photo else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "동영상",
            MPMediaItemPropertyArtist: "사진 보관함",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: m.time,
            MPMediaItemPropertyPlaybackDuration: m.duration,
            MPNowPlayingInfoPropertyPlaybackRate: m.isPlaying ? m.speed : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
    }
}
