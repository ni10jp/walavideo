import AVFoundation

/// A delay line whose length follows a sine: the centre is `widthMilliseconds`, the swing is
/// `intensityPercent` of it, and the sine runs at `rateHz`. The pitch deviation peaks at
/// 2π · rate · swing. The output trails the input by the centre delay.
/// History and phase belong to one effect instance in one render plan.
final class AudioVibratoProcessor {
    /// Ring size. A width beyond `maximumWidthFrames` is limited to it.
    private static let capacity = 16_384
    static let maximumWidthFrames = 5_000.0
    private static let margin = 3.0
    /// The delay history a plan must replay after a seek.
    static let historyFrames = Int64(2 * maximumWidthFrames + margin) + 1

    private let sampleRate = 48_000.0
    private let rings: [UnsafeMutablePointer<Float>]
    private var write = 0
    private var phase: Double

    /// `phase` is in cycles at the first sample.
    init(channels: Int, phase: Double) {
        rings = (0..<channels).map { _ in
            let ring = UnsafeMutablePointer<Float>.allocate(capacity: Self.capacity)
            ring.initialize(repeating: 0, count: Self.capacity)
            return ring
        }
        self.phase = phase - phase.rounded(.down)
    }

    deinit {
        for ring in rings {
            ring.deinitialize(count: Self.capacity)
            ring.deallocate()
        }
    }

    func process(input: UnsafePointer<UnsafeMutablePointer<Float>>, output: UnsafePointer<UnsafeMutablePointer<Float>>,
                 frames: Int, intensityPercent: UnsafeBufferPointer<Float>,
                 widthMilliseconds: UnsafeBufferPointer<Float>, rateHz: UnsafeBufferPointer<Float>) throws {
        guard intensityPercent.count == frames, widthMilliseconds.count == frames, rateHz.count == frames else {
            throw CocoaError(.coderInvalidValue)
        }
        let mask = Self.capacity - 1
        for frame in 0..<frames {
            let intensity = Double(intensityPercent[frame]), width = Double(widthMilliseconds[frame])
            let rate = Double(rateHz[frame])
            guard intensity.isFinite, width.isFinite, rate.isFinite else { throw CocoaError(.coderInvalidValue) }
            let centre = min(Self.maximumWidthFrames, max(0, width) * sampleRate / 1000)
            let swing = centre * min(100, max(0, intensity)) / 100
            let hertz = max(0, rate)
            let delay = max(Self.margin, centre) + swing * sin(2 * Double.pi * phase)
            phase += hertz / sampleRate
            phase -= phase.rounded(.down)
            let position = Double(write) - delay
            let base = position.rounded(.down)
            let fraction = Float(position - base)
            let index = Int(base)
            for channel in rings.indices {
                let ring = rings[channel]
                ring[write & mask] = input[channel][frame]
                let y0 = ring[(index - 1) & mask], y1 = ring[index & mask]
                let y2 = ring[(index + 1) & mask], y3 = ring[(index + 2) & mask]
                let c1 = 0.5 * (y2 - y0)
                let c2 = y0 - 2.5 * y1 + 2 * y2 - 0.5 * y3
                let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
                output[channel][frame] = ((c3 * fraction + c2) * fraction + c1) * fraction + y1
            }
            write += 1
        }
    }
}
