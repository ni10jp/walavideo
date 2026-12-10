// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "WalavideoAudioSeparation",
    platforms: [.macOS("27.0")],
    products: [.library(name: "WalavideoAudioSeparation", targets: ["WalavideoAudioSeparation"])],
    targets: [
        .target(name: "WalavideoAudioSeparation", resources: [.copy("AudioSep-LICENSE.txt")])
    ]
)
