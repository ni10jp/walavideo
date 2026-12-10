import Foundation
import PackagePlugin

/// SwiftPM does not compile xcstrings by itself. Use the same Apple compiler as Xcode.
/// Only build products are generated; there is no custom localization code at runtime.
@main
struct CompileStringCatalog: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        guard let swiftTarget = target as? SwiftSourceModuleTarget else { return [] }
        let catalog = swiftTarget.directoryURL
            .appendingPathComponent("Resources/Localizable.xcstrings")
        let output = context.pluginWorkDirectoryURL.appendingPathComponent("Localization")
        if FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.removeItem(at: output)
        }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return [.prebuildCommand(
            displayName: "Compile String Catalog with Apple's xcstringstool",
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["xcstringstool", "compile", catalog.path, "--output-directory", output.path],
            outputFilesDirectory: output
        )]
    }
}
