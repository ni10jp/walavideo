import AVFoundation
import Accelerate
import Darwin
import Foundation
import WalavideoCore

private struct WalavideoBenchmarkAudioSource: AudioPCMSource {
    let body: (Int64, AVAudioPCMBuffer, isolated (any Actor)?) async throws -> Void
    func read(frame: Int64, into buffer: AVAudioPCMBuffer,
              isolation: isolated (any Actor)?) async throws -> Void {
        try await body(frame, buffer, isolation)
    }
}

extension AudioRenderPlan.Operation {
    static func source(layout: SpatialAudioLayout,
                       read: @escaping (Int64, AVAudioPCMBuffer, isolated (any Actor)?) async throws -> Void) -> Self {
        .source(layout: layout, reader: WalavideoBenchmarkAudioSource(body: read))
    }
}

/// Build optimized, linking WalavideoCore.o and the App/Audio implementations.
@main struct WalavideoAudioRenderPerformance {
    private struct Record: Decodable { let routing: ImpulseResponseRouting }
    private static func matrixBenchmark() throws {
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_HOA_ACN_SN3D | 16)!
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256)!
        let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256)!
        for channel in 0..<16 { input.floatChannelData![channel].initialize(repeating: Float(channel + 1), count: 256) }
        let identity = (0..<16).map { row in (0..<16).map { row == $0 ? 1.0 : 0.0 } }
        let matrix = try PreparedAudioMatrix(identity)
        let coefficients = identity.flatMap { $0.map(Float.init) }
        let source = input.floatChannelData!, destination = output.floatChannelData!
        let dense = {
            for row in 0..<16 {
                var gain = coefficients[row * 16]
                vDSP_vsmul(source[0], 1, &gain, destination[row], 1, 256)
                for column in 1..<16 {
                    gain = coefficients[row * 16 + column]
                    vDSP_vsma(source[column], 1, &gain, destination[row], 1, destination[row], 1, 256)
                }
            }
        }
        let sparse = { matrix.process(input: source, output: destination, frameCount: 256) }
        for _ in 0..<1000 { dense(); sparse() }
        for (name, operation) in [("Previous dense identity", dense), ("Prepared sparse identity", sparse)] {
            let before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            for _ in 0..<50000 { operation() }
            let micros = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - before) / 1000 / 50000
            print("\(name): \(micros) us per 16ch/256-frame block; sample \(destination[15][255])")
        }
    }
    static func main() async throws {
        if CommandLine.arguments[1] == "--matrix" { try matrixBenchmark(); return }
        let root = URL(filePath: CommandLine.arguments[1])
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: root.appending(path: "Asset.json")))
        let samples = try ImpulseResponseFile.read(url: root.appending(path: "response.caf"), routing: record.routing)
        let start = ContinuousClock.now
        let kernel = try samples.prepare()
        // D and E follow from the declared routing, as in the product.
        let response = SpatialAudioResponse(kernel: kernel, input: record.routing.input, output: record.routing.output)
        let source = AudioRenderPlan.Operation.source(layout: .ambisonics(order: 3)) { frame, buffer, _ in
            for channel in 0..<16 {
                for index in 0..<256 {
                    buffer.floatChannelData![channel][index] = Float(sin(Double(frame + Int64(index)) * 0.03)) * 0.05
                }
            }
        }
        let stages = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 1
        precondition(stages > 0)
        var operation = AudioRenderPlan.Operation.volume(
            input: .mix(layout: .ambisonics(order: 3), children: [source,source]),
            gain: { _, values in values.update(repeating: 0.5) })
        let constant: (Float) -> AudioRenderPlan.Control = { value in { _, values in values.update(repeating: value) } }
        for _ in 0..<stages {
            operation = .spatial(input: operation, stage: .init(
                response: response, amountPercent: constant(75), delaySeconds: constant(0),
                spreadDegrees: constant(60), azimuthDegrees: constant(40), elevationDegrees: constant(17),
                rollDegrees: constant(11)))
        }
        let plan = try AudioRenderPlan(.decodeField(input: operation, output: .binaural, offline: true))
        print("preparation \(start.duration(to: .now)); IR \(kernel.frameCount) frames; voices 2; stages \(stages); HOA order 3; block 256")
        for _ in 0..<256 { _ = try await plan.render() }
        var times = [Double](repeating: 0, count: 4096)
        var checksum = 0.0
        for index in times.indices {
            let before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let output = try await plan.render()
            times[index] = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - before) / 1_000_000
            checksum += Double(output.floatChannelData![0][0])
        }
        times.sort()
        print("mean \(times.reduce(0,+)/Double(times.count)) ms; p99 \(times[Int(Double(times.count-1)*0.99)]) ms; max \(times.last!) ms; deadline \(256.0/48) ms; checksum \(checksum)")
    }
}
