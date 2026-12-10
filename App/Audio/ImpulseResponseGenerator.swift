import Foundation
import simd
import WalavideoCore

/// Offline geometric-acoustics renderer. First reflections use exact image paths;
/// higher orders use energy ray tracing and reproducible signed pressure impulses.
/// It does not model wave diffraction or low-frequency room eigenmodes.
enum ImpulseResponseGenerator {
    private typealias Vector = SIMD3<Double>

    private struct Face {
        let points: [Vector]
        let normal: Vector
        let offset: Double
        let absorption: [Double]
        let scattering: Double

        func contains(_ point: Vector, tolerance: Double) -> Bool {
            var positive = false
            var negative = false
            for index in points.indices {
                let edge = points[(index + 1) % points.count] - points[index]
                let cross = simd_dot(simd_cross(edge,
                                               point - points[index]), normal)
                let threshold = tolerance * simd_length(edge)
                positive = positive || cross > threshold
                negative = negative || cross < -threshold
            }
            return !(positive && negative)
        }

        func distance(to point: Vector, tolerance: Double) -> Double {
            let height = simd_dot(normal, point) - offset
            if contains(point - height * normal, tolerance: tolerance) { return abs(height) }
            return points.indices.map { index in
                let a = points[index]
                let edge = points[(index + 1) % points.count] - a
                let t = min(1, max(0, simd_dot(point - a, edge) / simd_length_squared(edge)))
                return simd_distance(point, a + t * edge)
            }.min()!
        }
    }

    private struct Edge: Hashable { let a: Int; let b: Int }

    private struct Noise {
        var state: UInt64
        mutating func uniform() -> Double {
            state &+= 0x9E3779B97F4A7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
            value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
            value ^= value >> 31
            return Double(value >> 11) / 9_007_199_254_740_992
        }
        mutating func direction() -> Vector {
            let z = 2 * uniform() - 1
            let phi = 2 * Double.pi * uniform()
            let radius = sqrt(max(0, 1 - z * z))
            return Vector(radius * cos(phi), radius * sin(phi), z)
        }
        mutating func diffuseDirection(inward: Vector) -> Vector {
            let reference = abs(inward.z) < 0.9 ? Vector(0,0,1) : Vector(1,0,0)
            let tangent = simd_normalize(simd_cross(reference, inward))
            let bitangent = simd_cross(inward, tangent)
            let u = uniform()
            let phi = 2 * Double.pi * uniform()
            return inward * sqrt(u) + (tangent * cos(phi) + bitangent * sin(phi)) * sqrt(1 - u)
        }
    }

    static func generate(_ recipe: ImpulseResponseRecipe, sampleRate: Double = 48_000,
                         rayCount: Int = 32_768,
                         progress: ((Int64, Int64) -> Void)? = nil) throws -> ImpulseResponseSamples {
        try Task.checkCancellation()
        // This K is rendered from physical emitters. A sound field must first
        // pass through D into declared virtual speakers; SH components are not
        // individual physical sources. Imported HOA-to-HOA matrices remain valid.
        if case .ambisonics = recipe.inputLayout { throw CocoaError(.coderInvalidValue) }
        let inputs = try recipe.inputLayout.channelCount
        let outputs = try SpatialAudioLayout.ambisonics(order: recipe.ambisonicOrder).channelCount
        let bands = recipe.bandCentersHz.count
        guard sampleRate.isFinite, sampleRate > 0, recipe.durationSeconds.isFinite, recipe.durationSeconds > 0,
              let frameCount = Int(exactly: (sampleRate * recipe.durationSeconds).rounded(.up)), frameCount > 0,
              rayCount > 0, inputs == recipe.sources.count, bands > 0,
              recipe.airAbsorptionDecibelsPerMeter.count == bands,
              recipe.airAbsorptionDecibelsPerMeter.allSatisfy({ $0.isFinite && $0 >= 0 }),
              recipe.bandCentersHz.allSatisfy({ $0.isFinite && $0 > 0 && $0 < sampleRate / 2 }),
              zip(recipe.bandCentersHz, recipe.bandCentersHz.dropFirst()).allSatisfy({ $0 < $1 }),
              recipe.speedOfSound.isFinite, recipe.speedOfSound > 0 else { throw CocoaError(.coderInvalidValue) }
        let geometry = try faces(recipe)
        let faces = geometry.faces
        let epsilon = geometry.epsilon
        let receiver = vector(recipe.receiver)
        func validPosition(_ point: Vector) -> Bool {
            guard finite(point) else { return false }
            switch recipe.boundary {
            case .enclosed: return faces.allSatisfy { simd_dot($0.normal, point) < $0.offset - epsilon }
            case .open: return faces.allSatisfy { $0.distance(to: point, tolerance: epsilon) > epsilon }
            }
        }
        guard validPosition(receiver) else { throw CocoaError(.coderInvalidValue) }
        func hit(from point: Vector, direction: Vector, excluding: Int? = nil) -> (distance: Double, index: Int)? {
            var nearest: (distance: Double, index: Int)?
            for (index, face) in faces.enumerated() where index != excluding {
                let denominator = simd_dot(face.normal, direction)
                guard abs(denominator) > 64 * Double.ulpOfOne else { continue }
                let t = (face.offset - simd_dot(face.normal, point)) / denominator
                guard t > epsilon, nearest == nil || t < nearest!.distance,
                      face.contains(point + t * direction, tolerance: epsilon) else { continue }
                nearest = (t, index)
            }
            return nearest
        }
        func visible(_ a: Vector, _ b: Vector, excluding: Int? = nil) -> Bool {
            let length = simd_distance(a, b)
            guard let intersection = hit(from: a, direction: (b - a) / length, excluding: excluding) else { return true }
            return intersection.distance >= length - epsilon
        }
        let kernel = try PreparedImpulseResponse(inputCount: bands, outputCount: 1,
                                                 responses: bandFilters(recipe.bandCentersHz, sampleRate: sampleRate))
        let filterBlocks = (frameCount + (kernel.frameCount - 1) / 2 + kernel.blockSize - 1) / kernel.blockSize
        let units = Int64(inputs) * (1 + Int64(faces.count) + Int64(rayCount) + Int64(outputs) * Int64(filterBlocks))
        var completed: Int64 = 0
        func advance(report: Bool = true) {
            completed += 1
            if report { progress?(completed, units) }
        }
        progress?(0, units)
        let durationDistance = recipe.durationSeconds * recipe.speedOfSound
        var result = [[Float]](repeating: [], count: inputs * outputs)
        var noise = Noise(state: recipe.seed)
        for (input, source) in recipe.sources.enumerated() {
            try Task.checkCancellation()
            let position = vector(source.position)
            let forward = vector(source.forward)
            let distance = simd_distance(position, receiver)
            guard validPosition(position), distance > epsilon, finite(forward), simd_length(forward) > 0,
                  source.directivityExponent.isFinite, source.directivityExponent >= 0 else {
                throw CocoaError(.coderInvalidValue)
            }
            let axis = simd_normalize(forward)
            func radiation(_ direction: Vector) -> Double {
                pow(max(0, (1 + simd_dot(axis, direction)) / 2), source.directivityExponent)
            }
            var arrivals = [[Float]](repeating: [Float](repeating: 0, count: frameCount), count: outputs * bands)
            func deposit(distance: Double, direction: Vector, amplitudes: [Double]) throws {
                let frame = distance / recipe.speedOfSound * sampleRate
                guard frame < Double(frameCount) else { return }
                let start = Int(frame)
                let fraction = frame - Double(start)
                let azimuth = atan2(-direction.x, direction.y)
                let elevation = asin(min(1, max(-1, direction.z)))
                let coefficients = try AmbisonicBasis.coefficients(order: recipe.ambisonicOrder,
                    direction: .init(azimuth: azimuth, elevation: elevation))
                for band in 0..<bands {
                    let air = pow(10, -recipe.airAbsorptionDecibelsPerMeter[band] * distance / 20)
                    for output in 0..<outputs {
                        let gain = Float(amplitudes[band] * air * coefficients[output])
                        arrivals[output * bands + band][start] += gain * Float(1 - fraction)
                        if start + 1 < frameCount { arrivals[output * bands + band][start + 1] += gain * Float(fraction) }
                    }
                }
            }
            let directDirection = (position - receiver) / distance
            if visible(position, receiver) {
                try deposit(distance: distance, direction: directDirection,
                            amplitudes: [Double](repeating: radiation(-directDirection) / distance, count: bands))
            }
            advance()

            for (index, face) in faces.enumerated() {
                defer { advance() }
                // A reflection stays on the incident side of a two-sided surface.
                guard (simd_dot(face.normal, position) - face.offset) *
                      (simd_dot(face.normal, receiver) - face.offset) > 0 else { continue }
                let image = position - 2 * (simd_dot(face.normal, position) - face.offset) * face.normal
                let line = image - receiver
                let denominator = simd_dot(face.normal, line)
                guard abs(denominator) > epsilon else { continue }
                let t = (face.offset - simd_dot(face.normal, receiver)) / denominator
                guard t > 0, t < 1 else { continue }
                let reflection = receiver + t * line
                guard face.contains(reflection, tolerance: epsilon),
                      visible(position, reflection, excluding: index),
                      visible(receiver, reflection, excluding: index) else { continue }
                let length = simd_length(line)
                let gain = radiation(simd_normalize(reflection - position)) / length
                try deposit(distance: length, direction: simd_normalize(reflection - receiver),
                            amplitudes: face.absorption.map { gain * sqrt(1 - $0) * sqrt(1 - face.scattering) })
            }

            // A finite receiver sphere is an integration device for the ray estimator,
            // not inferred geometry in the input recording.
            let radius = min(0.1, distance / 8,
                (faces.map { $0.distance(to: receiver, tolerance: epsilon) }.min() ?? distance) / 8)
            for ray in 0..<rayCount {
                defer { advance(report: ray % 128 == 127 || ray + 1 == rayCount) }
                if ray % 128 == 0 { try Task.checkCancellation() }
                var point = position
                var direction = noise.direction()
                let emission = radiation(direction)
                var energy = [Double](repeating: emission * emission * 4 / (Double(rayCount) * radius * radius), count: bands)
                var travelled = 0.0
                var bounces = 0
                var lastBounceWasDiffuse = false
                while travelled < durationDistance && energy.contains(where: { $0 > 0 }) {
                    try Task.checkCancellation()
                    let nearest = hit(from: point, direction: direction)
                    if nearest == nil && recipe.boundary == .enclosed { throw CocoaError(.coderInvalidValue) }
                    let segmentLength = min(nearest?.distance ?? .infinity, durationDistance - travelled)
                    let towardReceiver = receiver - point
                    let projection = simd_dot(towardReceiver, direction)
                    let missSquared = simd_length_squared(towardReceiver) - projection * projection
                    // Specular direct and first-order paths were already enumerated exactly.
                    // Diffuse-to-receiver connections are integrated explicitly below;
                    // only specular last legs use the finite receiver estimator.
                    if bounces >= 2, !lastBounceWasDiffuse, projection > 0, projection < segmentLength, missSquared < radius * radius {
                        let sign = noise.uniform() < 0.5 ? -1.0 : 1.0
                        try deposit(distance: travelled + projection, direction: -direction,
                                    amplitudes: energy.map { sign * sqrt($0) })
                    }
                    // In an open scene a ray with no next intersection leaves the scene.
                    guard let nearest else { break }
                    travelled += nearest.distance
                    if travelled >= durationDistance { break }
                    point += nearest.distance * direction
                    let face = faces[nearest.index]
                    let incidentNormal = simd_dot(face.normal, direction) > 0 ? -face.normal : face.normal
                    for band in 0..<bands { energy[band] *= 1 - face.absorption[band] }
                    // Next-event estimation avoids waiting for a randomly traced ray
                    // to hit a tiny receiver after diffuse reflection in a large room.
                    let receiverDistance = simd_distance(receiver, point)
                    let toward = (receiver - point) / receiverDistance
                    let cosine = simd_dot(incidentNormal, toward)
                    if face.scattering > 0, cosine > 0,
                       visible(point + epsilon * incidentNormal, receiver, excluding: nearest.index) {
                        let weight = radius * radius * face.scattering * cosine / (receiverDistance * receiverDistance)
                        let sign = noise.uniform() < 0.5 ? -1.0 : 1.0
                        try deposit(distance: travelled + receiverDistance, direction: -toward,
                                    amplitudes: energy.map { sign * sqrt($0 * weight) })
                    }
                    if noise.uniform() < face.scattering {
                        direction = noise.diffuseDirection(inward: incidentNormal)
                        lastBounceWasDiffuse = true
                    } else {
                        direction -= 2 * simd_dot(direction, incidentNormal) * incidentNormal
                        lastBounceWasDiffuse = false
                    }
                    point += epsilon * incidentNormal
                    bounces += 1
                }
            }
            for output in 0..<outputs {
                let signals = Array(arrivals[(output * bands)..<((output + 1) * bands)])
                result[output * inputs + input] = try mixBands(signals, response: kernel, frameCount: frameCount) { report in
                    advance(report: report)
                }
            }
        }
        let routing = ImpulseResponseRouting(input: recipe.inputLayout,
            output: .ambisonics(order: recipe.ambisonicOrder), paths: (0..<outputs).flatMap { output in
                (0..<inputs).map { .init(input: $0, output: output, fileChannel: output * inputs + $0) }
            })
        return ImpulseResponseSamples(routing: routing, sampleRate: sampleRate, responses: result)
    }

    private static func vector(_ point: AcousticPoint) -> Vector { Vector(point.x, point.y, point.z) }
    private static func finite(_ point: Vector) -> Bool { point.x.isFinite && point.y.isFinite && point.z.isFinite }

    private static func faces(_ recipe: ImpulseResponseRecipe) throws -> (faces: [Face], epsilon: Double) {
        let vertices = recipe.vertices.map(vector)
        guard vertices.allSatisfy(finite), finite(vector(recipe.receiver)),
              recipe.sources.allSatisfy({ finite(vector($0.position)) }) else {
            throw CocoaError(.coderInvalidValue)
        }
        if recipe.boundary == .enclosed && (vertices.count < 4 || recipe.surfaces.count < 4) {
            throw CocoaError(.coderInvalidValue)
        }
        let bounds = vertices + [vector(recipe.receiver)] + recipe.sources.map { vector($0.position) }
        let center = bounds.reduce(Vector.zero, +) / Double(bounds.count)
        let extent = bounds.map { simd_distance($0, center) }.max()!
        guard extent.isFinite, extent > 0 else { throw CocoaError(.coderInvalidValue) }
        let epsilon = extent * 1e-9
        var edges: [Edge: Int] = [:]
        var result: [Face] = []
        for surface in recipe.surfaces {
            guard surface.vertices.count >= 3, Set(surface.vertices).count == surface.vertices.count,
                  surface.vertices.allSatisfy({ vertices.indices.contains($0) }),
                  surface.absorption.count == recipe.bandCentersHz.count,
                  surface.absorption.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                  surface.scattering.isFinite, (0...1).contains(surface.scattering) else {
                throw CocoaError(.coderInvalidValue)
            }
            let points = surface.vertices.map { vertices[$0] }
            let cross = simd_cross(points[1] - points[0], points[2] - points[0])
            guard simd_length(cross) > epsilon * epsilon else { throw CocoaError(.coderInvalidValue) }
            var normal = simd_normalize(cross)
            if recipe.boundary == .enclosed && simd_dot(normal, center - points[0]) > 0 { normal = -normal }
            let offset = simd_dot(normal, points[0])
            guard points.allSatisfy({ abs(simd_dot(normal, $0) - offset) <= epsilon }) else {
                throw CocoaError(.coderInvalidValue)
            }
            if recipe.boundary == .enclosed && !vertices.allSatisfy({ simd_dot(normal, $0) <= offset + epsilon }) {
                throw CocoaError(.coderInvalidValue)
            }
            let face = Face(points: points, normal: normal, offset: offset,
                            absorption: surface.absorption, scattering: surface.scattering)
            guard points.indices.allSatisfy({ simd_distance(points[$0], points[($0 + 1) % points.count]) > epsilon }) else {
                throw CocoaError(.coderInvalidValue)
            }
            guard points.allSatisfy({ face.contains($0, tolerance: epsilon) }) else { throw CocoaError(.coderInvalidValue) }
            for index in surface.vertices.indices {
                let a = surface.vertices[index]
                let b = surface.vertices[(index + 1) % surface.vertices.count]
                edges[Edge(a: min(a,b), b: max(a,b)), default: 0] += 1
            }
            result.append(face)
        }
        if recipe.boundary == .enclosed && !edges.values.allSatisfy({ $0 == 2 }) {
            throw CocoaError(.coderInvalidValue)
        }
        return (result, epsilon)
    }

    private static func bandFilters(_ centers: [Double], sampleRate: Double) -> [[Float]] {
        let half = 64
        func lowpass(_ frequency: Double) -> [Double] {
            var values = (-half...half).map { index -> Double in
                let x = Double(index)
                let impulse = index == 0 ? 2 * frequency / sampleRate : sin(2 * .pi * frequency * x / sampleRate) / (.pi * x)
                let window = 0.42 + 0.5 * cos(.pi * x / Double(half)) + 0.08 * cos(2 * .pi * x / Double(half))
                return impulse * window
            }
            let sum = values.reduce(0, +)
            for i in values.indices { values[i] /= sum }
            return values
        }
        var previous = [Double](repeating: 0, count: 2 * half + 1)
        var filters: [[Float]] = []
        for band in centers.indices {
            var next: [Double]
            if band + 1 < centers.count { next = lowpass(sqrt(centers[band] * centers[band + 1])) }
            else { next = [Double](repeating: 0, count: 2 * half + 1); next[half] = 1 }
            filters.append(zip(next, previous).map { Float($0 - $1) })
            previous = next
        }
        return filters
    }

    private static func mixBands(_ input: [[Float]], response: PreparedImpulseResponse, frameCount: Int,
                                 completedBlock: (_ report: Bool) -> Void) throws -> [Float] {
        let processor = PartitionedConvolver(response: response)
        let size = response.blockSize
        let sources = input.map { _ in UnsafeMutablePointer<Float>.allocate(capacity: size) }
        let destination = UnsafeMutablePointer<Float>.allocate(capacity: size)
        defer { for pointer in sources { pointer.deallocate() }; destination.deallocate() }
        let pointers = sources.map { UnsafePointer($0) }
        let outputs = [destination]
        let center = (response.frameCount - 1) / 2
        var result = [Float](repeating: 0, count: frameCount)
        for (block, start) in stride(from: 0, to: frameCount + center, by: size).enumerated() {
            try Task.checkCancellation()
            for channel in sources.indices {
                for frame in 0..<size { sources[channel][frame] = start + frame < frameCount ? input[channel][start + frame] : 0 }
            }
            pointers.withUnsafeBufferPointer { source in
                outputs.withUnsafeBufferPointer { output in processor.process(input: source, output: output) }
            }
            for frame in 0..<size {
                let index = start + frame - center
                if result.indices.contains(index) { result[index] = destination[frame] }
            }
            completedBlock(block % 128 == 127 || start + size >= frameCount + center)
        }
        return result
    }
}
