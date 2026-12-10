import CoreImage

/// Both operations evaluate the current pixel, with no frame history or object identity.
enum ChromaKeyKernel {
    static let mask = kernel(named: "walavideoChromaKeyMask")
    static let suppressSpill = kernel(named: "walavideoSuppressSpill")

    private static func kernel(named name: String) -> CIKernel {
        guard let kernel = kernels.first(where: { $0.name == name }) else {
            preconditionFailure("Missing built-in chroma kernel: \(name)")
        }
        return kernel
    }

    private static let kernels: [CIKernel] = {
        do { return try CIKernel.kernels(withMetalString: """
            #include <metal_stdlib>
            #include <CoreImage/CoreImage.h>
            using namespace metal;
            extern "C" { namespace coreimage {
            // Hue and saturation use nonnegative working-space RGB; output RGB is never clipped.
            float2 walavideoHueSaturation(float3 rgb) {
                rgb = max(rgb, float3(0.0f));
                float hi = max(rgb.r, max(rgb.g, rgb.b));
                float lo = min(rgb.r, min(rgb.g, rgb.b));
                float chroma = hi - lo;
                if (chroma == 0.0f) return float2(0.0f);
                float hue;
                if (hi == rgb.r) hue = (rgb.g - rgb.b) / chroma;
                else if (hi == rgb.g) hue = 2.0f + (rgb.b - rgb.r) / chroma;
                else hue = 4.0f + (rgb.r - rgb.g) / chroma;
                return float2(fract(hue / 6.0f + 1.0f), chroma / hi);
            }

            float4 walavideoChromaKeyMask(sample_t image, sample_t key,
                float hueTolerance, float saturationTolerance, float softness) [[ stitchable ]] {
                // Transparent input has no colour to classify; retain any unpainted foreground.
                if (image.a == 0.0f) return float4(1.0f);
                float2 hs = walavideoHueSaturation(image.rgb / image.a);
                float2 target = walavideoHueSaturation(key.rgb);
                // Hue is undefined for neutral colours, which are outside a chroma key.
                if (hs.y == 0.0f || target.y == 0.0f) return float4(1.0f);
                float hueDistance = abs(hs.x - target.x);
                hueDistance = 2.0f * min(hueDistance, 1.0f - hueDistance);
                float margin = max(hueDistance - hueTolerance,
                    abs(hs.y - target.y) - saturationTolerance);
                // smoothstep requires distinct edges. Zero softness is the exact hard threshold.
                float keep = softness > 0.0f ? smoothstep(0.0f, softness, margin)
                                             : float(margin > 0.0f);
                return float4(keep);
            }

            float4 walavideoSuppressSpill(sample_t image, sample_t gray,
                sample_t key, sample_t keyGray, float strength) [[ stitchable ]] {
                float3 direction = key.rgb - keyGray.rgb;
                float lengthSquared = dot(direction, direction);
                // A neutral selected colour has no chromatic component to remove.
                if (lengthSquared == 0.0f) return image;
                float amount = max(dot(image.rgb - gray.rgb, direction) / lengthSquared, 0.0f);
                return float4(image.rgb - direction * (amount * strength), image.a);
            }
            }}
            """) }
        catch { preconditionFailure("Invalid built-in chroma kernels: \(error)") }
    }()
}
