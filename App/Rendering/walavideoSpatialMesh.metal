#include <metal_stdlib>
using namespace metal;

struct WarpMeshVertex { float2 position; float2 source; };
struct WarpMeshRegions { float4 input; float4 output; };
struct WarpMeshRasterVertex { float4 position [[position]]; float2 source; float2 original; };
vertex WarpMeshRasterVertex walavideoWarpMeshVertex(uint id [[vertex_id]],
                                                    device const WarpMeshVertex *vertices [[buffer(0)]],
                                                    constant WarpMeshRegions& regions [[buffer(1)]]) {
    WarpMeshVertex v = vertices[id];
    float2 local = (v.position - regions.output.xy) / regions.output.zw;
    WarpMeshRasterVertex result;
    result.position = float4(local * 2.0f - 1.0f, 0.0f, 1.0f);
    result.source = float2(v.source.x - regions.input.x, regions.input.y + regions.input.w - v.source.y);
    result.original = v.source;
    return result;
}

struct WarpMeshGrid { float4 bounds; uint2 cells; };
float2 walavideoWarpMeshPosition(float2 point, device const float2 *positions, constant WarpMeshGrid& grid) {
    float2 coordinate = (point - grid.bounds.xy) / grid.bounds.zw * float2(grid.cells);
    int2 cell = clamp(int2(floor(coordinate)), int2(0), int2(grid.cells) - 1);
    float2 fraction = coordinate - float2(cell);
    uint stride = grid.cells.x + 1;
    uint index = uint(cell.y) * stride + uint(cell.x);
    float2 a = positions[index], b = positions[index + 1];
    float2 c = positions[index + stride], d = positions[index + stride + 1];
    if (fraction.x >= fraction.y) return a + fraction.x * (b - a) + fraction.y * (d - b);
    return a + fraction.x * (d - c) + fraction.y * (c - a);
}
fragment float4 walavideoWarpMeshOffset(WarpMeshRasterVertex in [[stage_in]],
                                       texture2d<float> image [[texture(0)]],
                                       device const float2 *positions [[buffer(0)]],
                                       constant WarpMeshGrid& grid [[buffer(1)]],
                                       constant float4x4& plane [[buffer(2)]],
                                       constant float4x4& inversePlane [[buffer(3)]]) {
    constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_zero);
    float4 value = image.sample(s, in.source);
    if (value.a <= 0.0f) return float4(0);
    float3 local = (inversePlane * float4(value.rgb / value.a, 0)).xyz;
    float2 origin = walavideoWarpMeshPosition(in.original, positions, grid);
    float2 moved = walavideoWarpMeshPosition(in.original + local.xy, positions, grid);
    float3 transformed = (plane * float4(moved - origin, local.z, 0)).xyz;
    return float4(transformed * value.a, value.a);
}
fragment float4 walavideoWarpMeshFragment(WarpMeshRasterVertex in [[stage_in]], texture2d<float> image [[texture(0)]]) {
    constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_zero);
    return image.sample(s, in.source);
}

struct SpatialParameters {
    float4x4 plane, placement, view;
    float4 domain;
    float2 canvas;
    uint2 grid;
    float nearDistance;
};
struct SpatialVertex {
    float4 position [[position]];
    float2 image;
    float2 texture;
    float distance;
};
vertex SpatialVertex walavideoSpatialVertex(uint id [[vertex_id]], constant SpatialParameters& p [[buffer(0)]],
                                           texture2d<float> offsets [[texture(0)]]) {
    const uint2 corners[6] = {uint2(0,0),uint2(1,0),uint2(0,1),uint2(1,0),uint2(1,1),uint2(0,1)};
    uint cell = id / 6;
    uint2 ij = uint2(cell % p.grid.x,cell / p.grid.x) + corners[id % 6];
    float2 uv = float2(ij) / float2(p.grid);
    float2 q = p.domain.xy + uv * p.domain.zw;
    constexpr sampler s(coord::pixel,filter::linear,address::clamp_to_zero);
    float2 position = uv * p.domain.zw;
    float2 edge = clamp(position, float2(0.5f), p.domain.zw - 0.5f);
    float3 delta = offsets.sample(s, edge).rgb;
    if (any(position != edge)) {
        float2 inward = clamp(edge - sign(position - edge), float2(0.5f), p.domain.zw - 0.5f);
        float2 span = inward - edge;
        float2 factor = (position - edge) / select(float2(1), span, span != 0);
        float3 x = offsets.sample(s, float2(inward.x, edge.y)).rgb;
        float3 y = offsets.sample(s, float2(edge.x, inward.y)).rgb;
        float3 xy = offsets.sample(s, inward).rgb;
        delta = mix(mix(delta, x, factor.x), mix(y, xy, factor.x), factor.y);
    }
    float4 world = p.placement * (p.plane * float4(q,0,1) + float4(delta,0));
    float4 screen = p.view * world;
    // z/w approaches one with distance, with the near plane at zero.
    float nearValue = max(p.nearDistance, 0.00001f);
    SpatialVertex out;
    out.position = float4(2*screen.x/p.canvas.x-screen.w, 2*screen.y/p.canvas.y-screen.w,
                          screen.w-nearValue, screen.w);
    out.distance = screen.z;
    out.image = q; out.texture = uv*p.domain.zw;
    return out;
}
struct SpatialFragment { float4 color [[color(0)]]; float depth [[depth(any)]]; };
fragment SpatialFragment walavideoSpatialFragment(SpatialVertex in [[stage_in]], texture2d<float> coverage [[texture(0)]]) {
    constexpr sampler s(coord::pixel,filter::linear,address::clamp_to_zero);
    if (coverage.sample(s,in.texture).a <= 0) discard_fragment();
    SpatialFragment out;
    out.color = float4(in.image,in.distance,1);
    out.depth = in.distance/(in.distance+1024.0f);
    return out;
}

struct SpatialOrderedContribution {
    float4 mapping [[color(0)]];
    uint primitive [[color(1)]];
    float4 facing [[color(2)]];
};
fragment SpatialOrderedContribution walavideoSpatialOrdered(SpatialVertex in [[stage_in]],
    uint primitive [[primitive_id]], bool front [[front_facing]],
    float4 current [[color(0), raster_order_group(0)]],
    uint currentPrimitive [[color(1), raster_order_group(0)]],
    float4 currentFacing [[color(2), raster_order_group(0)]],
    texture2d<float> coverage [[texture(0)]], texture2d<float, access::read> previous [[texture(1)]],
    texture2d<uint, access::read> previousPrimitive [[texture(2)]],
    device atomic_uint *found [[buffer(0)]], constant uint& initial [[buffer(1)]]) {
    constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_zero);
    if (!isfinite(in.distance) || in.distance <= 0 || coverage.sample(s, in.texture).a <= 0) discard_fragment();
    uint2 point = uint2(in.position.xy);
    if (initial == 0) {
        float4 prior = previous.read(point);
        uint priorPrimitive = previousPrimitive.read(point).r;
        if (prior.a <= 0 || in.distance < prior.b || (in.distance == prior.b && primitive <= priorPrimitive)) discard_fragment();
    }
    atomic_store_explicit(found, 1u, memory_order_relaxed);
    SpatialOrderedContribution out;
    if (current.a == 0 || in.distance < current.b || (in.distance == current.b && primitive < currentPrimitive)) {
        out.mapping = float4(in.image, in.distance, 1);
        out.primitive = primitive;
        out.facing = float4(front ? 1.0f : 0.0f, 0, 0, 1);
    } else {
        out.mapping = current;
        out.primitive = currentPrimitive;
        out.facing = currentFacing;
    }
    return out;
}
