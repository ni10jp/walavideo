import Foundation

/// Where the pipeline's standard-normal draws come from. The order of draws follows the official generate():
/// initial latent noise, one draw per sampling step, then for each decoded chunk the bottleneck noise followed by
/// the resampling-block noise.
public protocol NoiseSource {
    mutating func normal(_ count: Int) -> [Float]
}

/// Seeded standard normal values (xoshiro256** + Box–Muller). Not bit-compatible with PyTorch.
public struct SeededNoise: NoiseSource {
    var state: (UInt64, UInt64, UInt64, UInt64)

    public init(seed: UInt64) {
        var x = seed
        func splitMix() -> UInt64 {
            x &+= 0x9E37_79B9_7F4A_7C15
            var z = x
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        state = (splitMix(), splitMix(), splitMix(), splitMix())
    }

    mutating func next() -> UInt64 {
        let result = ((state.1 &* 5) << 7 | (state.1 &* 5) >> 57) &* 9
        let t = state.1 << 17
        state.2 ^= state.0
        state.3 ^= state.1
        state.1 ^= state.2
        state.0 ^= state.3
        state.2 ^= t
        state.3 = state.3 << 45 | state.3 >> 19
        return result
    }

    mutating func uniform() -> Double {
        Double(next() >> 11) * 0x1.0p-53
    }

    public mutating func normal(_ count: Int) -> [Float] {
        var values: [Float] = []
        values.reserveCapacity(count)
        while values.count < count {
            let u1 = max(uniform(), .leastNonzeroMagnitude)
            let u2 = uniform()
            let radius = (-2 * log(u1)).squareRoot()
            values.append(Float(radius * cos(2 * .pi * u2)))
            if values.count < count { values.append(Float(radius * sin(2 * .pi * u2))) }
        }
        return values
    }
}

