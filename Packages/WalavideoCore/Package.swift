// swift-tools-version: 6.0
import PackageDescription

// WalavideoCore: walavideo のコアデータモデル。UI 非依存(CLI で `swift test` 可能)。
// 表示名 Walavi とは別。内部識別子は walavideo → docs/manifest/naming.md
let package = Package(
    name: "WalavideoCore",
    defaultLocalization: "ja",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "WalavideoCore", targets: ["WalavideoCore"]),
    ],
    dependencies: [
        // 点ごとの角丸の計算。リポジトリ直下の `kido_curve/` を使う。
        .package(path: "../../kido_curve/swift"),
    ],
    targets: [
        .target(name: "WalavideoCore", dependencies: [.product(name: "KidoCurve", package: "swift")], exclude: ["Resources"], plugins: ["CompileStringCatalog"]),
        .plugin(name: "CompileStringCatalog", capability: .buildTool())
    ]
)
