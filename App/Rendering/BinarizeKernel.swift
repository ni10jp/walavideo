import CoreImage

/// Evaluates the current pixel only, with no frame history or object identity.
enum BinarizeKernel {
    static let binarize: CIKernel = {
        do {
            let kernels = try CIKernel.kernels(withMetalString: """
                #include <metal_stdlib>
                #include <CoreImage/CoreImage.h>
                using namespace metal;
                extern "C" { namespace coreimage {
                float4 walavideoBinarize(sample_t image, sample_t bright, sample_t dark,
                    float threshold, int basis) [[ stitchable ]] {
                    // Transparent input has no colour to classify; retain any unpainted foreground.
                    if (image.a <= 0.0f) return image;
                    float3 rgb = image.rgb / image.a;
                    float value = basis == 0 ? dot(rgb, float3(0.2289746f, 0.6917385f, 0.0792869f))
                                              : rgb[basis - 1];
                    return (value >= threshold ? bright : dark) * image.a;
                }
                } }
                """)
            guard let kernel = kernels.first(where: { $0.name == "walavideoBinarize" }) else {
                preconditionFailure("Missing built-in binarize kernel.")
            }
            return kernel
        } catch {
            preconditionFailure("Built-in binarize kernel must compile: \(error)")
        }
    }()
}
