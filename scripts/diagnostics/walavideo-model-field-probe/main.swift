import Foundation
import FoundationModels

@Generable struct WalavideoFullSettings {
    @Guide(description: "amountMapStrength") var amountMapStrength: Double
    @Guide(description: "timeShiftSeconds") var timeShiftSeconds: Double
    @Guide(description: "startOffset") var startOffset: Double
    @Guide(description: "pointPairStrength") var pointPairStrength: Double
    @Guide(description: "convergenceX") var convergenceX: Double
    @Guide(description: "convergenceY") var convergenceY: Double
    @Guide(description: "mergeTarget") var mergeTarget: Double
    @Guide(description: "cornerRetention") var cornerRetention: Double
    @Guide(description: "smoothness") var smoothness: Double
    @Guide(description: "areaPreservation") var areaPreservation: Double
    @Guide(description: "patternUniformity") var patternUniformity: Double
    @Guide(description: "fixedStrength") var fixedStrength: Double
    @Guide(description: "minimumRegion") var minimumRegion: Double
    @Guide(description: "tolerance") var tolerance: Double
    @Guide(description: "pointSpacing") var pointSpacing: Double
    @Guide(description: "gridSpacing") var gridSpacing: Double
    @Guide(description: "extractionResolution") var extractionResolution: Double
    @Guide(description: "amount") var amount: Double
    @Guide(description: "x") var x: Double
    @Guide(description: "y") var y: Double
    @Guide(description: "scalePercent") var scalePercent: Double
    @Guide(description: "aspect") var aspect: Double
    @Guide(description: "rotationDegrees") var rotationDegrees: Double
    @Guide(description: "referenceSeconds") var referenceSeconds: Double
    @Guide(description: "timeOffsetSeconds") var timeOffsetSeconds: Double
    @Guide(description: "speedPercent") var speedPercent: Double
    @Guide(description: "threshold") var threshold: Double
    @Guide(description: "outlineBlur") var outlineBlur: Double
    @Guide(description: "invertsAmountMap") var invertsAmountMap: Bool
    @Guide(description: "allowsTopologyChanges") var allowsTopologyChanges: Bool
    @Guide(description: "reversesDirection") var reversesDirection: Bool
    @Guide(description: "suppressesSelfIntersection") var suppressesSelfIntersection: Bool
    @Guide(description: "followsTargetTime") var followsTargetTime: Bool
    @Guide(description: "deformsPattern") var deformsPattern: Bool
}
@Generable struct WalavideoPartialSettings {
    @Guide(description: "amount") var amount: Double
    @Guide(description: "smoothness") var smoothness: Double
}

let prompt = "Add a contour morph effect to a shape layer. Make the morph strong (amount 0.8) and smooth (smoothness 0.6)."
let runs = 10

func summary(_ label: String, _ times: [Double], _ failures: [String], _ values: [[String: String]]) {
    print("== \(label): success \(times.count)/\(runs), failures \(failures.count)")
    if !times.isEmpty { print(String(format: "   seconds avg %.1f min %.1f max %.1f", times.reduce(0,+)/Double(times.count), times.min()!, times.max()!)) }
    for f in Set(failures) { print("   failure:", f.prefix(160)) }
    guard values.count > 1 else { return }
    var varied = 0
    var lines: [String] = []
    for key in values[0].keys.sorted() {
        let set = Set(values.map { $0[key] ?? "" })
        if set.count > 1 { varied += 1 }
        if key != "amount" && key != "smoothness" { lines.append("\(key): \(set.count) distinct") }
    }
    print("   fields that differ between runs: \(varied) of \(values[0].count)")
    print("   (unmentioned fields) " + lines.prefix(12).joined(separator: "; "))
}

func run<T: Generable>(_ type: T.Type, _ label: String) async {
    var times: [Double] = [], failures: [String] = [], values: [[String: String]] = []
    for _ in 0..<runs {
        let session = LanguageModelSession()
        let start = Date()
        do {
            let r = try await session.respond(to: prompt, generating: type)
            times.append(Date().timeIntervalSince(start))
            var dict: [String: String] = [:]
            for child in Mirror(reflecting: r.content).children { if let l = child.label { dict[l] = "\(child.value)" } }
            values.append(dict)
        } catch { failures.append("\(error)") }
    }
    summary(label, times, failures, values)
}

print("fields in full set: \(34)")
var dump: [[String: String]] = []
for _ in 0..<5 {
    let session = LanguageModelSession()
    if let r = try? await session.respond(to: prompt, generating: WalavideoFullSettings.self) {
        var dict: [String: String] = [:]
        for child in Mirror(reflecting: r.content).children { if let l = child.label { dict[l] = "\(child.value)" } }
        dump.append(dict)
    }
}
let data = try JSONSerialization.data(withJSONObject: dump)
FileManager.default.createFile(atPath: "walavideo-model-values.json", contents: data)
