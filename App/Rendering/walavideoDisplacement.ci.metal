#include <metal_stdlib>
#include <CoreImage/CoreImage.h>

using namespace metal;

// The caller has normalized the premultiplied numerical map before filtering.
// Transparent pixels naturally give zero; no alpha division is necessary.
static inline float2 walavideoMapVector(float4 value) {
    return 2.0f * value.rg - value.a;
}

extern "C" { namespace coreimage {

static float2 walavideoVectorField(sampler points, int count, int columns, float2 p, float maximum) {
    float2 result = float2(0);
    for (int i = 0; i < count; ++i) {
        float2 location = float2(float((i % columns) * 2), float(i / columns));
        float4 a = points.sample(points.transform(location + float2(0.5f, 0.5f)));
        float4 b = points.sample(points.transform(location + float2(1.5f, 0.5f)));
        float2 d = p - a.xy;
        float radius = max(1.0f, b.y);
        result += radius / (dot(d, d) + radius * radius) *
            (a.z * d + b.x * float2(-d.y, d.x));
    }
    float magnitude = length(result);
    float limit = max(0.0f, maximum);
    return magnitude > limit && magnitude > 0.0f ? result * (limit / magnitude) : result;
}

static float2 walavideoVectorFieldTrace(sampler points, int count, int columns, float2 p, float duration,
                                         float maximum, int iterations) {
    float step = duration / float(iterations);
    for (int i = 0; i < iterations; ++i) {
        float2 v = walavideoVectorField(points, count, columns, p, maximum);
        p += step * walavideoVectorField(points, count, columns, p + v * (step * 0.5f), maximum);
    }
    return p;
}

float4 walavideoVectorFieldWarp(sampler image, sampler points, int count, int columns, float amount,
                                float maximum, int iterations, float4 bounds, destination dest) {
    float2 p = walavideoVectorFieldTrace(points, count, columns, dest.coord(), -amount, maximum, iterations);
    if (any(p < bounds.xy) || any(p >= bounds.xy + bounds.zw)) return float4(0);
    p = clamp(p, bounds.xy + 0.5f, bounds.xy + bounds.zw - 0.5f);
    return image.sample(image.transform(p));
}

// Offset images store the displacement multiplied by their alpha.
float4 walavideoVectorFieldWarpOffset(sampler image, sampler points, int count, int columns, float amount,
                                      float maximum, int iterations, float4 bounds, float4 px, float4 py, float4 pz,
                                      float4 ix, float4 iy, float4 iz, destination dest) {
    float2 q = walavideoVectorFieldTrace(points, count, columns, dest.coord(), -amount, maximum, iterations);
    if (any(q < bounds.xy) || any(q >= bounds.xy + bounds.zw)) return float4(0);
    float2 samplePoint = clamp(q, bounds.xy + 0.5f, bounds.xy + bounds.zw - 0.5f);
    float4 value = image.sample(image.transform(samplePoint));
    if (value.a <= 0.0f) return float4(0);
    float4 vector = float4(value.rgb / value.a, 0);
    float3 local = float3(dot(ix, vector), dot(iy, vector), dot(iz, vector));
    float2 mapped = walavideoVectorFieldTrace(points, count, columns, q + local.xy,
                                               amount, maximum, iterations);
    float2 origin = walavideoVectorFieldTrace(points, count, columns, q, amount, maximum, iterations);
    float4 transformed = float4(mapped - origin, local.z, 0);
    return float4(float3(dot(px, transformed), dot(py, transformed), dot(pz, transformed)) * value.a, value.a);
}

float4 walavideoDisplacementTranslation(sampler image, sampler map,
                                      float2 amount, destination dest) {
    float2 p = dest.coord();
    float2 v0 = walavideoMapVector(map.sample(map.transform(p)));
    float2 v1 = walavideoMapVector(map.sample(map.transform(p + float2(1, 0))));
    float2 v2 = walavideoMapVector(map.sample(map.transform(p + float2(0, -1))));
    float2 v3 = walavideoMapVector(map.sample(map.transform(p + float2(1, -1))));
    float2 low = min(min(v0, v1), min(v2, v3));
    float2 high = max(max(v0, v1), max(v2, v3));
    float2 q = p + amount * (low + high) * 0.5f;
    float2 radius = abs(amount * (high - low) * 0.5f);
    int2 count = int2(min(float2(16), floor(radius + 0.5f) + 1.0f));
    float4 total = float4(0);
    for (int y = 0; y < count.y; ++y) {
        for (int x = 0; x < count.x; ++x) {
            float2 offset = 2.0f * radius * ((float2(x, y) + 0.5f) / float2(count) - 0.5f);
            total += image.sample(image.transform(q + offset));
        }
    }
    return total / float(count.x * count.y);
}

// Coefficients are supplied by the method's time-independent inverse mapping.
// This routine does not choose a source type, fit a map, or alter item bounds.
float4 walavideoDisplacementScale(sampler image, sampler map,
                                float2 coefficients, float2 center, destination dest) {
    float2 p = dest.coord();
    float2 vector = walavideoMapVector(map.sample(map.transform(p)));
    float2 q = center + (p - center) * (1.0f - coefficients * vector);
    return image.sample(image.transform(q));
}

float4 walavideoDisplacementRotation(sampler image, sampler map,
                                   float radians, float2 center, destination dest) {
    float2 p = dest.coord();
    float angle = radians * walavideoMapVector(map.sample(map.transform(p))).x;
    float c = cos(angle);
    float s = sin(angle);
    float2 offset = p - center;
    float2 q = center + float2(c * offset.x - s * offset.y,
                              s * offset.x + c * offset.y);
    return image.sample(image.transform(q));
}

} }
