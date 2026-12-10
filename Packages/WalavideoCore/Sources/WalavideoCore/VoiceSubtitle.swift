import Foundation

/// The subtitle line of a voice layer at one time. A monitoring text's body is read through this one function
/// by ordinary evaluation and by prepared evaluation: the layer's playing voice, or between objects, when the
/// text fills gaps, the voice before the gap, read at the source's time.
enum VoiceSubtitle {
    /// What reading a voice gives: its subtitle as written, and its speed over time.
    struct Reading: Equatable, Sendable {
        let subtitle: String
        let speed: SpeedCurve
    }

    /// `reading` gives nil where the voice has no subtitle text to read; the line is then empty.
    static func line(of layer: Layer, at time: Double, frameRate fps: Double, fillingGapsUpTo maximumGap: Double?,
                     reading: (Object) -> Reading?) -> String {
        guard !layer.isHidden,
              let voice = layer.speakingObject(at: time, frameRate: fps)
                ?? maximumGap.flatMap({ gapFillingVoice(in: layer, at: time, frameRate: fps, maximumGap: $0) }),
              let read = reading(voice) else { return "" }
        let local = min(time - Double(voice.startFrame) / fps, Double(voice.durationFrame - 1) / fps)
        let source = voice.mediaSourceTime(localTime: local, durationSeconds: Double(voice.durationFrame) / fps,
                                           sourceDurationSeconds: nil, speed: read.speed)
        return SubtitleText.line(read.subtitle, atSourceSeconds: source)
    }

    /// The voice before `time` on the layer, when the next object on the layer starts within the longest gap filled.
    private static func gapFillingVoice(in layer: Layer, at time: Double, frameRate fps: Double, maximumGap: Double) -> Object? {
        let objects = layer.objects.filter { !$0.isHidden }
        guard let previous = objects.filter({ ($0.kind == .audio || $0.kind == .video) && Double($0.endFrame) / fps <= time })
                .max(by: { $0.endFrame < $1.endFrame }),
              let next = objects.filter({ $0.startFrame >= previous.endFrame && $0.id != previous.id })
                .min(by: { $0.startFrame < $1.startFrame }),
              time < Double(next.startFrame) / fps,
              Double(next.startFrame - previous.endFrame) / fps <= maximumGap else { return nil }
        return previous
    }
}

/// A monitoring text's body prepared before an audio callback: the monitored layer and, for each of its
/// objects, the subtitle value and speed that evaluation would read. Nothing of the media is decoded.
public struct PreparedVoiceSubtitle: Equatable, Sendable {
    let layer: Layer
    let maximumGap: Double?
    let frameRate: Double
    let readings: [UUID: PreparedGraphValue]
    let speeds: [UUID: SpeedCurve]

    func value(at time: Double) -> GraphValue {
        .text(VoiceSubtitle.line(of: layer, at: time, frameRate: frameRate, fillingGapsUpTo: maximumGap) { voice in
            guard case let .text(subtitle)? = readings[voice.id]?.value(at: time), let speed = speeds[voice.id] else { return nil }
            return VoiceSubtitle.Reading(subtitle: subtitle, speed: speed)
        })
    }
}
