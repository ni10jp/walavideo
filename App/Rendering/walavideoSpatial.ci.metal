#include <metal_stdlib>
#include <CoreImage/CoreImage.h>
using namespace metal;

static float2 imagePoint(float2 p, float3 a, float3 b, float3 w) {
    float3 h = float3(p, 1);
    return float2(dot(a, h), dot(b, h)) / dot(w, h);
}


static float3 solveBasis(float3 a,float3 b,float3 c,float3 v) {
    return float3(dot(cross(b,c),v),dot(cross(c,a),v),dot(cross(a,b),v))/dot(a,cross(b,c));
}
static float3 surfacePoint(float2 q, coreimage::sampler offsets, float4 bx,float4 by,float4 bz,float4 px,float4 py,float4 pz) {
    float4 h = float4(q,0,1);
    float4 d = float4(offsets.sample(offsets.transform(q)).rgb,0);
    return float3(dot(bx,h)+dot(px,d),dot(by,h)+dot(py,d),dot(bz,h)+dot(pz,d));
}
extern "C" { namespace coreimage {

float4 walavideoFaceMask(sample_t source, sample_t facing, float front) {
    return source * (facing.a > 0 && ((facing.r >= 0.5f) == (front > 0.5f)) ? 1.0f : 0.0f);
}






// Positive camera distances sort before uncovered pixels; ties retain layer order.
float4 walavideoTagDepth(sample_t depth, float index) {
    return depth.a > 0 ? float4(depth.r, index, 0, 1) : float4(0, 0, 0, 1);
}

float4 walavideoOrderDepth(sample_t a, sample_t b, float far) {
    bool aFirst = a.r > b.r || (a.r == b.r && a.g <= b.g);
    return aFirst == (far != 0) ? float4(a) : float4(b);
}

// Keep one depth interval. Equal distances retain their input order.
float4 walavideoDepthSelection(sample_t winner, float index) {
    float value = winner.r > 0 && winner.g == index ? 1.0f : 0.0f;
    return float4(value);
}

// A plane's depth where it lies behind the reference, or where the reference has none. An equal
// depth counts as behind: the reference is composited after it.
float4 walavideoDepthBehind(sample_t depth, sample_t reference) {
    return depth.a > 0 && (reference.a <= 0 || depth.r >= reference.r) ? depth : float4(0);
}

// The nearer of two depths at each pixel.
float4 walavideoDepthNearer(sample_t a, sample_t b) {
    if (a.a <= 0) return b;
    if (b.a <= 0) return a;
    return a.r <= b.r ? a : b;
}

float4 walavideoDepthMask(sample_t depth) {
    return float4(depth.a > 0 ? 1.0f : 0.0f);
}

float4 walavideoGroupFactorProduct(sample_t product, sample_t transmission, float opacity) {
    float value = product.r * (1.0f - opacity + opacity * transmission.r);
    return float4(value, value, value, 1);
}
float4 walavideoGroupAccumulate(sample_t accumulated, sample_t source, sample_t transmission,
                                sample_t before, sample_t after, sample_t winner, float index, float opacity) {
    float selected = winner.r > 0 && winner.g == index ? 1.0f : 0.0f;
    return accumulated + source * (opacity * transmission.r * before.r * after.r * selected);
}
float4 walavideoGroupTransmission(sample_t transmission, sample_t source, sample_t winner, float index) {
    float selected = winner.r > 0 && winner.g == index ? 1.0f : 0.0f;
    float value = transmission.r * (1.0f - source.a * selected);
    return float4(value, value, value, 1);
}
float4 walavideoGroupFinish(sample_t accumulated, sample_t backdrop, sample_t transmission) {
    return accumulated + backdrop * transmission.r;
}

float4 walavideoSurfaceTransform(sampler positions, float4 px, float4 py, float4 pz,
                                float4 ix, float4 iy, destination dest) {
    float4 q = float4(dest.coord(), 0, 1);
    float2 uv = float2(dot(ix, q), dot(iy, q));
    float4 p = float4(positions.sample(positions.transform(uv)).rgb, 0);
    return float4(dot(px, p), dot(py, p), dot(pz, p), 1);
}
float4 walavideoDisplaceDepth(sampler prior, sampler map, float amount, destination dest) {
    float2 uv = dest.coord();
    float3 offsets = prior.sample(prior.transform(uv)).rgb;
    float4 value = map.sample(map.transform(uv));
    offsets.z += amount * (2.0f * value.b - value.a);
    return float4(offsets, 1);
}

float4 walavideoSurfaceDistance(sampler surface, float4 inverseZ, destination dest) {
    float2 q = dest.coord();
    float3 offset = surface.sample(surface.transform(q)).rgb;
    return float4(0, 0, abs(dot(inverseZ, float4(offset, 0))), 1);
}

float4 walavideoShadowCoordinates(sampler offsets, float4 bx, float4 by, float4 bz,
                                  float3 x, float3 y, float3 z, destination dest) {
    float2 q = dest.coord();
    float4 p = float4(q, 0, 1);
    float3 world = float3(dot(bx, p), dot(by, p), dot(bz, p)) + offsets.sample(offsets.transform(q)).rgb;
    return float4(dot(x, world), dot(y, world), dot(z, world), 1);
}

float4 walavideoShadowTranslate(sample_t position, float3 offset) {
    return float4(position.rgb + offset, 1);
}

float4 walavideoShadowReceiver(sample_t position, float4 x, float4 y, float4 z) {
    if (position.a <= 0) return float4(0);
    float4 p = float4(position.rgb, 1);
    return float4(dot(x, p), dot(y, p), dot(z, p), 1);
}

float4 walavideoShadowTransmission(sampler prior, sampler position, sampler mapping, sampler facing,
                                  sampler front, sampler back, float opacity, int sameSurface, destination dest) {
    float2 q = dest.coord();
    float value = prior.sample(prior.transform(q)).r;
    float4 p = position.sample(position.transform(q));
    float4 hit = mapping.sample(mapping.transform(p.xy));
    float bias = 0.00001f * max(1.0f, abs(p.b));
    if (p.a > 0 && hit.a > 0 && hit.b / hit.a < p.b - bias &&
        (sameSurface == 0 || distance(hit.rg / hit.a, q) > 1.5f)) {
        float4 face = facing.sample(facing.transform(p.xy));
        float2 source = hit.rg / hit.a;
        float alpha = face.r >= 0.5f ? front.sample(front.transform(source)).a : back.sample(back.transform(source)).a;
        value *= 1.0f - clamp(alpha * hit.a * opacity, 0.0f, 1.0f);
    }
    return float4(value, value, value, 1);
}



float4 walavideoSurfaceOpacity(sampler image, sampler distanceField, sampler curve,
                              float startDistance, float endDistance, float strength, destination dest) {
    float2 q = dest.coord();
    float distance = distanceField.sample(distanceField.transform(q)).b;
    float position = clamp((distance - startDistance) / (endDistance - startDistance), 0.0f, 1.0f);
    float response = distance <= startDistance ? 0.0f :
        clamp(curve.sample(curve.transform(float2(0.5f + 1024.0f * position, 0.5f))).r, 0.0f, 1.0f);
    float factor = clamp(1.0f - strength / 100.0f * response, 0.0f, 1.0f);
    return image.sample(image.transform(q)) * factor;
}

float4 walavideoAdhesionBrightness(sample_t map) {
    float value = dot(map.rgb, float3(0.2126f, 0.7152f, 0.0722f));
    return float4(value, value, value, 1);
}

float4 walavideoAdhesionSeed(sampler brightness, sampler maximum, destination dest) {
    float level = brightness.sample(brightness.transform(dest.coord())).r;
    float peak = maximum.sample(maximum.transform(float2(0.5f))).r;
    float value = level > 0 && level >= peak ? 1.0f : 0.0f;
    return float4(value, value, value, 1);
}

float4 walavideoAdhesionSurface(sampler prior, sampler brightness, sampler maximum,
                               sampler fine, sampler coarse, float fineRatio, float distanceScale,
                               float progress, int side, float separation,
                               float4 px, float4 py, float4 pz,
                               float4 ix, float4 iy, float4 iz, destination dest) {
    float2 q = dest.coord();
    float3 old = prior.sample(prior.transform(q)).rgb;
    float4 offset = float4(old, 0);
    float3 local = float3(dot(ix, offset), dot(iy, offset), dot(iz, offset));
    float2 position = q + local.xy;
    float level = brightness.sample(brightness.transform(position)).r;
    float peak = maximum.sample(maximum.transform(float2(0.5f))).r;
    float fineDistance = max(0.0f, fine.sample(fine.transform(position)).r);
    float outside = fineDistance < 1.0f ? fineDistance * fineRatio
        : max(0.0f, coarse.sample(coarse.transform(position)).r);
    float required = clamp(outside * distanceScale * (2.0f - clamp(peak, 0.0f, 1.0f) - clamp(level, 0.0f, 1.0f)), 0.0f, 1.0f);
    local.z = float(side) * separation * max(0.0f, required - clamp(progress / 100.0f, 0.0f, 1.0f));
    float4 result = float4(local, 0);
    return float4(dot(px, result), dot(py, result), dot(pz, result), 1);
}

float4 walavideoApplySurfaceAreaCorrection(sampler offsets, sampler correction, float3 normal, float4 grid,
                                          destination dest) {
    float2 p = dest.coord();
    float4 base = offsets.sample(offsets.transform(p));
    float baseHeight = dot(base.rgb, normal);
    if (abs(baseHeight) <= 1.0e-8f) return base;
    float2 position = (p - grid.xy) / grid.zw;
    float2 centre = floor(position) + 0.5f;
    float2 fraction = fract(position);
    float3 b = correction.sample(correction.transform(centre + float2(1, 0))).rgb;
    float3 c = correction.sample(correction.transform(centre + float2(0, 1))).rgb;
    float3 delta;
    if (fraction.x + fraction.y <= 1.0f) {
        float3 a = correction.sample(correction.transform(centre)).rgb;
        delta = a + fraction.x * (b - a) + fraction.y * (c - a);
    } else {
        float3 d = correction.sample(correction.transform(centre + 1.0f)).rgb;
        delta = d + (1.0f - fraction.y) * (b - d) + (1.0f - fraction.x) * (c - d);
    }
    float height = dot(delta, normal);
    // Keep finer contact boundaries continuous where the fitted mesh spans them.
    float fractionFree = min(1.0f, abs(baseHeight) / max(abs(height), 1.0e-8f));
    float3 bent = base.rgb - baseHeight * normal + fractionFree * delta;
    return float4(bent, base.a);
}

float4 walavideoFoldSurface(sampler prior, float2 crease, float2 normal, float amount,
                           int side, float width, float depthScale, float4 px, float4 py, float4 pz,
                           float4 ix, float4 iy, float4 iz, destination dest) {
    float2 q = dest.coord();
    float3 old = prior.sample(prior.transform(q)).rgb;
    float4 offset = float4(old, 0);
    float3 local = float3(dot(ix, offset), dot(iy, offset), dot(iz, offset));
    float u = dot(q + local.xy - crease, normal);
    if ((side > 0 && u <= 0) || (side < 0 && u >= 0)) return float4(old, 1);
    float progress = abs(amount) / 100.0f;
    float theta = progress * (side == 0 ? M_PI_F / 2.0f : M_PI_F);
    float curveWidth = width * (side == 0 ? max(0.0f, 1.0f - progress) : 1.0f);
    float distance = abs(u);
    float curveDistance = min(distance, curveWidth);
    float localAngle = curveWidth > 0 ? theta * curveDistance / curveWidth : theta;
    float x, z;
    if (curveWidth > 0 && theta > 0.000001f) {
        float radius = curveWidth / theta;
        x = radius * sin(localAngle) + (distance - curveDistance) * cos(localAngle);
        z = radius * (1.0f - cos(localAngle)) + (distance - curveDistance) * sin(localAngle);
    } else {
        x = distance * cos(theta);
        z = distance * sin(theta);
    }
    // Both sides meet at the crease as the amount reaches its endpoint.
    float collapse = side == 0 ? max(0.0f, 1.0f - progress) : 1.0f;
    if (side == 0 && progress == 1.0f) x = 0;
    float direction = sign(amount);
    float turn = -direction * sign(u) * localAngle;
    float foldedU = sign(u) * x - local.z * sin(turn) * collapse;
    float foldedZ = (-direction * z * depthScale + local.z * cos(turn)) * collapse;
    local.xy += normal * (foldedU - u);
    local.z = foldedZ;
    float4 result = float4(local, 0);
    return float4(dot(px, result), dot(py, result), dot(pz, result), 1);
}

float4 walavideoProjectMesh(sampler image, sampler mapping, float sampleScale, float4 bounds, destination dest) {
    float4 q = mapping.sample(mapping.transform(dest.coord()));
    float2 uv=q.rg*sampleScale;
    return q.a > 0 && all(uv>=bounds.xy) && all(uv<bounds.xy+bounds.zw) ? image.sample(image.transform(uv)) : float4(0);
}
float4 walavideoMeshDepth(sample_t mapping,sample_t coverage) { return mapping.a > 0 && coverage.a > 0 ? float4(mapping.b,0,0,1) : float4(0); }
float4 walavideoDepthBlurMask(sampler mapping,float focus,destination dest) {
    float4 p=mapping.sample(mapping.transform(dest.coord()));
    float value=p.a>0 && p.b>0 ? clamp(abs(1-focus/p.b),0.0f,1.0f):1.0f;
    return float4(value,value,value,1);
}

float4 walavideoPlaneMapping(sampler coverage,float3 ix,float3 iy,float3 iw,float3 distance,float nearDistance,destination dest) {
    float2 q=imagePoint(dest.coord(),ix,iy,iw);
    float d=dot(distance,float3(q,1));
    return all(isfinite(q)) && d>0 && d>=nearDistance ? float4(q,d,1):float4(0);
}
float4 walavideoSurfaceGeometry(sampler mapping,sampler offsets,float4 bx,float4 by,float4 bz,float4 px,float4 py,float4 pz,int normal,destination dest) {
    float4 mapped=mapping.sample(mapping.transform(dest.coord()));
    if(mapped.a<=0) return float4(0);
    float2 q=mapped.rg;
    float3 p=surfacePoint(q,offsets,bx,by,bz,px,py,pz);
    if(normal==0) return float4(p,1);
    float3 a=surfacePoint(q+float2(1,0),offsets,bx,by,bz,px,py,pz)-p;
    float3 b=surfacePoint(q+float2(0,1),offsets,bx,by,bz,px,py,pz)-p;
    float3 n=cross(a,b);
    return float4(length(n)>0 ? normalize(n):float3(0),1);
}
float4 walavideoSurfaceShadow(sampler visibility,sampler receiver,sampler offsets,sampler coverage,
    float4 bx,float4 by,float4 bz,float4 px,float4 py,float4 pz,float3 direction,float opacity,float4 bounds,destination dest) {
    float2 uv=dest.coord();
    float4 target=receiver.sample(receiver.transform(uv));
    float transmission=visibility.sample(visibility.transform(uv)).r;
    if(target.a<=0) return float4(transmission,transmission,transmission,1);
    float3 a=float3(bx.x,by.x,bz.x),b=float3(bx.y,by.y,bz.y),c=float3(bx.w,by.w,bz.w);
    float3x3 basis=float3x3(a,b,-direction);
    float det=determinant(basis);
    if(abs(det)<0.0000001f) return float4(transmission,transmission,transmission,1);
    float3 solution=solveBasis(a,b,-direction,target.rgb-c);
    for(int i=0;i<8;++i) {
        float2 q=solution.xy;
        float3 p=surfacePoint(q,offsets,bx,by,bz,px,py,pz);
        float3 du=surfacePoint(q+float2(1,0),offsets,bx,by,bz,px,py,pz)-p;
        float3 dv=surfacePoint(q+float2(0,1),offsets,bx,by,bz,px,py,pz)-p;
        float3x3 j=float3x3(du,dv,-direction);
        if(abs(determinant(j))<0.0000001f) return float4(transmission,transmission,transmission,1);
        solution-=solveBasis(du,dv,-direction,p-target.rgb-solution.z*direction);
    }
    float3 error=surfacePoint(solution.xy,offsets,bx,by,bz,px,py,pz)-target.rgb-solution.z*direction;
    if(solution.z>0.01f && length(error)<0.5f && all(solution.xy>=bounds.xy) && all(solution.xy<bounds.xy+bounds.zw)) transmission*=1-clamp(coverage.sample(coverage.transform(solution.xy)).a*opacity,0.0f,1.0f);
    return float4(transmission,transmission,transmission,1);
}
float4 walavideoSurfaceLight(sample_t current,sample_t normal,sample_t visibility,float3 direction,float3 color) {
    return float4(current.rgb+color*abs(dot(normal.rgb,direction))*visibility.r,1);
}
float4 walavideoSurfacePaint(sample_t image,sample_t light) {return float4(image.rgb*light.rgb,image.a);}

float4 walavideoWeightedDepth(sample_t mapping,sample_t coverage) {
    return mapping.a>0 ? float4(mapping.b*coverage.a,0,0,coverage.a):float4(0);
}
float4 walavideoBlurredDepth(sample_t weighted,sample_t coverage) {
    return weighted.a>0 && coverage.a>0 ? float4(weighted.r/weighted.a,0,0,1):float4(0);
}

float4 walavideoRasterBounds(sampler mapping,float4 bounds,int mode,destination dest) {
    float2 p=dest.coord();
    float4 q=mapping.sample(mapping.transform(p));
    if(mode!=0) {
        float2 value=q.a>0 ? q.rg : (mode==1 ? bounds.xy:bounds.xy+bounds.zw);
        return float4(value,0,1);
    }
    float4 x=mapping.sample(mapping.transform(p+float2(1,0))),y=mapping.sample(mapping.transform(p+float2(0,1)));
    float value=1;
    if(q.a>0 && x.a>0 && y.a>0) {
        float2 a=x.rg-q.rg,b=y.rg-q.rg;
        float aa=dot(a,a),bb=dot(b,b),ab=dot(a,b);
        float minimum=(aa+bb-sqrt(max(0.0f,(aa-bb)*(aa-bb)+4*ab*ab)))*0.5f;
        if(minimum>0) value=max(1.0f,rsqrt(minimum));
    }
    return float4(value,value,value,1);
}
}}
