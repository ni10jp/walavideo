import CoreImage
import Foundation

enum GlowKernel {
    static let source: Result<CIKernel, Error> = Result {
        guard let url = Bundle.main.url(forResource: "walavideoGlow", withExtension: "ci.metallib")
        else { throw CocoaError(.fileReadNoSuchFile) }
        return try CIKernel(functionName: "walavideoGlowSource", fromMetalLibraryData: Data(contentsOf: url))
    }
}
