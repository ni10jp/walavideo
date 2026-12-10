import CoreAI
import CoreML
import Darwin
import Foundation

struct ComponentManifest: Decodable {
    struct Input: Decodable {
        let name: String
        let shape: [Int]
        let dtype: String
        let file: String
    }
    let asset: String
    let backend: String
    let component: String
    let inputs: [Input]
    let outputName: String
    let outputShape: [Int]
    let reference: String
}

func values(_ array: MLMultiArray) throws -> [Float] {
    switch array.dataType {
    case .float32: return MLShapedArray<Float>(array).scalars
    case .float16: return MLShapedArray<Float16>(array).scalars.map(Float.init)
    default: throw CocoaError(.coderInvalidValue)
    }
}

@MainActor
func checkComponent(root: URL, compute: String) async throws {
    let manifest = try JSONDecoder().decode(ComponentManifest.self,
        from: Data(contentsOf: root.appending(path: "walavideo-component.json")))
    let clock = ContinuousClock()
    let loadStart = clock.now
    let run: () async throws -> [Float]
    if manifest.backend == "coreai" {
        let kind: ComputeUnitKind
        switch compute {
        case "gpu": kind = .gpu
        case "neural": kind = .neuralEngine
        default: throw CocoaError(.coderInvalidValue)
        }
        let model = try await AIModel(contentsOf: root.appending(path: manifest.asset),
                                      options: SpecializationOptions(preferredComputeUnitKind: kind))
        guard let function = try model.loadFunction(named: "main") else { throw CocoaError(.fileReadCorruptFile) }
        var inputs: [String: NDArray] = [:]
        for input in manifest.inputs {
            guard case .ndArray(let descriptor) = function.descriptor.inputDescriptor(of: input.name) else {
                throw CocoaError(.coderInvalidValue)
            }
            var array = NDArray(descriptor: descriptor.resolvingDynamicDimensions(input.shape))
            let data = try Data(contentsOf: root.appending(path: input.file))
            guard data.count == input.shape.reduce(1, *) * 4 else { throw CocoaError(.fileReadCorruptFile) }
            switch input.dtype {
            case "float32":
                let floats = data.withUnsafeBytes { bytes in
                    (0..<(data.count / 4)).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
                }
                try assignFloats(floats, to: &array)
            case "int32":
                guard array.scalarType == .int32 else { throw CocoaError(.coderInvalidValue) }
                array.mutableView(as: Int32.self).withUnsafeMutablePointer { pointer, shape, strides in
                    data.withUnsafeBytes { bytes in
                        offsets(shape: shape, strides: strides) { index, offset in
                            pointer[offset] = bytes.loadUnaligned(fromByteOffset: index * 4, as: Int32.self)
                        }
                    }
                }
            default: throw CocoaError(.coderInvalidValue)
            }
            inputs[input.name] = array
        }
        run = {
            // Keep the model alive for the lifetime of its inference function.
            _ = model
            var outputs = try await function.run(inputs: inputs)
            guard let output = outputs.remove(manifest.outputName)?.ndArray else { throw CocoaError(.coderInvalidValue) }
            return try values(output)
        }
    } else if manifest.backend == "coreml" {
        let configuration = MLModelConfiguration()
        switch compute {
        case "gpu": configuration.computeUnits = .cpuAndGPU
        case "all": configuration.computeUnits = .all
        case "neural": configuration.computeUnits = .cpuAndNeuralEngine
        case "cpu": configuration.computeUnits = .cpuOnly
        default: throw CocoaError(.coderInvalidValue)
        }
        let compiled = try await MLModel.compileModel(at: root.appending(path: manifest.asset))
        let model = try MLModel(contentsOf: compiled, configuration: configuration)
        var inputs: [String: Any] = [:]
        for input in manifest.inputs {
            let type: MLMultiArrayDataType
            switch input.dtype {
            case "float32": type = .float32
            case "int32": type = .int32
            default: throw CocoaError(.coderInvalidValue)
            }
            let array = try MLMultiArray(shape: input.shape.map(NSNumber.init), dataType: type)
            let data = try Data(contentsOf: root.appending(path: input.file))
            guard data.count == array.count * 4 else { throw CocoaError(.fileReadCorruptFile) }
            data.copyBytes(to: UnsafeMutableRawBufferPointer(start: array.dataPointer, count: data.count))
            inputs[input.name] = array
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: inputs)
        run = {
            let result = try model.prediction(from: provider)
            guard let output = result.featureValue(for: manifest.outputName)?.multiArrayValue else { throw CocoaError(.coderInvalidValue) }
            return try values(output)
        }
    } else {
        throw CocoaError(.coderInvalidValue)
    }
    let loadSeconds = WalavideoAudioSeparationCheck.seconds(loadStart.duration(to: clock.now))
    let firstStart = clock.now
    let output = try await run()
    let firstSeconds = WalavideoAudioSeparationCheck.seconds(firstStart.duration(to: clock.now))
    let error = try metrics(output, reference: readFloats(root.appending(path: manifest.reference)))
    guard output.count == manifest.outputShape.reduce(1, *) else { throw CocoaError(.coderInvalidValue) }
    try output.withUnsafeBufferPointer {
        try Data(buffer: $0).write(to: root.appending(path: "walavideo-\(compute)-output.f32"))
    }
    var timings: [Double] = []
    for _ in 0..<5 {
        let started = clock.now
        _ = try await run()
        timings.append(WalavideoAudioSeparationCheck.seconds(started.duration(to: clock.now)))
    }
    timings.sort()
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw CocoaError(.coderInvalidValue) }
    let record: [String: Any] = ["backend": manifest.backend, "computePreference": compute,
        "component": manifest.component, "loadSeconds": loadSeconds, "firstSeconds": firstSeconds,
        "steadyMedianSeconds": timings[2], "steadySeconds": timings, "error": error,
        "processPeakResidentBytes": usage.ru_maxrss, "timingIncludesOutputReadback": true,
        "outputCount": output.count, "runtime": "Native Swift"]
    let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: root.appending(path: "walavideo-\(compute)-metrics.json"))
    print(String(decoding: data, as: UTF8.self))
    guard let relative = error["relativeRMSE"], relative < 0.0001 else { throw CocoaError(.coderInvalidValue) }
}
