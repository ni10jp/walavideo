// swift-tools-version: 6.0
import PackageDescription

// WalavideoUI: 本体(walavideo)と別アプリ(walavideoTachieSettings)が共有する画面の部品。
// データモデルと論理は WalavideoCore に置く。表示名 Walavi とは別。内部識別子は walavideo → docs/manifest/naming.md
let package = Package(
    name: "WalavideoUI",
    defaultLocalization: "ja",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "WalavideoUI", targets: ["WalavideoUI"]),
    ],
    dependencies: [
        .package(path: "../WalavideoCore"),
    ],
    targets: [
        .target(name: "WalavideoUI", dependencies: ["WalavideoCore"])
    ]
)
