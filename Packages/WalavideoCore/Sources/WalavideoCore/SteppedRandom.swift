import Foundation

/// The one random rule of the random object and the random-move effect: a number at every
/// interval, joined smoothly to the next over the whole interval.
enum SteppedRandom {
    /// `number` gives the value chosen for each interval index.
    static func value(time: Double, interval: Double, frameRate: Double, number: (Double) -> Double) -> Double {
        let interval = max(interval, 1 / max(frameRate, 1))
        let position = time / interval
        let index = position.rounded(.down)
        let progress = position - index
        let eased = progress * progress * (3 - 2 * progress)
        let start = number(index)
        return start + (number(index + 1) - start) * eased
    }

    /// A number in 0..<1 from fixed arithmetic, independent of the process's hashing and of the
    /// order things are evaluated in. `stream` separates the independent numbers of one owner.
    static func unit(id: UUID, stream: UInt64, index: Double) -> Double {
        func mix(_ input: UInt64) -> UInt64 {
            var bits = input &+ 0x9e3779b97f4a7c15
            bits = (bits ^ (bits >> 30)) &* 0xbf58476d1ce4e5b9
            bits = (bits ^ (bits >> 27)) &* 0x94d049bb133111eb
            return bits ^ (bits >> 31)
        }
        let bytes = id.uuid
        let high = withUnsafeBytes(of: (bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5, bytes.6, bytes.7)) {
            $0.load(as: UInt64.self)
        }
        let low = withUnsafeBytes(of: (bytes.8, bytes.9, bytes.10, bytes.11, bytes.12, bytes.13, bytes.14, bytes.15)) {
            $0.load(as: UInt64.self)
        }
        let bits = mix(mix(mix(high ^ mix(low)) ^ UInt64(bitPattern: Int64(index))) ^ stream)
        return Double(bits >> 11) / 9_007_199_254_740_992
    }
}
