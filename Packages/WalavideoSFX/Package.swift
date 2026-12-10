// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WalavideoSFX",
    platforms: [.macOS("27.0")],
    products: [.library(name: "WalavideoSFX", targets: ["WalavideoSFX"])],
    targets: [
        .target(name: "WalavideoSFX")
    ]
)
