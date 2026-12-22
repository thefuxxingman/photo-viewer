import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import AudioToolbox

// 꺼낸 조각을 애플 부품으로 푸는 부분. 영상은 칩(VideoToolbox), 소리는 AudioToolbox가 푼다.

// MARK: - 코덱 이름표

struct MKVCodecLabel {
    var name: String
    var detail: String
    /// 못 트는 이유 (nil = 틀 수 있음)
    var issue: String?
}

enum MKVCodec {
    /// 영상 트랙의 이름·세부·재생 가능 여부
    static func video(_ t: MKVTrack) -> MKVCodecLabel {
        let size = "\(t.width)×\(t.height)" + (t.interlaced ? " 비월(i)" : "")
        let fps = t.frameDuration > 0 ? String(format: "%.3g fps", (1 / t.frameDuration * 1000).rounded() / 1000) : ""
        func join(_ a: [String]) -> String { a.filter { !$0.isEmpty }.joined(separator: " · ") }
        let p = [UInt8](t.priv)
        if let e = t.encodingIssue { return .init(name: t.codec, detail: size, issue: e) }
        switch t.codec {
        case "V_MPEG4/ISO/AVC":
            guard p.count > 6 else { return .init(name: "H.264", detail: join([size, fps]), issue: "H.264 설정 정보가 없어요") }
            let prof = [66: "Baseline", 77: "Main", 88: "Extended", 100: "High", 110: "High 10", 122: "High 4:2:2", 244: "High 4:4:4"][Int(p[1])] ?? "프로필 \(p[1])"
            let ten = [110, 122, 244].contains(Int(p[1]))
            return .init(name: "H.264", detail: join([size, fps, ten ? "10비트 계열" : "8비트", prof]),
                         issue: ten ? "10비트 계열 H.264(\(prof))는 아이폰 칩이 풀지 못해요" : nil)
        case "V_MPEGH/ISO/HEVC":
            guard p.count > 22 else { return .init(name: "HEVC (H.265)", detail: join([size, fps]), issue: "HEVC 설정 정보가 없어요") }
            let bits = 8 + Int(p[17] & 7), chroma = Int(p[16] & 3)
            let tf = MKVVideoFormat.make(t).flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String } ?? ""
            let hdr = tf.contains("2084") ? "HDR10" : tf.contains("HLG") ? "HLG" : ""
            return .init(name: "HEVC (H.265)", detail: join([size, fps, "\(bits)비트", chroma > 1 ? (chroma == 2 ? "4:2:2" : "4:4:4") : "", hdr]), issue: nil)
        case "V_AV1":
            return .init(name: "AV1", detail: join([size, fps]),
                         issue: VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) ? nil : "이 기기의 칩은 AV1을 풀지 못해요")
        case "V_VP9":
            _ = vp9Ready
            return .init(name: "VP9", detail: join([size, fps]),
                         issue: VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9) ? nil : "이 기기에서는 VP9을 풀지 못해요")
        case "V_VP8": return .init(name: "VP8", detail: join([size, fps]), issue: "VP8은 아이폰이 풀지 못해요")
        case "V_MPEG2": return .init(name: "MPEG-2", detail: join([size, fps]), issue: "MPEG-2는 아이폰이 풀지 못해요")
        case let c where c.hasPrefix("V_MPEG4/"): return .init(name: "MPEG-4 (DivX·Xvid 계열)", detail: join([size, fps]), issue: "MPEG-4 옛 형식은 아이폰이 풀지 못해요")
        case "V_MS/VFW/FOURCC":
            let cc = p.count >= 20 ? String(decoding: p[16..<20], as: UTF8.self) : "?"
            return .init(name: cc, detail: join([size, fps]), issue: "옛 영상 형식(\(cc))은 아이폰이 풀지 못해요")
        default: return .init(name: t.codec, detail: join([size, fps]), issue: "이 영상 형식은 아이폰이 풀지 못해요")
        }
    }

    /// VP9 해독기를 앱에서 쓰겠다고 알림 (한 번만)
    static let vp9Ready: Void = {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
    }()

    static func audio(_ t: MKVTrack) -> MKVCodecLabel {
        let ch = switch t.channels { case 1: "모노"; case 2: "스테레오"; case 6: "5.1"; case 8: "7.1"; default: "\(t.channels)채널" }
        let rate = String(format: "%gkHz", max(t.sampleRate, t.outputRate) / 1000)
        var det = "\(ch) · \(rate)"
        if t.bitDepth > 0 { det += " · \(t.bitDepth)비트" }
        let names: [(String, String)] = [
            ("A_AAC", "AAC"), ("A_AC3", "AC-3 (돌비 디지털)"), ("A_EAC3", "E-AC-3 (돌비 디지털 플러스)"), ("A_OPUS", "Opus"),
            ("A_FLAC", "FLAC"), ("A_ALAC", "ALAC"), ("A_MPEG/L3", "MP3"), ("A_MPEG/L2", "MP2"), ("A_MPEG/L1", "MP1"), ("A_PCM", "PCM (무압축)"),
            ("A_DTS", "DTS"), ("A_TRUEHD", "TrueHD"), ("A_MLP", "MLP"), ("A_VORBIS", "Vorbis"), ("A_MS/ACM", "옛 윈도 소리 형식"),
        ]
        let name = names.first { t.codec.hasPrefix($0.0) }?.1 ?? t.codec
        if let e = t.encodingIssue { return .init(name: name, detail: det, issue: e) }
        let ok = MKVAudioDecoder(t) != nil
        return .init(name: name, detail: det, issue: ok ? nil : "\(name) 소리는 아이폰이 풀지 못해요")
    }

    static func subtitle(_ t: MKVTrack) -> MKVCodecLabel {
        let name = switch t.codec {
        case "S_TEXT/UTF8": "SRT"
        case "S_TEXT/ASS", "S_ASS": "ASS"
        case "S_TEXT/SSA", "S_SSA": "SSA"
        case "S_TEXT/WEBVTT": "WebVTT"
        case "S_HDMV/PGS": "PGS (그림 자막)"
        case "S_VOBSUB": "VobSub (그림 자막)"
        default: t.codec
        }
        return .init(name: name, detail: t.name, issue: nil)
    }
}

// MARK: - 영상

enum MKVVideoFormat {
    static func make(_ t: MKVTrack) -> CMVideoFormatDescription? {
        var fd: CMVideoFormatDescription?
        let p = [UInt8](t.priv)
        switch t.codec {
        case "V_MPEG4/ISO/AVC": fd = h264(p)
        case "V_MPEGH/ISO/HEVC": fd = hevc(p)
        case "V_AV1": fd = atoms(t, kCMVideoCodecType_AV1, "av1C", t.priv)
        case "V_VP9":
            _ = MKVCodec.vp9Ready
            // MKV에는 vpcC가 없어서 흔한 값(프로필 0, 8비트)으로 만든다
            let c: [UInt8] = [1, 0, 0, 0, 0, 40, 0x82, UInt8(t.primaries > 0 ? t.primaries : 1), UInt8(t.transfer > 0 ? t.transfer : 1), UInt8(t.matrix > 0 ? t.matrix : 1), 0, 0]
            fd = atoms(t, kCMVideoCodecType_VP9, "vpcC", Data(c))
        default: break
        }
        guard let base = fd else { return nil }
        return withDisplayInfo(base, t)
    }

    private static func atoms(_ t: MKVTrack, _ type: CMVideoCodecType, _ name: String, _ d: Data) -> CMVideoFormatDescription? {
        guard !d.isEmpty else { return nil }
        var out: CMVideoFormatDescription?
        let ext = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [name: d]] as CFDictionary
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: type, width: Int32(t.width), height: Int32(t.height), extensions: ext, formatDescriptionOut: &out)
        return out
    }

    private static func h264(_ p: [UInt8]) -> CMVideoFormatDescription? {
        guard p.count > 6, p[0] == 1 else { return nil }
        let nal = Int32(p[4] & 3) + 1
        var sets: [[UInt8]] = [], i = 6
        func take(_ n: Int) -> Bool {
            for _ in 0..<n {
                guard i + 2 <= p.count else { return false }
                let l = Int(p[i]) << 8 | Int(p[i + 1]); i += 2
                guard l > 0, i + l <= p.count else { return false }
                sets.append(Array(p[i..<(i + l)])); i += l
            }
            return true
        }
        guard take(Int(p[5] & 0x1F)), i < p.count else { return nil }
        let pps = Int(p[i]); i += 1
        guard take(pps), sets.count >= 2 else { return nil }
        return withPointers(sets) { ptrs, sizes in
            var out: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                                                                parameterSetSizes: sizes, nalUnitHeaderLength: nal, formatDescriptionOut: &out)
            return out
        }
    }

    private static func hevc(_ p: [UInt8]) -> CMVideoFormatDescription? {
        guard p.count > 23 else { return nil }
        let nal = Int32(p[21] & 3) + 1
        var byType: [UInt8: [[UInt8]]] = [:], i = 23
        for _ in 0..<Int(p[22]) {
            guard i + 3 <= p.count else { break }
            let type = p[i] & 0x3F, n = Int(p[i + 1]) << 8 | Int(p[i + 2]); i += 3
            for _ in 0..<n {
                guard i + 2 <= p.count else { return nil }
                let l = Int(p[i]) << 8 | Int(p[i + 1]); i += 2
                guard i + l <= p.count else { return nil }
                if l > 0 { byType[type, default: []].append(Array(p[i..<(i + l)])) }
                i += l
            }
        }
        // VPS(32) SPS(33) PPS(34) 순서로
        let sets = [32, 33, 34].flatMap { byType[$0] ?? [] }
        guard byType[33] != nil, byType[34] != nil else { return nil }
        return withPointers(sets) { ptrs, sizes in
            var out: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                                                                parameterSetSizes: sizes, nalUnitHeaderLength: nal, extensions: nil, formatDescriptionOut: &out)
            return out
        }
    }

    private static func withPointers<T>(_ sets: [[UInt8]], _ f: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> T) -> T {
        let bufs = sets.map { s -> UnsafeMutablePointer<UInt8> in
            let b = UnsafeMutablePointer<UInt8>.allocate(capacity: s.count)
            b.initialize(from: s, count: s.count)
            return b
        }
        defer { bufs.forEach { $0.deallocate() } }
        return f(bufs.map { UnsafePointer($0) }, sets.map(\.count))
    }

    /// 상자에 적힌 색 정보·화면 비율이 영상 안에 없으면 덧붙인다
    private static func withDisplayInfo(_ fd: CMVideoFormatDescription, _ t: MKVTrack) -> CMVideoFormatDescription {
        var ext = (CMFormatDescriptionGetExtensions(fd) as? [CFString: Any]) ?? [:]
        var changed = false
        func put(_ k: CFString, _ v: CFString?) { if ext[k] == nil, let v { ext[k] = v; changed = true } }
        if t.primaries > 0 { put(kCMFormatDescriptionExtension_ColorPrimaries, CVColorPrimariesGetStringForIntegerCodePoint(Int32(t.primaries))?.takeUnretainedValue()) }
        if t.transfer > 0 { put(kCMFormatDescriptionExtension_TransferFunction, CVTransferFunctionGetStringForIntegerCodePoint(Int32(t.transfer))?.takeUnretainedValue()) }
        if t.matrix > 0 { put(kCMFormatDescriptionExtension_YCbCrMatrix, CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(t.matrix))?.takeUnretainedValue()) }
        // 픽셀이 정사각형이 아닌 영상 (DVD 등)
        if t.displayWidth > 0, t.displayHeight > 0, t.width > 0, t.height > 0, ext[kCMFormatDescriptionExtension_PixelAspectRatio] == nil {
            let num = t.displayWidth * t.height, den = t.displayHeight * t.width
            if abs(Double(num) / Double(den) - 1) > 0.01 {
                ext[kCMFormatDescriptionExtension_PixelAspectRatio] = [kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: num,
                                                                       kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: den] as CFDictionary
                changed = true
            }
        }
        guard changed else { return fd }
        let dim = CMVideoFormatDescriptionGetDimensions(fd)
        var out: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: CMFormatDescriptionGetMediaSubType(fd), width: dim.width, height: dim.height,
                                       extensions: ext as CFDictionary, formatDescriptionOut: &out)
        return out ?? fd
    }

    /// 화면에 보이는 크기 (비율 반영)
    static func presentationSize(_ fd: CMVideoFormatDescription) -> CGSize {
        CMVideoFormatDescriptionGetPresentationDimensions(fd, usePixelAspectRatio: true, useCleanAperture: true)
    }
}

func mkvBlockBuffer(_ d: UnsafeRawBufferPointer) -> CMBlockBuffer? {
    guard d.count > 0, let base = d.baseAddress else { return nil }
    var bb: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: d.count, blockAllocator: nil, customBlockSource: nil,
                                             offsetToData: 0, dataLength: d.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr,
          let bb, CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: d.count) == noErr else { return nil }
    return bb
}

/// 압축된 영상 조각 → 그림. 칩이 다른 스레드에서 풀고, 다 되면 done을 부른다
final class MKVVideoDecoder {
    let format: CMVideoFormatDescription
    private let interlaced: Bool
    private var session: VTDecompressionSession?
    /// 마지막 오류 (상태 표시용)
    private(set) var lastError: OSStatus = 0

    init?(_ t: MKVTrack) {
        guard let f = MKVVideoFormat.make(t) else { return nil }
        format = f
        interlaced = t.interlaced
        guard open() else { return nil }
    }
    deinit { close() }

    private func open() -> Bool {
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var s: VTDecompressionSession?
        lastError = VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                                 imageBufferAttributes: attrs, outputCallback: nil, decompressionSessionOut: &s)
        guard lastError == noErr, let s else { return false }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        if interlaced {
            // 비월(1080i) 영상의 빗살무늬를 없앤다 (못 하는 기기에서는 무시됨)
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_FieldMode, value: kVTDecompressionProperty_FieldMode_DeinterlaceFields)
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_DeinterlaceMode, value: kVTDecompressionProperty_DeinterlaceMode_Temporal)
        }
        session = s
        return true
    }

    func close() {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil
    }

    /// 앱이 뒤로 갔다 오면 칩 연결이 끊겨 있어서 새로 만든다
    @discardableResult func reopen() -> Bool { close(); return open() }

    /// 돌려주는 값: false면 연결이 끊긴 것 (새로 만들고 키 화면부터 다시)
    func decode(_ p: MKVPacket, show: Bool, done: @escaping (CVPixelBuffer?, OSStatus) -> Void) -> Bool {
        guard let session else { return false }
        guard let bb = p.data.withUnsafeBytes({ mkvBlockBuffer($0) }) else { done(nil, -1); return true }
        var timing = CMSampleTimingInfo(duration: p.duration > 0 ? CMTime(seconds: p.duration, preferredTimescale: 90000) : .invalid,
                                        presentationTimeStamp: CMTime(seconds: p.pts, preferredTimescale: 90000), decodeTimeStamp: .invalid)
        var size = p.data.count
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                  sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
        guard let sb else { done(nil, -2); return true }
        var flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
        if !show { flags.insert(._DoNotOutputFrame) }
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: flags, infoFlagsOut: nil) { status, _, image, _, _ in
            done(show ? image : nil, status)
        }
        if st != noErr { lastError = st }
        if st == kVTInvalidSessionErr { return false }
        if st != noErr { done(nil, st) }
        return true
    }

    /// 맡긴 것을 다 풀 때까지 기다림 (시험용)
    func drain() { if let s = session { VTDecompressionSessionFinishDelayedFrames(s); VTDecompressionSessionWaitForAsynchronousFrames(s) } }
}

// MARK: - 소리

/// 풀린 소리의 시각. 조각 시각은 1ms 단위로 반올림돼 있어서 그대로 이으면 틱틱거리므로, 표본 수로 세어 나간다.
/// 해독기는 처음 켜질 때 앞부분을 덜 내놓기도 하는데(예열), 그땐 조각의 '끝'에 맞춘다
struct MKVAudioClock {
    private(set) var next: Double?
    private var off = 0
    mutating func reset() { next = nil; off = 0 }
    /// 이번에 나온 소리의 시작 시각
    mutating func stamp(pts: Double, packet dur: Double, frames: Int, rate: Double) -> Double {
        let len = Double(frames) / rate
        let want = dur > len ? pts + dur - len : pts
        var t = want
        if let n = next {
            let d = want - n
            off = abs(d) > 0.012 ? off + 1 : 0
            // 크게 비었거나(0.1초), 작게라도 계속 어긋나면 다시 맞춘다
            if abs(d) < 0.1 && off < 4 { t = n } else { off = 0 }
        }
        next = t + len
        return t
    }
}

/// 압축된 소리 조각 → 스테레오 실수(Float) 소리
final class MKVAudioDecoder {
    let sampleRate: Double
    private var conv: AudioConverterRef?
    private var chans = 2
    private var framesPerPacket: UInt32 = 1024
    private var mixL: [Float] = [], mixR: [Float] = []
    private var out: [Float] = []
    // 무압축 소리
    private enum PCM { case int(Int, Bool), float(Int) }
    private var pcm: PCM?

    deinit { if let conv { AudioConverterDispose(conv) } }

    init?(_ t: MKVTrack) {
        guard t.encodingIssue == nil, t.channels > 0, t.sampleRate > 0 else { return nil }
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = t.sampleRate
        asbd.mChannelsPerFrame = UInt32(t.channels)
        var cookies: [Data] = [Data()]
        let p = [UInt8](t.priv)
        switch t.codec {
        case let c where c.hasPrefix("A_AAC"):
            let asc = p.isEmpty ? Self.ascFromName(c, t) : p
            guard !asc.isEmpty else { return nil }
            let esds = Self.esds(asc)
            cookies = [esds]
            asbd.mFormatID = kAudioFormatMPEG4AAC
            asbd.mFramesPerPacket = 1024
            // 설정 정보에서 실제 형식(HE-AAC 여부, 채널 수)을 알아낸다
            if let best = Self.aacFormat(esds) { asbd = best }
            // 확장(SBR) 표시 없이 출력 주파수만 두 배로 적힌 HE-AAC
            else if t.outputRate == t.sampleRate * 2 { asbd.mFormatID = kAudioFormatMPEG4AAC_HE; asbd.mFramesPerPacket = 2048; asbd.mSampleRate = t.outputRate }
        case let c where c.hasPrefix("A_AC3"): asbd.mFormatID = kAudioFormatAC3; asbd.mFramesPerPacket = 1536
        case let c where c.hasPrefix("A_EAC3"): asbd.mFormatID = kAudioFormatEnhancedAC3; asbd.mFramesPerPacket = 1536
        case "A_MPEG/L3": asbd.mFormatID = kAudioFormatMPEGLayer3; asbd.mFramesPerPacket = t.sampleRate < 32000 ? 576 : 1152
        case "A_MPEG/L2": asbd.mFormatID = kAudioFormatMPEGLayer2; asbd.mFramesPerPacket = 1152
        case "A_MPEG/L1": asbd.mFormatID = kAudioFormatMPEGLayer1; asbd.mFramesPerPacket = 384
        case "A_ALAC":
            guard p.count >= 24 else { return nil }
            asbd.mFormatID = kAudioFormatAppleLossless
            asbd.mFramesPerPacket = UInt32(p[0]) << 24 | UInt32(p[1]) << 16 | UInt32(p[2]) << 8 | UInt32(p[3])
            asbd.mFormatFlags = [16: 1, 20: 2, 24: 3, 32: 4][Int(p[5])] ?? 1
            cookies = [t.priv]
        case "A_FLAC":
            // CodecPrivate = "fLaC" + 메타데이터 블록들. 첫 블록이 STREAMINFO(34바이트)
            guard p.count >= 42, p[4] & 0x7F == 0 else { return nil }
            let si = Array(p[8..<42])
            asbd.mFormatID = kAudioFormatFLAC
            asbd.mFramesPerPacket = UInt32(si[2]) << 8 | UInt32(si[3])
            let bits = Int(si[12] & 1) << 4 | Int(si[13] >> 4) + 1
            asbd.mFormatFlags = [16: 1, 20: 2, 24: 3, 32: 4][bits] ?? 1
            // 쿠키 모양이 OS마다 다를 수 있어 차례로 시도
            let block = [0x80, 0, 0, 34] + si
            let dfla: [UInt8] = [0, 0, 0, UInt8(12 + block.count), 0x64, 0x66, 0x4C, 0x61, 0, 0, 0, 0] + block
            cookies = [Data(dfla), Data([0x66, 0x4C, 0x61, 0x43] + block), Data(si), Data()]
        case "A_OPUS":
            asbd.mFormatID = kAudioFormatOpus
            asbd.mSampleRate = 48000
            asbd.mFramesPerPacket = UInt32((t.frameDuration > 0 ? t.frameDuration : 0.02) * 48000 + 0.5)
            cookies = t.priv.isEmpty ? [Data()] : [t.priv, Data()]
        case let c where c.hasPrefix("A_PCM/INT"):
            guard [8, 16, 24, 32].contains(t.bitDepth) else { return nil }
            pcm = .int(t.bitDepth, c.contains("BIG"))
        case let c where c.hasPrefix("A_PCM/FLOAT"):
            guard t.bitDepth == 32 || t.bitDepth == 64 else { return nil }
            pcm = .float(t.bitDepth)
        default: return nil
        }
        if pcm != nil {
            sampleRate = t.sampleRate
            chans = t.channels
            setMix(t.codec.hasSuffix("/BD") ? Self.discLabels(chans) : Self.waveLabels(chans))
            return
        }
        framesPerPacket = asbd.mFramesPerPacket
        sampleRate = asbd.mSampleRate
        chans = Int(asbd.mChannelsPerFrame)
        for ck in cookies {
            var o = AudioStreamBasicDescription(mSampleRate: asbd.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                                                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                mBytesPerPacket: UInt32(chans * 4), mFramesPerPacket: 1, mBytesPerFrame: UInt32(chans * 4),
                                                mChannelsPerFrame: UInt32(chans), mBitsPerChannel: 32, mReserved: 0)
            var c: AudioConverterRef?
            guard AudioConverterNew(&asbd, &o, &c) == noErr, let c else { continue }
            if !ck.isEmpty {
                let st = ck.withUnsafeBytes { AudioConverterSetProperty(c, kAudioConverterDecompressionMagicCookie, UInt32($0.count), $0.baseAddress!) }
                if st != noErr { AudioConverterDispose(c); continue }
            }
            // 맨 앞을 잘라 내지 않게 (소리가 화면보다 먼저 나오는 것을 막음)
            var none = kConverterPrimeMethod_None
            AudioConverterSetProperty(c, kAudioConverterPrimeMethod, 4, &none)
            conv = c
            break
        }
        guard let conv else { return nil }
        setMix(Self.outputLabels(conv, chans) ?? Self.defaultLabels(t.codec, chans))
    }

    func reset() { if let conv { AudioConverterReset(conv) } }

    // MARK: 풀기

    private final class Feed {
        var ptr: UnsafeMutableRawPointer?
        var size: UInt32 = 0
        var given = false
        let desc = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
        deinit { desc.deallocate() }
    }
    private let feed = Feed()
    private static let noMore: OSStatus = 0x6E6F6D6F   // 'nomo'
    private var tmp: [Float] = []

    /// 조각 하나를 풀어 스테레오(L R L R …)로
    func decode(_ d: Data) -> [Float] {
        if let pcm { return decodePCM(d, pcm) }
        guard let conv, !d.isEmpty else { return [] }
        out.removeAll(keepingCapacity: true)
        let cap = max(8192, Int(framesPerPacket) * 2)
        if tmp.count < cap * chans { tmp = [Float](repeating: 0, count: cap * chans) }
        d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            feed.ptr = UnsafeMutableRawPointer(mutating: raw.baseAddress!)
            feed.size = UInt32(raw.count)
            feed.given = false
            for _ in 0..<8 {
                var frames = UInt32(cap)
                let st = tmp.withUnsafeMutableBytes { buf -> OSStatus in
                    var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(chans), mDataByteSize: UInt32(cap * chans * 4), mData: buf.baseAddress))
                    return AudioConverterFillComplexBuffer(conv, { _, count, list, descOut, user in
                        let f = Unmanaged<Feed>.fromOpaque(user!).takeUnretainedValue()
                        if f.given { count.pointee = 0; list.pointee.mBuffers.mDataByteSize = 0; return MKVAudioDecoder.noMore }
                        f.given = true
                        count.pointee = 1
                        list.pointee.mBuffers.mData = f.ptr
                        list.pointee.mBuffers.mDataByteSize = f.size
                        f.desc.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: f.size)
                        if let descOut { descOut.pointee = f.desc }
                        return noErr
                    }, Unmanaged.passUnretained(feed).toOpaque(), &frames, &abl, nil)
                }
                if frames > 0 { mixDown(Int(frames)) }
                if st != noErr {
                    // 깨진 조각이면 상태를 비우고 다음 조각부터
                    if st != MKVAudioDecoder.noMore { AudioConverterReset(conv) }
                    break
                }
                if frames == 0 { break }
            }
        }
        return out
    }

    private func mixDown(_ n: Int) {
        let base = out.count
        out.append(contentsOf: repeatElement(0, count: n * 2))
        let c = chans
        tmp.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                if c == 1 { for i in 0..<n { o[base + i * 2] = s[i]; o[base + i * 2 + 1] = s[i] }; return }
                if c == 2 { for i in 0..<(n * 2) { o[base + i] = s[i] }; return }
                for i in 0..<n {
                    var l: Float = 0, r: Float = 0
                    for k in 0..<c { let v = s[i * c + k]; l += v * mixL[k]; r += v * mixR[k] }
                    o[base + i * 2] = l; o[base + i * 2 + 1] = r
                }
            }
        }
    }

    private func decodePCM(_ d: Data, _ kind: PCM) -> [Float] {
        let bytes: Int = switch kind { case .int(let b, _): b / 8; case .float(let b): b / 8 }
        let n = d.count / bytes / chans
        guard n > 0 else { return [] }
        if tmp.count < n * chans { tmp = [Float](repeating: 0, count: n * chans) }
        d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            for i in 0..<(n * chans) {
                let o = i * bytes
                switch kind {
                case .int(8, _): tmp[i] = (Float(p[o]) - 128) / 128
                case .int(let b, let big):
                    var v: UInt32 = 0
                    let nb = b / 8
                    for k in 0..<nb { v |= UInt32(p[big ? o + nb - 1 - k : o + k]) << UInt32(8 * (k + 4 - nb)) }
                    tmp[i] = Float(Int32(bitPattern: v)) / 2147483648
                case .float(32): tmp[i] = p.loadUnaligned(fromByteOffset: o, as: Float.self)
                case .float: tmp[i] = Float(p.loadUnaligned(fromByteOffset: o, as: Double.self))
                }
            }
        }
        out.removeAll(keepingCapacity: true)
        mixDown(n)
        return out
    }

    // MARK: 여러 채널 → 스테레오

    private func setMix(_ labels: [AudioChannelLabel]) {
        var l: [Float] = [], r: [Float] = []
        let h: Float = 0.7071
        for k in 0..<chans {
            let c: (Float, Float) = switch k < labels.count ? labels[k] : kAudioChannelLabel_Unknown {
            case kAudioChannelLabel_Left: (1, 0)
            case kAudioChannelLabel_Right: (0, 1)
            case kAudioChannelLabel_Center, kAudioChannelLabel_Mono: (h, h)
            case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_LeftSideSurround, kAudioChannelLabel_LeftBackSurround: (h, 0)
            case kAudioChannelLabel_RightSurround, kAudioChannelLabel_RearSurroundRight, kAudioChannelLabel_RightSurroundDirect, kAudioChannelLabel_RightSideSurround, kAudioChannelLabel_RightBackSurround: (0, h)
            case kAudioChannelLabel_CenterSurround: (0.5, 0.5)
            case kAudioChannelLabel_LeftCenter, kAudioChannelLabel_LeftWide: (h, 0)
            case kAudioChannelLabel_RightCenter, kAudioChannelLabel_RightWide: (0, h)
            default: (0, 0)   // 저음 전용(LFE) 등은 섞지 않는다
            }
            l.append(c.0); r.append(c.1)
        }
        // 다 합쳐도 넘치지 않게
        let m = max(1, l.reduce(0, +), r.reduce(0, +))
        mixL = l.map { $0 / m }; mixR = r.map { $0 / m }
    }

    private static func outputLabels(_ c: AudioConverterRef, _ n: Int) -> [AudioChannelLabel]? {
        guard n > 2 else { return nil }
        var size: UInt32 = 0
        guard AudioConverterGetPropertyInfo(c, kAudioConverterOutputChannelLayout, &size, nil) == noErr, size >= 12 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioConverterGetProperty(c, kAudioConverterOutputChannelLayout, &size, raw) == noErr else { return nil }
        return labels(raw, Int(size), n)
    }

    private static func labels(_ raw: UnsafeMutableRawPointer, _ size: Int, _ n: Int) -> [AudioChannelLabel]? {
        let lay = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        var tag = lay.pointee.mChannelLayoutTag
        if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
            let cnt = Int(lay.pointee.mNumberChannelDescriptions)
            guard cnt == n else { return nil }
            let off = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
            guard off + cnt * MemoryLayout<AudioChannelDescription>.stride <= size else { return nil }
            let d = raw.advanced(by: off).assumingMemoryBound(to: AudioChannelDescription.self)
            return (0..<cnt).map { d[$0].mChannelLabel }
        }
        var s2: UInt32 = 0
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutForTag, 4, &tag, &s2) == noErr, s2 >= 12 else { return nil }
        let r2 = UnsafeMutableRawPointer.allocate(byteCount: Int(s2), alignment: 16)
        defer { r2.deallocate() }
        guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForTag, 4, &tag, &s2, r2) == noErr,
              r2.assumingMemoryBound(to: AudioChannelLayout.self).pointee.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions else { return nil }
        return labels(r2, Int(s2), n)
    }

    private static let L = kAudioChannelLabel_Left, R = kAudioChannelLabel_Right, C = kAudioChannelLabel_Center, E = kAudioChannelLabel_LFEScreen
    private static let SL = kAudioChannelLabel_LeftSurround, SR = kAudioChannelLabel_RightSurround
    private static let BL = kAudioChannelLabel_RearSurroundLeft, BR = kAudioChannelLabel_RearSurroundRight, CS = kAudioChannelLabel_CenterSurround

    /// WAV·FLAC 순서
    private static func waveLabels(_ n: Int) -> [AudioChannelLabel] {
        switch n {
        case 3: [L, R, C]
        case 4: [L, R, SL, SR]
        case 5: [L, R, C, SL, SR]
        case 6: [L, R, C, E, SL, SR]
        case 7: [L, R, C, E, CS, SL, SR]
        case 8: [L, R, C, E, BL, BR, SL, SR]
        default: [L, R]
        }
    }
    /// 블루레이 무압축 소리 순서
    private static func discLabels(_ n: Int) -> [AudioChannelLabel] {
        n == 6 ? [L, R, C, SL, SR, E] : n == 8 ? [L, R, C, SL, BL, BR, SR, E] : waveLabels(n)
    }
    /// 변환기가 순서를 안 알려 줄 때
    private static func defaultLabels(_ codec: String, _ n: Int) -> [AudioChannelLabel] {
        if codec == "A_FLAC" { return waveLabels(n) }
        if codec == "A_OPUS" || codec.hasPrefix("A_AC3") || codec.hasPrefix("A_EAC3") {
            switch n { case 3: return [L, C, R]; case 5: return [L, C, R, SL, SR]; case 6: return [L, C, R, SL, SR, E]
            case 8: return [L, C, R, SL, SR, BL, BR, E]; default: return waveLabels(n) }
        }
        switch n { case 3: return [C, L, R]; case 4: return [C, L, R, CS]; case 5: return [C, L, R, SL, SR]; case 6: return [C, L, R, SL, SR, E]
        case 8: return [C, SL, SR, L, R, BL, BR, E]; default: return waveLabels(n) }
    }

    // MARK: AAC 설정

    private static func esds(_ asc: [UInt8]) -> Data {
        // ES_Descriptor > DecoderConfigDescriptor > DecoderSpecificInfo
        func desc(_ tag: UInt8, _ b: [UInt8]) -> [UInt8] {
            let n = b.count
            return [tag, 0x80 | UInt8(n >> 21 & 0x7F), 0x80 | UInt8(n >> 14 & 0x7F), 0x80 | UInt8(n >> 7 & 0x7F), UInt8(n & 0x7F)] + b
        }
        let dsi = desc(5, asc)
        let dcd = desc(4, [0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + dsi)
        return Data(desc(3, [0, 0, 0] + dcd + desc(6, [2])))
    }

    private static func aacFormat(_ esds: Data) -> AudioStreamBasicDescription? {
        esds.withUnsafeBytes { raw -> AudioStreamBasicDescription? in
            var a = AudioStreamBasicDescription(); a.mFormatID = kAudioFormatMPEG4AAC
            var info = AudioFormatInfo(mASBD: a, mMagicCookie: raw.baseAddress!, mMagicCookieSize: UInt32(raw.count))
            var size: UInt32 = 0
            let isz = UInt32(MemoryLayout<AudioFormatInfo>.size)
            guard AudioFormatGetPropertyInfo(kAudioFormatProperty_FormatList, isz, &info, &size) == noErr, size > 0 else { return nil }
            var list = [AudioFormatListItem](repeating: AudioFormatListItem(), count: Int(size) / MemoryLayout<AudioFormatListItem>.stride)
            guard !list.isEmpty, AudioFormatGetProperty(kAudioFormatProperty_FormatList, isz, &info, &size, &list) == noErr else { return nil }
            var idx: UInt32 = 0, s4: UInt32 = 4
            if AudioFormatGetProperty(kAudioFormatProperty_FirstPlayableFormatFromList, size, &list, &s4, &idx) != noErr || Int(idx) >= list.count { idx = 0 }
            let r = list[Int(idx)].mASBD
            return r.mSampleRate > 0 && r.mChannelsPerFrame > 0 && r.mFramesPerPacket > 0 ? r : nil
        }
    }

    /// 옛 MKV: 설정 정보 없이 이름에만 적혀 있음 (A_AAC/MPEG4/LC/SBR)
    private static func ascFromName(_ c: String, _ t: MKVTrack) -> [UInt8] {
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        guard let i = rates.firstIndex(of: t.sampleRate) else { return [] }
        let obj = c.contains("/MAIN") ? 1 : c.contains("/SSR") ? 3 : 2
        let ch = t.channels == 8 ? 7 : t.channels
        let v = obj << 11 | i << 7 | ch << 3
        return [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }
}
