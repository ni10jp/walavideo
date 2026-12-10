import Foundation
import Darwin
import WalavideoCore

@main struct WalavideoConvolutionPerformance {
    private struct Record: Decodable { let routing: ImpulseResponseRouting }
    static func main() throws {
        let root = URL(filePath: CommandLine.arguments[1])
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: root.appending(path: "Asset.json")))
        let samples = try ImpulseResponseFile.read(url: root.appending(path: "response.caf"), routing: record.routing)
        let preparationStart = Date.now
        let response = try samples.prepare()
        let processor = PartitionedConvolver(response: response)
        let preparationSeconds = Date.now.timeIntervalSince(preparationStart)
        let inputs = (0..<response.inputCount).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: response.blockSize) }
        let outputs = (0..<response.outputCount).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: response.blockSize) }
        defer { for pointer in inputs + outputs { pointer.deallocate() } }
        for pointer in inputs + outputs { pointer.initialize(repeating: 0, count: response.blockSize) }
        inputs[0][0] = 1
        let sources = inputs.map { UnsafePointer($0) }
        var durations: [Double] = []
        durations.reserveCapacity(4096)
        sources.withUnsafeBufferPointer { source in
            outputs.withUnsafeBufferPointer { destination in
                for block in 0..<4096 {
                    if block == 1 { inputs[0][0] = 0 }
                    let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    processor.process(input: source, output: destination)
                    durations.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1_000_000)
                }
            }
        }
        durations.sort()
        print("IR \(response.frameCount) frames, \(response.inputCount)x\(response.outputCount), block \(response.blockSize)")
        print("preparation \(preparationSeconds) s; mean \(durations.reduce(0,+) / Double(durations.count)) ms; p99 \(durations[Int(Double(durations.count-1)*0.99)]) ms; max \(durations.last!) ms; deadline \(Double(response.blockSize)/48) ms")
    }
}
