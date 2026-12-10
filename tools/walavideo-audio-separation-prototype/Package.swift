// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "WalavideoAudioSeparationPrototype",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "walavideo-audio-separation-check", targets: ["WalavideoAudioSeparationCheck"])],
    targets: [.executableTarget(name: "WalavideoAudioSeparationCheck")]
)
