#include <metal_stdlib>
#include <CoreImage/CoreImage.h>
using namespace metal;
extern "C" { namespace coreimage {
float4 walavideoNumericalMapRange(sample_t value) {
    float4 bounded=float4(clamp(value.rgb,float3(0),float3(value.a)),value.a);
    half4 rounded=half4(bounded);
    ushort4 bits=as_type<ushort4>(rounded);
    bits-=ushort4(float4(rounded)>bounded);
    return float4(as_type<half4>(bits));
}
float4 walavideoVectorMapBlur(sampler image,sampler directions,float radius,float angle,destination dest) {
    float2 p=dest.coord();
    float4 map=directions.sample(directions.transform(p));
    float2 v=(2*map.rg-map.a)*float2(1,-1);
    v/=max(1.0f,length(v));
    float c=cos(angle),s=sin(angle);
    v=float2(c*v.x-s*v.y,s*v.x+c*v.y);
    if(dot(v,v)<0.000001f) return image.sample(image.transform(p));
    float4 total=float4(0);
    for(int i=0;i<32;++i) total+=image.sample(image.transform(p+v*radius*(2*(float(i)+0.5f)/32-1)));
    return total/32;
}
} }
