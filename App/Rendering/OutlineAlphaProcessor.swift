import CoreImage
import Metal
import Synchronization
import WalavideoCore

/// Joins the current alpha's contours entirely on the GPU. No pixels or paths are read by the CPU.
final class OutlineAlphaProcessor: CIImageProcessorKernel {
    override class var synchronizeInputs: Bool { false }
    override class var outputFormat: CIFormat { .RGBAh }
    override class func formatForInput(at index: Int32) -> CIFormat { .RGBAh }

    static func maximum(_ input: CIImage, roundCoverage: CIImage, radius: CGFloat, extent: CGRect,
                        join: StrokeLineJoin, miterLimit: CGFloat) throws -> CIImage {
        // Following a contour requires the whole input, so produce its output as one tile.
        try apply(tiledExtent: [CIVector(cgRect: extent)], inputs: [input, roundCoverage], arguments: [
            "inputExtent": CIVector(cgRect: input.extent.insetBy(dx: -2, dy: -2).integral),
            "extent": CIVector(cgRect: extent), "radius": radius,
            "miterLimit": miterLimit, "bevel": join == .bevel,
        ])
    }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        input == 0 ? (arguments?["inputExtent"] as! CIVector).cgRectValue : outputRect
    }

    override class func process(with inputs: [any CIImageProcessorInput]?, arguments: [String: Any]?,
                                output: any CIImageProcessorOutput) throws {
        guard let input = inputs?.first, let source = input.metalTexture,
              let coverage = inputs?.last, let round = coverage.metalTexture,
              let destination = output.metalTexture, let commandBuffer = output.metalCommandBuffer,
              let radius = arguments?["radius"] as? CGFloat,
              let limit = arguments?["miterLimit"] as? CGFloat,
              let bevel = arguments?["bevel"] as? Bool,
              let extent = (arguments?["extent"] as? CIVector)?.cgRectValue
        else { throw CocoaError(.coderInvalidValue) }
        let device = commandBuffer.device
        let pipelines = try resources.withLock { cache in
            if let cached = cache[device.registryID] { return cached }
            let compiled = try Pipelines(device: device)
            cache[device.registryID] = compiled
            return compiled
        }
        guard destination.width * destination.height * 8 <= device.maxBufferLength
        else { throw CocoaError(.coderInvalidValue) }
        guard let mask = device.makeBuffer(length: destination.width * destination.height * 8, options: .storageModePrivate)
        else { throw CocoaError(.coderInvalidValue) }
        // Core Image owns the command buffer; its resource-retention mode is an API property.
        if !commandBuffer.retainedReferences {
            commandBuffer.addCompletedHandler { _ in withExtendedLifetime(mask) {} }
        }
        var parameters = Parameters(
            origin: SIMD2(Float(output.region.minX - input.region.minX), Float(input.region.maxY - output.region.maxY)),
            size: SIMD2(Float(destination.width), Float(destination.height)),
            coverageOrigin: SIMD2(Float(output.region.minX - coverage.region.minX), Float(coverage.region.maxY - output.region.maxY)),
            radius: Float(radius), limit: Float(limit), bevel: bevel ? 1 : 0,
            clip: SIMD4(Float(extent.minX - output.region.minX), Float(output.region.maxY - extent.maxY),
                        Float(extent.maxX - output.region.minX), Float(output.region.maxY - extent.minY)))
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw CocoaError(.coderInvalidValue) }
        let threads = MTLSize(width: pipelines.initialize.threadExecutionWidth, height: 8, depth: 1)
        encoder.setComputePipelineState(pipelines.initialize)
        encoder.setTexture(source, index: 0)
        encoder.setBuffer(mask, offset: 0, index: 0)
        encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 1)
        encoder.dispatchThreads(MTLSize(width: destination.width, height: destination.height, depth: 1), threadsPerThreadgroup: threads)
        encoder.memoryBarrier(scope: .buffers)
        if source.width > 1, source.height > 1 {
            encoder.setComputePipelineState(pipelines.join)
            encoder.dispatchThreads(MTLSize(width: source.width - 1, height: source.height - 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: pipelines.join.threadExecutionWidth, height: 8, depth: 1))
            encoder.memoryBarrier(scope: .buffers)
        }
        encoder.setComputePipelineState(pipelines.merge)
        encoder.setTexture(destination, index: 0)
        encoder.setTexture(round, index: 1)
        encoder.dispatchThreads(MTLSize(width: destination.width, height: destination.height, depth: 1), threadsPerThreadgroup: threads)
        encoder.endEncoding()
    }

    private struct Parameters {
        var origin: SIMD2<Float>
        var size: SIMD2<Float>
        var coverageOrigin: SIMD2<Float>
        var radius: Float
        var limit: Float
        var bevel: UInt32
        var clip: SIMD4<Float>
    }

    private struct Pipelines {
        let initialize: any MTLComputePipelineState
        let join: any MTLComputePipelineState
        let merge: any MTLComputePipelineState
        init(device: any MTLDevice) throws {
            let library = try device.makeLibrary(source: metalSource, options: nil)
            func pipeline(_ name: String) throws -> any MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw CocoaError(.coderInvalidValue) }
                let descriptor = MTLComputePipelineDescriptor()
                descriptor.computeFunction = function
                descriptor.label = name
                return try device.makeComputePipelineState(descriptor: descriptor, options: [], reflection: nil)
            }
            initialize = try pipeline("walavideoInitialize")
            join = try pipeline("walavideoJoinedContour")
            merge = try pipeline("walavideoMergeOutline")
        }
    }
    private static let resources = Mutex<[UInt64: Pipelines]>([:])
    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct Params { float2 origin; float2 size; float2 coverageOrigin; float radius; float limit; uint bevel; float4 clip; };
    float cross2(float2 a, float2 b) { return a.x*b.y-a.y*b.x; }
    float4 values(texture2d<half, access::read> src, int2 c) {
        int2 last=int2(src.get_width()-1, src.get_height()-1);
        if(any(c<0)||any(c>=last)) return float4(0);
        return float4(src.read(uint2(c)).a, src.read(uint2(c+int2(1,0))).a,
                      src.read(uint2(c+int2(1,1))).a, src.read(uint2(c+int2(0,1))).a);
    }
    // Edge order in texture coordinates: y-min, x-max, y-max, x-min.
    float2 point(int2 c, uint edge, float4 a, float t, int2 base=int2(0)) {
        if(edge>=4)return float2(c-base)+0.5f;
        constexpr float2 corners[4]={float2(0,0),float2(1,0),float2(1,1),float2(0,1)};
        uint j=(edge+1)%4;
        float denom=a[j]-a[edge];
        float f=abs(denom)>1e-6f?clamp((t-a[edge])/denom,0.0f,1.0f):0.5f;
        return float2(c-base)+0.5f+mix(corners[edge],corners[j],f);
    }
    uint paired(float4 a, float t, uint entering) {
        if(entering>=4)return 4;
        uint inside=uint(a.x>t)|(uint(a.y>t)<<1)|(uint(a.z>t)<<2)|(uint(a.w>t)<<3);
        uint crossings=(inside^((inside>>1)|(inside<<3)))&15u;
        uint count=popcount(crossings);
        if(count==2)return ctz(crossings&~(1u<<entering));
        if(count==4) {
            // Asymptotic decider connects the same superlevel component across a saddle.
            float det=(a.x-t)*(a.z-t)-(a.y-t)*(a.w-t);
            bool bottomRight=det>0;
            return bottomRight ? (entering^1u) : (3u-entering);
        }
        return 4;
    }
    float2 advance(texture2d<half, access::read> src, thread int2 &cell, thread uint &edge, float t, int2 base=int2(0)) {
        if(edge>=4)return float2(cell-base)+0.5f;
        constexpr int2 steps[4]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};
        cell+=steps[edge];
        uint incoming=(edge+2)%4;
        float4 a=values(src,cell);
        edge=paired(a,t,incoming);
        // A crossing enters another paired crossing; the zero ROI border closes every contour.
        return point(cell,edge,a,t,base);
    }
    
    struct Cursor { int2 cell;uint edge;float2 point; };
    Cursor nextPoint(texture2d<half,access::read> src,Cursor c,float t,int2 base=int2(0)){c.point=advance(src,c.cell,c.edge,t,base);return c;}
    bool same(Cursor a,Cursor b){return all(a.cell==b.cell)&&a.edge==b.edge;}
    Cursor previousPoint(texture2d<half,access::read> src,Cursor c,float t,int2 base=int2(0)) {
        uint edge=paired(values(src,c.cell),t,c.edge);
        if(edge>=4){c.edge=4;return c;}
        constexpr int2 steps[4]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};
        c.cell+=steps[edge];c.edge=(edge+2)%4;c.point=point(c.cell,c.edge,values(src,c.cell),t,base);return c;
    }
    float2 atDistance(texture2d<half,access::read> src,thread Cursor &c,thread float &travelled,float t,float reach,bool forward,int2 base=int2(0)) {
        for(uint iter=0;iter<4096u&&travelled<reach&&c.edge<4;++iter) {
            Cursor next=forward?nextPoint(src,c,t,base):previousPoint(src,c,t,base);
            if(next.edge>=4)break;
            float step=distance(c.point,next.point);
            if(step>0&&travelled+step>=reach)return mix(c.point,next.point,(reach-travelled)/step);
            if(step<=0&&same(c,next))break;
            travelled+=step;c=next;
        }
        return c.point;
    }
    bool isCorner(texture2d<half,access::read> src,Cursor c,float t,float length,bool bevel=false,int2 base=int2(0)) {
        float reach=min(12.0f,length*0.125f);
        Cursor before=c,after=c;float backDistance=0,forwardDistance=0;
        float2 a=atDistance(src,before,backDistance,t,reach,false,base),b=atDistance(src,after,forwardDistance,t,reach,true,base);
        float2 aa=atDistance(src,before,backDistance,t,reach*2,false,base),bb=atDistance(src,after,forwardDistance,t,reach*2,true,base);
        float small=acos(clamp(dot(normalize(c.point-a),normalize(b-c.point)),-1.0f,1.0f));
        float large=acos(clamp(dot(normalize(c.point-aa),normalize(bb-c.point)),-1.0f,1.0f));
        // A corner retains its turn at both arc scales; a curve's turn grows with arc length.
        return small>0.2f&&(bevel?(small>large*0.6f&&small<large*1.5f):(small>large*0.9f&&small<large*1.1f));
    }
    struct Corner { float2 point;bool valid;float2 incoming;float2 outgoing; };
    Corner cornerPoint(texture2d<half,access::read> src,Cursor c,float t,float contourLength,bool bevel,int2 base=int2(0)) {
        // Estimate the arms over a longer run than the corner test, so pixel steps do not steer the apex.
        float reach=min(bevel?48.0f:24.0f,contourLength*0.125f);
        float2 a=float2(0),b=float2(0),u=float2(0),v=float2(0);
        Cursor beforeCursor=c,afterCursor=c;float backDistance=0,forwardDistance=0;
        // Fit each arm across several pixels, continuing the same walk for successive samples.
        for(uint k=0;k<8;k++) {
            float f=float(k)/7.0f;
            float2 before=atDistance(src,beforeCursor,backDistance,t,reach*(1+f),false,base);
            float2 after=atDistance(src,afterCursor,forwardDistance,t,reach*(1+f),true,base);
            a+=before/8.0f;b+=after/8.0f;
            u-=before*(f-0.5f);v+=after*(f-0.5f);
        }
        float det=cross2(u,v);
        if(abs(det)<0.00001f)return {c.point,false,float2(0),float2(0)};
        float2 intersection=a+u*(cross2(b-a,v)/det),delta=intersection-c.point;
        // An intersection beyond the fitting error belongs to another feature, not this corner.
        if(length(delta)>1.5f)return {c.point,false,float2(0),float2(0)};
        return {intersection,true,u,v};
    }
    void triangle(device atomic_uint *mask,float2 a,float2 b,float2 c,float alpha,thread const Params &p,uint component=0) {
        float area=cross2(b-a,c-a);if(abs(area)<0.00001f)return;
        // Keep padding out of floating-point edge tests, including ceil/floor at pixel boundaries.
        int2 origin=int2(floor(p.origin));float2 phase=p.origin-float2(origin);
        int2 first=max(int2(floor(min(a,min(b,c))-phase)),origin);
        int2 last=min(int2(ceil(max(a,max(b,c))-phase)),origin+int2(p.size)-1);
        float2 points[3]={a,b,c};
        for(int y=first.y;y<=last.y;y++){
            float yy=float(y)+phase.y+0.5f;float lo=INFINITY,hi=-INFINITY;
            for(uint k=0;k<3;k++) {
                float2 u=points[k],v=points[(k+1)%3];
                if(yy>=min(u.y,v.y)&&yy<max(u.y,v.y)) {
                    float x=mix(u.x,v.x,(yy-u.y)/(v.y-u.y));lo=min(lo,x);hi=max(hi,x);
                }
            }
            if(!isfinite(lo)||!isfinite(hi))continue;
            int begin=max(first.x,int(ceil(lo-phase.x-0.5f))),end=min(last.x,int(floor(hi-phase.x-0.5f)));
            for(int x=begin;x<=end;x++)
                atomic_fetch_max_explicit(mask+2*((y-origin.y)*uint(p.size.x)+x-origin.x)+component,as_type<uint>(max(0.0f,alpha)),memory_order_relaxed);
        }
    }
    void segment(device atomic_uint *mask,Corner start,Corner end,float alpha,float fittingTolerance,thread const Params &p) {
        float2 a=start.point,b=end.point;if(distance(a,b)<0.0001f)return;
        float2 u=normalize(start.outgoing),v=normalize(end.incoming);
        // Sweep the fitted normals, covering their error before the exact disk clips the result.
        float2 na=float2(-u.y,u.x)*(p.radius+fittingTolerance),nb=float2(-v.y,v.x)*(p.radius+fittingTolerance);
        triangle(mask,a+na,a-na,b+nb,alpha,p);
        triangle(mask,a-na,b-nb,b+nb,alpha,p);
    }
    void joint(device atomic_uint *mask,float2 a,float2 v,float2 b,float alpha,thread const Params &p,Corner corner){
        if(!corner.valid&&(distance(a,v)<0.001f||distance(v,b)<0.001f))return;
        float2 u=normalize(corner.incoming),w=normalize(corner.outgoing);float turn=cross2(u,w);
        // Contours have their foreground on the left; concave joins add no outward miter.
        if(turn<0.0001f)return;
        float2 na=float2(u.y,-u.x),nb=float2(w.y,-w.x);
        float2 bisector=normalize(na+nb);float ratio=1/max(dot(bisector,na),0.0001f);
        if((p.bevel&&corner.valid)||ratio>p.limit){triangle(mask,v,v+na*p.radius,v+nb*p.radius,alpha,p);return;}
        float2 apex=v+bisector*p.radius*ratio;
        uint component=corner.valid?1u:0u;
        triangle(mask,v,v+na*p.radius,apex,alpha,p,component);triangle(mask,v,apex,v+nb*p.radius,alpha,p,component);
    }
    kernel void walavideoInitialize(texture2d<half,access::read> src [[texture(0)]],device uint *mask [[buffer(0)]],
        constant Params &p [[buffer(1)]],uint2 c [[thread_position_in_grid]]){
        int2 q=int2(c)+int2(p.origin);
        float alpha=all(q>=0)&&all(q<int2(src.get_width(),src.get_height()))?max(0.0f,float(src.read(uint2(q)).a)):0.0f;
        mask[2*(c.y*uint(p.size.x)+c.x)]=as_type<uint>(alpha);
        mask[2*(c.y*uint(p.size.x)+c.x)+1]=0;
    }
    Corner localCorner(texture2d<half,access::read> src,Cursor c,float t,float contourLength,float smoothingReach,bool bevel,int2 base) {
        if(isCorner(src,c,t,contourLength,bevel,base)){
            Corner corner=cornerPoint(src,c,t,contourLength,bevel,base);
            if(!corner.valid){corner.incoming=c.point-previousPoint(src,c,t,base).point;corner.outgoing=nextPoint(src,c,t,base).point-c.point;}
            return corner;
        }
        Corner corner={c.point,false,float2(0),float2(0)};
        float reach=min(smoothingReach,contourLength/16.0f);
        Cursor before=c,after=c;float backDistance=0,forwardDistance=0;
        float2 a=atDistance(src,before,backDistance,t,reach,false,base),b=atDistance(src,after,forwardDistance,t,reach,true,base);
        float2 direction=b-a;
        corner.point=a+direction*clamp(dot(c.point-a,direction)/max(dot(direction,direction),0.000001f),0.0f,1.0f);
        corner.incoming=direction;corner.outgoing=direction;
        return corner;
    }
    kernel void walavideoJoinedContour(texture2d<half,access::read> src [[texture(0)]],
        constant Params &p [[buffer(1)]],device atomic_uint *mask [[buffer(0)]],
        uint2 position [[thread_position_in_grid]]){
        int2 cell=int2(position);float4 samples=values(src,cell);
        if(min(min(samples.x,samples.y),min(samples.z,samples.w))==max(max(samples.x,samples.y),max(samples.z,samples.w)))return;
        for(uint k=0;k<4;k++){
            float alpha=samples[k];if(alpha<=0)continue;
            bool repeated=false;for(uint earlier=0;earlier<k;earlier++)repeated|=samples[earlier]==alpha;
            if(repeated)continue;
            float t=float(nextafter(half(alpha),half(0)));
            for(uint edge=0;edge<4;edge++){
                if((samples[edge]>t)==(samples[(edge+1)%4]>t))continue;
                uint other=paired(samples,t,edge);if(edge>other)continue;
                int2 base=cell;
                Cursor c={cell,edge,point(cell,edge,samples,t,base)};
                float2 entry=point(cell,other,samples,t,base),direction=c.point-entry;
                float2 midpoint=0.5f*(entry+c.point)-0.5f;
                float2 gradient=float2(mix(samples.y-samples.x,samples.z-samples.w,midpoint.y),
                                       mix(samples.w-samples.x,samples.z-samples.y,midpoint.x));
                if(cross2(direction,gradient)<0){c.edge=other;c.point=entry;}
                Cursor walk=c;float contourLength=0;float2 minimum=c.point,maximumPoint=c.point;
                do{minimum=min(minimum,walk.point);maximumPoint=max(maximumPoint,walk.point);
                    Cursor next=nextPoint(src,walk,t,base);contourLength+=distance(walk.point,next.point);walk=next;}
                while(contourLength<(p.bevel?384.0f:192.0f)&&!same(walk,c));
                Params local=p;local.origin-=float2(base);
                float2 size=maximumPoint-minimum;float breadth=min(size.x,size.y);
                // A capped walk along a straight arm has not measured the contour's thickness.
                if(breadth==0&&!same(walk,c))breadth=INFINITY;
                float smoothingReach=min(4.0f,breadth);
                float fittingTolerance=min(2.0f,min(contourLength/16.0f,breadth/4.0f));
                Corner center=localCorner(src,c,t,contourLength,smoothingReach,p.bevel,base);
                Corner before=localCorner(src,previousPoint(src,c,t,base),t,contourLength,smoothingReach,p.bevel,base);
                Corner after=localCorner(src,nextPoint(src,c,t,base),t,contourLength,smoothingReach,p.bevel,base);
                segment(mask,center,after,alpha,fittingTolerance,local);
                joint(mask,before.point,center.point,after.point,alpha,local,center);
            }
        }
    }

    kernel void walavideoMergeOutline(device const uint *mask [[buffer(0)]],texture2d<half,access::write> dst [[texture(0)]],texture2d<half,access::read> coverage [[texture(1)]],constant Params &params [[buffer(1)]],uint2 p [[thread_position_in_grid]]){
        float2 q=float2(p)+0.5f;
        int2 sample=int2(p)+int2(params.coverageOrigin);
        float round=all(sample>=0)&&all(sample<int2(coverage.get_width(),coverage.get_height()))?float(coverage.read(uint2(sample)).a):0;
        uint index=2*(p.y*dst.get_width()+p.x);
        // Preserve disk coverage on curves; only genuine miter wedges may exceed it.
        float alpha=all(q>=params.clip.xy)&&all(q<params.clip.zw)?max(min(as_type<float>(mask[index]),round),as_type<float>(mask[index+1])):0.0f;
        dst.write(half4(alpha),p);
    }
    """
}
