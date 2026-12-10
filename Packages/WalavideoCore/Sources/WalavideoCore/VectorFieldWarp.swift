import Foundation

/// A control point in the image coordinate system.
public struct VectorFieldWarpPoint: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: UUID
    public var x: Double
    public var y: Double
    public var radius: Double
    public var rotation: Double
    public var radial: Double

    public init(id: UUID = UUID(), x: Double = 0, y: Double = 0, radius: Double = 200,
                rotation: Double = 120, radial: Double = 0) {
        self.id = id
        self.x = x
        self.y = y
        self.radius = radius
        self.rotation = rotation
        self.radial = radial
    }
}

public struct VectorFieldWarpSettings: Codable, Sendable, Equatable, Hashable {
    public var points: [VectorFieldWarpPoint]
    public var amount: Double
    public var maximumDisplacement: Double
    public var iterations: Int
    public var includesInObjectBounds: Bool

    var hasValidPointIDs: Bool { Set(points.map(\.id)).count == points.count }

    public init(points: [VectorFieldWarpPoint] = [VectorFieldWarpPoint()], amount: Double = 100,
                maximumDisplacement: Double = 200, iterations: Int = 8, includesInObjectBounds: Bool = false) {
        self.points = points
        self.amount = amount
        self.maximumDisplacement = maximumDisplacement
        self.iterations = iterations
        self.includesInObjectBounds = includesInObjectBounds
    }

    private enum CodingKeys: String, CodingKey { case points, amount, maximumDisplacement, iterations, includesInObjectBounds }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        points = try values.decode([VectorFieldWarpPoint].self, forKey: .points)
        amount = try values.decode(Double.self, forKey: .amount)
        maximumDisplacement = try values.decode(Double.self, forKey: .maximumDisplacement)
        iterations = try values.decode(Int.self, forKey: .iterations)
        includesInObjectBounds = try values.decode(Bool.self, forKey: .includesInObjectBounds)
        guard hasValidPointIDs else {
            throw DecodingError.dataCorruptedError(forKey: .points, in: values, debugDescription: "Duplicate vector field point identifiers")
        }
    }

    mutating func visitPointScalars(effectID: UUID, _ access: inout AnimatedNumberAccess) {
        let prefix = EffectAnimationKey.prefix(effectID) + "vectorFieldWarp.point."
        for index in points.indices {
            let key = prefix + points[index].id.uuidString + "."
            access.number(key + "x", &points[index].x, presentation: access.presentation(WStrings.warpCoordinateX, "px"))
            access.number(key + "y", &points[index].y, presentation: access.presentation(WStrings.warpCoordinateY, "px"))
            access.number(key + "radius", &points[index].radius,
                          presentation: access.presentation(WStrings.warpInfluenceRadius, "px"))
            access.number(key + "rotation", &points[index].rotation,
                          presentation: access.presentation(WStrings.warpRotationStrength))
            access.number(key + "radial", &points[index].radial, presentation: access.presentation(WStrings.warpRadialStrength))
        }
    }

    mutating func visitAnimatedNumbers(effectID: UUID, _ access: inout AnimatedNumberAccess) {
        let prefix = EffectAnimationKey.prefix(effectID) + "vectorFieldWarp."
        access.number(prefix + "amount", &amount, presentation: access.presentation(WStrings.warpAmount, "%"))
        access.number(prefix + "maximumDisplacement", &maximumDisplacement,
                      presentation: access.presentation(WStrings.warpMaximumDisplacement, "px"))
        visitPointScalars(effectID: effectID, &access)
    }

    /// Resolve the numerical ranges used by the vector-field renderer.
    public var renderingValues: Self {
        func limit(_ value: Double, _ minimum: Double, _ maximum: Double, fallback: Double = 0) -> Double {
            value.isFinite ? min(max(value, minimum), maximum) : fallback
        }
        var result = self
        result.amount = limit(amount, 0, 100)
        result.maximumDisplacement = limit(maximumDisplacement, 0, 2048)
        result.iterations = min(max(iterations, 1), 16)
        for index in result.points.indices {
            result.points[index].x = limit(points[index].x, -65536, 65536)
            result.points[index].y = limit(points[index].y, -65536, 65536)
            result.points[index].radial = limit(points[index].radial, -4096, 4096)
            result.points[index].rotation = limit(points[index].rotation, -4096, 4096)
            result.points[index].radius = limit(points[index].radius, 1, 4096, fallback: 1)
        }
        return result
    }

    public func resolved(in bounds: CGRect, yAxisPointsDown: Bool) -> Self {
        var result = renderingValues
        // Points with no field contribution remain in the saved settings, but need no sampling.
        result.points.removeAll { $0.rotation == 0 && $0.radial == 0 }
        for index in result.points.indices {
            result.points[index].x += bounds.midX
            result.points[index].y = bounds.midY + (yAxisPointsDown ? result.points[index].y : -result.points[index].y)
            if !yAxisPointsDown { result.points[index].rotation = -result.points[index].rotation }
        }
        return result
    }
}

/// The field and midpoint integration, expressed independently of rendering.
public enum VectorFieldWarp {
    /// Maps the boundary through the inverse of the same discrete sampling map as the renderer.
    public static func mappedBoundary(_ polygon: [CGPoint], settings: VectorFieldWarpSettings) -> [CGPoint] {
        guard !polygon.isEmpty else { return [] }
        let amount = settings.amount / 100
        let reach = maximumTravel(points: settings.points, amount: amount, maximum: settings.maximumDisplacement)
        var result: [CGPoint] = []
        func mapped(_ target: SIMD2<Double>) -> SIMD2<Double> {
            var output = sourcePosition(for: target, points: settings.points, amount: -amount,
                                        maximum: settings.maximumDisplacement, iterations: settings.iterations)
            // Refine the inverse of the renderer's discrete midpoint integration.
            for _ in 0..<4 {
                func sample(_ point: SIMD2<Double>) -> SIMD2<Double> {
                    sourcePosition(for: point, points: settings.points, amount: amount,
                                   maximum: settings.maximumDisplacement, iterations: settings.iterations)
                }
                let error = sample(output) - target
                if hypot(error.x, error.y) < 0.0001 { break }
                let h = 0.01
                let x = (sample(output + SIMD2(h, 0)) - sample(output - SIMD2(h, 0))) / (2 * h)
                let y = (sample(output + SIMD2(0, h)) - sample(output - SIMD2(0, h))) / (2 * h)
                let determinant = x.x * y.y - x.y * y.x
                guard determinant.isFinite, abs(determinant) > 1e-12 else { break }
                let correction = SIMD2((y.y * error.x - y.x * error.y) / determinant,
                                       (x.x * error.y - x.y * error.x) / determinant)
                let candidate = output - correction
                guard candidate.x.isFinite, candidate.y.isFinite,
                      hypot(candidate.x - target.x, candidate.y - target.y) <= reach + 1 else { break }
                output = candidate
            }
            return output
        }
        func append(_ inputStart: SIMD2<Double>, _ inputEnd: SIMD2<Double>,
                    _ outputStart: SIMD2<Double>, _ outputEnd: SIMD2<Double>, depth: Int) {
            let inputMid = (inputStart + inputEnd) * 0.5
            let outputMid = mapped(inputMid)
            let difference = outputMid - (outputStart + outputEnd) * 0.5
            if depth < 6 && hypot(difference.x, difference.y) > 0.25 {
                append(inputStart, inputMid, outputStart, outputMid, depth: depth + 1)
                append(inputMid, inputEnd, outputMid, outputEnd, depth: depth + 1)
            } else {
                result.append(CGPoint(x: outputStart.x, y: outputStart.y))
                result.append(CGPoint(x: outputMid.x, y: outputMid.y))
            }
        }
        let smallestRadius = settings.points.map(\.radius).min() ?? 1
        let spacing = max(1, min(32, smallestRadius / 2))
        for index in polygon.indices {
            let first = polygon[index], last = polygon[(index + 1) % polygon.count]
            let distance = hypot(last.x - first.x, last.y - first.y)
            let count = Int(min(4096, max(1, ceil(distance / spacing))))
            var inputStart = SIMD2(Double(first.x), Double(first.y))
            var outputStart = mapped(inputStart)
            for step in 0..<count {
                let t = Double(step + 1) / Double(count)
                let inputEnd = SIMD2(Double(first.x + (last.x - first.x) * t),
                                     Double(first.y + (last.y - first.y) * t))
                let outputEnd = mapped(inputEnd)
                append(inputStart, inputEnd, outputStart, outputEnd, depth: 0)
                inputStart = inputEnd
                outputStart = outputEnd
            }
        }
        return result
    }

    /// Conservative bound on the distance traced by midpoint integration.
    public static func maximumTravel(points: [VectorFieldWarpPoint], amount: Double, maximum: Double) -> Double {
        let fieldBound = points.reduce(0.0) { $0 + hypot($1.radial, $1.rotation) * 0.5 }
        return abs(amount) * min(fieldBound, max(0, maximum))
    }

    public static func velocity(at position: SIMD2<Double>, points: [VectorFieldWarpPoint], maximum: Double) -> SIMD2<Double> {
        var result = SIMD2<Double>.zero
        for point in points {
            let difference = position - SIMD2(point.x, point.y)
            let radius = max(1, point.radius)
            let factor = radius / (difference.x * difference.x + difference.y * difference.y + radius * radius)
            result += factor * SIMD2(point.radial * difference.x - point.rotation * difference.y,
                                     point.radial * difference.y + point.rotation * difference.x)
        }
        let length = hypot(result.x, result.y)
        let limit = max(0, maximum)
        if length > limit && length > 0 { result *= limit / length }
        return result
    }

    public static func sourcePosition(for position: SIMD2<Double>, points: [VectorFieldWarpPoint], amount: Double,
                                      maximum: Double, iterations: Int) -> SIMD2<Double> {
        guard iterations > 0 else { return position }
        let step = amount / Double(iterations)
        var current = position
        for _ in 0..<iterations {
            let first = velocity(at: current, points: points, maximum: maximum)
            let midpoint = current - first * (step / 2)
            current -= velocity(at: midpoint, points: points, maximum: maximum) * step
        }
        return current
    }
}
