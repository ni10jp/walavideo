#include <metal_stdlib>
using namespace metal;
struct WalavideoContourGridParameters {
    float2 origin;
    float2 step;
    uint count;
    float exponent;
    float range;
    float padding;
};
kernel void walavideoContourGrid(device const float4 *positions [[buffer(0)]],
                               device const float2 *offsets [[buffer(1)]],
                               constant WalavideoContourGridParameters &parameters [[buffer(2)]],
                               texture2d<float, access::write> output [[texture(0)]],
                               uint2 index [[thread_position_in_grid]]) {
    if (index.x >= output.get_width() || index.y >= output.get_height()) return;
    float2 p=parameters.origin+float2(index)*parameters.step;
    float2 sum=float2(0);float total=0;
    for(uint i=0;i<parameters.count;++i) {
        float2 delta=p-positions[i].xy;
        float weight=positions[i].z*pow(max(0.0001f,dot(delta,delta)),-parameters.exponent);
        sum+=offsets[i]*weight;total+=weight;
    }
    float2 displacement=total>0 ? sum/total : float2(0);
    output.write(float4(displacement/(2.0f*parameters.range)+0.5f,0.5f,1.0f),index);
}
