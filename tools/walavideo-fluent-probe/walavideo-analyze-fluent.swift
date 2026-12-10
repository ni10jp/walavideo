import CoreGraphics
import Foundation
import ImageIO

// Reads only the probe's test captures. No screenshot of the user's desktop is needed.
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
var rows: [[String: Any]] = []
for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    where file.pathExtension == "png" && file.lastPathComponent.hasPrefix("walavideo-fluent-") {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let data = try bytes.withUnsafeMutableBytes { memory -> [String: Any] in
        guard let context = CGContext(data: memory.baseAddress, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.fileReadCorruptFile) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let center = CGRect(x: width / 2 - 32, y: height / 2 - 32, width: 64, height: 64)
        var means = [Double](repeating: 0, count: 3)
        for y in Int(center.minY)..<Int(center.maxY) {
            for x in Int(center.minX)..<Int(center.maxX) {
                for c in 0..<3 { means[c] += Double(memory[(y * width + x) * 4 + c]) / (255 * center.width * center.height) }
            }
        }
        let profile = (0..<width).map { x in
            (0..<3).map { c in
                ((height / 2 - 16)..<(height / 2 + 16)).reduce(0.0) { sum, y in
                    sum + Double(memory[(y * width + x) * 4 + c]) / (255 * 32)
                }
            }
        }
        return ["file": file.lastPathComponent, "mean": means, "profile": profile]
    }
    rows.append(data)
}
let json = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
try json.write(to: directory.appendingPathComponent("walavideo-fluent-analysis.json"))
for row in rows.sorted(by: { ($0["file"] as! String) < ($1["file"] as! String) }) {
    print(row["file"]!, row["mean"]!)
}
