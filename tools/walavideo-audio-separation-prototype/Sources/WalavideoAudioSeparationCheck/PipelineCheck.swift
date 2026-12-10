import AVFoundation
import CoreAI
import CoreML
import Darwin
import Foundation

struct PipelineFixture: Decodable {
    struct Tensor: Decodable { let file: String; let shape: [Int] }
    let sampleRate: Int
    let sampleCount: Int
    let description: String
    let input: Tensor
    let tokenIDs: Tensor
    let textMask: Tensor
    let noise: Tensor
    let message: Tensor
    let encodedReference: Tensor
    let textReference: Tensor
    let latentReference: Tensor
    let waveReference: Tensor
}

@MainActor
final class PipelineModel {
    enum Backend {
        case coreAI(AIModel, InferenceFunction)
        case coreML(MLModel)
    }
    let backend: Backend
    let manifest: ComponentManifest

    init(root: URL) async throws {
        manifest = try JSONDecoder().decode(ComponentManifest.self,
            from: Data(contentsOf: root.appending(path: "walavideo-component.json")))
        switch manifest.backend {
        case "coreai":
            let model = try await AIModel(contentsOf: root.appending(path: manifest.asset),
                                         options: SpecializationOptions(preferredComputeUnitKind: .gpu))
            guard let function = try model.loadFunction(named: "main") else { throw CocoaError(.fileReadCorruptFile) }
            backend = .coreAI(model, function)
        case "coreml":
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuAndGPU
            let compiled = try await MLModel.compileModel(at: root.appending(path: manifest.asset))
            backend = .coreML(try MLModel(contentsOf: compiled, configuration: configuration))
        default: throw CocoaError(.coderInvalidValue)
        }
    }

    func run(_ floats: [String: [Float]], integers: [String: [Int32]] = [:]) async throws -> [Float] {
        switch backend {
        case .coreML(let model):
            var inputs: [String: Any] = [:]
            for input in manifest.inputs {
                let type: MLMultiArrayDataType
                switch input.dtype {
                case "float32": type = .float32
                case "int32": type = .int32
                default: throw CocoaError(.coderInvalidValue)
                }
                let array = try MLMultiArray(shape: input.shape.map(NSNumber.init), dataType: type)
                switch input.dtype {
                case "float32":
                    guard let data = floats[input.name], data.count == array.count else { throw CocoaError(.coderInvalidValue) }
                    try data.withUnsafeBytes { bytes in
                        guard let address = bytes.baseAddress else { throw CocoaError(.coderInvalidValue) }
                        array.dataPointer.copyMemory(from: address, byteCount: bytes.count)
                    }
                case "int32":
                    guard let data = integers[input.name], data.count == array.count else { throw CocoaError(.coderInvalidValue) }
                    try data.withUnsafeBytes { bytes in
                        guard let address = bytes.baseAddress else { throw CocoaError(.coderInvalidValue) }
                        array.dataPointer.copyMemory(from: address, byteCount: bytes.count)
                    }
                default: throw CocoaError(.coderInvalidValue)
                }
                inputs[input.name] = array
            }
            // Use the synchronous API for sequential inference, as in the
            // component benchmark; the model stays on this actor.
            let prediction: () throws -> any MLFeatureProvider = {
                try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
            }
            let output = try prediction()
            guard let array = output.featureValue(for: manifest.outputName)?.multiArrayValue,
                  array.count == manifest.outputShape.reduce(1, *) else { throw CocoaError(.coderInvalidValue) }
            return try values(array)
        case .coreAI(_, let function):
            var inputs: [String: NDArray] = [:]
            for input in manifest.inputs {
                guard case .ndArray(let descriptor) = function.descriptor.inputDescriptor(of: input.name) else {
                    throw CocoaError(.coderInvalidValue)
                }
                var array = NDArray(descriptor: descriptor.resolvingDynamicDimensions(input.shape))
                let count = input.shape.reduce(1, *)
                switch input.dtype {
                case "float32":
                    guard let data = floats[input.name], data.count == count else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    try assignFloats(data, to: &array)
                case "int32":
                    guard let data = integers[input.name], data.count == count, array.scalarType == .int32 else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    array.mutableView(as: Int32.self).withUnsafeMutablePointer { pointer, shape, strides in
                        offsets(shape: shape, strides: strides) { index, offset in pointer[offset] = data[index] }
                    }
                default: throw CocoaError(.coderInvalidValue)
                }
                inputs[input.name] = array
            }
            var outputs = try await function.run(inputs: inputs)
            guard let output = outputs.remove(manifest.outputName)?.ndArray,
                  output.shape == manifest.outputShape else { throw CocoaError(.coderInvalidValue) }
            return try values(output)
        }
    }
}

func readIntegers(_ url: URL) throws -> [Int32] {
    let data = try Data(contentsOf: url)
    guard data.count.isMultiple(of: 4) else { throw CocoaError(.fileReadCorruptFile) }
    return data.withUnsafeBytes { bytes in
        (0..<(data.count / 4)).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Int32.self) }
    }
}

func writeWave(_ samples: [Float], sampleRate: Int, to url: URL) throws {
    guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
          let channel = buffer.floatChannelData else { throw CocoaError(.coderInvalidValue) }
    buffer.frameLength = buffer.frameCapacity
    samples.withUnsafeBufferPointer { source in
        if let address = source.baseAddress { channel[0].update(from: address, count: source.count) }
    }
    let file = try AVAudioFile(forWriting: url, settings: format.settings,
                              commonFormat: .pcmFormatFloat32, interleaved: false)
    try file.write(from: buffer)
}

@MainActor
func checkPipeline(root: URL, implementation: String) async throws {
    let fixtureRoot = root.appending(path: "walavideo-pipeline")
    let fixture = try JSONDecoder().decode(PipelineFixture.self,
        from: Data(contentsOf: fixtureRoot.appending(path: "walavideo-pipeline-fixture.json")))
    func floats(_ tensor: PipelineFixture.Tensor) throws -> [Float] {
        let data = try readFloats(fixtureRoot.appending(path: tensor.file))
        guard data.count == tensor.shape.reduce(1, *) else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }
    let clock = ContinuousClock()
    let loadStart = clock.now
    let encoder = try await PipelineModel(root: root.appending(path: "walavideo-encoder-10s"))
    let textModel = try await PipelineModel(root: root.appending(path: "walavideo-t5-coreai"))
    let stepRoot: String
    switch implementation {
    case "coreai": stepRoot = "walavideo-step-trained"
    case "hybrid": stepRoot = "walavideo-step-coreml"
    case "coreai-fp16": stepRoot = "walavideo-step-coreai-fp16"
    case "hybrid-fp16": stepRoot = "walavideo-step-coreml-fp16"
    default: throw CocoaError(.coderInvalidValue)
    }
    let step = try await PipelineModel(root: root.appending(path: stepRoot))
    let decoder = try await PipelineModel(root: root.appending(path: "walavideo-decoder-10s"))
    let loadSeconds = WalavideoAudioSeparationCheck.seconds(loadStart.duration(to: clock.now))
    let ids = try readIntegers(fixtureRoot.appending(path: fixture.tokenIDs.file))
    let textMask = try readIntegers(fixtureRoot.appending(path: fixture.textMask.file)).map(Float.init)
    let input = try floats(fixture.input)
    let message = try floats(fixture.message)
    let noise = try floats(fixture.noise)
    func run() async throws -> (encoded: [Float], text: [Float], latent: [Float], wave: [Float]) {
        let encoded = try await encoder.run(["audio": input])
        let text = try await textModel.run(["mask": textMask], integers: ["token_ids": ids])
        let frames = fixture.encodedReference.shape[2]
        let channels = fixture.encodedReference.shape[1]
        var features = [Float](repeating: 0, count: frames * channels * 2)
        for frame in 0..<frames {
            for channel in 0..<(channels * 2) {
                features[frame * channels * 2 + channel] = encoded[(channel % channels) * frames + frame]
            }
        }
        var state = noise
        var feeds: [String: [Float]] = ["audio_features": features, "text_features": text,
                                      "text_mask": textMask, "audio_pad_mask": [Float](repeating: 1, count: frames)]
        for index in 0..<16 {
            feeds["noisy_audio"] = state
            feeds["time"] = [Float(index) / 16]
            let first = try await step.run(feeds)
            feeds["noisy_audio"] = zip(state, first).map { $0 + $1 / 32 }
            feeds["time"] = [(Float(index) + 0.5) / 16]
            let second = try await step.run(feeds)
            state = zip(state, second).map { $0 + $1 / 16 }
        }
        var latent = [Float](repeating: 0, count: state.count)
        for frame in 0..<frames {
            for channel in 0..<(channels * 2) {
                latent[channel * frames + frame] = state[frame * channels * 2 + channel]
            }
        }
        let wave = try await decoder.run(["latent": latent, "message": message])
        return (encoded, text, latent, wave)
    }
    let firstStart = clock.now
    var result = try await run()
    let firstSeconds = WalavideoAudioSeparationCheck.seconds(firstStart.duration(to: clock.now))
    var timings: [Double] = []
    for _ in 0..<3 {
        let started = clock.now
        result = try await run()
        timings.append(WalavideoAudioSeparationCheck.seconds(started.duration(to: clock.now)))
    }
    timings.sort()
    let (encoded, text, latent, wave) = result
    let errors = try ["encoder": metrics(encoded, reference: floats(fixture.encodedReference)),
                      "text": metrics(text, reference: floats(fixture.textReference)),
                      "latent": metrics(latent, reference: floats(fixture.latentReference)),
                      "wave": metrics(wave, reference: floats(fixture.waveReference))]
    guard wave.count == fixture.sampleCount * 2 else { throw CocoaError(.coderInvalidValue) }
    try writeWave(Array(wave[..<fixture.sampleCount]), sampleRate: fixture.sampleRate,
                  to: fixtureRoot.appending(path: "walavideo-target-\(implementation)-swift.wav"))
    try writeWave(Array(wave[fixture.sampleCount...]), sampleRate: fixture.sampleRate,
                  to: fixtureRoot.appending(path: "walavideo-residual-\(implementation)-swift.wav"))
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw CocoaError(.coderInvalidValue) }
    let record: [String: Any] = ["loadSeconds": loadSeconds, "firstSeconds": firstSeconds, "steadyMedianSeconds": timings[1], "steadySeconds": timings, "errors": errors,
        "sampleCount": fixture.sampleCount, "sampleRate": fixture.sampleRate,
        "processPeakResidentBytes": usage.ru_maxrss, "timingIncludesTensorCopiesAndOutputReadback": true,
        "tokenization": "Fixture tokens, not native tokenization", "runtime": "Native Swift", "implementation": implementation,
        "input": "Apple speech synthesis and synthetic harmonic background"]
    let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: fixtureRoot.appending(path: "walavideo-pipeline-\(implementation)-metrics.json"))
    print(String(decoding: data, as: UTF8.self))
    guard errors.values.allSatisfy({ ($0["relativeRMSE"] ?? .infinity) < 0.0001 }) else {
        throw CocoaError(.coderInvalidValue)
    }
}
