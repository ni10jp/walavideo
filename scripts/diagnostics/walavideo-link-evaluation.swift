// Release-only synthetic benchmark. Arguments: object count, plain|linked, iteration count.
import Foundation
import WalavideoCore

let count = Int(CommandLine.arguments[1])!
let linked = CommandLine.arguments[2] == "linked"
let iterations = Int(CommandLine.arguments[3])!
let source = Object(kind: .shape, startFrame: 0, durationFrame: 120,
                  shape: ShapeSpec(width: 321), videoEffects: [.fill(), .position()])
let objects = (0..<count).map { _ in
    Object(kind: .shape, startFrame: 0, durationFrame: 120,
         shape: ShapeSpec(width: 123), videoEffects: [.fill(), .position()])
}
let key = AnimatedProperty.shapeWidth.rawValue
let graph = SpaceGraph(links: linked ? objects.map {
    GraphLink(source: GraphPort(owner: source.id, key: key),
              destination: GraphPort(owner: $0.id, key: key))
} : [])
let space = Space(name: "benchmark", timeline: Timeline(layers: ([source] + objects).map { Layer(objects: [$0]) }), graph: graph)
let project = Project(settings: VideoSettings(frameRate: 30), spaces: [space], rootSpaceID: space.id)
var checksum = 0.0
func run() -> Double {
    let evaluator = SpaceGraphEvaluator(project: project, spaceID: space.id, time: 1)
    return objects.reduce(0) { $0 + evaluator.object($1).shape!.width }
}
checksum += run()
let start = DispatchTime.now().uptimeNanoseconds
for _ in 0..<iterations { checksum += run() }
let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 / Double(iterations)
precondition(checksum == Double(count) * (linked ? 321 : 123) * Double(iterations + 1))
print("count=\(count) linked=\(linked) iterations=\(iterations) ms=\(milliseconds) checksum=\(checksum)")
