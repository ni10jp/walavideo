import CoreAI
import Darwin
import Foundation

struct Manifest: Decodable {
    struct Input: Decodable {
        let name: String
        let shape: [Int]
        let file: String
    }
    let asset: String
    let inputs: [Input]
    let steps: Int
    let reference: String
    let trajectoryReference: String
    let trained: Bool
    let sourceRevision: String
}

func readFloats(_ url: URL) throws -> [Float] {
    let data = try Data(contentsOf: url)
    guard data.count.isMultiple(of: MemoryLayout<Float>.size) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    return data.withUnsafeBytes { bytes in
        (0..<(data.count / 4)).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
    }
}

func offsets(shape: Span<Int>, strides: Span<Int>, _ body: (Int, Int) -> Void) {
    let count = (0..<shape.count).reduce(1) { $0 * shape[$1] }
    var position = [Int](repeating: 0, count: shape.count)
    for index in 0..<count {
        var offset = 0
        for dimension in position.indices { offset += position[dimension] * strides[dimension] }
        body(index, offset)
        for dimension in position.indices.reversed() {
            position[dimension] += 1
            if position[dimension] < shape[dimension] { break }
            position[dimension] = 0
        }
    }
}

func values(_ array: NDArray) throws -> [Float] {
    var result = [Float](repeating: 0, count: array.shape.reduce(1, *))
    switch array.scalarType {
    case .float32:
        array.view(as: Float.self).withUnsafePointer { pointer, shape, strides in
            offsets(shape: shape, strides: strides) { index, offset in result[index] = pointer[offset] }
        }
    case .float16:
        array.view(as: Float16.self).withUnsafePointer { pointer, shape, strides in
            offsets(shape: shape, strides: strides) { index, offset in result[index] = Float(pointer[offset]) }
        }
    default: throw CocoaError(.coderInvalidValue)
    }
    return result
}

func assignFloats(_ data: [Float], to array: inout NDArray) throws {
    guard array.shape.reduce(1, *) == data.count else { throw CocoaError(.coderInvalidValue) }
    switch array.scalarType {
    case .float32:
        array.mutableView(as: Float.self).withUnsafeMutablePointer { pointer, shape, strides in
            offsets(shape: shape, strides: strides) { index, offset in pointer[offset] = data[index] }
        }
    case .float16:
        array.mutableView(as: Float16.self).withUnsafeMutablePointer { pointer, shape, strides in
            offsets(shape: shape, strides: strides) { index, offset in pointer[offset] = Float16(data[index]) }
        }
    default: throw CocoaError(.coderInvalidValue)
    }
}

func metrics(_ actual: [Float], reference: [Float]) throws -> [String: Double] {
    guard actual.count == reference.count, !actual.isEmpty,
          actual.allSatisfy(\.isFinite), reference.allSatisfy(\.isFinite) else {
        throw CocoaError(.coderInvalidValue)
    }
    var squareError = 0.0, squareReference = 0.0, maximumError = 0.0
    for (value, expected) in zip(actual, reference) {
        let difference = Double(value) - Double(expected)
        squareError += difference * difference
        squareReference += Double(expected) * Double(expected)
        maximumError = max(maximumError, abs(difference))
    }
    guard squareReference > 0 else { throw CocoaError(.coderInvalidValue) }
    return ["relativeRMSE": sqrt(squareError / squareReference), "maximumAbsoluteError": maximumError]
}

@main
struct WalavideoAudioSeparationCheck {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    static func run() async throws {
        if (3...4).contains(CommandLine.arguments.count), CommandLine.arguments[1] == "pipeline" {
            try await checkPipeline(root: URL(fileURLWithPath: CommandLine.arguments[2]),
                                    implementation: CommandLine.arguments.count == 4 ? CommandLine.arguments[3] : "coreai")
            return
        }
        if (3...4).contains(CommandLine.arguments.count), CommandLine.arguments[1] == "component" {
            try await checkComponent(root: URL(fileURLWithPath: CommandLine.arguments[2]),
                                     compute: CommandLine.arguments.count == 4 ? CommandLine.arguments[3] : "gpu")
            return
        }
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: root.appending(path: "walavideo-manifest.json")))
        let clock = ContinuousClock()
        let loadStart = clock.now
        let model = try await AIModel(contentsOf: root.appending(path: manifest.asset),
                                      options: SpecializationOptions(preferredComputeUnitKind: .gpu))
        guard let function = try model.loadFunction(named: "main") else { throw CocoaError(.fileReadCorruptFile) }
        let loadSeconds = seconds(loadStart.duration(to: clock.now))
        var arrays: [String: NDArray] = [:]
        var source: [String: [Float]] = [:]
        for input in manifest.inputs {
            let data = try readFloats(root.appending(path: input.file))
            guard data.count == input.shape.reduce(1, *) else { throw CocoaError(.fileReadCorruptFile) }
            source[input.name] = data
            arrays[input.name] = try makeArray(function, name: input.name, shape: input.shape, data: data)
        }
        func run(_ inputs: [String: NDArray]) async throws -> [Float] {
            var output = try await function.run(inputs: inputs)
            guard let velocity = output.remove("velocity")?.ndArray else { throw CocoaError(.coderInvalidValue) }
            return try values(velocity)
        }
        let start = clock.now
        let single = try await run(arrays)
        let firstRunSeconds = seconds(start.duration(to: clock.now))
        let singleMetrics = try metrics(single, reference: readFloats(root.appending(path: manifest.reference)))
        guard let initial = source["noisy_audio"],
              let noisyInput = manifest.inputs.first(where: { $0.name == "noisy_audio" }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard manifest.steps > 0 else { throw CocoaError(.coderInvalidValue) }
        let dt = 1 / Float(manifest.steps)
        var state = initial
        let trajectoryStart = clock.now
        for index in 0..<manifest.steps {
            arrays["noisy_audio"] = try makeArray(function, name: "noisy_audio", shape: noisyInput.shape, data: state)
            arrays["time"] = try makeArray(function, name: "time", shape: [1], data: [Float(index) * dt])
            let first = try await run(arrays)
            let midpoint = zip(state, first).map { $0 + $1 * (dt * 0.5) }
            arrays["noisy_audio"] = try makeArray(function, name: "noisy_audio", shape: noisyInput.shape, data: midpoint)
            arrays["time"] = try makeArray(function, name: "time", shape: [1], data: [(Float(index) + 0.5) * dt])
            let second = try await run(arrays)
            state = zip(state, second).map { $0 + $1 * dt }
        }
        let trajectorySeconds = seconds(trajectoryStart.duration(to: clock.now))
        let trajectoryMetrics = try metrics(state, reference: readFloats(root.appending(path: manifest.trajectoryReference)))
        try state.withUnsafeBufferPointer { try Data(buffer: $0).write(to: root.appending(path: "walavideo-swift-trajectory.f32")) }
        let record: [String: Any] = ["trained": manifest.trained, "sourceRevision": manifest.sourceRevision,
            "singleStep": singleMetrics, "trajectory": trajectoryMetrics,
            "loadSeconds": loadSeconds, "firstRunSeconds": firstRunSeconds,
            "trajectorySeconds": trajectorySeconds, "steps": manifest.steps,
            "runtime": "Apple Core AI, GPU preferred, Swift",
            "timingIncludesTensorCopies": true]
        let result = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
        try result.write(to: root.appending(path: "walavideo-swift-metrics.json"))
        print(String(decoding: result, as: UTF8.self))
        guard let stepError = singleMetrics["relativeRMSE"], let trajectoryError = trajectoryMetrics["relativeRMSE"],
              stepError < 0.0001, trajectoryError < 0.0001 else { throw CocoaError(.coderInvalidValue) }
    }

    static func makeArray(_ function: InferenceFunction, name: String, shape: [Int], data: [Float]) throws -> NDArray {
        guard case .ndArray(let descriptor) = function.descriptor.inputDescriptor(of: name) else {
            throw CocoaError(.coderInvalidValue)
        }
        var array = NDArray(descriptor: descriptor.resolvingDynamicDimensions(shape))
        try assignFloats(data, to: &array)
        return array
    }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
