import Foundation
import WalavideoCore

/// Offline resource preparation, not part of application launch or playback.
@main
struct WalavideoBuildImpulseResponses {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileWriteInvalidFileName) }
        let directory = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for preset in BuiltinImpulseResponse.allCases {
            try autoreleasepool {
                let recipe = preset.recipe
                let start = Date.now
                let samples = try ImpulseResponseGenerator.generate(recipe)
                let destination = directory.appending(path: preset.id.uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                let file = destination.appending(path: "response.caf")
                try ImpulseResponseFile.write(samples, to: file)
                let restored = try ImpulseResponseFile.read(url: file, routing: samples.routing)
                guard restored.responses == samples.responses else { throw CocoaError(.fileReadCorruptFile) }
                let metadata = ImpulseResponseAsset(id: preset.id, name: preset.rawValue,
                    createdAt: Date(timeIntervalSince1970: 0), routing: samples.routing, recipe: recipe)
                try JSONEncoder().encode(metadata).write(to: destination.appending(path: "Asset.json"), options: .atomic)
                let peak = samples.responses.lazy.flatMap { $0 }.map { abs($0) }.max() ?? 0
                let window = 4800
                let w = samples.responses[0]
                let energies = stride(from: 0, to: w.count, by: window).map { start in
                    (start..<min(start + window, w.count)).reduce(0.0) { $0 + Double(w[$1]) * Double(w[$1]) }
                }
                let tailDecibels = 10 * log10(energies.last! / energies.max()!)
                let line = "\(preset.rawValue): \(samples.responses.count) paths, \(w.count) frames, peak \(peak), last/peak 100ms energy \(tailDecibels) dB, round-trip exact, \(Date.now.timeIntervalSince(start)) s\n"
                try FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
            }
        }
    }
}
