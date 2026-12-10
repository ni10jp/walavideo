// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KidoCurve",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "KidoCurve", targets: ["KidoCurve"]),
    ],
    targets: [
        .target(name: "KidoCurve"),
        .executableTarget(name: "kido-validate", dependencies: ["KidoCurve"])
    ]
)
