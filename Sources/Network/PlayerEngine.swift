import Foundation
import AVFoundation
import MediaPlayer
import Combine
import UIKit

/// 재생 상태 전체를 관리 (메인 스레드에서 사용)
struct ScrubPreview: Equatable {
    let text: String
    let index: Int
    /// 그 지점이 자막 사이 빈 구간 (바로 앞 줄을 보여 주는 중)
    let inGap: Bool
}

/// 재생 위치만 따로 (이것을 읽는 진행 막대·시간 글자만 다시 그려진다)
@Observable
final class PlaybackClock {
    static let shared = PlaybackClock()
    var time: Double = 0
    /// 초 단위 (시간 글자는 이것만 보면 1초에 한 번만 갱신)
    var second: Int = 0
    /// 재생바를 끌어 탐색 중인 위치 (자막 미리보기용, 탐색 중이 아니면 nil)
    var scrub: Double?
}

final class PlayerEngine: ObservableObject {
    static let shared = PlayerEngine()

    /// 미디어 서비스가 재시작되면(-11819) 새로 만든다
    @Published private(set) var player = AVPlayer()
    private var playerBag = Set<AnyCancellable>()
    let lyricPiP = LyricPiPController()

    @Published private(set) var server: ServerConfig?
    @Published private(set) var current: RemoteItem?
    @Published private(set) var playlist: [RemoteItem] = []
    @Published private(set) var index = 0
    @Published private(set) var siblings: [RemoteItem] = []

    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    /// 파일을 열고 실제로 소리가 나기 시작할 때까지 (불러오는 중 표시용)
    @Published private(set) var isLoading = false
    /// 재생 위치. 1초에 10번 바뀌므로 @Published로 두지 않는다 (앱 전체가 다시 그려지지 않게).
    /// 화면에 보여 줄 때는 PlaybackClock.shared를 읽는다
    private(set) var currentTime: Double = 0 {
        didSet {
            let c = PlaybackClock.shared
            c.time = currentTime
            let s = Int(currentTime)
            if s != c.second { c.second = s }
        }
    }
    @Published private(set) var duration: Double = 0
    @Published var rate: Float = 1 {
        didSet {
            if let mkv { mkv.setRate(rate) } else if isPlaying { player.rate = rate }
            syncExternal()
        }
    }

    /// MKV를 틀 때만 쓰는 재생기 (그동안 player는 비어 있다)
    @Published private(set) var mkv: MKVPlayer?
    /// 지금 파일의 코덱 정보
    @Published private(set) var mediaInfo: MediaInfoReport?
    /// 화면에 나오는 영상 크기
    var videoSize: CGSize { mkv?.videoSize ?? player.currentItem?.presentationSize ?? .zero }
    func setVolume(_ v: Float) { player.volume = v; mkv?.volume = v }

    @Published private(set) var subtitle: SubtitleTrack?
    @Published private(set) var subtitleText = ""
    @Published private(set) var nextSubtitleText = ""
    /// 구간 반복 (A~B를 계속 반복)
    @Published private(set) var loopA: Double?
    @Published private(set) var loopB: Double?

    func abTap() {
        if loopA == nil { loopA = currentTime }
        else if loopB == nil {
            guard let a = loopA, currentTime > a + 0.5 else { loopA = nil; return }
            loopB = currentTime
            seek(to: a)
        } else { loopA = nil; loopB = nil }
    }

    /// 자막 빈 구간일 때 바로 앞 줄 (미니 플레이어·PIP 첫 줄에 작게)
    @Published private(set) var prevSubtitleText = ""
    @Published private(set) var lyricIndex: Int?
    @Published var subtitleOffset: Double = 0 { didSet { refreshSubtitle(force: true) } }

    @Published private(set) var metaTitle = ""
    @Published private(set) var metaArtist = ""
    @Published private(set) var artwork: UIImage?
    @Published var errorMessage: String?

    /// 영상 확장자여도 열어 보니 소리만 든 파일은 음악처럼 다룬다 (음악 화면·자막 PIP)
    var isVideo: Bool { current.map { $0.kind == .video && !soundOnly.contains($0.pathData) } ?? false }
    @Published private var soundOnly = Set<Data>()
    var hasItem: Bool { current != nil }
    var subtitleFiles: [RemoteItem] { siblings.filter { $0.kind == .subtitle } }

    private var timeObserver: Any?
    private var bag = Set<AnyCancellable>()
    private var itemBag = Set<AnyCancellable>()
    private var lastPositionSave = Date.distantPast
    private var pendingResume: Double?

    private init() {
        lyricPiP.engine = self
        attachPlayer()

        // iOS 미디어 서비스가 재시작되면 플레이어를 새로 만들고 같은 자리부터 다시
        NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recoverFromMediaReset() }
            .store(in: &bag)

        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] n in
                guard let self, let item = n.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.playedToEnd()
            }
            .store(in: &bag)

        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] n in
                guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .ended,
                      let optRaw = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt,
                      AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume) else { return }
                self?.resume()
            }
            .store(in: &bag)

        setupRemoteCommands()
    }

    /// 파일 끝까지 재생됨: 기록을 마무리하고 다음 파일로
    private func playedToEnd() {
        if let s = server, let c = current { PositionStore.clear(s, c) }
        mergeSegments()
        takeTailSegment()
        pushRemote(force: true)
        if index + 1 < playlist.count { next() } else { isPlaying = false }
    }

    // MARK: MKV

    /// 이 자리부터 열기 (다시 열 때)
    private var mkvStart: Double?

    /// 확장자는 MKV인데 실제로는 MP4였던 파일 (기본 재생기로 튼다)
    private var actuallyMP4 = Set<Data>()
    /// 확장자는 MP4 등인데 기본 재생기가 못 열어서, 직접 만든 재생기로 다시 열어 보는 파일
    private var tryOwn = Set<Data>()
    private func usesMKV(_ i: RemoteItem) -> Bool {
        i.kind == .video && (tryOwn.contains(i.pathData) || (i.usesMKVEngine && !actuallyMP4.contains(i.pathData)))
    }

    private func closeMKV() {
        if let m = mkv { VideoPiPHolder.shared.detachSample(m.displayLayer) }
        mkv?.stop(); mkv = nil
    }

    private func beginMKV(_ item: RemoteItem, server: ServerConfig) {
        player.pause()
        player.replaceCurrentItem(with: nil)
        rgAsset = nil; rgSkipTag = false
        let saved = PositionStore.get(server, item)
        let start = mkvStart ?? (saved > 5 ? saved : 0)
        mkvStart = nil; pendingResume = nil
        if start > 0 { currentTime = start }
        let m = MKVPlayer(start: start, play: true, rate: rate) { FTPByteStream(server, item) }
        m.volume = player.volume
        let fx = FXStream()
        m.processAudio = { p, n, sr, t in
            AudioFX.mediaTime = t
            fx.run(p, frames: n, sampleRate: sr)
        }
        m.onReady = { [weak self, weak m] info in
            guard let self, let m, self.mkv === m else { return }
            if info.duration > 0 { self.duration = info.duration }
            self.mediaInfo = .make(info, item: item, playingAudio: m.audioTrack)
            if !info.tracks.contains(where: { $0.kind == .video }), !self.soundOnly.contains(item.pathData) {
                self.soundOnly.insert(item.pathData)
                self.lyricPiP.title = self.metaTitle; self.lyricPiP.artist = self.metaArtist
                if self.subtitle != nil { self.lyricPiP.setEnabled(true); self.refreshSubtitle(force: true) }
            }
            self.syncExternal()
        }
        m.onDuration = { [weak self, weak m] d in
            guard let self, self.mkv === m else { return }
            self.duration = d; self.syncExternal()
        }
        m.onState = { [weak self, weak m] playing, waiting in
            guard let self, self.mkv === m else { return }
            if self.isPlaying != playing { self.isPlaying = playing }
            if self.isBuffering != waiting { self.isBuffering = waiting }
            if !waiting { self.isLoading = false }
            self.syncExternal()
        }
        m.onTime = { [weak self, weak m] t in
            guard let self, self.mkv === m else { return }
            self.tick(self.duration > 0 ? min(t, self.duration) : t)
        }
        m.onEnd = { [weak self, weak m] in
            guard let self, self.mkv === m else { return }
            self.playedToEnd()
        }
        m.onIssue = { [weak self, weak m] s in
            guard let self, self.mkv === m else { return }
            self.videoIssue = s
        }
        m.onOther = { [weak self, weak m] kind in
            guard let self, let m, self.mkv === m else { return }
            guard kind == "MP4", !self.tryOwn.contains(item.pathData) else {
                let s = self.tryOwn.contains(item.pathData) ? "이 파일은 아이폰 기본 재생기로도 열리지 않았어요 (파일이 깨졌거나 풀 수 없는 형식)" : "실제로는 \(kind) 파일이라 아직 틀 수 없어요"
                self.isLoading = false; self.isBuffering = false; self.isPlaying = false
                self.videoIssue = s; self.errorMessage = s
                return
            }
            self.actuallyMP4.insert(item.pathData)
            self.closeMKV()
            self.beginItem(item, server: server, url: LocalStreamServer.shared.register(item, server: server, ext: "mp4"), precise: false)
        }
        m.onFail = { [weak self, weak m] s in
            guard let self, let m, self.mkv === m else { return }
            if !m.info.tracks.isEmpty { self.mediaInfo = .make(m.info, item: item) }
            self.isLoading = false; self.isBuffering = false; self.isPlaying = false
            self.videoIssue = s
            self.errorMessage = "재생할 수 없어요\n\(s)"
        }
        isPlaying = true; isBuffering = true
        mkv = m
        prepareLoudness()
        autoLoadSubtitle(for: item)
        syncExternal()
    }

    // MARK: 재생 시작

    func play(_ item: RemoteItem, folder: [RemoteItem], server: ServerConfig) {
        self.server = server
        siblings = folder
        playlist = folder.filter { $0.kind == item.kind && ($0.isPlayable || $0 == item) }
        index = playlist.firstIndex(of: item) ?? 0
        if playlist.isEmpty { playlist = [item]; index = 0 }
        load(playlist[index])
    }

    func next() {
        guard index + 1 < playlist.count else { return }
        index += 1; load(playlist[index])
    }

    func previous() {
        if currentTime > 3 || index == 0 { seek(to: 0); return }
        index -= 1; load(playlist[index])
    }

    func stop() {
        savePosition()
        storeLoudness(force: true)
        pushRemote(force: true)
        closeMKV()
        isPlaying = false; isBuffering = false
        mediaInfo = nil
        player.pause()
        isLoading = false
        player.replaceCurrentItem(with: nil)
        current = nil
        subtitle = nil
        subtitleText = ""
        lyricPiP.setEnabled(false)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        cancelPreciseSwap()
        cancelDownload()
    }

    private func load(_ item: RemoteItem) {
        guard let server else { return }
        savePosition()
        storeLoudness(force: true)   // 다른 파일로 넘어가기 전에, 지금 파일에서 잰 값 저장
        pushRemote(force: true)
        // 같은 곡을 다시 열어도 기록을 새로 읽고 서버에서도 다시 받게
        recordKey = nil; record = nil
        itemBag.removeAll()
        cancelPreciseSwap()
        cancelDownload()
        closeMKV()
        mediaInfo = nil
        if current != item { LoadMonitor.shared.mark() }

        current = item
        isLoading = true
        subtitle = nil; subtitleText = ""; lyricIndex = nil
        SubtitleMarkup.load(nil)
        subtitleFile = nil
        subtitleOffset = 0
        currentTime = 0; duration = 0
        metaTitle = item.baseName; metaArtist = ""; artwork = nil
        errorMessage = nil
        videoIssue = nil
        recoverTries = 0
        loopA = nil; loopB = nil
        lyricPiP.setEnabled(false)

        do { try LocalStreamServer.shared.ensureRunning() } catch {
            errorMessage = error.localizedDescription; return
        }
        AudioSettings.apply(muted: false)   // 앱 소리 설정(독점/섞기)을 따른다

        if usesMKV(item) { beginMKV(item, server: server); return }
        mkvStart = nil

        // MP3·FLAC: 중간으로 옮길 때 위치를 어림잡아 소리와 시간이 어긋나서 정확한 시간 계산이 필요한데,
        // 그러려면 파일 전체를 읽어야 한다 → 한 번에 내려받아 휴대폰에 두고 거기서 재생 (다시 열면 바로)
        if AudioCache.wants(item) {
            if let local = AudioCache.cached(server, item) {
                beginItem(item, server: server, url: local, precise: true)
            } else if item.ext == "mp3", Mp3Probe.known(server, item) == true {
                // 고정 비트레이트 MP3: 위치를 정확히 알 수 있어 받지 않고 바로 스트리밍
                beginItem(item, server: server, url: LocalStreamServer.shared.register(item, server: server), precise: false)
            } else if item.ext == "mp3", Mp3Probe.known(server, item) == nil {
                // 처음 여는 MP3: 앞부분만 읽어 고정인지 확인한 뒤 정한다
                player.pause()
                player.replaceCurrentItem(with: nil)
                autoLoadSubtitle(for: item)
                let token = UUID()
                probeToken = token
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let cbr = Mp3Probe.check(server, item)
                    DispatchQueue.main.async {
                        guard let self, self.probeToken == token, self.current == item else { return }
                        if cbr {
                            self.beginItem(item, server: server, url: LocalStreamServer.shared.register(item, server: server), precise: false)
                        } else {
                            self.startDownload(item, server: server)
                        }
                    }
                }
            } else {
                // 받는 동안 이전 곡이 계속 나오지 않게 지금 재생은 멈춘다
                player.pause()
                player.replaceCurrentItem(with: nil)
                autoLoadSubtitle(for: item)
                startDownload(item, server: server)
            }
            return
        }
        let url = LocalStreamServer.shared.register(item, server: server, ext: item.usesMKVEngine ? "mp4" : nil)
        beginItem(item, server: server, url: url, precise: false)
    }

    // MARK: MP3·FLAC 내려받기

    /// 내려받는 중 진행률 (0~1). 화면 전체를 자꾸 다시 그리지 않게 알림 없이 두고, 표시는 따로 0.3초마다 읽는다
    private(set) var downloadProgress: Double?
    private var downloadCancel: AudioCache.Cancel?
    private var probeToken: UUID?

    private func cancelDownload() {
        probeToken = nil
        downloadCancel?.flag = true
        downloadCancel = nil
        downloadProgress = nil
    }

    private func startDownload(_ item: RemoteItem, server: ServerConfig) {
        cancelDownload()
        let cancel = AudioCache.Cancel()
        downloadCancel = cancel
        downloadProgress = 0
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let local = try AudioCache.download(server, item, cancel: cancel) { p in
                    DispatchQueue.main.async {
                        guard let self, self.downloadCancel === cancel else { return }
                        self.downloadProgress = p ?? self.downloadProgress
                    }
                }
                DispatchQueue.main.async {
                    guard let self, self.downloadCancel === cancel, self.current == item else { return }
                    self.downloadCancel = nil
                    self.downloadProgress = nil
                    self.beginItem(item, server: server, url: local, precise: true)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.downloadCancel === cancel, !cancel.flag else { return }
                    self.downloadCancel = nil
                    self.downloadProgress = nil
                    // 내려받기가 안 되면 예전처럼 스트리밍으로라도 (위치는 어림잡을 수 있음)
                    let url = LocalStreamServer.shared.register(item, server: server)
                    self.beginItem(item, server: server, url: url, precise: false)
                }
            }
        }
    }

    /// 재생 항목 만들어 틀기 (스트리밍 주소 또는 휴대폰에 받아 둔 파일)
    private func beginItem(_ item: RemoteItem, server: ServerConfig, url: URL, precise: Bool) {
        let asset = AVURLAsset(url: url, options: precise ? [AVURLAssetPreferPreciseDurationAndTimingKey: true] : nil)
        let pi = AVPlayerItem(asset: asset)
        pi.audioTimePitchAlgorithm = .timeDomain
        AudioFX.apply(to: pi)

        pi.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak pi] st in
                guard let self, let pi else { return }
                switch st {
                case .readyToPlay:
                    let d = pi.duration.seconds
                    self.duration = d.isFinite ? d : 0
                    if let r = self.pendingResume, r > 5, self.duration == 0 || r < self.duration - 10 {
                        self.seek(to: r)
                    }
                    self.pendingResume = nil
                    self.syncExternal()
                case .failed where (pi.error as NSError?)?.code == -11819:
                    // 미디어 서비스가 재시작됨: 플레이어부터 새로
                    self.recoverFromMediaReset()
                case .failed:
                    // 잠깐 끊긴 경우가 많아서, 같은 자리에서 두 번까지 다시 열어 본다
                    if self.recoverTries < 2, let cur = self.current {
                        self.recoverTries += 1
                        let at = self.currentTime
                        let wasPlaying = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 * Double(self.recoverTries)) {
                            guard self.current == cur else { return }
                            self.reopen(at: at, play: wasPlaying)
                        }
                    } else if let cur = self.current, cur.kind == .video, !self.tryOwn.contains(cur.pathData), !self.actuallyMP4.contains(cur.pathData) {
                        // 확장자가 틀린 파일일 수 있으니, 내용을 보고 판단하는 재생기로 한 번 더
                        self.tryOwn.insert(cur.pathData)
                        self.reopen(at: self.currentTime, play: true)
                    } else {
                        self.reportFailure(pi.error, asset: asset)
                    }
                default: break
                }
            }
            .store(in: &itemBag)

        let saved = PositionStore.get(server, item)
        pendingResume = saved > 0 ? saved : nil

        player.replaceCurrentItem(with: pi)
        player.playImmediately(atRate: rate)

        if item.kind == .audio { loadMetadata(asset) } else {
            checkVideoCodec(asset)
            Task { [weak self] in
                let r = await MediaInfoReport.make(asset, item: item)
                await MainActor.run { if let self, self.current == item, self.mkv == nil { self.mediaInfo = r } }
            }
        }
        rgAsset = asset
        rgSkipTag = false
        prepareLoudness()
        if subtitleFile == nil && subtitle == nil { autoLoadSubtitle(for: item) }
        syncExternal()
    }

    // MARK: 파일끼리 크기 맞추기
    private var rgAsset: AVURLAsset?
    private func rgKey(_ item: RemoteItem) -> String? {
        guard let server else { return nil }
        return Self.loudKey(server, item.pathData)
    }
    static func loudKey(_ server: ServerConfig, _ path: Data) -> String {
        "rg.\(server.id.uuidString).\(path.base64EncodedString())"
    }

    private var loudBaseSeconds: Double = 0     // 지금 쓰는 크기 값이 몇 초 분량을 재서 나온 값인지 (파일 정보면 무한)
    private var loudChangedAt: Double = 0       // 마지막으로 바꾼 때 (이번에 잰 시간 기준)
    /// 마지막으로 게인을 올린 때 (이번 재생에서 잰 시간 기준)
    private var lastRaiseSecs: Double = -1e9
    /// 이 파일의 측정 기록 (10초 칸 단위로 쌓임)
    private var record: LoudRecord?
    private var recordKey: String?
    private var recordDirty = false
    private var recordSavedAt = Date.distantPast
    /// 기록의 평균 (기록이 바뀔 때만 다시 계산)
    private var recordEstimate: Float?
    /// 실시간 측정 평균 (화면용): 30초 넘게 쌓인 기록 → 없으면 이번 재생에서 잰 값
    var liveLUFS: Float? { recordEstimate ?? AudioFX.measuredLUFS }

    /// 잰 구간 지도 (효과 상세 화면용)
    func loudMap() -> (measured: [Bool], total: Int, position: Double, gaps: [(Int, Int)])? {
        guard let r = record, duration > 0 else { return nil }
        let total = max(1, Int((duration / LoudRecord.segSeconds).rounded(.up)))
        return ((0..<total).map { r.has($0) }, total, PlaybackClock.shared.time / duration, r.gaps(total: total))
    }

    /// 새 파일(또는 리플레이 게인·볼륨 키우기를 켰을 때): 측정 기록 → 파일 속 리플레이게인 정보 순으로 찾고, 없으면 재생하며 잰다
    func prepareLoudness(keepMeasuring: Bool = false) {
        if !keepMeasuring {
            AudioFX.measureGen &+= 1; _ = AudioFX.takeSegments(); _ = AudioFX.takePartial()
            // 새 파일의 소리가 처리기에 닿기 전에 이전 파일에서 잰 값이 쓰이지 않게 바로 비운다
            AudioFX.measuredLUFS = nil; AudioFX.measuredSeconds = 0; AudioFX.shortLUFS = nil
        }
        AudioFX.fileLUFS = nil
        AudioFX.loudSource = ""
        if !keepMeasuring { AudioFX.maxShortLUFS = nil; AudioFX.peak3 = nil }
        lastCapDB = nil
        AudioFX.rampSeconds = 0.05
        loudBaseSeconds = 0; loudChangedAt = 0; lastRaiseSecs = -1e9
        guard AudioFX.wantsMeasure, let item = current, let k = rgKey(item) else { return }
        if recordKey != k {
            recordKey = k
            record = LoudnessStore.load(k) ?? LoudRecord()
            recordEstimate = (record?.measuredSeconds ?? 0) >= 30 ? record?.integrated : nil
            recordDirty = false
            remoteState = nil; remotePushAt = .distantPast
            pullRemote(key: k, initial: true)
            // 예전 버전에서 설정 저장소에 넣어 둔 값은 정리
            for suffix in ["", ".s", ".max", ".pk"] { UserDefaults.standard.removeObject(forKey: k + suffix) }
        }
        if let r = record {
            if let mx = r.maxShort { AudioFX.maxShortLUFS = max(AudioFX.maxShortLUFS ?? -200, mx) }
            if let pk = r.peak3 { AudioFX.peak3 = max(AudioFX.peak3 ?? 0, pk) }
            if r.measuredSeconds >= 30, let est = r.integrated {
                useLoudness(est, source: "전에 잰 값", seconds: r.measuredSeconds, ramp: 0.05)
                return
            }
        }
        guard let asset = rgAsset, !rgSkipTag else { return }
        Task { [weak self] in
            let tag = await Self.replayGainTag(asset)
            await MainActor.run {
                guard let self, self.current == item, AudioFX.fileLUFS == nil, let tag else { return }
                // 리플레이게인 기준은 -18 LUFS: 파일 크기 = -18 - 이득
                self.useLoudness(-18 - tag, source: "파일 정보", seconds: .infinity, ramp: 0.05)
            }
        }
    }

    /// 다 잰 10초 칸들을 기록에 더한다 (이미 잰 칸은 건너뜀 = 두 번 세지 않음)
    private func mergeSegments() {
        let segs = AudioFX.takeSegments()
        guard !segs.isEmpty, var r = record else { return }
        var changed = false
        for (i, blocks) in segs where r.set(i, blocks: blocks) { changed = true }
        if let mx = AudioFX.maxShortLUFS, mx > (r.maxShort ?? -200) { r.maxShort = mx; changed = true }
        if let pk = AudioFX.peak3, pk > (r.peak3 ?? 0) { r.peak3 = pk; changed = true }
        if changed {
            record = r; recordDirty = true
            recordEstimate = r.measuredSeconds >= 30 ? r.integrated : nil
            // 10초 칸을 다 잴 때마다 바로 파일에 저장 (앱이 갑자기 꺼져도 잰 칸은 남게)
            if let k = recordKey { LoudnessStore.save(r, k); recordDirty = false; recordSavedAt = Date() }
        }
    }

    /// 기록 저장 (30초마다, 그리고 파일을 떠날 때)
    private func storeLoudness(force: Bool) {
        mergeSegments()
        guard recordDirty, let r = record, let k = recordKey else { return }
        guard force || Date().timeIntervalSince(recordSavedAt) > 30 else { return }
        LoudnessStore.save(r, k)
        recordDirty = false
        recordSavedAt = Date()
    }

    /// 파일 전체 중 잰 비율 (0~1). 끝의 자투리 칸까지 포함 (끝까지 들으면 그 칸도 잰다)
    var loudCoverage: Double {
        guard let r = record, duration > 0 else { return 0 }
        let all = max(1, Int((duration / LoudRecord.segSeconds).rounded(.up)))
        return min(1, Double(r.measuredSegments) / Double(all))
    }

    /// 파일이 끝까지 재생됐을 때: 마지막 자투리 칸을, 그 칸 길이의 70% 이상 쟀으면 기록에 넣는다
    private func takeTailSegment() {
        guard AudioFX.wantsMeasure, duration > 0, var r = record, let (i, blocks) = AudioFX.takePartial() else { return }
        let last = Int((duration / LoudRecord.segSeconds).rounded(.up)) - 1
        guard i == last, !r.has(i) else { return }
        let tailSeconds = duration - Double(i) * LoudRecord.segSeconds
        let expected = max(1, Int(tailSeconds / 0.1) - 3)
        guard Double(blocks.count) >= Double(expected) * 0.7 else { return }
        r.set(i, blocks: blocks)
        record = r
        recordEstimate = r.integrated
        if let k = recordKey { LoudnessStore.save(r, k); recordDirty = false; recordSavedAt = Date() }
    }

    /// 이 파일 크기 다시 재기: 기록 지우고 처음부터 (30초 동안은 원래 크기)
    func resetLoudness() {
        guard let item = current, let k = rgKey(item) else { return }
        for suffix in ["", ".s", ".max", ".pk"] { UserDefaults.standard.removeObject(forKey: k + suffix) }
        // 빈 기록에 '지금 초기화함' 표시를 남겨 저장 → 서버에도 올린다.
        // 다른 기기는 이 표시를 보고 자기 쪽 예전 기록을 버린다
        var fresh = LoudRecord()
        fresh.resetAt = Date().timeIntervalSince1970
        LoudnessStore.save(fresh, k)
        record = fresh; recordKey = k; recordDirty = false; recordEstimate = nil
        remoteState = nil; remotePushAt = .distantPast
        pushRemote(force: true)
        rgSkipTag = true
        prepareLoudness()
    }
    // MARK: 서버에 측정 기록 저장 (곡 폴더 안 .photoviewer/<곡>.loud)

    /// 서버에 있다고 알고 있는 기록 (nil = 아직 못 받아 봄)
    private var remoteState: LoudRecord?
    private var remotePushAt = Date.distantPast
    private var remotePushing = false

    /// 곡을 열 때: 서버 기록을 받아 기기 기록과 합친다 (재생은 기다리지 않음)
    /// 재생 중에도 1분마다 다시 받아, 다른 기기가 그새 올린 칸을 가져온다
    private func pullRemote(key: String, initial: Bool) {
        guard let server, server.syncLoudness, !remotePulling, let item = current,
              let rp = LoudnessStore.remotePaths(item) else { return }
        remotePulling = true; remotePullAt = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let data = try? FTPPool.shared.with(server, lane: .background) { c in try? c.download(rp.file, maxBytes: 4 << 20) }
            let remote = (data ?? nil).flatMap(LoudnessStore.decode)
            DispatchQueue.main.async {
                guard let self else { return }
                self.remotePulling = false
                // 재생 중에 받기가 실패했으면(연결 문제) 서버 상태를 모르는 채로 둔다
                if remote == nil && !initial { return }
                self.absorbRemote(remote ?? LoudRecord(), key: key, initial: initial)
            }
        }
    }
    private var remotePulling = false
    private var remotePullAt = Date.distantPast

    /// 재생 중 1분마다 서버 기록 다시 받기 (올리기와 겹치면 건너뜀 — 올리기도 받아서 합침)
    private func pullRemoteIfDue() {
        guard let key = recordKey, remoteState != nil, !remotePushing,
              Date().timeIntervalSince(remotePullAt) > 60 else { return }
        pullRemote(key: key, initial: false)
    }

    /// 서버 기록 합치기. 새 칸이 들어와 30초 넘게 쌓였으면 그 값으로 (3초에 걸쳐) 바꾼다
    private func absorbRemote(_ remote: LoudRecord, key: String, initial: Bool = false) {
        guard recordKey == key, var r = record else { return }
        remoteState = remote
        let wasReset = r.resetAt
        guard r.merge(remote) else { return }
        // 다른 기기에서 '다시 재기'를 했으면: 여기 기록도 버렸으니 처음부터 다시 잰다
        if (r.resetAt ?? 0) > (wasReset ?? 0) {
            record = r
            LoudnessStore.save(r, key); recordDirty = false; recordSavedAt = Date()
            recordEstimate = r.measuredSeconds >= 30 ? r.integrated : nil
            rgSkipTag = true
            prepareLoudness()
            return
        }
        record = r
        LoudnessStore.save(r, key); recordDirty = false; recordSavedAt = Date()
        recordEstimate = r.measuredSeconds >= 30 ? r.integrated : nil
        if let mx = r.maxShort { AudioFX.maxShortLUFS = max(AudioFX.maxShortLUFS ?? -200, mx) }
        if let pk = r.peak3 { AudioFX.peak3 = max(AudioFX.peak3 ?? 0, pk) }
        // 곡을 열 때 받은 기록이면 바로 그 값으로. 재생 중에 받은 거면 기록만 늘리고,
        // 게인은 평소 규칙(2dB 넘게 크면 낮추고, 3분 이상 쌓이면 한 번 올림)대로 따라간다
        guard initial || AudioFX.fileLUFS == nil else { return }
        if AudioFX.wantsMeasure, let est = recordEstimate, r.measuredSeconds > loudBaseSeconds || AudioFX.loudSource == "파일 정보" {
            useLoudness(est, source: "전에 잰 값", seconds: r.measuredSeconds, ramp: 3)
        }
    }

    /// 서버에 올리기: 곡을 떠날 때, 그리고 재생 중 새 칸이 1분치(6칸) 쌓일 때마다.
    /// 올리기 직전에 서버 기록을 다시 받아 합치므로 다른 기기가 올린 칸을 덮어쓰지 않는다
    private func pushRemote(force: Bool) {
        guard let server, server.syncLoudness, AudioFX.wantsMeasure || force,
              let item = current, let key = recordKey, let r = record,
              let rp = LoudnessStore.remotePaths(item) else { return }
        // 아직 서버 기록을 못 받아 봤으면 떠날 때만 올림 (올릴 때 어차피 다시 받아 합침)
        if remoteState == nil && !force { return }
        guard r.hasMore(than: remoteState) else { return }
        // 재생 중에는 서버에 없는 10초 칸이 6개(1분치) 쌓일 때마다 올림
        if !force {
            let known = remoteState?.segs
            let fresh = r.segs.keys.reduce(0) { $0 + (known?[$1] == nil ? 1 : 0) }
            guard !remotePushing, fresh >= 6, Date().timeIntervalSince(remotePushAt) > 30 else { return }   // 실패하면 30초 뒤 다시
        }
        remotePushing = true; remotePushAt = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var merged = r
            let ok = (try? FTPPool.shared.with(server, lane: .background) { c -> Bool in
                if let d = try? c.download(rp.file, maxBytes: 4 << 20), let rem = LoudnessStore.decode(d) {
                    merged.merge(rem)
                    if !merged.hasMore(than: rem) { return true }   // 서버에 이미 다 있음
                }
                try? c.makeDir(rp.dir)
                guard let out = LoudnessStore.encode(merged) else { return false }
                try c.store(rp.file, data: out)
                return true
            }) ?? false
            DispatchQueue.main.async {
                guard let self else { return }
                self.remotePushing = false
                if ok, self.recordKey == key { self.remotePullAt = Date(); self.absorbRemote(merged, key: key) }
            }
        }
    }

    /// 다시 재기를 누른 파일은 파일 속 리플레이게인 정보도 무시하고 직접 잰다
    private var rgSkipTag = false

    // MARK: 소리 멎음 감시
    /// 재생 중이라고 나오고 시간도 흐르는데 소리가 안 나는 상태를 찾아서, 같은 자리로 살짝 다시 이동해 되살린다
    private var silentSince: Double?
    private var lastNudge = Date.distantPast
    private func watchSilence(_ t: Double) {
        guard isPlaying, !isBuffering, rate > 0, current != nil else { silentSince = nil; return }
        var stuck = false
        if AudioFX.needsTap && player.currentItem?.audioMix != nil {
            // 처리기가 1.5초 넘게 불리지 않음 = 소리 처리가 멈춤
            if CACurrentMediaTime() - AudioFX.tapSeen > 1.5 { stuck = true }
            // 들어오는 소리는 있는데 나가는 소리가 완전히 0
            let r = AudioFX.report
            if r.inPeak > 0.003 && r.outPeak == 0 { stuck = true }
        }
        if stuck {
            if silentSince == nil { silentSince = t }
            if let s = silentSince, t - s > 1.5, Date().timeIntervalSince(lastNudge) > 5 {
                lastNudge = Date()
                silentSince = nil
                AudioFX.autoNudges += 1
                seek(to: max(0, t - 0.5))
            }
        } else {
            silentSince = nil
        }
    }

    private func useLoudness(_ lufs: Float, source: String, seconds: Double, ramp: Float) {
        AudioFX.rampSeconds = ramp
        AudioFX.fileLUFS = lufs
        AudioFX.loudSource = source
        loudBaseSeconds = seconds
        loudChangedAt = AudioFX.measuredSeconds
    }

    /// 파일 속 'REPLAYGAIN_TRACK_GAIN' (mp3 ID3 TXXX, m4a iTunes 자유 항목 등)
    private static func replayGainTag(_ asset: AVURLAsset) async -> Float? {
        guard let items = try? await asset.load(.metadata) else { return nil }
        for m in items {
            var names: [String] = []
            if let k = m.key as? String { names.append(k) }
            if let id = m.identifier?.rawValue { names.append(id) }
            if let ex = try? await m.load(.extraAttributes) { names += ex.values.compactMap { $0 as? String } }
            guard names.contains(where: { $0.lowercased().contains("replaygain_track_gain") }) else { continue }
            guard let v = try? await m.load(.stringValue) else { continue }
            let num = v.lowercased().replacingOccurrences(of: "db", with: "").trimmingCharacters(in: .whitespaces)
            if let f = Float(num) { return f }
        }
        return nil
    }

    /// 재생하며 잰 값으로 판단 (1초에 10번 불리지만 하는 일은 비교 몇 번)
    /// - 처음 듣는 파일: 30초 재면 한 번, 3초에 걸쳐 맞춤
    /// - 그 뒤: 기록(여러 번 들은 것까지 합친 값)이 2dB 넘게 커졌으면 10초에 걸쳐 낮추고, 1분 넘게 잰 뒤 3dB 넘게 작아졌으면 올림 (1분 간격)
    /// - 파일의 90% 이상을 잰 기록은 정확하다고 보고 더 고치지 않음
    private var lastCapDB: Float?
    private func checkMeasured() {
        guard AudioFX.wantsMeasure, current != nil else { return }
        // MKV는 소리를 미리 처리하므로 처리하는 쪽에서 시각을 직접 적는다
        if mkv == nil { AudioFX.mediaTime = currentTime }
        // 큰 구간이 나와서 이득이 내려가야 하면 1.5초에 걸쳐 (리미터로 계속 누르지 않게)
        let total = AudioFX.rgGainDB + AudioFX.effBoostDB
        if let last = lastCapDB, total < last - 0.2 { AudioFX.rampSeconds = 1.5 }
        if let last = lastCapDB, abs(total - last) > 0.2 {
            AudioFX.gainChangedAt = CACurrentMediaTime()
            AudioFX.gainChangeDB = total - last
        }
        lastCapDB = total
        mergeSegments()
        storeLoudness(force: false)
        pushRemote(force: false)
        pullRemoteIfDue()
        // 지금 가장 정확한 추정: 30초 넘게 쌓인 기록 → 없으면 이번에 잰 값 (기록 평균은 바뀔 때만 계산해 둔 값)
        let rec = recordEstimate
        guard let m = rec ?? AudioFX.measuredLUFS else { return }
        let basis = rec != nil ? (record?.measuredSeconds ?? 0) : AudioFX.measuredSeconds
        let secs = AudioFX.measuredSeconds
        if let used = AudioFX.fileLUFS {
            // 온전한 칸을 전부 잰 기록이면 더 고치지 않는다
            let whole = loudCoverage >= 1 && AudioFX.loudSource == "전에 잰 값"
            guard loudBaseSeconds.isFinite, !whole, secs - loudChangedAt > 10 else { return }
            if m > used + 2 {
                useLoudness(m, source: "재생하며 잰 값", seconds: basis, ramp: 10)
            } else if basis >= 60, m < used - 3, secs - lastRaiseSecs >= 60 {
                // 1분 넘게 쟀고 평균이 3dB 넘게 작으면 올림 (여러 번 가능, 올린 뒤 1분은 기다림)
                lastRaiseSecs = secs
                useLoudness(m, source: "재생하며 잰 값", seconds: basis, ramp: 10)
            } else {
                loudBaseSeconds = basis
            }
        } else if secs >= 30 || basis >= 30 {
            useLoudness(m, source: "재생하며 잰 값", seconds: basis, ramp: 3)
        }
    }

    /// 재생 실패: 오류 번호와 파일 속 형식을 같이 알려 준다 (원인 찾기용)
    private func reportFailure(_ error: Error?, asset: AVURLAsset) {
        isLoading = false
        let ns = error as NSError?
        var code = ns.map { "\($0.code)" } ?? "?"
        if let u = ns?.userInfo[NSUnderlyingErrorKey] as? NSError { code += " / \(u.domain.replacingOccurrences(of: "NSOSStatusErrorDomain", with: "OS")) \(u.code)" }
        let base = "재생 실패: \(ns?.localizedDescription ?? "알 수 없음") (오류 \(code))"
        errorMessage = base
        let item = current
        Task { [weak self] in
            var parts: [String] = []
            if let tracks = try? await asset.load(.tracks) {
                for t in tracks {
                    let fds = (try? await t.load(.formatDescriptions)) ?? []
                    let kind = t.mediaType == .video ? "영상" : t.mediaType == .audio ? "소리" : t.mediaType.rawValue
                    for fd in fds {
                        let sub = CMFormatDescriptionGetMediaSubType(fd)
                        let cc = String(bytes: [24, 16, 8, 0].map { UInt8((sub >> $0) & 0xFF) }, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "?"
                        parts.append("\(kind) \(cc)")
                    }
                }
            } else {
                parts.append("파일 구조(목차)를 읽지 못함")
            }
            await MainActor.run { [weak self] in
                guard let self, self.current == item, self.errorMessage == base, !parts.isEmpty else { return }
                self.errorMessage = base + "\n파일 속 형식: " + parts.joined(separator: " · ")
            }
        }
    }

    /// 같은 파일을 새로 열어 t부터 (재생 실패 자동 복구용)
    private var recoverTries = 0
    private var recoverAt: Double?
    private func reopen(at t: Double, play: Bool) {
        guard let item = current else { return }
        let tries = recoverTries
        if usesMKV(item) { mkvStart = max(0.01, t) }
        load(item)
        recoverTries = tries
        if usesMKV(item) { return }
        if preparingPrecise {
            pendingResume = nil
            preciseSeekTarget = t > 1 ? t : nil
        } else {
            pendingResume = t > 1 ? t : nil
        }
        recoverAt = t
    }

    // MARK: FLAC 정확한 위치 준비 (처음부터 재생하며 뒤에서)

    /// 정확한 위치표를 만드는 중 (그동안 위치 옮기기는 기억해 뒀다가 준비되면 이동)
    @Published private(set) var preparingPrecise = false
    /// 준비되면 옮겨 갈 위치
    @Published private(set) var preciseSeekTarget: Double?
    private var preciseTask: Task<Void, Never>?

    private func cancelPreciseSwap() {
        preciseTask?.cancel(); preciseTask = nil
        preparingPrecise = false
        preciseSeekTarget = nil
    }

    /// 정확한 위치표를 쓰는 재생 항목을 '보이지 않는 두 번째 플레이어'에서 미리 다 준비해 둔 뒤,
    /// 준비가 끝나면 플레이어째로 바꿔 낀다 (항목만 바꿔 끼우면 그 자리에서 다시 준비하느라 한참 멈췄다)
    private func startPreciseSwap(url: URL, item: RemoteItem) {
        preciseTask?.cancel()
        preparingPrecise = true
        preciseSeekTarget = nil
        preciseTask = Task { @MainActor [weak self] in
            let a = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let npi = AVPlayerItem(asset: a)
            npi.audioTimePitchAlgorithm = .timeDomain
            AudioFX.apply(to: npi)
            let shadow = AVPlayer()
            shadow.volume = 0
            shadow.replaceCurrentItem(with: npi)
            // 1) 준비될 때까지 (정확한 위치표를 만들려고 파일을 훑음)
            var ready = false
            for await st in npi.publisher(for: \.status).values {
                if st == .readyToPlay { ready = true; break }
                if st == .failed { break }
                if Task.isCancelled { break }
            }
            guard let self, !Task.isCancelled, self.current == item else { shadow.replaceCurrentItem(with: nil); return }
            guard ready else { shadow.replaceCurrentItem(with: nil); self.preparingPrecise = false; self.flushPreciseSeek(); return }
            // 2) 지금 듣는 자리(또는 기다리던 자리) 조금 앞으로 미리 옮겨 둔다 (여기서 위치표가 완성됨)
            let first = self.preciseSeekTarget ?? self.player.currentTime().seconds
            _ = await shadow.seek(to: CMTime(seconds: first + 0.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, self.current == item else { shadow.replaceCurrentItem(with: nil); return }
            // 3) 그 사이 흘러간 만큼 다시 맞추고 (이제는 빠름) 바로 바꿔 끼우기
            let target = self.preciseSeekTarget ?? self.player.currentTime().seconds
            _ = await shadow.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, self.current == item else { shadow.replaceCurrentItem(with: nil); return }
            let old = self.player
            let wasPlaying = old.rate > 0 || old.timeControlStatus == .waitingToPlayAtSpecifiedRate
            let now = self.preciseSeekTarget ?? old.currentTime().seconds
            if let o = self.timeObserver { old.removeTimeObserver(o); self.timeObserver = nil }
            self.playerBag.removeAll()
            old.pause()
            old.replaceCurrentItem(with: nil)
            shadow.volume = old.volume
            shadow.isMuted = old.isMuted
            self.player = shadow
            self.attachPlayer()
            self.rgAsset = a
            self.preparingPrecise = false
            self.preciseSeekTarget = nil
            // 위에서 맞춘 자리와 0.3초 넘게 다르면 한 번 더 (기다리던 이동이 그 사이 바뀐 경우 등)
            if abs(now - target) > 0.3 {
                self.seek(to: now) { [weak self] in
                    guard let self, wasPlaying else { return }
                    self.player.playImmediately(atRate: self.rate)
                }
            } else {
                self.currentTime = target
                if wasPlaying { shadow.playImmediately(atRate: self.rate) }
            }
            self.syncExternal()
        }
    }

    /// 준비에 실패했으면 기다리던 이동은 그냥 (어림잡은 위치로라도) 한다
    private func flushPreciseSeek() {
        if let t = preciseSeekTarget { preciseSeekTarget = nil; seek(to: t) }
    }

    /// 화면이 안 나올 때 이유 (아이폰이 못 푸는 영상 형식)
    @Published private(set) var videoIssue: String?

    private func checkVideoCodec(_ asset: AVURLAsset) {
        Task { [weak self] in
            guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return }
            let decodable = (try? await track.load(.isDecodable)) ?? true
            let fds = (try? await track.load(.formatDescriptions)) ?? []
            var issue: String?
            if let fd = fds.first {
                let sub = CMFormatDescriptionGetMediaSubType(fd)
                let fourcc = String(bytes: [24, 16, 8, 0].map { UInt8((sub >> $0) & 0xFF) }, encoding: .ascii) ?? "?"
                if sub == kCMVideoCodecType_H264,
                   let ext = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                   let avcC = ext["avcC"] as? Data, avcC.count > 1, [110, 122, 244].contains(Int(avcC[avcC.startIndex + 1])) {
                    issue = "H.264 10비트 영상(Hi10P)이라 아이폰이 화면을 그리지 못해요. 소리만 나와요."
                } else if !decodable {
                    issue = "이 영상 형식(\(fourcc.trimmingCharacters(in: .whitespaces)))은 아이폰이 화면을 그리지 못해요."
                }
            } else if !decodable {
                issue = "이 영상은 아이폰이 화면을 그리지 못해요."
            }
            await MainActor.run { [weak self] in
                guard let self, self.current?.kind == .video else { return }
                self.videoIssue = issue
            }
        }
    }

    private func loadMetadata(_ asset: AVURLAsset) {
        Task { [weak self] in
            guard let meta = try? await asset.load(.commonMetadata) else { return }
            var title: String?, artist: String?, art: UIImage?
            for m in meta {
                switch m.commonKey {
                case .commonKeyTitle?: title = try? await m.load(.stringValue)
                case .commonKeyArtist?: artist = try? await m.load(.stringValue)
                case .commonKeyArtwork?:
                    if let d = try? await m.load(.dataValue) { art = UIImage(data: d) }
                default: break
                }
            }
            await MainActor.run {
                guard let self else { return }
                if let title, !title.isEmpty { self.metaTitle = title }
                if let artist { self.metaArtist = artist }
                self.artwork = art
                self.lyricPiP.title = self.metaTitle
                self.lyricPiP.artist = self.metaArtist
                self.refreshSubtitle(force: true)
                self.syncExternal()
            }
        }
    }

    // MARK: 자막

    private func autoLoadSubtitle(for item: RemoteItem) {
        let base = item.baseName.lowercased()
        let candidates = subtitleFiles.filter {
            let b = $0.baseName.lowercased()
            return b == base || b.hasPrefix(base + ".")
        }
        let order: [String] = item.kind == .audio ? ["lrc", "srt", "vtt", "smi", "sami", "ass", "ssa"]
                                                  : ["smi", "sami", "srt", "vtt", "ass", "ssa", "lrc"]
        let best = candidates.min { (order.firstIndex(of: $0.ext) ?? 99) < (order.firstIndex(of: $1.ext) ?? 99) }
        if let best { loadSubtitle(best) }
    }

    /// 지금 붙어 있는 자막 파일 (자막을 고쳐 저장하면 다시 읽으려고)
    private(set) var subtitleFile: RemoteItem?

    func loadSubtitle(_ file: RemoteItem?) {
        subtitleFile = file
        guard let file else {
            subtitle = nil; subtitleText = ""; lyricIndex = nil
            SubtitleMarkup.load(nil)
            lyricPiP.setEnabled(false)
            return
        }
        guard let server else { return }
        let forItem = current
        Task { [weak self] in
            do {
                let data = try await runBlocking { try FTPPool.shared.with(server) { try $0.download(file.pathData) } }
                let track = SubtitleParser.parse(data: data, ext: file.ext, name: file.name)
                await MainActor.run {
                    guard let self, self.current == forItem else { return }
                    guard let track else { self.errorMessage = "자막을 읽을 수 없습니다: \(file.name)"; return }
                    self.subtitle = track
                    SubtitleMarkup.load(track)
                    self.lyricPiP.title = self.metaTitle
                    self.lyricPiP.artist = self.metaArtist
                    if !self.isVideo { self.lyricPiP.setEnabled(true) }
                    self.refreshSubtitle(force: true)
                }
            } catch {
                await MainActor.run { self?.errorMessage = "자막 다운로드 실패: \(error.localizedDescription)" }
            }
        }
    }

    private func refreshSubtitle(force: Bool = false) {
        guard let sub = subtitle else {
            if !subtitleText.isEmpty { subtitleText = "" }
            if !nextSubtitleText.isEmpty { nextSubtitleText = "" }
            if !prevSubtitleText.isEmpty { prevSubtitleText = "" }
            return
        }
        let t = currentTime - subtitleOffset
        let text = sub.text(at: t)
        if text != subtitleText { subtitleText = text }
        let li = sub.lyricIndex(at: t)
        if li != lyricIndex { lyricIndex = li }
        let nIdx = (li ?? -1) + 1
        let nText = nIdx < sub.cues.count ? sub.cues[nIdx].text : ""
        if nText != nextSubtitleText { nextSubtitleText = nText }
        let pText = (text.isEmpty && !sub.isLyrics) ? (li.map { sub.cues[$0].text } ?? "") : ""
        if pText != prevSubtitleText { prevSubtitleText = pText }

        if current != nil, !isVideo {
            let cur: String
            let nxt: String
            if sub.isLyrics {
                cur = li.map { sub.cues[$0].text } ?? ""
                let ni = (li ?? -1) + 1
                nxt = ni < sub.cues.count ? sub.cues[ni].text : ""
            } else {
                cur = text
                let ni = (li ?? -1) + 1
                nxt = ni < sub.cues.count ? sub.cues[ni].text : ""
            }
            lyricPiP.render(current: cur, next: nxt, previous: cur.isEmpty ? pText : "", force: force)
        }
    }

    // MARK: 컨트롤

    func togglePlay() { isPlaying ? pause() : resume() }

    func pause() {
        if let mkv { mkv.pause() } else { player.pause() }
        savePosition()
    }

    func resume() {
        AudioSettings.apply(muted: false)   // 앱 소리 설정(독점/섞기)을 따른다
        if let mkv { mkv.play() } else { player.playImmediately(atRate: rate) }
    }

    /// 이동이 끝날 때까지 화면 시간은 목표 시각에 고정 (그사이 들어오는 옛 위치는 무시).
    /// 연달아 누르면 이전 이동은 취소되고 마지막 목표만 남는다
    private var seekTarget: Double?
    private var seekGen = 0
    private var seekStartedAt = Date.distantPast

    func seek(to t: Double, completion: (() -> Void)? = nil) {
        let target = max(0, duration > 0 ? min(t, duration - 0.5) : t)
        // FLAC 위치표를 만드는 중이면, 어림잡아 옮기지 않고 기억해 뒀다가 준비되면 옮긴다
        if preparingPrecise {
            preciseSeekTarget = target
            PlaybackClock.shared.scrub = nil
            completion?()
            return
        }
        seekGen += 1
        let gen = seekGen
        seekTarget = target
        currentTime = target
        if mkv == nil { AudioFX.mediaTime = target }
        seekStartedAt = Date()
        if let mkv {
            mkv.seek(to: target) { [weak self] in
                guard let self, gen == self.seekGen else { completion?(); return }
                self.seekTarget = nil
                completion?()
                self.syncExternal()
            }
            refreshSubtitle(force: true)
            return
        }
        player.currentItem?.cancelPendingSeeks()
        // 목표보다 앞에 떨어지지 않게 (앞에 떨어지면 자막이 이전 줄로 잠깐 돌아가 번쩍임)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: CMTime(value: 1, timescale: 10)) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, gen == self.seekGen else { completion?(); return }
                if finished { self.seekTarget = nil }
                completion?()
                self.syncExternal()
            }
        }
        refreshSubtitle(force: true)
    }

    /// 다음 자막 줄 위치로
    func seekToNextSubtitle() {
        guard let sub = subtitle else { return }
        let ni = (lyricIndex ?? -1) + 1
        guard ni < sub.cues.count else { return }
        seek(to: sub.cues[ni].start + subtitleOffset + 0.02)
    }

    /// 이전 자막 줄로 (지금 줄이 시작된 지 2초가 넘었으면 지금 줄 처음으로)
    func seekToPreviousSubtitle() {
        guard let sub = subtitle else { return }
        guard let li = lyricIndex else {
            if let last = sub.cues.lastIndex(where: { $0.start + subtitleOffset < currentTime }) { seek(to: sub.cues[last].start + subtitleOffset + 0.02) }
            return
        }
        let start = sub.cues[li].start + subtitleOffset
        if currentTime - start > 2 || li == 0 { seek(to: start + 0.02) }
        else { seek(to: sub.cues[li - 1].start + subtitleOffset + 0.02) }
    }

    func seek(by delta: Double) { seek(to: (seekTarget ?? currentTime) + delta) }

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        if seekTarget != nil {
            // 이동이 끝났다고 알려 올 때까지 옛 위치 값은 전부 무시 (목표 근처 옛 값이 끼어들면 번쩍임).
            // 끝 알림이 안 오는 경우를 대비해 3초가 지나면 풀어 준다
            guard Date().timeIntervalSince(seekStartedAt) > 3 else { return }
            seekTarget = nil
        }
        currentTime = t
        if mkv == nil, isLoading, player.timeControlStatus != .waitingToPlayAtSpecifiedRate, player.currentItem?.status == .readyToPlay {
            isLoading = false
        }
        if let a = loopA, let b = loopB, t >= b { seek(to: a) }
        if AudioFX.wantsMeasure { checkMeasured() }
        watchSilence(t)
        if recoverTries > 0, let a = recoverAt, t > a + 15 { recoverTries = 0; recoverAt = nil }
        if duration == 0, let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 { duration = d }
        refreshSubtitle()
        lyricPiP.syncClock(time: t, rate: isPlaying ? rate : 0)
        if Date().timeIntervalSince(lastPositionSave) > 5 { savePosition() }
    }

    private func savePosition() {
        lastPositionSave = Date()
        guard let s = server, let c = current, currentTime > 5 else { return }
        if duration > 0 && currentTime > duration - 10 { PositionStore.clear(s, c) } else { PositionStore.set(s, c, currentTime) }
    }

    // MARK: 잠금화면 / 제어센터 / PiP 상태 동기화

    /// 제어센터·PIP에 알린 마지막 상태. 바뀐 게 없으면 다시 보내지 않는다
    /// (특히 앨범 그림을 매번 다시 보내면, PIP 창을 그리는 시스템 쪽이 바빠져 PIP를 옮길 때 버벅였다)
    private var extKey = ""
    private var extElapsed: Double = 0
    private var extAt = Date.distantPast
    private var nowPlayingArt: MPMediaItemArtwork?
    private var nowPlayingArtSource: UIImage?
    private var pipStateKey = ""

    private func syncExternal() {
        lyricPiP.syncClock(time: currentTime, rate: isPlaying ? rate : 0)
        let pk = "\(isPlaying)|\(duration)"
        if pk != pipStateKey { pipStateKey = pk; lyricPiP.invalidate() }

        guard current != nil else { extKey = ""; return }
        // 사진 동영상이 소리 내며 재생 중이면 그쪽이 제어센터를 쓴다
        if MainActor.assumeIsolated({ NowPlayingHub.photo != nil }) { extKey = ""; return }
        let r = isPlaying ? Double(rate) : 0
        let key = "\(metaTitle)|\(metaArtist)|\(duration)|\(r)|\(artwork.map { ObjectIdentifier($0).hashValue } ?? 0)"
        // 같은 상태에서 시간도 예상대로 흘러가고 있으면 보내지 않음 (제어센터는 알아서 시간을 흘린다)
        let expected = extElapsed + Date().timeIntervalSince(extAt) * r
        if key == extKey && abs(expected - currentTime) < 1.0 { return }
        extKey = key; extElapsed = currentTime; extAt = Date()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: metaTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyMediaType: isVideo ? MPNowPlayingInfoMediaType.video.rawValue : MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if !metaArtist.isEmpty { info[MPMediaItemPropertyArtist] = metaArtist }
        if let art = artwork {
            // 같은 그림이면 만들어 둔 것을 다시 쓴다
            if nowPlayingArtSource !== art {
                nowPlayingArtSource = art
                nowPlayingArt = MPMediaItemArtwork(boundsSize: art.size) { _ in art }
            }
            info[MPMediaItemPropertyArtwork] = nowPlayingArt
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func attachPlayer() {
        player.automaticallyWaitsToMinimizeStalling = true
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
            guard let self, self.mkv == nil else { return }
            self.tick(t.seconds)
        }
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] st in
                guard let self, self.mkv == nil else { return }
                // 값이 같아도 대입하면 이 객체를 보는 화면이 전부 다시 그려지므로, 바뀔 때만
                let playing = st != .paused, buffering = st == .waitingToPlayAtSpecifiedRate
                if self.isPlaying != playing { self.isPlaying = playing }
                if self.isBuffering != buffering { self.isBuffering = buffering }
                if st == .paused, self.isLoading, self.player.currentItem?.status == .readyToPlay { self.isLoading = false }
                self.syncExternal()
            }
            .store(in: &playerBag)
    }

    private var lastMediaReset = Date.distantPast
    /// 미디어 서비스 재시작(-11819): 소리 설정 다시 → 플레이어 새로 → 같은 자리에서 다시 열기
    func recoverFromMediaReset() {
        guard Date().timeIntervalSince(lastMediaReset) > 2 else { return }
        lastMediaReset = Date()
        let at = currentTime
        if let o = timeObserver { player.removeTimeObserver(o); timeObserver = nil }
        playerBag.removeAll()
        player.replaceCurrentItem(with: nil)
        player = AVPlayer()
        attachPlayer()
        guard current != nil else { return }
        AudioSettings.apply(muted: false)
        recoverTries = 0
        reopen(at: at, play: true)
    }

    /// 음향 효과 설정이 바뀌었을 때 지금 항목에 다시 적용
    func applyAudioFX() { if let it = player.currentItem { AudioFX.apply(to: it) } }

    /// 탐색 중 미리보기: t 시점의 자막 (exact = 그 순간 떠 있는 자막만, 아니면 마지막으로 시작된 줄)
    func subtitlePreview(at t: Double, exact: Bool) -> String {
        guard let sub = subtitle else { return "" }
        let tt = t - subtitleOffset
        if exact { return sub.text(at: tt) }
        guard let i = sub.lyricIndex(at: tt) else { return "" }
        return sub.cues[i].text
    }

    /// t 지점(빈 구간이면 바로 앞) 자막 줄의 시작 시각
    func cueStart(atTime t: Double) -> Double? {
        guard let sub = subtitle, let i = sub.lyricIndex(at: t - subtitleOffset) else { return nil }
        return sub.cues[i].start + subtitleOffset
    }

    /// 탐색 미리보기: 그 지점 자막 줄 (빈 구간이면 바로 앞 줄 + inGap)
    func scrubPreview(at t: Double) -> ScrubPreview? {
        guard let sub = subtitle, let i = sub.lyricIndex(at: t - subtitleOffset) else { return nil }
        let c = sub.cues[i]
        return ScrubPreview(text: c.text, index: i, inGap: c.end + subtitleOffset <= t)
    }

    func lyricIndex(atTime t: Double) -> Int? { subtitle?.lyricIndex(at: t - subtitleOffset) }

    /// 제어센터 정보를 다시 올린다 (사진 동영상이 주인 자리를 내놓았을 때)
    func refreshNowPlaying() { syncExternal() }

    private func photo() -> VideoModel? { MainActor.assumeIsolated { NowPlayingHub.photo } }

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            if let v = self?.photo() { MainActor.assumeIsolated { v.play() } } else { self?.resume() }; return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            if let v = self?.photo() { MainActor.assumeIsolated { v.pause() } } else { self?.pause() }; return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            if let v = self?.photo() { MainActor.assumeIsolated { v.toggle() } } else { self?.togglePlay() }; return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            guard self?.photo() == nil else { return .commandFailed }
            self?.next(); return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            guard self?.photo() == nil else { return .commandFailed }
            self?.previous(); return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            if let v = self?.photo() {
                MainActor.assumeIsolated { v.seek(v.duration > 0 ? e.positionTime.truncatingRemainder(dividingBy: v.duration) : e.positionTime) }
            } else { self?.seek(to: e.positionTime) }
            return .success
        }
    }
}
