import Foundation

public struct MeshWarpPoint: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: UUID
    public var x: Double
    public var y: Double

    public init(id: UUID = UUID(), x: Double, y: Double) {
        self.id = id
        self.x = x
        self.y = y
    }
}

public struct MeshWarpSettings: Codable, Sendable, Equatable, Hashable {
    public var columns: Int
    public var rows: Int
    public var points: [MeshWarpPoint]
    public var smoothness: Double
    public var includesInObjectBounds: Bool

    public var isIdentity: Bool { points.allSatisfy { $0.x == 0 && $0.y == 0 } }

    public var hasValidDimensions: Bool {
        guard columns >= 2, rows >= 2 else { return false }
        let (count, overflow) = columns.multipliedReportingOverflow(by: rows)
        return !overflow && count == points.count
    }

    var hasValidPointIDs: Bool { Set(points.map(\.id)).count == points.count }

    public init() {
        self.init(columns: 2, rows: 2, points: (0..<4).map { _ in MeshWarpPoint(x: 0, y: 0) },
                  smoothness: 0, includesInObjectBounds: false)
    }

    public init(columns: Int, rows: Int, points: [MeshWarpPoint], smoothness: Double,
                includesInObjectBounds: Bool) {
        self.columns = columns
        self.rows = rows
        self.points = points
        self.smoothness = smoothness
        self.includesInObjectBounds = includesInObjectBounds
    }

    private enum CodingKeys: String, CodingKey { case columns, rows, points, smoothness, includesInObjectBounds }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        columns = try values.decode(Int.self, forKey: .columns)
        rows = try values.decode(Int.self, forKey: .rows)
        points = try values.decode([MeshWarpPoint].self, forKey: .points)
        smoothness = try values.decode(Double.self, forKey: .smoothness)
        includesInObjectBounds = try values.decode(Bool.self, forKey: .includesInObjectBounds)
        guard hasValidDimensions, hasValidPointIDs else {
            throw DecodingError.dataCorruptedError(forKey: .points, in: values, debugDescription: "Invalid mesh dimensions or point identifiers")
        }
    }

    mutating func visitPointScalars(effectID: UUID, _ access: inout AnimatedNumberAccess) {
        let prefix = EffectAnimationKey.prefix(effectID) + "meshWarp.point."
        for index in points.indices {
            let key = prefix + points[index].id.uuidString + "."
            access.number(key + "x", &points[index].x, presentation: access.presentation(WStrings.meshWarpOffsetX, "px"))
            access.number(key + "y", &points[index].y, presentation: access.presentation(WStrings.meshWarpOffsetY, "px"))
        }
    }

    mutating func visitAnimatedNumbers(effectID: UUID, _ access: inout AnimatedNumberAccess) {
        access.number(EffectAnimationKey.prefix(effectID) + "meshWarp.smoothness", &smoothness,
                      presentation: access.presentation(WStrings.meshWarpSmoothness, "%"))
        visitPointScalars(effectID: effectID, &access)
    }

    public func renderingValues(yAxisPointsDown: Bool) -> Self {
        var result = self
        result.smoothness = smoothness.isFinite ? min(max(smoothness, 0), 100) : 0
        for index in result.points.indices {
            let x = points[index].x, y = points[index].y
            result.points[index].x = x.isFinite ? min(max(x, -100_000), 100_000) : 0
            result.points[index].y = y.isFinite ? min(max(y, -100_000), 100_000) : 0
        }
        guard !yAxisPointsDown else { return result }
        let normalized = result.points
        for row in 0..<rows {
            for column in 0..<columns {
                var point = normalized[(rows - 1 - row) * columns + column]
                point.y = -point.y
                result.points[row * columns + column] = point
            }
        }
        return result
    }
}

/// Interpolates offsets at a position within a grid cell.
public enum MeshWarp {
    public struct Vertex: Sendable, Equatable {
        public var position: SIMD2<Double>
        public var source: SIMD2<Double>
    }

    /// Bounds of the tessellated surface, including interpolation overshoot.
    public static func bounds(of triangles: [Vertex]) -> CGRect {
        guard let first = triangles.first else { return .null }
        var minX = first.position.x, maxX = first.position.x
        var minY = first.position.y, maxY = first.position.y
        for vertex in triangles.dropFirst() {
            minX = min(minX, vertex.position.x)
            maxX = max(maxX, vertex.position.x)
            minY = min(minY, vertex.position.y)
            maxY = max(maxY, vertex.position.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Bounds of the part of the mesh whose source coordinates belong to one drawing.
    public static func bounds(of triangles: [Vertex], restrictedTo sourceBounds: CGRect) -> CGRect {
        guard !sourceBounds.isNull, !sourceBounds.isEmpty else { return .null }
        precondition(triangles.count.isMultiple(of: 3))
        var outputMinX = Double.infinity, outputMinY = Double.infinity
        var outputMaxX = -Double.infinity, outputMaxY = -Double.infinity
        func coordinate(_ vertex: Vertex, axis: Int) -> Double {
            axis == 0 ? vertex.source.x : vertex.source.y
        }
        func clip(_ polygon: [Vertex], axis: Int, limit: Double, keepGreater: Bool) -> [Vertex] {
            guard var previous = polygon.last else { return [] }
            var output: [Vertex] = []
            var previousDistance = coordinate(previous, axis: axis) - limit
            var previousInside = keepGreater ? previousDistance >= 0 : previousDistance <= 0
            for current in polygon {
                let distance = coordinate(current, axis: axis) - limit
                let inside = keepGreater ? distance >= 0 : distance <= 0
                if inside != previousInside {
                    let t = previousDistance / (previousDistance - distance)
                    output.append(Vertex(position: previous.position + (current.position - previous.position) * t,
                                         source: previous.source + (current.source - previous.source) * t))
                }
                if inside { output.append(current) }
                previous = current
                previousDistance = distance
                previousInside = inside
            }
            return output
        }
        for index in stride(from: 0, to: triangles.count, by: 3) {
            let a = triangles[index], b = triangles[index + 1], c = triangles[index + 2]
            let minX = min(a.source.x, b.source.x, c.source.x), maxX = max(a.source.x, b.source.x, c.source.x)
            let minY = min(a.source.y, b.source.y, c.source.y), maxY = max(a.source.y, b.source.y, c.source.y)
            guard maxX >= sourceBounds.minX, minX <= sourceBounds.maxX,
                  maxY >= sourceBounds.minY, minY <= sourceBounds.maxY else { continue }
            var polygon = [a, b, c]
            if minX < sourceBounds.minX { polygon = clip(polygon, axis: 0, limit: sourceBounds.minX, keepGreater: true) }
            if maxX > sourceBounds.maxX { polygon = clip(polygon, axis: 0, limit: sourceBounds.maxX, keepGreater: false) }
            if minY < sourceBounds.minY { polygon = clip(polygon, axis: 1, limit: sourceBounds.minY, keepGreater: true) }
            if maxY > sourceBounds.maxY { polygon = clip(polygon, axis: 1, limit: sourceBounds.maxY, keepGreater: false) }
            for vertex in polygon {
                outputMinX = min(outputMinX, vertex.position.x)
                outputMinY = min(outputMinY, vertex.position.y)
                outputMaxX = max(outputMaxX, vertex.position.x)
                outputMaxY = max(outputMaxY, vertex.position.y)
            }
        }
        guard outputMinX.isFinite, outputMinY.isFinite, outputMaxX.isFinite, outputMaxY.isFinite else { return .null }
        return CGRect(x: outputMinX, y: outputMinY, width: outputMaxX - outputMinX, height: outputMaxY - outputMinY)
    }

    /// Builds triangles in the order of increasing cell stretch.
    public static func triangles(settings: MeshWarpSettings, origin: SIMD2<Double>, size: SIMD2<Double>) -> [Vertex] {
        let columns = settings.columns, rows = settings.rows
        precondition(columns >= 2 && rows >= 2 && settings.points.count == columns * rows)
        precondition(size.x > 0 && size.y > 0)
        let dx = size.x / Double(columns - 1), dy = size.y / Double(rows - 1)
        let count = subdivisions(cellWidth: dx, cellHeight: dy, columns: columns, rows: rows,
                                 smoothness: settings.smoothness)
        let points = settings.points.map { SIMD2($0.x, $0.y) }
        func original(_ x: Int, _ y: Int) -> SIMD2<Double> {
            origin + SIMD2(Double(x) * dx, Double(y) * dy)
        }
        func stretch(_ cell: Int) -> Double {
            let x = cell % (columns - 1), y = cell / (columns - 1)
            func moved(_ x: Int, _ y: Int) -> SIMD2<Double> { original(x, y) + points[y * columns + x] }
            let a = moved(x, y), b = moved(x + 1, y), c = moved(x, y + 1), d = moved(x + 1, y + 1)
            let horizontal = ((b - a) + (d - c)) / (2 * dx)
            let vertical = ((c - a) + (d - b)) / (2 * dy)
            let sum = horizontal.x * horizontal.x + horizontal.y * horizontal.y + vertical.x * vertical.x + vertical.y * vertical.y
            let determinant = horizontal.x * vertical.y - vertical.x * horizontal.y
            return sqrt(0.5 * (sum + sqrt(max(0, sum * sum - 4 * determinant * determinant))))
        }
        let cells = Array(0..<((columns - 1) * (rows - 1)))
        let measured: [(Int, Double)] = cells.map { ($0, stretch($0)) }
        let sorted = measured.sorted { left, right in
            if left.1 == right.1 { return left.0 < right.0 }
            return left.1 < right.1
        }
        var vertices: [Vertex] = []
        for (cell, _) in sorted {
            let column = cell % (columns - 1), row = cell / (columns - 1)
            func vertex(_ x: Int, _ y: Int) -> Vertex {
                let u = Double(x) / Double(count), v = Double(y) / Double(count)
                let source = original(column, row) + SIMD2(u * dx, v * dy)
                let delta = offset(points: points, columns: columns, rows: rows, column: column, row: row,
                                   x: u, y: v, smoothness: settings.smoothness / 100)
                return Vertex(position: source + delta, source: source)
            }
            var upper = (0...count).map { vertex($0, 0) }
            for y in 0..<count {
                let lower = (0...count).map { vertex($0, y + 1) }
                for x in 0..<count {
                    let a = upper[x], b = upper[x + 1], c = lower[x], d = lower[x + 1]
                    vertices.append(contentsOf: [a, b, d, a, d, c])
                }
                upper = lower
            }
        }
        return vertices
    }

    /// The per-cell tessellation count for a finite, nonempty grid.
    public static func subdivisions(cellWidth: Double, cellHeight: Double,
                                    columns: Int, rows: Int, smoothness: Double) -> Int {
        precondition(columns >= 2 && rows >= 2 && cellWidth > 0 && cellHeight > 0)
        let cells = Double(columns - 1) * Double(rows - 1)
        let requested = max(smoothness > 0 ? 4.0 : 1.0, ceil(max(cellWidth, cellHeight) / 32))
        let budget = floor(sqrt(393216 / (6 * cells)))
        return Int(min(256, max(1, min(requested, budget))))
    }

    public static func offset(points: [SIMD2<Double>], columns: Int, rows: Int,
                              column: Int, row: Int, x: Double, y: Double,
                              smoothness: Double) -> SIMD2<Double> {
        precondition(columns >= 2 && rows >= 2 && points.count == columns * rows)
        precondition((0..<(columns - 1)).contains(column) && (0..<(rows - 1)).contains(row))
        func point(_ x: Int, _ y: Int) -> SIMD2<Double> {
            points[min(max(y, 0), rows - 1) * columns + min(max(x, 0), columns - 1)]
        }
        func interpolate(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, _ d: SIMD2<Double>, _ t: Double) -> SIMD2<Double> {
            let t2 = t * t, t3 = t2 * t
            return 0.5 * (2 * b + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (-a + 3 * b - 3 * c + d) * t3)
        }
        let top = point(column, row) * (1 - x) + point(column + 1, row) * x
        let bottom = point(column, row + 1) * (1 - x) + point(column + 1, row + 1) * x
        let linear = top * (1 - y) + bottom * y
        let samples = (-1...2).map { j in
            interpolate(point(column - 1, row + j), point(column, row + j),
                        point(column + 1, row + j), point(column + 2, row + j), x)
        }
        let cubic = interpolate(samples[0], samples[1], samples[2], samples[3], y)
        let amount = min(max(smoothness, 0), 1)
        return linear * (1 - amount) + cubic * amount
    }
}
