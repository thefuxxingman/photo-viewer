import SwiftUI
import AVFoundation
import UIKit

// MARK: - 코덱 정보

struct MediaInfoReport {
    struct Line: Identifiable {
        let id = UUID()
        var title: String
        var detail: String
        var issue: String?
        var using = false
    }
    var file: [(String, String)] = []
    var video: [Line] = []
    var audio: [Line] = []
    var subtitle: [Line] = []

    /// 재생 화면 제목 아래 한 줄 (예: HEVC (H.265) · AAC)
    var short: String { [video.first?.title, (audio.first { $0.using } ?? audio.first)?.title].compactMap { $0 }.joined(separator: " · ") }

    static func make(_ i: MKVInfo, item: RemoteItem?, playingAudio: UInt64 = 0) -> MediaInfoReport {
        var r = MediaInfoReport()
        var box = ["webm": "WebM", "matroska": "MKV"][i.docType] ?? i.docType
        if let e = item?.ext.uppercased(), e != box.uppercased(), !(e == "MTS" && box == "M2TS"), !(e == "MK3D" && box == "MKV"), !(e == "TS" && box == "M2TS") { box += " (확장자만 \(e))" }
        r.file = common(box, size: i.size > 0 ? i.size : item?.size, duration: i.duration)
        if !i.title.isEmpty { r.file.append(("제목", i.title)) }
        for t in i.tracks {
            let extra = [t.language == "und" ? "" : t.language, t.name].filter { !$0.isEmpty }.joined(separator: " · ")
            switch t.kind {
            case .video: let l = MKVCodec.video(t); r.video.append(Line(title: l.name, detail: l.detail, issue: l.issue))
            case .audio: let l = MKVCodec.audio(t); r.audio.append(Line(title: l.name, detail: [l.detail, extra].filter { !$0.isEmpty }.joined(separator: "\n"), issue: l.issue, using: t.number == playingAudio))
            case .subtitle: r.subtitle.append(Line(title: MKVCodec.subtitle(t).name, detail: extra))
            case .other: break
            }
        }
        return r
    }

    private static func common(_ box: String, size: Int64?, duration: Double) -> [(String, String)] {
        var f: [(String, String)] = [("형식", box)]
        if let s = size, s > 0 {
            f.append(("크기", formatSize(s)))
            if duration > 1 { f.append(("평균 비트레이트", String(format: "%.1f Mbps", Double(s) * 8 / duration / 1e6))) }
        }
        if duration > 0 { f.append(("길이", formatTime(duration))) }
        return f
    }

    /// MP4 등 아이폰 기본 재생기가 여는 파일
    static func make(_ asset: AVAsset, item: RemoteItem?) async -> MediaInfoReport {
        var r = MediaInfoReport()
        let dur = (try? await asset.load(.duration).seconds) ?? 0
        r.file = common(item?.usesMKVEngine == true ? "MP4 (확장자만 \(item!.ext.uppercased()))" : (item?.ext ?? "").uppercased(), size: item?.size, duration: dur.isFinite ? dur : 0)
        for t in (try? await asset.load(.tracks)) ?? [] {
            let rate = (try? await t.load(.estimatedDataRate)) ?? 0
            for fd in (try? await t.load(.formatDescriptions)) ?? [] {
                let sub = CMFormatDescriptionGetMediaSubType(fd)
                let cc = String(bytes: [24, 16, 8, 0].map { UInt8((sub >> $0) & 0xFF) }, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "?"
                var parts: [String] = []
                if t.mediaType == .video {
                    let d = CMVideoFormatDescriptionGetDimensions(fd)
                    parts.append("\(d.width)×\(d.height)")
                    if let f = try? await t.load(.nominalFrameRate), f > 0 { parts.append(String(format: "%.4g fps", f)) }
                    if let b = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int { parts.append("\(b)비트") }
                    if let tf = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String {
                        if tf.contains("2084") { parts.append("HDR10") } else if tf.contains("HLG") { parts.append("HLG") }
                    }
                    if rate > 0 { parts.append(String(format: "%.1f Mbps", rate / 1e6)) }
                    let name = ["avc1": "H.264", "avc3": "H.264", "hvc1": "HEVC (H.265)", "hev1": "HEVC (H.265)", "dvh1": "Dolby Vision", "dvhe": "Dolby Vision", "av01": "AV1", "vp09": "VP9", "mp4v": "MPEG-4"][cc] ?? cc
                    let ok = (try? await t.load(.isDecodable)) ?? true
                    r.video.append(Line(title: name, detail: parts.joined(separator: " · "), issue: ok ? nil : "이 기기가 풀지 못해요"))
                } else if t.mediaType == .audio {
                    if let a = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
                        parts.append(a.mChannelsPerFrame == 1 ? "모노" : a.mChannelsPerFrame == 2 ? "스테레오" : a.mChannelsPerFrame == 6 ? "5.1" : "\(a.mChannelsPerFrame)채널")
                        parts.append(String(format: "%gkHz", a.mSampleRate / 1000))
                    }
                    if rate > 0 { parts.append(String(format: "%.0f kbps", rate / 1000)) }
                    let name = ["mp4a": "AAC", "aac": "AAC", "aach": "HE-AAC", "ac-3": "AC-3 (돌비 디지털)", "ec-3": "E-AC-3 (돌비 디지털 플러스)", "alac": "ALAC", "lpcm": "PCM (무압축)", ".mp3": "MP3", "fLaC": "FLAC", "Opus": "Opus", "opus": "Opus"][cc] ?? cc
                    r.audio.append(Line(title: name, detail: parts.joined(separator: " · ")))
                }
            }
        }
        return r
    }

    /// 재생하지 않고 파일 앞부분만 읽어서 (블로킹)
    static func probeMKV(_ s: ServerConfig, _ item: RemoteItem) throws -> MediaInfoReport {
        let d = AutoDemuxer(makeSource: { FTPByteStream(s, item, lane: .interactive) })
        defer { d.close() }
        do { try d.open() } catch { if case MKVError.unsupported = error, !d.info.tracks.isEmpty { return make(d.info, item: item) }; throw error }
        return make(d.info, item: item)
    }
}

/// 코덱 정보 창. target이 있으면 그 파일을(재생 안 함), 없으면 지금 재생 중인 것을
struct MediaInfoSheet: View {
    struct Target: Identifiable { let server: ServerConfig; let item: RemoteItem; var id: Data { item.pathData } }
    var target: Target?
    @EnvironmentObject private var engine: PlayerEngine
    @Environment(\.dismiss) private var dismiss
    @State private var report: MediaInfoReport?
    @State private var error: String?
    @AppStorage(LoadMonitor.badgeKey) private var badge = false

    var body: some View {
        NavigationStack {
            List {
                if let report {
                    lines("영상", report.video)
                    lines("소리", report.audio)
                    if !report.subtitle.isEmpty { lines("파일 속 자막 (아직 표시는 안 돼요)", report.subtitle) }
                    Section("파일") {
                        ForEach(report.file, id: \.0) { r in LabeledContent(r.0, value: r.1) }
                    }
                } else if let error {
                    Text(error).foregroundStyle(.secondary)
                } else {
                    HStack { ProgressView(); Text("읽는 중…").foregroundStyle(.secondary) }
                }
                if target == nil {
                    Section {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            VStack(spacing: 10) {
                                ForEach(LoadMonitor.shared.rows(engine), id: \.0) { r in LabeledContent(r.0, value: r.1) }
                            }
                        }
                        Toggle("재생 화면에 계속 표시", isOn: $badge)
                    } header: { Text("기기 상태") } footer: {
                        Text("발열 단계는 정상 → 약간 → 높음 → 심각 순이에요. 비교할 때는 화면 밝기를 같게 두고 MP4와 MKV를 비슷한 시간 동안 틀어 보세요.")
                    }
                }
            }
            .navigationTitle("코덱 정보")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("닫기") { dismiss() } } }
        }
        .task(id: engine.mediaInfo?.short) { await load() }
    }

    private func lines(_ title: String, _ ls: [MediaInfoReport.Line]) -> some View {
        Section(title) {
            if ls.isEmpty { Text("없음").foregroundStyle(.secondary) }
            ForEach(ls) { l in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(l.title).font(.headline)
                        Spacer()
                        if l.issue != nil { Label("재생 불가", systemImage: "xmark.circle.fill").font(.caption).foregroundStyle(.red) }
                        else if l.using { Label("재생 중", systemImage: "speaker.wave.2.fill").font(.caption).foregroundStyle(.blue) }
                    }
                    if !l.detail.isEmpty { Text(l.detail).font(.subheadline).foregroundStyle(.secondary) }
                    if let i = l.issue { Text(i).font(.caption).foregroundStyle(.red) }
                }
            }
        }
    }

    private func load() async {
        guard let t = target else {
            report = engine.mediaInfo
            if report == nil { error = engine.isLoading ? nil : "파일 정보를 읽지 못했어요" }
            return
        }
        do {
            var native = !t.item.usesMKVEngine
            if !native {
                do { report = try await runBlocking { try MediaInfoReport.probeMKV(t.server, t.item) } }
                catch MKVError.other("MP4") { native = true }
            }
            if native {
                try LocalStreamServer.shared.ensureRunning()
                let url = LocalStreamServer.shared.register(t.item, server: t.server, lane: .background, ext: t.item.usesMKVEngine ? "mp4" : nil)
                report = await MediaInfoReport.make(AVURLAsset(url: url), item: t.item)
            }
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: - 발열·CPU·배터리

/// 지금 기기가 얼마나 힘들어하는지 (발열 단계, 앱 CPU, 배터리)
final class LoadMonitor {
    static let shared = LoadMonitor()
    static let badgeKey = "loadBadge"
    private var startAt: Date?
    private var startBattery: Float = -1

    /// 새 파일을 틀 때: 비교 기준을 여기부터
    func mark() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        startAt = Date(); startBattery = UIDevice.current.batteryLevel
    }

    var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "정상"
        case .fair: "약간"
        case .serious: "높음"
        case .critical: "심각"
        @unknown default: "알 수 없음"
        }
    }

    /// 이 앱의 CPU 사용률 (코어 하나를 다 쓰면 100%)
    var cpu: Double {
        var list: thread_act_array_t?
        var n = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let list else { return 0 }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(n) * MemoryLayout<thread_t>.stride)) }
        var sum = 0.0
        for i in 0..<Int(n) {
            var info = thread_basic_info()
            var c = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { thread_info(list[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &c) }
            }
            if ok == KERN_SUCCESS, info.flags & TH_FLAGS_IDLE == 0 { sum += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100 }
            mach_port_deallocate(mach_task_self_, list[i])
        }
        return sum
    }

    private func pct(_ b: Float) -> String { b < 0 ? "?" : "\(Int((b * 100).rounded()))%" }

    func rows(_ e: PlayerEngine) -> [(String, String)] {
        var r: [(String, String)] = [("발열", thermal), ("앱 CPU", String(format: "%.0f%%", cpu))]
        let b = UIDevice.current.batteryLevel
        if let s = startAt {
            let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
            r.append(("배터리", "\(pct(startBattery)) → \(pct(b))\(charging ? " (충전 중)" : "")"))
            r.append(("이 파일 튼 지", formatTime(Date().timeIntervalSince(s))))
        }
        if let m = e.mkv {
            let s = m.readStats()
            r.append(("미리 받아 둔 양", s.ahead >= 999 ? "끝까지" : String(format: "%.0f초 · %.0fMB", s.ahead, Double(s.bytes) / 1048576)))
            r.append(("늦은 화면", "\(s.late)장 / \(s.frames)장" + (s.errors > 0 ? " · 오류 \(s.errors)" : "")))
        }
        return r
    }

    var badgeText: String { "발열 \(thermal) · CPU \(String(format: "%.0f%%", cpu)) · 배터리 \(pct(UIDevice.current.batteryLevel))" }
}

struct LoadBadge: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            Text(LoadMonitor.shared.badgeText)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.black.opacity(0.5), in: Capsule())
        }
    }
}

// MARK: - 화면

/// 재생기에 맞는 영상 화면 (MP4 등은 기본 재생기, MKV는 직접 만든 재생기)
struct EngineVideoView: View {
    @EnvironmentObject private var engine: PlayerEngine
    var body: some View {
        if let m = engine.mkv { MKVLayerView(layer: m.displayLayer) } else { VideoLayerView(player: engine.player) }
    }
}

/// MKV 화면 부품은 하나뿐이라, 새로 뜬 쪽(전체 화면 또는 미니 플레이어)이 가져간다
struct MKVLayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    func makeUIView(context: Context) -> LyricHostView {
        let v = LyricHostView()
        v.backgroundColor = .black
        v.clipsToBounds = true
        v.claim(layer)
        VideoPiPHolder.shared.attachSample(layer)
        return v
    }
    func updateUIView(_ v: LyricHostView, context: Context) { if v.hosted !== layer { v.claim(layer); VideoPiPHolder.shared.attachSample(layer) } }
}
