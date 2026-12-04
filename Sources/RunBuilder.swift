import Foundation
import AVFoundation
import CoreGraphics

enum RunBuilder {
    struct Run {
        let composition: AVComposition
        let videoComposition: AVVideoComposition?
        let bounds: [Double]     // 한 바퀴 안에서 각 항목의 시작 시각
        let durations: [Double]
        let length: Double       // 한 바퀴 길이
    }

    /// 여러 동영상을 하나의 타임라인으로. 크기·방향이 달라도 한 화면 안에 맞춘다.
    /// useVideoComposition: nil이면 크기·방향이 모두 같을 때만 생략, false면 항상 생략
    static func build(avAssets: [AVAsset], repeatToFill: Bool, useVideoComposition: Bool?) async -> Run? {
        struct Clip { let video: AVAssetTrack; let audio: AVAssetTrack?; let range: CMTimeRange
                      let transform: CGAffineTransform; let natural: CGSize; let display: CGSize }
        var clips: [Clip] = []
        for av in avAssets {
            guard let v = try? await av.loadTracks(withMediaType: .video).first,
                  let range = try? await v.load(.timeRange), range.duration.seconds > 0.05,
                  let tf = try? await v.load(.preferredTransform),
                  let nat = try? await v.load(.naturalSize) else { continue }
            let audio = try? await av.loadTracks(withMediaType: .audio).first
            let r = CGRect(origin: .zero, size: nat).applying(tf)
            clips.append(Clip(video: v, audio: audio, range: range, transform: tf, natural: nat,
                              display: CGSize(width: abs(r.width), height: abs(r.height))))
        }
        guard !clips.isEmpty else { return nil }
        let biggest = clips.max { $0.display.width * $0.display.height < $1.display.width * $1.display.height }!.display
        let render = CGSize(width: (biggest.width / 2).rounded() * 2, height: (biggest.height / 2).rounded() * 2)

        let length = clips.reduce(0) { $0 + $1.range.duration.seconds }
        var bounds: [Double] = []
        var acc = 0.0
        for c in clips { bounds.append(acc); acc += c.range.duration.seconds }
        let reps = repeatToFill ? max(1, min(200, Int((300 / length).rounded(.up)))) : 1

        let uniform = clips.allSatisfy { $0.natural == clips[0].natural && $0.transform == clips[0].transform }
        let needVC = useVideoComposition ?? !uniform
        let hasAudio = clips.contains { $0.audio != nil }
        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        cv.preferredTransform = clips[0].transform
        let ca = hasAudio ? comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var cursor = CMTime.zero
        for _ in 0..<reps {
            for c in clips {
                do {
                    try cv.insertTimeRange(c.range, of: c.video, at: cursor)
                    if let au = c.audio, let ar = try? await au.load(.timeRange) {
                        let r = ar.intersection(c.range)
                        if r.duration.seconds > 0 { try? ca?.insertTimeRange(r, of: au, at: cursor + (r.start - c.range.start)) }
                    }
                } catch { continue }
                let ins = AVMutableVideoCompositionInstruction()
                ins.timeRange = CMTimeRange(start: cursor, duration: c.range.duration)
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: cv)
                let rect = CGRect(origin: .zero, size: c.natural).applying(c.transform)
                let s = min(render.width / c.display.width, render.height / c.display.height)
                let t = c.transform
                    .concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
                    .concatenating(CGAffineTransform(scaleX: s, y: s))
                    .concatenating(CGAffineTransform(translationX: (render.width - c.display.width * s) / 2,
                                                     y: (render.height - c.display.height * s) / 2))
                layer.setTransform(t, at: cursor)
                ins.layerInstructions = [layer]
                instructions.append(ins)
                cursor = cursor + c.range.duration
            }
        }
        var vc: AVVideoComposition?
        if needVC {
            let m = AVMutableVideoComposition()
            m.renderSize = render
            m.frameDuration = CMTime(value: 1, timescale: 60)
            m.instructions = instructions
            // 아이폰 HDR 영상을 섞어 합성할 때 색 변환 실패로 검게 나오지 않도록 일반(SDR) 색 공간을 명시
            m.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            m.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            m.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            vc = m
        }
        return Run(composition: comp, videoComposition: vc, bounds: bounds,
                   durations: clips.map { $0.range.duration.seconds }, length: length)
    }
}

