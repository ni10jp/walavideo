import CoreImage
import Foundation

enum LuminanceKeyKernel {
    static let mask: Result<CIKernel, Error> = Result {
        guard let url = Bundle.main.url(forResource: "walavideoLuminanceKey", withExtension: "ci.metallib")
        else { throw CocoaError(.fileReadNoSuchFile) }
        return try CIKernel(functionName: "walavideoLuminanceKeyMask", fromMetalLibraryData: Data(contentsOf: url))
    }
}
