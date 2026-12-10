#include <metal_stdlib>
#include <CoreImage/CoreImage.h>

using namespace metal;

extern "C" { namespace coreimage {

float4 walavideoChromaticAberration(sampler image, float3 red, float3 green,
                                  float3 blue, destination dest) {
    float2 p = dest.coord();
    float4 original = image.sample(image.transform(p));
    float4 r = image.sample(image.transform(p * red.x + red.yz));
    float4 g = image.sample(image.transform(p * green.x + green.yz));
    float4 b = image.sample(image.transform(p * blue.x + blue.yz));
    float3 color = float3(r.a > 0 ? r.r / r.a : 0,
                          g.a > 0 ? g.g / g.a : 0,
                          b.a > 0 ? b.b / b.a : 0);
    return float4(color * original.a, original.a);
}

} }
