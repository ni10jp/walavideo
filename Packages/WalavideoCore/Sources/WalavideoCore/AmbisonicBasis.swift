import Foundation

/// Real spherical harmonics, ACN channel order and SN3D normalization, without
/// the Condon–Shortley phase. Azimuth is positive to the listener's left.
public enum AmbisonicBasis {
    /// The one linear mapping between declared channel meanings, rows by output.
    /// Equal layouts are unchanged. Channels with directions enter a field from
    /// those directions; ordinary stereo's directions are ±spread/2 and mono's
    /// is the front. A field leaves toward directions by sampling its pattern
    /// there, normalized to unit gain for a plane wave from that direction.
    /// Binaural audio has no directions and is never converted.
    public static func conversion(from input: SpatialAudioLayout, to output: SpatialAudioLayout,
                                  spreadDegrees: Double = SpatialAudioSettings.defaultSpreadDegrees) throws -> [[Double]] {
        let inputs = try input.channelCount
        let outputs = try output.channelCount
        if input == output {
            return (0..<outputs).map { row in (0..<inputs).map { $0 == row ? 1 : 0 } }
        }
        guard spreadDegrees.isFinite else { throw CocoaError(.coderInvalidValue) }
        if case .ambisonics = input, case .ambisonics = output {
            // ACN shares lower orders: a lower order embeds, a higher order truncates.
            return (0..<outputs).map { row in (0..<inputs).map { $0 == row ? 1 : 0 } }
        }
        func directions(_ layout: SpatialAudioLayout) throws -> [AudioDirection]? {
            switch layout {
            case .mono: return [.init(azimuth: 0, elevation: 0)]
            case .stereo:
                let half = spreadDegrees / 360 * .pi
                return [.init(azimuth: half, elevation: 0), .init(azimuth: -half, elevation: 0)]
            case let .speakers(directions): return directions
            case .ambisonics: return nil
            case .binaural: throw CocoaError(.coderInvalidValue)
            }
        }
        let fieldOrder: Int
        switch (input, output) {
        case let (.ambisonics(order), _), let (_, .ambisonics(order)): fieldOrder = order
        default: fieldOrder = 3
        }
        let fieldCount = (fieldOrder + 1) * (fieldOrder + 1)
        // Input to a field of `fieldOrder`: columns are input channels.
        let encode: [[Double]]
        if let sources = try directions(input) {
            let columns = try sources.map { try coefficients(order: fieldOrder, direction: $0) }
            encode = (0..<fieldCount).map { row in columns.map { $0[row] } }
        } else {
            encode = (0..<fieldCount).map { row in (0..<inputs).map { $0 == row ? 1 : 0 } }
        }
        guard let targets = try directions(output) else { return encode }
        let normalization = Double(fieldCount)
        let decode = try targets.map { direction in
            try coefficients(order: fieldOrder, direction: direction).enumerated().map { component, value in
                let degree = Int(Double(component).squareRoot())
                return Double(2 * degree + 1) * value / normalization
            }
        }
        return decode.map { row in
            (0..<inputs).map { column in (0..<fieldCount).reduce(0.0) { $0 + row[$1] * encode[$1][column] } }
        }
    }

    public static func coefficients(order: Int, direction: AudioDirection) throws -> [Double] {
        _ = try SpatialAudioLayout.ambisonics(order: order).channelCount
        guard direction.azimuth.isFinite, direction.elevation.isFinite,
              abs(direction.elevation) <= .pi / 2 else { throw CocoaError(.coderInvalidValue) }
        let z = sin(direction.elevation)
        let horizontal = cos(direction.elevation)
        var result = [Double](repeating: 0, count: (order + 1) * (order + 1))
        for m in 0...order {
            var diagonal = 1.0
            if m > 0 { for k in 1...m { diagonal *= Double(2 * k - 1) * horizontal } }
            var previous = 0.0
            var current = diagonal
            for degree in m...order {
                let polynomial: Double
                if degree == m { polynomial = diagonal }
                else if degree == m + 1 { polynomial = Double(2 * m + 1) * z * current }
                else { polynomial = (Double(2 * degree - 1) * z * current - Double(degree + m - 1) * previous) / Double(degree - m) }
                previous = current
                current = polynomial
                var ratio = 1.0
                if m > 0 { for k in (degree - m + 1)...(degree + m) { ratio /= Double(k) } }
                let value = polynomial * sqrt((m == 0 ? 1 : 2) * ratio)
                let center = degree * (degree + 1)
                result[center + m] = value * cos(Double(m) * direction.azimuth)
                if m > 0 { result[center - m] = value * sin(Double(m) * direction.azimuth) }
            }
        }
        return result
    }

    /// A 26-direction, degree-7 spherical quadrature. This is a processing basis,
    /// not a user-visible speaker layout or a claim about positions in a recording.
    public static func quadrature(order: Int) throws -> (directions: [AudioDirection], encode: [[Double]], decode: [[Double]]) {
        let components = try SpatialAudioLayout.ambisonics(order: order).channelCount
        var points: [(Double, Double, Double, Double)] = []
        for axis in 0..<3 {
            for sign in [-1.0, 1.0] {
                var vector = [0.0, 0.0, 0.0]
                vector[axis] = sign
                points.append((vector[0], vector[1], vector[2], 1.0 / 21))
            }
        }
        let edge = 1 / sqrt(2.0)
        for zero in 0..<3 {
            for a in [-edge, edge] { for b in [-edge, edge] {
                var vector = [a, b]
                vector.insert(0, at: zero)
                points.append((vector[0], vector[1], vector[2], 4.0 / 105))
            } }
        }
        let corner = 1 / sqrt(3.0)
        for x in [-corner, corner] { for y in [-corner, corner] { for z in [-corner, corner] {
            points.append((x, y, z, 9.0 / 280))
        } } }
        let directions = points.map { AudioDirection(azimuth: atan2($0.1, $0.0), elevation: asin($0.2)) }
        let basis = try directions.map { try coefficients(order: order, direction: $0) }
        let encode = (0..<components).map { component in basis.map { $0[component] } }
        let decode = points.indices.map { point in
            (0..<components).map { component in
                let degree = Int(Double(component).squareRoot())
                return points[point].3 * Double(2 * degree + 1) * basis[point][component]
            }
        }
        return (directions, encode, decode)
    }

    /// Active sound-field rotation. Roll is about forward (+y), elevation about
    /// right (+x), then azimuth about up (+z), in that order. Angles are radians.
    /// Projection through the degree-7 quadrature is exact through third order.
    public static func rotation(order: Int, azimuth: Double, elevation: Double, roll: Double) throws -> [[Double]] {
        guard azimuth.isFinite, elevation.isFinite, roll.isFinite else { throw CocoaError(.coderInvalidValue) }
        let basis = try quadrature(order: order)
        let ca = cos(azimuth), sa = sin(azimuth)
        let ce = cos(elevation), se = sin(elevation)
        let cr = cos(roll), sr = sin(roll)
        let rotated = try basis.directions.map { direction -> [Double] in
            let x = -sin(direction.azimuth) * cos(direction.elevation)
            let y = cos(direction.azimuth) * cos(direction.elevation)
            let z = sin(direction.elevation)
            let rolledX = cr * x + sr * z
            let rolledZ = -sr * x + cr * z
            let pitchedY = ce * y - se * rolledZ
            let pitchedZ = se * y + ce * rolledZ
            let rotatedX = ca * rolledX - sa * pitchedY
            let rotatedY = sa * rolledX + ca * pitchedY
            return try coefficients(order: order, direction: .init(
                azimuth: atan2(-rotatedX, rotatedY), elevation: asin(min(1, max(-1, pitchedZ)))))
        }
        return basis.encode.indices.map { output in
            basis.encode.indices.map { input in
                rotated.indices.reduce(0.0) { $0 + rotated[$1][output] * basis.decode[$1][input] }
            }
        }
    }
}
