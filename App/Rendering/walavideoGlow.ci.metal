#include <metal_stdlib>
#include <CoreImage/CoreImage.h>
using namespace metal;
extern "C" { namespace coreimage {
float4 walavideoGlowSource(sample_t image, sample_t tint, float threshold, float strength) {
    if (image.a <= 0.0f) return float4(0.0f);
    float3 rgb = image.rgb / image.a;
    float luminance = dot(max(rgb, float3(0.0f)), float3(0.2289746f, 0.6917385f, 0.0792869f));
    float selected = threshold <= 0.0f ? 1.0f : float(luminance >= threshold);
    float amount = selected * strength;
    return float4(image.rgb * tint.rgb * amount, min(image.a * tint.a * amount, 1.0f));
}
} }
