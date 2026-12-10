import Foundation

/// The one judgement of when a voice plays: from its start frame up to but not including its end frame.
func voicePlays(at time: Double, startFrame: Int, endFrame: Int, frameRate: Double) -> Bool {
    time >= Double(startFrame) / frameRate && time < Double(endFrame) / frameRate
}

public extension Object {
    /// Whether this object carries a voice that can play: audio or video, and shown.
    var isVoice: Bool { (kind == .audio || kind == .video) && !isHidden }

    /// Whether this object plays its voice at `time`. The subtitle of a monitoring text and the
    /// speakers of a space both read it.
    func isSpeaking(at time: Double, frameRate: Double) -> Bool {
        isVoice && voicePlays(at: time, startFrame: startFrame, endFrame: endFrame, frameRate: frameRate)
    }
}

public extension Layer {
    /// The object whose voice this layer plays at `time`; none while the layer is hidden.
    func speakingObject(at time: Double, frameRate: Double) -> Object? {
        isHidden ? nil : objects.first { $0.isSpeaking(at: time, frameRate: frameRate) }
    }
}

/// A shown voice layer's name with the frame intervals of its shown voices, nothing else of the layer.
public struct SpeakerTrack: Hashable, Sendable {
    public let name: String
    let intervals: [(start: Int, end: Int)]

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.intervals.elementsEqual(rhs.intervals) { $0 == $1 }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        for interval in intervals { hasher.combine(interval.start); hasher.combine(interval.end) }
    }
}

public extension [Layer] {
    /// The tracks of the voice layers that are shown, in layer order.
    var speakerTracks: [SpeakerTrack] {
        compactMap { layer in
            guard layer.voice != nil, !layer.isHidden else { return nil }
            return SpeakerTrack(name: layer.name,
                                intervals: layer.objects.filter(\.isVoice).map { (start: $0.startFrame, end: $0.endFrame) })
        }
    }
}

public extension [SpeakerTrack] {
    /// The tracks playing a voice at `time`, in layer order, as table rows: one row each, its name in the
    /// only column. Layers that play at once each give their own row; a name is never read from the media
    /// or its subtitle.
    func speakingRows(at time: Double, frameRate: Double) -> [[String]] {
        compactMap { track in
            track.intervals.contains { voicePlays(at: time, startFrame: $0.start, endFrame: $0.end, frameRate: frameRate) }
                ? [track.name] : nil
        }
    }
}
