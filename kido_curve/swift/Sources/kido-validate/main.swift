// fixtures/expected.json に対して Swift 実装の出力を検証する。
// 実行: swift run kido-validate [path-to-expected.json]
// 既定パスは ../fixtures/expected.json(パッケージルート = kido_curve/swift から実行)。

import Foundation
import KidoCurve

let args = CommandLine.arguments
let path = args.count > 1 ? args[1] : "../fixtures/expected.json"

guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
      let cases = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
    FileHandle.standardError.write("cannot read fixtures at \(path)\n".data(using: .utf8)!)
    exit(2)
}

func num(_ any: Any?) -> Double? {
    if let n = any as? NSNumber { return n.doubleValue }
    return nil
}

func parseParam(_ any: Any?) -> KidoParam {
    if let arr = any as? [Any] {
        return .perVertex(arr.compactMap { num($0) })
    }
    if let n = num(any) { return .uniform(n) }
    return .uniform(0)
}

var maxDevAll = 0.0
var failures = 0
var totalCmds = 0
let tol = 1e-6   // グラフィクス用途の合格ライン。1e-9 との差は下で報告する。
var maxDevOver9 = 0.0

for c in cases {
    let name = c["name"] as? String ?? "?"
    guard let input = c["input"] as? [String: Any],
          let ptsRaw = input["points"] as? [[Any]] else { continue }
    let points = ptsRaw.map { p in [num(p[0]) ?? 0, num(p[1]) ?? 0] }
    let closed = (input["closed"] as? NSNumber)?.boolValue ?? true
    let radius = parseParam(input["radius"])
    let smoothing = input["smoothing"] != nil ? parseParam(input["smoothing"]) : KidoParam.uniform(0.6)
    let tension = num(input["tension"]) ?? 0.25
    let resolution = Int(num(input["resolution"]) ?? 10)
    let mode: KidoMode = (input["mode"] as? String) == "flow" ? .flow : .contain

    let res = kidoCurve(points: points, closed: closed, radius: radius, smoothing: smoothing,
                        tension: tension, resolution: resolution, mode: mode)

    guard let expCmds = c["commands"] as? [[String: Any]] else { continue }
    var caseDev = 0.0
    if expCmds.count != res.commands.count {
        print(String(format: "  ✗ %@: command count %d != expected %d", name, res.commands.count, expCmds.count))
        failures += 1
        continue
    }
    for (i, ec) in expCmds.enumerated() {
        let got = res.commands[i]
        let type = ec["type"] as? String ?? ""
        func cmp(_ key: String, _ v: Double) {
            if let e = num(ec[key]) { caseDev = max(caseDev, abs(e - v)) }
        }
        switch got {
        case .move(let x, let y): if type != "M" { caseDev = .infinity }; cmp("x", x); cmp("y", y)
        case .line(let x, let y): if type != "L" { caseDev = .infinity }; cmp("x", x); cmp("y", y)
        case .cubic(let x1, let y1, let x2, let y2, let x, let y):
            if type != "C" { caseDev = .infinity }
            cmp("x1", x1); cmp("y1", y1); cmp("x2", x2); cmp("y2", y2); cmp("x", x); cmp("y", y)
        case .close: if type != "Z" { caseDev = .infinity }
        }
    }
    totalCmds += expCmds.count

    // corner f / rhoEff
    if let ef = c["cornerF"] as? [Any] {
        for (i, v) in ef.enumerated() where i < res.corners.count {
            if let e = num(v) { caseDev = max(caseDev, abs(e - res.corners[i].f)) }
        }
    }
    if let er = c["cornerRhoEff"] as? [Any] {
        for (i, v) in er.enumerated() where i < res.corners.count {
            let got = res.corners[i].rhoEff
            if v is NSNull {
                if got.isFinite { caseDev = .infinity }
            } else if let e = num(v) {
                caseDev = max(caseDev, abs(e - got))
            }
        }
    }

    maxDevAll = max(maxDevAll, caseDev)
    if caseDev > 1e-9 { maxDevOver9 = max(maxDevOver9, caseDev) }
    let mark = caseDev <= tol ? "✓" : "✗"
    if caseDev > tol { failures += 1 }
    print(String(format: "  %@ %-20@  maxΔ=%.3e", mark, name as NSString, caseDev))
}

print(String(format: "\n%d cases, %d commands. overall maxΔ=%.3e (tol=%.0e)", cases.count, totalCmds, maxDevAll, tol))
if maxDevOver9 > 0 {
    print(String(format: "note: max deviation exceeding 1e-9 = %.3e (JS/Python/Dart agree to 1e-9; Swift uses Darwin libm)", maxDevOver9))
} else {
    print("all cases agree to 1e-9.")
}
exit(failures == 0 ? 0 : 1)
