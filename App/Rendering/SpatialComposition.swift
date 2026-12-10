import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import simd
import WalavideoCore

/// The common compositor receives only resolved geometry, camera and drawings.
enum SpatialComposition {
    struct Plane {
        var content: PreparedEffectImage
        var depth: CIImage
        let constantDepth: Float?
        let facing: CIImage?
        var opacity: CGFloat
        let geometry: SpatialLighting.Geometry
        let lights: [ResolvedSpatialLight]
        let camera: CameraSettings?
    }

    struct Surface {
        let planes: [Plane]
    }

    struct Group {
        let surfaces: [Surface]
        let opacity: CGFloat
    }

    private static func projectionDomain(of image: PreparedEffectImage) -> CGRect {
        let bounds = image.drawings.reduce(CGRect.null) { $0.union($1.bounds) }
        // Include the neighbouring mesh vertices and their linear samples.
        return bounds.insetBy(dx: -2, dy: -2).integral.intersection(image.extent)
    }

    static func projectGroup(_ image: PreparedEffectImage, by transform: simd_double4x4,
                             camera: CameraSettings?, projectSize: CGSize, opacity: CGFloat,
                             lights: [ResolvedSpatialLight] = []) throws -> Group {
        var surfaces: [Surface] = []
        for image in image.surfaces() {
            let planes: [Plane]
            let deformation = image.spatialSurface ?? (image.drawings.contains { $0.face != nil }
                ? SpatialSurface(CIImage(color: .black).cropped(to: image.extent)) : nil)
            if let deformation {
                let domain = projectionDomain(of: image)
                let coverage = image.drawings.reduce(CIImage.empty()) { $1.image.composited(over: $0) }
                guard !domain.isEmpty, !coverage.extent.isEmpty else { continue }
                let contributions = try SpatialMesh.contributions(surface: deformation,
                    plane: image.spatialPlane ?? SpatialPlane(bounds: image.extent), placement: transform,
                    camera: camera, coverage: coverage, domain: domain, size: projectSize)
                planes = try contributions.reversed().compactMap { contribution in
                    try project(image, by: transform, camera: camera, projectSize: projectSize,
                        opacity: opacity, lights: lights, resolvedMapping: contribution.mapping, facing: contribution.facing)
                }
            } else if let plane = try project(image, by: transform, camera: camera,
                                               projectSize: projectSize, opacity: opacity, lights: lights) {
                planes = [plane]
            } else {
                planes = []
            }
            if !planes.isEmpty { surfaces.append(Surface(planes: planes)) }
        }
        return Group(surfaces: surfaces, opacity: opacity)
    }

    private struct Kernels {
        let mapping: CIKernel
        let sample: CIKernel
        let faceMask: CIColorKernel
        let blurMask: CIKernel
        let depth: CIColorKernel
        let weightedDepth: CIColorKernel
        let blurredDepth: CIColorKernel
        let rasterBounds: CIKernel
        let tagDepth: CIColorKernel
        let orderDepth: CIColorKernel
        let selection: CIColorKernel
        let depthMask: CIColorKernel
        let depthBehind: CIColorKernel
        let depthNearer: CIColorKernel
        let groupFactorProduct: CIColorKernel
        let groupAccumulate: CIColorKernel
        let groupTransmission: CIColorKernel
        let groupFinish: CIColorKernel
    }
    private static let kernels: Result<Kernels, Error> = Result {
        guard let url = Bundle.main.url(forResource: "walavideoSpatial.ci", withExtension: "metallib") else { throw CocoaError(.fileReadNoSuchFile) }
        let data = try Data(contentsOf: url)
        return try Kernels(
            mapping: CIKernel(functionName: "walavideoPlaneMapping", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            sample: CIKernel(functionName: "walavideoProjectMesh", fromMetalLibraryData: data),
            faceMask: CIColorKernel(functionName: "walavideoFaceMask", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            blurMask: CIKernel(functionName: "walavideoDepthBlurMask", fromMetalLibraryData: data),
            depth: CIColorKernel(functionName: "walavideoMeshDepth", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            weightedDepth: CIColorKernel(functionName: "walavideoWeightedDepth", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            blurredDepth: CIColorKernel(functionName: "walavideoBlurredDepth", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            rasterBounds: CIKernel(functionName: "walavideoRasterBounds", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            tagDepth: CIColorKernel(functionName: "walavideoTagDepth", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            orderDepth: CIColorKernel(functionName: "walavideoOrderDepth", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            selection: CIColorKernel(functionName: "walavideoDepthSelection", fromMetalLibraryData: data),
            depthMask: CIColorKernel(functionName: "walavideoDepthMask", fromMetalLibraryData: data),
            depthBehind: CIColorKernel(functionName: "walavideoDepthBehind", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            depthNearer: CIColorKernel(functionName: "walavideoDepthNearer", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            groupFactorProduct: CIColorKernel(functionName: "walavideoGroupFactorProduct", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            groupAccumulate: CIColorKernel(functionName: "walavideoGroupAccumulate", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            groupTransmission: CIColorKernel(functionName: "walavideoGroupTransmission", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            groupFinish: CIColorKernel(functionName: "walavideoGroupFinish", fromMetalLibraryData: data, outputPixelFormat: .RGBAf))
    }
    private static func rows(_ matrix: simd_double3x3) -> [CIVector] {
        let m = matrix.transpose
        return [m.columns.0,m.columns.1,m.columns.2].map { CIVector(x:$0.x,y:$0.y,z:$0.z) }
    }
    private static let numericalContext = CIContext(options:[.workingColorSpace:NSNull(),.workingFormat:CIFormat.RGBAf])
    private static func rasterSampling(mapping: CIImage, domain: CGRect) throws -> (scale: Double, region: CGRect) {
        let k = try kernels.get()
        func reduce(_ mode: Int32, minimum: Bool = false) throws -> [Float] {
            guard let field = k.rasterBounds.apply(extent:mapping.extent,roiCallback:{ _,rect in rect.insetBy(dx:-1,dy:-1) },
                arguments:[mapping,CIVector(cgRect:domain),mode]) else { throw CocoaError(.coderInvalidValue) }
            let reduced = field.applyingFilter(minimum ? "CIAreaMinimum":"CIAreaMaximum",parameters:[kCIInputExtentKey:CIVector(cgRect:mapping.extent)])
            var pixel = [Float](repeating:0,count:4)
            numericalContext.render(reduced,toBitmap:&pixel,rowBytes:16,bounds:reduced.extent,format:.RGBAf,colorSpace:nil)
            return pixel
        }
        let magnitude = try reduce(0), maximum = try reduce(1), minimum = try reduce(2,minimum:true)
        return (max(1,Double(magnitude[0])),CGRect(x:Double(minimum[0]),y:Double(minimum[1]),
            width:max(0,Double(maximum[0]-minimum[0])),height:max(0,Double(maximum[1]-minimum[1]))))
    }
    static func project(_ image: PreparedEffectImage, by transform: simd_double4x4,
                        camera: CameraSettings?, projectSize: CGSize, opacity: CGFloat,
                        lights: [ResolvedSpatialLight] = [], resolvedMapping: CIImage? = nil,
                        facing: CIImage? = nil) throws -> Plane? {
        let surface = image.spatialPlane ?? SpatialPlane(bounds: image.extent)
        let origin = SpatialGeometry.point(surface.origin, applying: transform)
        let projection = try PlaneProjection(surface: transform * surface.matrix, origin: origin, size: projectSize, camera: camera)
        guard projection != nil || image.spatialSurface != nil || resolvedMapping != nil else { return nil }
        let domain = projectionDomain(of: image)
        guard !domain.isEmpty else { return nil }
        let extent = CGRect(origin: .zero,size:projectSize)
        func coverage(_ face: EffectDrawingFace) -> CIImage {
            image.drawings.filter { $0.face == nil || $0.face == face }
                .reduce(CIImage.empty()) { $1.image.composited(over: $0) }
                .cropped(to: domain)
        }
        let frontCoverage = coverage(.front), backCoverage = coverage(.back)
        let sourceCoverage = frontCoverage.applyingFilter("CIMaximumCompositing", parameters: [
            kCIInputBackgroundImageKey: backCoverage,
        ])
        guard !sourceCoverage.extent.isEmpty else { return nil }
        let k = try kernels.get()
        let mapping: CIImage
        if let resolvedMapping {
            mapping = resolvedMapping
        } else if let field = image.spatialSurface {
            mapping = try SpatialMesh.mapping(surface:field,plane:surface,placement:transform,camera:camera,
                coverage:sourceCoverage,domain:domain,size:projectSize)
        } else if let projection {
            let d = projection.distance
            let arguments: [Any] = [sourceCoverage] + rows(projection.screenToImage)
                + [CIVector(x:d.x,y:d.y,z:d.z),projection.nearDistance]
            guard let value = k.mapping.apply(extent:extent,roiCallback:{ _,_ in sourceCoverage.extent },arguments:arguments)
            else { throw CocoaError(.coderInvalidValue) }
            mapping = value
        } else { return nil }
        let offsetsImage = image.spatialSurface?.offsets ?? CIImage.empty()
        let world = transform * surface.matrix
        let view = try SpatialView(origin:origin,size:projectSize,camera:camera)
        let needsScalableSampling = image.drawings.contains { $0.scalableImage != nil || $0.scalableAlpha != nil }
        let meshSampling = image.spatialSurface != nil && needsScalableSampling ? try rasterSampling(mapping:mapping,domain:domain) : nil
        func projected(_ source: CIImage, scale: Double = 1) throws -> CIImage {
            let source = source.cropped(to: domain.applying(CGAffineTransform(scaleX: scale, y: scale)))
            guard !source.extent.isEmpty else { return CIImage.empty() }
            guard let value = k.sample.apply(extent:extent,roiCallback:{ index,rect in index == 0 ? source.extent : rect },
                arguments:[source,mapping,scale,CIVector(cgRect:source.extent)]) else { throw CocoaError(.coderInvalidValue) }
            return value
        }
        var drawings = image.drawings
        for i in drawings.indices {
            let original = drawings[i]
            try drawings[i].mapImages { try projected($0) }
            func scalable(_ vector: ScalableImage?) throws -> CIImage? {
                guard let vector else { return nil }
                let scale = meshSampling?.scale ?? projection?.rasterScale(in:vector.bounds,visibleIn:extent) ?? 1
                guard scale > 1 else { return nil }
                let a = CGAffineTransform(scaleX:scale,y:scale)
                let visible = meshSampling?.region ?? projection?.visibleImageBounds(in:vector.bounds,visibleIn:extent) ?? vector.bounds
                let source = try vector.rasterized(by:a,clip:visible.insetBy(dx:-1,dy:-1).intersection(vector.bounds).applying(a),
                    colorSpace:EffectFrameRasterizer.colorSpace(for:image.dynamicRange))
                return try projected(source,scale:scale)
            }
            if let value = try scalable(original.scalableImage) { drawings[i].image = value }
            if let value = try scalable(original.scalableAlpha) { drawings[i].alphaMask = value }
            drawings[i].bounds = extent
            drawings[i].space = nil
            if let face = original.face, let facing {
                try drawings[i].mapImages { source in
                    guard let result = k.faceMask.apply(extent: extent,
                        arguments: [source, facing, face == .front ? 1 : 0])
                    else { throw CocoaError(.coderInvalidValue) }
                    return result
                }
            }
        }
        let coverage = drawings.reduce(CIImage.empty()) { $1.image.composited(over:$0) }
        guard let depth = k.depth.apply(extent:extent,arguments:[mapping,coverage]) else { throw CocoaError(.coderInvalidValue) }
        let constantDepth: Float?
        if resolvedMapping == nil, image.spatialSurface == nil, let distance = projection?.distance,
           distance.x == 0, distance.y == 0, (camera?.depthBlurPercent ?? 0) <= 0,
           Float(distance.z).isFinite {
            constantDepth = Float(distance.z)
        } else {
            constantDepth = nil
        }
        let geometry = SpatialLighting.Geometry(mapping:mapping,offsets:offsetsImage,coverage:sourceCoverage,
            frontCoverage:frontCoverage,backCoverage:backCoverage,base:world,placement:transform)
        return Plane(content:PreparedEffectImage(drawings:drawings,extent:extent,padding:0,dynamicRange:image.dynamicRange),
            depth:depth,constantDepth:constantDepth,facing:facing,opacity:opacity,geometry:geometry,lights:lights,camera:camera)
    }

    private static func focus(_ planes: [Plane]) throws -> [Plane] {
        var result = planes
        for index in result.indices {
            guard let camera = result[index].camera, camera.depthBlurPercent > 0 else { continue }
            let plane = result[index], extent = plane.content.extent, k = try kernels.get()
            guard let mask = k.blurMask.apply(extent:extent,roiCallback:{ _,rect in rect },
                arguments:[plane.geometry.mapping,camera.focusDistance]) else { throw CocoaError(.coderInvalidValue) }
            let radius = min(extent.width,extent.height)*0.05*camera.depthBlurPercent/100
            func blur(_ image: CIImage) throws -> CIImage {
                let filter = CIFilter.maskedVariableBlur()
                filter.inputImage = image; filter.mask = mask; filter.radius = Float(radius)
                guard let output = filter.outputImage else { throw CocoaError(.coderInvalidValue) }
                return output.cropped(to:extent)
            }
            let sourceCoverage = plane.content.drawings.reduce(CIImage.empty()) { $1.image.composited(over:$0) }
            guard let weighted = k.weightedDepth.apply(extent:extent,arguments:[plane.geometry.mapping,sourceCoverage]) else { throw CocoaError(.coderInvalidValue) }
            var drawings = plane.content.drawings
            for i in drawings.indices { try drawings[i].mapImages(blur) }
            let coverage = drawings.reduce(CIImage.empty()) { $1.image.composited(over:$0) }
            guard let depth = k.blurredDepth.apply(extent:extent,arguments:[try blur(weighted),coverage]) else { throw CocoaError(.coderInvalidValue) }
            result[index].depth = depth
            result[index].content = PreparedEffectImage(drawings:drawings,extent:extent,padding:0,dynamicRange:plane.content.dynamicRange)
        }
        return result
    }

    /// Each step selects, at every pixel, one plane in far-to-near order.
    private static func depthSteps(_ planes: [Plane], extent: CGRect) throws -> [(winner: CIImage, indices: [Int])] {
        let k = try kernels.get()
        let exhausted = CIImage(color: .black).cropped(to: extent)
        let others = Array(planes.indices)
        func tagged(_ index: Int) throws -> CIImage {
            guard let tagged = k.tagDepth.apply(extent: extent, arguments: [planes[index].depth, Double(index)])
            else { throw CocoaError(.coderInvalidValue) }
            return tagged
        }

        // A bitonic sorting network compares independent pairs in the same pass. Each pixel
        // keeps the original far-to-near order, including the input index for equal depths.
        var sorted = try others.map(tagged)
        if sorted.count > 1 {
            let count = 1 << (Int.bitWidth - (sorted.count - 1).leadingZeroBitCount)
            sorted.append(contentsOf: repeatElement(exhausted, count: count - sorted.count))
            var width = 2
            while width <= count {
                var stride = width / 2
                while stride > 0 {
                    for left in sorted.indices where left & stride == 0 {
                        let right = left | stride
                        let a = sorted[left], b = sorted[right]
                        let farFirst = left & width == 0
                        guard let far = k.orderDepth.apply(extent: extent, arguments: [a, b, 1]),
                              let near = k.orderDepth.apply(extent: extent, arguments: [a, b, 0])
                        else { throw CocoaError(.coderInvalidValue) }
                        sorted[left] = farFirst ? far : near
                        sorted[right] = farFirst ? near : far
                    }
                    stride /= 2
                }
                width *= 2
            }
            sorted.removeLast(count - others.count)
        }
        return sorted.map { ($0, others) }
    }

    /// The parts of `groups` that lie behind the planes of `reference` at each pixel: what an object
    /// reading the composition behind it sees, without what is nearer than it. A plane extends beyond
    /// the object's coverage, as the object also reads the composition around it.
    static func behind(_ groups: [Group], reference: Group) throws -> [Group] {
        let k = try kernels.get()
        let everywhere = CIImage(color: .white)
        let depths = try reference.surfaces.flatMap(\.planes).map { plane in
            let mapping = plane.geometry.mapping
            guard let depth = k.depth.apply(extent: mapping.extent, arguments: [mapping, everywhere])
            else { throw CocoaError(.coderInvalidValue) }
            return depth
        }
        guard var nearest = depths.first else { return groups }
        for depth in depths.dropFirst() {
            guard let value = k.depthNearer.apply(extent: nearest.extent.union(depth.extent), arguments: [nearest, depth])
            else { throw CocoaError(.coderInvalidValue) }
            nearest = value
        }
        return try groups.map { group in
            Group(surfaces: try group.surfaces.map { surface in
                Surface(planes: try surface.planes.map { plane in
                    var value = plane
                    guard let depth = k.depthBehind.apply(extent: plane.depth.extent, arguments: [plane.depth, nearest])
                    else { throw CocoaError(.coderInvalidValue) }
                    value.depth = depth
                    return value
                })
            }, opacity: group.opacity)
        }
    }

    static func composite(_ planes: [Plane], over backdrop: CIImage) throws -> CIImage {
        guard !planes.isEmpty else { return backdrop }
        let planes = try focus(SpatialLighting.illuminate(planes))
        let k = try kernels.get()
        let extent = backdrop.extent
        func blend(_ paint: CIImage, over behind: CIImage, mask: CIImage) -> CIImage {
            paint.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: behind, kCIInputMaskImageKey: mask,
            ]).cropped(to: extent)
        }
        if planes.count == 1 || planes.allSatisfy({ $0.constantDepth != nil }) {
            return try planes.sorted { ($0.constantDepth ?? 0) > ($1.constantDepth ?? 0) }
                .reduce(backdrop) { behind, plane in
                    guard let mask = k.depthMask.apply(extent: extent, arguments: [plane.depth])
                    else { throw CocoaError(.coderInvalidValue) }
                    return blend(plane.content.composited(over: behind, opacity: plane.opacity), over: behind, mask: mask)
                }
        }
        var result = backdrop
        for step in try depthSteps(planes, extent: extent) {
            // Multiple draws read this same completed depth step.
            let behind = result.insertingTiledIntermediate()
            result = behind
            for index in step.indices {
                let plane = planes[index]
                guard let mask = k.selection.apply(extent: extent, arguments: [step.winner, Double(index)])
                else { throw CocoaError(.coderInvalidValue) }
                let paint = plane.content.composited(over: behind, opacity: plane.opacity)
                result = blend(paint, over: result, mask: mask)
            }
        }
        return result
    }

    /// Apply one object's opacity once, even when its surfaces cross other objects in depth.
    static func composite(_ groups: [Group], over backdrop: CIImage) throws -> CIImage {
        struct Entry {
            var plane: Plane
            let group: Int
            let surface: Int
        }
        struct Branch {
            let enabled: [Bool]
            var image: CIImage
        }
        guard groups.allSatisfy({ $0.opacity.isFinite && (0...1).contains($0.opacity) })
        else { throw CocoaError(.coderInvalidValue) }
        var entries: [Entry] = []
        var surfaceKey = 0
        for (groupIndex, group) in groups.enumerated() {
            for surface in group.surfaces {
                for var plane in surface.planes {
                    plane.opacity = group.opacity
                    entries.append(Entry(plane: plane, group: groupIndex, surface: surfaceKey))
                }
                surfaceKey += 1
            }
        }
        guard !entries.isEmpty else { return backdrop }
        let illuminated = try focus(SpatialLighting.illuminate(entries.map(\.plane), surfaceKeys: entries.map(\.surface)))
        for index in entries.indices { entries[index].plane = illuminated[index] }
        let specialGroups = groups.indices.filter { group in
            groups[group].opacity > 0 && groups[group].opacity < 1 && entries.filter { $0.group == group }.count > 1
        }
        let specialIndex = Dictionary(uniqueKeysWithValues: specialGroups.enumerated().map { ($0.element, $0.offset) })
        let k = try kernels.get()
        let extent = backdrop.extent
        let clear = CIImage(color: .clear).cropped(to: extent)
        func blend(_ paint: CIImage, over behind: CIImage, mask: CIImage) -> CIImage {
            paint.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: behind, kCIInputMaskImageKey: mask,
            ]).cropped(to: extent)
        }

        let steps = try depthSteps(entries.map(\.plane), extent: extent)
        let winners = steps.map(\.winner)

        // Source-over is affine in the backdrop. Its independent group opacities can be
        // accumulated without enumerating every combination of group visibility.
        let sourceOverOnly = entries.allSatisfy { entry in
            entry.plane.content.drawings.allSatisfy {
                $0.blendMode == .normal
            }
        }
        if sourceOverOnly {
            let white = CIImage(color: .white).cropped(to: extent)
            var transmission = Array(repeating: white, count: groups.count)
            let images = entries.map { $0.plane.content.image }
            var accumulated = clear
            func product(_ current: CIImage, _ group: Int) throws -> CIImage {
                guard let result = k.groupFactorProduct.apply(extent: extent,
                    arguments: [current, transmission[group], groups[group].opacity])
                else { throw CocoaError(.coderInvalidValue) }
                return result
            }
            for step in winners.indices.reversed() {
                var prefix = [white]
                for group in groups.indices { prefix.append(try product(prefix[prefix.count - 1], group)) }
                var suffix = Array(repeating: white, count: groups.count + 1)
                for group in groups.indices.reversed() { suffix[group] = try product(suffix[group + 1], group) }
                for (index, entry) in entries.enumerated() {
                    let group = entry.group, opacity = groups[group].opacity
                    guard opacity > 0 else { continue }
                    guard let color = k.groupAccumulate.apply(extent: extent,
                        arguments: [accumulated, images[index], transmission[group], prefix[group], suffix[group + 1], winners[step], Double(index), opacity]),
                          let next = k.groupTransmission.apply(extent: extent,
                        arguments: [transmission[group], images[index], winners[step], Double(index)])
                    else { throw CocoaError(.coderInvalidValue) }
                    accumulated = color
                    transmission[group] = next
                }
            }
            var combined = white
            for group in groups.indices { combined = try product(combined, group) }
            guard let result = k.groupFinish.apply(extent: extent, arguments: [accumulated, backdrop, combined])
            else { throw CocoaError(.coderInvalidValue) }
            return result
        }

        let selections: [[CIImage]] = try winners.map { winner in
            try entries.indices.map { index in
                guard let mask = k.selection.apply(extent: extent, arguments: [winner, Double(index)])
                else { throw CocoaError(.coderInvalidValue) }
                return mask
            }
        }

        var remaining = Array(repeating: clear, count: specialGroups.count)
        var endings = Array(repeating: Array(repeating: clear, count: specialGroups.count), count: selections.count)
        for step in selections.indices.reversed() {
            for (special, group) in specialGroups.enumerated() {
                var current = clear
                for index in entries.indices where entries[index].group == group {
                    current = selections[step][index].composited(over: current)
                }
                endings[step][special] = current.applyingFilter("CISourceOutCompositing", parameters: [
                    kCIInputBackgroundImageKey: remaining[special],
                ]).cropped(to: extent)
                remaining[special] = current.composited(over: remaining[special])
            }
        }

        var branches = [Branch(enabled: [], image: backdrop)]
        for _ in specialGroups {
            branches = branches.flatMap { branch in
                [Branch(enabled: branch.enabled + [false], image: branch.image),
                 Branch(enabled: branch.enabled + [true], image: branch.image)]
            }
        }
        let indices = Dictionary(uniqueKeysWithValues: branches.enumerated().map { ($0.element.enabled, $0.offset) })
        var pairs = Array(repeating: [(Int, Int)](), count: specialGroups.count)
        for special in specialGroups.indices {
            for (index, branch) in branches.enumerated() where !branch.enabled[special] {
                var enabled = branch.enabled
                enabled[special] = true
                guard let other = indices[enabled] else { throw CocoaError(.coderInvalidValue) }
                pairs[special].append((index, other))
            }
        }

        for step in selections.indices {
            for branchIndex in branches.indices {
                let behind = branches[branchIndex].image.insertingTiledIntermediate()
                var result = behind
                for index in steps[step].indices {
                    let entry = entries[index]
                    let opacity = groups[entry.group].opacity
                    guard opacity > 0 else { continue }
                    if let special = specialIndex[entry.group], !branches[branchIndex].enabled[special] { continue }
                    let paint = entry.plane.content.composited(over: behind,
                        opacity: specialIndex[entry.group] == nil ? opacity : 1)
                    result = blend(paint, over: result, mask: selections[step][index])
                }
                branches[branchIndex].image = result
            }
            for (special, group) in specialGroups.enumerated() {
                let opacity = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: groups[group].opacity)).cropped(to: extent)
                for (without, with) in pairs[special] {
                    let a = branches[without].image, b = branches[with].image
                    let mixed = blend(b, over: a, mask: opacity)
                    branches[without].image = blend(mixed, over: a, mask: endings[step][special])
                    branches[with].image = blend(mixed, over: b, mask: endings[step][special])
                }
            }
        }
        return branches[0].image
    }
}

/// A runtime-sized set of source-over inputs cannot be passed to a single CIKernel.
