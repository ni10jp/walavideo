#include <metal_stdlib>
#include <CoreImage/CoreImage.h>
using namespace metal;
extern "C" { namespace coreimage {
float walavideoContourLuma(float4 c) {
    return dot(clamp(c.rgb,float3(0),float3(c.a)),float3(0.2126f,0.7152f,0.0722f));
}
float4 walavideoContourAmount(sampler amountMap, sampler timeMap, sampler distribution, sampler progress,
                            float amount, float strength, int hasMap, int inverted, int delayed, float progressWidth, destination dest) {
    float2 p=dest.coord();
    if(delayed!=0) {
        float t=walavideoContourLuma(timeMap.sample(timeMap.transform(p)));
        amount=progress.sample(progress.transform(float2(0.5f+t*(progressWidth-1.0f),0.5f))).r;
    }
    if(hasMap!=0) {
        float value=walavideoContourLuma(amountMap.sample(amountMap.transform(p)));
        if(inverted!=0) value=1.0f-value;
        float shaped=distribution.sample(distribution.transform(float2(0.5f+value*4096.0f,0.5f))).r;
        amount*=1.0f+(shaped-1.0f)*strength;
    }
    return float4(amount,0,0,1);
}
float4 walavideoContourDistanceRanges(sampler fine,sampler coarse,float scale,float coarseScale,
                                     float fineRange,float reach,int hasCoarse,destination dest) {
    float2 p=dest.coord();
    float distance=fine.sample(fine.transform(p*scale)).r*fineRange;
    if(hasCoarse!=0) {
        float blend=smoothstep(fineRange*0.8f,fineRange*0.95f,abs(distance));
        distance=mix(distance,coarse.sample(coarse.transform(p*coarseScale)).r*reach,blend);
    }
    return float4(distance/(2.0f*reach)+0.5f,0.5f,0.5f,1.0f);
}
float4 walavideoContourGrowth(sample_t coverage,sample_t source,sample_t amount,int selection) {
    float region=source.a<0.5f && amount.r!=0.0f ? 1.0f:0.0f;
    float value=selection==0 ? region : region*coverage.a;
    return float4(value);
}
float4 walavideoContourCoverage(sample_t image,float threshold) {
    return float4(clamp(image.a-threshold+0.5f,0.0f,1.0f));
}
float4 walavideoContourMask(sample_t image, float threshold) {
    float value = image.a >= threshold ? 1.0f : 0.0f;
    return float4(value, value, value, 1.0f);
}
float walavideoContourDistance(sampler field, float2 p, float reach, float halfPixel, float2 fieldOrigin) {
    float value = (field.sample(field.transform(p-fieldOrigin)).r-0.5f)*2.0f*reach;
    return value - sign(value) * min(halfPixel, abs(value));
}
float2 walavideoContourNormal(sampler field, float2 p, float reach, float halfPixel, float2 fieldOrigin) {
    float2 g = float2(
        walavideoContourDistance(field,p+float2(1,0),reach,halfPixel,fieldOrigin)-walavideoContourDistance(field,p-float2(1,0),reach,halfPixel,fieldOrigin),
        walavideoContourDistance(field,p+float2(0,1),reach,halfPixel,fieldOrigin)-walavideoContourDistance(field,p-float2(0,1),reach,halfPixel,fieldOrigin));
    float n=length(g);
    if(n>0.00001f) return g/n;
    // At a medial axis the central gradient can cancel. Find a descending direction.
    float center=walavideoContourDistance(field,p,reach,halfPixel,fieldOrigin);
    for(int k=0;k<5;++k) {
        float step=float(1<<k), best=center;
        float2 direction=float2(0);
        for(int axis=0;axis<4;++axis) {
            float2 v=axis==0 ? float2(step,0) : axis==1 ? float2(-step,0) : axis==2 ? float2(0,step):float2(0,-step);
            float value=walavideoContourDistance(field,p+v,reach,halfPixel,fieldOrigin);
            if(value<best) { best=value;direction=-v/step; }
        }
        if(best<center) return direction;
    }
    return float2(0);
}
float walavideoContourCubic(float x) {
    x=abs(x);
    return x<1.0f ? (1.5f*x-2.5f)*x*x+1.0f : x<2.0f ? ((-0.5f*x+2.5f)*x-4.0f)*x+2.0f : 0.0f;
}
float4 walavideoContourSample(sampler image,float2 p,int interpolation) {
    if(interpolation==0) return image.sample(image.transform(floor(p)+0.5f));
    if(interpolation==1) return image.sample(image.transform(p));
    float2 origin=floor(p-0.5f)+0.5f;
    float4 value=float4(0);
    for(int y=-1;y<=2;++y) for(int x=-1;x<=2;++x) {
        float2 q=origin+float2(x,y);
        value+=image.sample(image.transform(q))*walavideoContourCubic(p.x-q.x)*walavideoContourCubic(p.y-q.y);
    }
    float alpha=clamp(value.a,0.0f,1.0f);
    if(value.a>0.0f) value.rgb*=alpha/value.a;
    else value.rgb=float3(0);
    return float4(value.rgb,alpha);
}
float4 walavideoContourMorph(sampler image, sampler sourceField, sampler targetField,
                            sampler colorField, sampler targetMask, sampler sourceHoles, sampler contourMask, sampler inverseMap, sampler amountField,
                            float unusedAmount, float reach, float halfPixel, int pattern, int holes, int method, int interpolation, int coverageOnly, int targetCoverage, float inverseRange, float2 gridSize, float4 surface, destination dest) {
    float2 p=dest.coord();
    float2 fieldOrigin=floor(surface.xy-17.0f);
    float amount=amountField.sample(amountField.transform(p)).r;
    if(amount==0.0f) return image.sample(image.transform(p));
    float ds=0,dt=0,coverage=0;
    if(method==1) coverage=contourMask.sample(contourMask.transform(p)).a;
    else {
        ds=walavideoContourDistance(sourceField,p,reach,halfPixel,fieldOrigin);
        dt=walavideoContourDistance(targetField,p,reach,halfPixel,fieldOrigin);
        coverage=clamp(0.5f-mix(ds,dt,amount),0.0f,1.0f);
    }
    if (amount==1.0f && targetCoverage!=0) coverage=targetMask.sample(targetMask.transform(p)).a;
    if (holes==1 && (method==0 || (amount==1.0f && targetCoverage!=0))) coverage*=1.0f-sourceHoles.sample(sourceHoles.transform(p)).a;
    if (coverageOnly!=0) return float4(coverage);
    if (coverage==0.0f) return float4(0);
    float2 q=p;
    if (pattern!=0) {
        if(method==1) {
            float2 grid=(p-surface.xy)/surface.zw*(gridSize-1.0f)+0.5f;
            q+=(inverseMap.sample(inverseMap.transform(grid)).rg-0.5f)*(2.0f*inverseRange);
        }
        else q+=walavideoContourNormal(sourceField,p,reach,halfPixel,fieldOrigin)*(amount*(dt-ds));
    }
    q=clamp(q,surface.xy+0.5f,surface.xy+surface.zw-0.5f);
    // Continue the source's colour into newly covered regions without sampling transparent black.
    float interior=interpolation==2 ? 2.0f:1.5f;
    for(int i=0;i<4;++i) {
        float d=walavideoContourDistance(colorField,q,reach,halfPixel,fieldOrigin);
        if(d<=-interior) break;
        q-=walavideoContourNormal(colorField,q,reach,halfPixel,fieldOrigin)*(d+interior);
    }
    float4 value=walavideoContourSample(image,q,interpolation);
    return value*coverage;
}
}}
