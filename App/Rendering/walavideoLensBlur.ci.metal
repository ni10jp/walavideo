#include <metal_stdlib>
#include <CoreImage/CoreImage.h>
using namespace metal;
extern "C" { namespace coreimage {
// RG is the vector from the nearest point of the origin, B its distance, A is one.
float4 walavideoBlurPoint(float2 center, destination dest) {
    float2 v=dest.coord()-center;
    return float4(v,length(v),1);
}
float4 walavideoBlurLine(sampler segments,int count,destination dest) {
    float2 p=dest.coord(), delta=float2(INFINITY);
    float best=INFINITY;
    for(int i=0;i<count;++i) {
        float4 line=segments.sample(segments.transform(float2(float(i)+0.5f,0.5f)));
        float2 v=line.zw-line.xy;
        float n=dot(v,v);
        float2 q=line.xy+v*(n>0 ? clamp(dot(p-line.xy,v)/n,0.0f,1.0f):0.0f);
        float2 d=p-q;
        if(dot(d,d)<best) {best=dot(d,d);delta=d;}
    }
    return float4(delta,sqrt(best),1);
}
float walavideoBlurDistance(sampler fine,sampler coarse,float2 p,float reach,float scale) {
    float near=fine.sample(fine.transform(p)).r*min(reach,1000.0f);
    float far=coarse.sample(coarse.transform(p*scale)).r*reach;
    return max(0.0f,mix(near,far,smoothstep(800.0f,950.0f,abs(near)))-0.5f);
}
float4 walavideoBlurArea(sampler fine,sampler coarse,float reach,float scale,destination dest) {
    float2 p=dest.coord();
    float d=walavideoBlurDistance(fine,coarse,p,reach,scale);
    float2 g=float2(walavideoBlurDistance(fine,coarse,p+float2(1,0),reach,scale)-walavideoBlurDistance(fine,coarse,p-float2(1,0),reach,scale),
                    walavideoBlurDistance(fine,coarse,p+float2(0,1),reach,scale)-walavideoBlurDistance(fine,coarse,p-float2(0,1),reach,scale));
    // At equidistant boundaries the nearest direction is not unique; choose a descending axis.
    if(d>0 && dot(g,g)<0.000001f) {
        float best=d;
        for(int i=0;i<4;++i) {
            float2 axis=i==0 ? float2(1,0):i==1 ? float2(-1,0):i==2 ? float2(0,1):float2(0,-1);
            float a=walavideoBlurDistance(fine,coarse,p+axis,reach,scale);
            if(a<best) {best=a;g=-axis;}
        }
    }
    float n=length(g);
    return float4(n>0 ? g*d/n : float2(0),d,1);
}
float4 walavideoLensBlur(sampler image,sampler field,sampler curve,
                        sampler aperture,sampler directions,float radius,float amount,int flow,int proportional,
                        float2 direction,int distribution,float span,float start,int usesDirection,destination dest) {
    float2 p=dest.coord();
    float4 origin=field.sample(field.transform(p));
    float gain=1;
    if(distribution!=0) {
        float t=span>0 ? clamp((origin.b-start)/span,0.0f,1.0f) : (origin.b>start ? 1.0f:0.0f);
        gain=distribution==2 && origin.b<=start ? 0.0f :
            clamp(curve.sample(curve.transform(float2(0.5f+t*1024.0f,0.5f))).r,0.0f,1.0f);
    }
    float2 motion=float2(0);
    if(flow==1) motion=direction*amount;
    else if(flow==2) motion=proportional!=0 ? origin.rg*amount/100.0f : (origin.b>0 ? origin.rg/origin.b*amount:float2(0));
    if(usesDirection!=0 && flow!=0) {
        float4 field=directions.sample(directions.transform(p));
        float2 v=(2*field.rg-field.a)*float2(1,-1);
    v/=max(1.0f,length(v));
        float c=direction.x,s=direction.y;
        float length=flow==2 && proportional!=0 ? origin.b*amount/100.0f:amount;
        motion=float2(c*v.x-s*v.y,s*v.x+c*v.y)*length;
    }
    motion*=gain; radius*=gain;
    float4 color=float4(0);
    const int count=64;
    for(int i=0;i<count;++i) {
        float3 a=aperture.sample(aperture.transform(float2(float(i)+0.5f,0.5f))).rgb;
        color+=image.sample(image.transform(p+a.xy*radius+motion*a.z));
    }
    return color/float(count);
}
} }
