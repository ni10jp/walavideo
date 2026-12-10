#include <metal_stdlib>
#include <CoreImage/CoreImage.h>
using namespace metal;
extern "C" { namespace coreimage {
float4 walavideoLuminanceKeyMask(sample_t image, float reference, float range, int mode) {
    // No color exists for an unpainted foreground; retain its coverage.
    if (image.a <= 0.0f) return float4(1.0f);
    float3 rgb = image.rgb / image.a;
    float luminance = dot(rgb, float3(0.2289746f, 0.6917385f, 0.0792869f));
    float distance = luminance - reference;
    float keep;
    if (mode == 0 || mode == 1) {
        float direction = mode == 0 ? distance : -distance;
        keep = range > 0.0f ? clamp(0.5f + direction / range, 0.0f, 1.0f)
                            : float(direction >= 0.0f);
    } else {
        float d = abs(distance);
        keep = (mode == 2 || mode == 4) && range > 0.0f
             ? clamp(1.0f - d / range, 0.0f, 1.0f)
             : float(d <= range);
        if (mode == 4 || mode == 5) keep = 1.0f - keep;
    }
    return float4(keep);
}
} }
