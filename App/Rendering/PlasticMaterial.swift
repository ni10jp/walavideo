import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import simd
import WalavideoCore

/// The distance to the current outline gives the surface its normal and height profile.
/// Lighting uses the normal. Reflection and refraction read the background supplied by the compositor.
enum PlasticMaterial {
    // MARK: Light (section 4)

    struct Light: Equatable {
        var diffuse: Double
        var specular: Double
        var reflection: Double
    }

    private static let refractiveIndex = 1.59

    /// Diffuse, specular and reflection weight for a front-facing normal (x right, y down).
    static func light(normalX inputX: Double, normalY inputY: Double, gloss: Double) -> Light {
        let length = hypot(inputX, inputY)
        let nx = inputX / max(length, 1), ny = inputY / max(length, 1)
        let nz = sqrt(max(0, 1 - nx * nx - ny * ny))
        let sinp = min(1, hypot(nx, ny))
        let lz = sqrt(0.5), ly = lz
        let halfLength = hypot(ly, lz + 1)
        let hy = ly / halfLength, hz = (lz + 1) / halfLength
        let ndl = ny * ly + nz * lz
        let opposite = -ny * ly + nz * lz
        let cosT = sqrt(1 - (1 - nz * nz) / (refractiveIndex * refractiveIndex))
        let rs = (nz - refractiveIndex * cosT) / (nz + refractiveIndex * cosT)
        let rp = (refractiveIndex * nz - cosT) / (refractiveIndex * nz + cosT)
        let fresnel = (rs * rs + rp * rp) / 2
        let f0 = pow((refractiveIndex - 1) / (refractiveIndex + 1), 2)
        let face = 1 - f0
        let sky = 1 - 0.35 + 0.35 * (0.5 + 0.5 * nz)
        let diffuse = (0.48 * sky + 0.52 * (max(ndl, 0) + max(opposite, 0)) * 0.5 / lz) * (1 - fresnel)
        let roughness = 0.65 / (1 + 0.7 * max(0, gloss))
        let alpha = roughness * roughness
        let alpha2 = alpha * alpha + 0.12 * 0.12
        let fresnelHalf = f0 + (1 - f0) * pow(1 - hz, 5)
        func smith(_ n: Double) -> Double {
            n > 0 ? 2 * n / (n + sqrt(alpha2 + (1 - alpha2) * n * n)) : 0
        }
        func lobe(_ nh: Double, _ nl: Double) -> Double {
            guard nh > 0, nl > 0 else { return 0 }
            let denom = 1 + (alpha2 - 1) * nh * nh
            return alpha2 / (Double.pi * denom * denom) * smith(nz) * smith(nl) * fresnelHalf / (4 * max(nz, 0.0001))
        }
        let key = 3 * (lobe(ny * hy + nz * hz, ndl) + lobe(-ny * hy + nz * hz, opposite))
        let ry = 2 * nz * ny, rz = 2 * nz * nz - 1
        let windowLength = hypot(0.5, 0.84), dy = 0.5 / windowLength, dz = 0.84 / windowLength
        let window = fresnel * (0.15 + 0.45 * gloss) * 0.5
            * (exp((ry * dy + rz * dz - 1) / 0.18) + exp((-ry * dy + rz * dz - 1) / 0.18))
        return Light(diffuse: face + (diffuse - face) * 0.75,
                     specular: key + window, reflection: asin(sinp) / (Double.pi / 2))
    }

    private static func faceGlow(gloss: Double) -> Double {
        let roughness = 0.65 / (1 + 0.7 * max(0, gloss))
        let alpha = roughness * roughness
        let source = pow(tan(Double.pi / 9), 2)
        let f0 = pow((refractiveIndex - 1) / (refractiveIndex + 1), 2)
        return f0 * 0.12 * source / (source + alpha * alpha)
    }

    // MARK: Edge (section 3.2)

    /// NemUI's default profile ratio. Walavideo specifies the resulting bevel width directly.
    private static let roundness = 0.625

    static func edgeEase(roundness: Double) -> Double {
        0.6 * min(max((1 - roundness) / 0.85, 0), 1)
    }

    /// `tan φ` at the place `tau` of the edge, 0 at the face and 1 at the outline.
    static func slope(tau: Double, roundness: Double) -> Double {
        let t = min(max(tau, 0), 1)
        let ease = edgeEase(roundness: roundness)
        let sine = min((t < ease ? t * t / (2 * ease) : t - ease / 2) / (1 - ease / 2), sin(1.56))
        return sine / (1 - sine * sine).squareRoot()
    }

    /// The light for every normal, baked once per gloss: texel `i` holds the normal `-1 + 2i/127`.
    static let tableSize = 128
    private final class LightingTables: @unchecked Sendable {
        let images = NSCache<NSNumber, CIImage>()
        init() { images.totalCostLimit = 4 * 1024 * 1024 }
    }
    private static let lightingTables = LightingTables()

    static func lookupTable(gloss: Double) -> CIImage {
        let key = NSNumber(value: gloss)
        if let table = lightingTables.images.object(forKey: key) { return table }
        let size = tableSize
        var data = [Float](repeating: 1, count: size * size * 4)
        for row in 0..<size {
            let y = -1 + 2 * Double(size - 1 - row) / Double(size - 1)
            for column in 0..<size {
                let x = -1 + 2 * Double(column) / Double(size - 1)
                let value = light(normalX: x, normalY: y, gloss: gloss)
                let index = (row * size + column) * 4
                data[index] = Float(value.diffuse)
                data[index + 1] = Float(value.specular)
                data[index + 2] = Float(value.reflection)
            }
        }
        let rowBytes = size * 4 * MemoryLayout<Float>.size
        let table = CIImage(bitmapData: data.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: rowBytes,
                            size: CGSize(width: size, height: size), format: .RGBAf, colorSpace: nil)
        lightingTables.images.setObject(table, forKey: key, cost: rowBytes * size)
        return table
    }

    // MARK: Surface

    /// The lengths of the surface, all from the object's boundary.
    struct Dimensions: Equatable {
        /// The reference radius: half the shorter side of the object's boundary.
        var radius: Double
        var bevel: Double
        /// The blur that takes the creases out of the distance (section 3.3).
        var sigma: Double
        /// How far the distance is followed, in pixels.
        var reach: Double

        init(objectBounds: CGRect, bevelThickness: Double) {
            radius = Double(min(objectBounds.width, objectBounds.height)) / 2
            bevel = min(radius, min(max(bevelThickness, 0), 100))
            sigma = 0.12 * radius
            reach = max(bevel + 3 * sigma, radius).rounded(.up) + 1
        }

        /// The local thickness maximum is calculated on a grid fixed by the input bounds.
        var scale: Int { max(1, Int(((radius + 3 * sigma + 2) / 48).rounded(.up))) }
    }

    /// Full-resolution signed distance to the current coverage, inside positive. The filter's
    /// distance is to the opposite pixel centre; the boundary lies half a pixel between centres.
    static func field(shape: CIImage, extent: CGRect, dimensions: Dimensions, diamondCut: Bool = false) -> CIImage {
        let mask = shape.cropped(to: extent).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ]).cropped(to: extent)
        let fineReach = dimensions.reach > 1000 ? 256 : dimensions.reach
        let signed = mask.applyingFilter("CISignedDistanceGradientFromRedMask", parameters: [
            "inputMaximumDistance": fineReach,
        ])
        let coarse: CIImage
        if dimensions.reach > fineReach {
            let scale = 1000 / dimensions.reach
            coarse = mask.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .applyingFilter("CISignedDistanceGradientFromRedMask", parameters: ["inputMaximumDistance": 1000])
                .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
                .samplingLinear()
        } else {
            coarse = signed
        }
        guard let distance = kernels.distance.apply(extent: extent, roiCallback: { _, rect in rect },
            arguments: [signed, coarse, Float(fineReach), Float(dimensions.reach)])
        else { preconditionFailure("Configured distance kernel must produce an image.") }
        // The exact distance locates the cut. Smooth only its sampled gradient over a few pixels
        // to remove spokes caused by differentiating a pixel-grid outline.
        let normalSigma = diamondCut ? min(dimensions.sigma, 1.5) : dimensions.sigma
        let blurred = distance.clampedToExtent().applyingGaussianBlur(sigma: normalSigma).cropped(to: extent)
        let scale = CGFloat(dimensions.scale)
        let small = distance.samplingLinear().transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        let span = (dimensions.radius / Double(dimensions.scale)).rounded(.up) * 2 + 1
        let thickness = small.clampedToExtent().applyingFilter("CIMorphologyRectangleMaximum", parameters: [
            "inputWidth": span, "inputHeight": span,
        ]).transformed(by: CGAffineTransform(scaleX: scale, y: scale)).cropped(to: extent)
        guard let result = kernels.pair.apply(extent: extent, roiCallback: { _, rect in rect },
                                              arguments: [blurred, distance, thickness])
        else { preconditionFailure("Configured distance field kernel must produce an image.") }
        return result
    }

    // MARK: Body and reflection

    /// What the kernels that read the distance field need: the lengths, the edge's profile and how much
    /// of the bevel an edge keeps by the direction it faces (+x, -x, +y, -y; x to the right, y downward).
    private struct SurfaceShape {
        static let edgeEase = Float(PlasticMaterial.edgeEase(roundness: PlasticMaterial.roundness))
        static let diamondRidge = edgeEase * 0.5 + (1 - edgeEase * 0.5) * Float(0.5.squareRoot())

        let reach: Float
        let radius: Float
        let bevel: Float
        let ease: Float
        /// Zero for a round edge. For a cut edge, invert sin(phi) on the circular part at 45°.
        let ridge: Float
        let directions: CIVector
        let spatialMatrix: simd_double4x4
        let spatialOffsets: CIImage

        init(_ dimensions: Dimensions, _ plastic: ColorMaterial.Plastic, spatialMatrix: simd_double4x4, spatialOffsets: CIImage) {
            self.spatialMatrix = spatialMatrix; self.spatialOffsets = spatialOffsets
            reach = Float(dimensions.reach)
            radius = Float(dimensions.radius)
            bevel = Float(dimensions.bevel)
            ease = Self.edgeEase
            ridge = plastic.diamondCut ? Self.diamondRidge : 0
            func fraction(_ percent: Double) -> CGFloat { CGFloat(min(max(percent, 0), 100) / 100) }
            directions = CIVector(x: fraction(plastic.bevelXPositivePercent), y: fraction(plastic.bevelXNegativePercent),
                                  z: fraction(plastic.bevelYPositivePercent), w: fraction(plastic.bevelYNegativePercent))
        }

        var arguments: [Any] { [reach, radius, bevel, ease, ridge, directions] + SpatialSurface.rows(spatialMatrix) + [spatialOffsets] }
    }

    private static func prepared(shape: CIImage, material: ColorMaterial, objectBounds: CGRect, extent: CGRect, spatialMatrix: simd_double4x4, spatialOffsets: CIImage)
        -> (field: CIImage, table: CIImage, shape: SurfaceShape, dimensions: Dimensions) {
        let dimensions = Dimensions(objectBounds: objectBounds, bevelThickness: material.plastic.bevelThickness)
        let distance = field(shape: shape, extent: extent, dimensions: dimensions, diamondCut: material.plastic.diamondCut)
            .insertingTiledIntermediate()
            .clampedToExtent()
        let gloss = min(max(material.plastic.glossPercent, 0), 100) / 100
        return (distance, lookupTable(gloss: gloss).samplingLinear(), SurfaceShape(dimensions, material.plastic, spatialMatrix:spatialMatrix,spatialOffsets:spatialOffsets), dimensions)
    }

    private static func box(_ objectBounds: CGRect) -> CIVector {
        CIVector(x: objectBounds.minX, y: objectBounds.maxY, z: objectBounds.width, w: objectBounds.height)
    }

    /// Where on the background each pixel reflects and how strongly, as a premultiplied image: the
    /// weight is the alpha and the weighted offset in pixels the colour.
    private static func reflectionField(_ distance: CIImage, _ table: CIImage, _ shape: SurfaceShape,
                                        material: ColorMaterial, extent: CGRect) -> CIImage {
        let tableRect = table.extent
        let amount = Float(min(max(material.plastic.reflectionPercent, 0), 100) / 100)
        guard let reflection = kernels.rim.apply(extent: extent,
            roiCallback: { index, rect in index == 1 ? tableRect : rect.insetBy(dx: -4, dy: -4) },
            arguments: [distance, table] + shape.arguments + [amount])
        else { preconditionFailure("Configured plastic kernels must produce an image.") }
        return reflection
    }

    /// The shaded plastic and the field that tells `reflect` where on the backdrop each pixel
    /// reflects, and how strongly.
    static func render(shape: CIImage, tint: CIImage, coverage: CIImage, material: ColorMaterial,
                       objectBounds: CGRect, extent: CGRect, spatialMatrix: simd_double4x4 = matrix_identity_double4x4, spatialOffsets: CIImage = .empty()) -> (image: CIImage, reflection: CIImage) {
        let surface = prepared(shape: shape, material: material, objectBounds: objectBounds, extent: extent, spatialMatrix:spatialMatrix,spatialOffsets:spatialOffsets)
        let tableRect = surface.table.extent
        guard let image = kernels.body.apply(extent: extent,
            roiCallback: { index, rect in
                switch index {
                case 2: rect.insetBy(dx: -4, dy: -4)
                case 3: tableRect
                case 4: rect.insetBy(dx:-2,dy:-2)
                default: rect
                }
            },
            arguments: [tint, coverage, surface.field, surface.table] + surface.shape.arguments
                + [box(objectBounds), Float(light(normalX: 0, normalY: 0, gloss: material.plastic.glossPercent / 100).specular),
                   Float(faceGlow(gloss: material.plastic.glossPercent / 100)),
                   Float(min(max(material.plastic.glossPercent, 0), 100) / 100)])
        else { preconditionFailure("Configured plastic kernels must produce an image.") }
        return (image, reflectionField(surface.field, surface.table, surface.shape, material: material, extent: extent))
    }

    /// How far, in pixels, the reflection can read from where it is drawn.
    static let farthestReflection: CGFloat = 380

    /// Adds the reflection of the background to the body (section 5). The background is read as a
    /// table of colours, never as a picture, so it is blurred first.
    static func reflect(_ body: CIImage, field: CIImage, backdrop: CIImage) -> CIImage {
        let table = backdrop.clampedToExtent().applyingGaussianBlur(sigma: 24)
        let reach = farthestReflection + 2
        guard let image = kernels.reflect.apply(extent: body.extent,
            roiCallback: { index, rect in index == 2 ? rect.insetBy(dx: -reach, dy: -reach) : rect },
            arguments: [body, field, table])
        else { preconditionFailure("Configured reflection kernel must produce an image.") }
        return image
    }

    // MARK: Clear (section 6.2)

    private static let plateThickness: Float = 6
    private static let refractiveIndexForPlate: Float = 1.59

    /// The height of the edge at each place of it, 1 at the face and 0 at the outline (section 3.2).
    private static func heightTable(ridge: Double) -> CIImage {
        let size = 256, steps = 16
        var remaining = [Double](repeating: 0, count: size)
        var sum = 0.0
        for cell in stride(from: size - 1, through: 1, by: -1) {
            for step in 0..<steps {
                let upper = (Double(cell) - Double(step) / Double(steps)) / Double(size - 1)
                let lower = min(upper, max(ridge, upper - 1 / Double(steps * (size - 1))))
                sum += slope(tau: (upper + lower) / 2, roundness: roundness) * (upper - lower)
            }
            remaining[cell - 1] = sum
        }
        var data = [Float](repeating: 1, count: size * 4)
        for index in 0..<size { data[index * 4] = Float(sum > 0 ? remaining[index] / sum : 0) }
        return CIImage(bitmapData: data.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: size * 16,
                       size: CGSize(width: size, height: 1), format: .RGBAf, colorSpace: nil).samplingLinear()
    }

    private static let roundHeightTable = heightTable(ridge: 0)
    private static let diamondHeightTable = heightTable(ridge: Double(SurfaceShape.diamondRidge))

    /// The finished clear plastic within `coverage`: the backdrop blurred and lifted with the colour
    /// over it, read through the edge where the plate bends it, with the reflection added, and the
    /// glass's shine and shade over that. `backdrop` and `contrastImage` lie in the drawing's coordinates.
    static func renderClear(shape: CIImage, tint: CIImage, coverage: CIImage, material: ColorMaterial,
                            backdrop: CIImage, contrastImage: CIImage?, objectBounds: CGRect, extent: CGRect,
                            spatialMatrix: simd_double4x4 = matrix_identity_double4x4, spatialOffsets: CIImage = .empty()) -> CIImage {
        let surface = prepared(shape: shape, material: material, objectBounds: objectBounds, extent: extent, spatialMatrix:spatialMatrix,spatialOffsets:spatialOffsets)
        let tableRect = surface.table.extent
        let heights = material.plastic.diamondCut ? diamondHeightTable : roundHeightTable
        let heightRect = heights.extent
        let slope = (refractiveIndexForPlate * refractiveIndexForPlate - 1).squareRoot()
        let faceDiffuse = Float(light(normalX: 0, normalY: 0, gloss: 0).diffuse)
        guard let overlay = kernels.overlay.apply(extent: extent,
                roiCallback: { index, rect in
                    switch index {
                    case 1: rect.insetBy(dx: -4, dy: -4)
                    case 2: tableRect
                    case 3: rect.insetBy(dx:-2,dy:-2)
                    default: rect
                    }
                },
                arguments: [coverage, surface.field, surface.table] + surface.shape.arguments
                    + [box(objectBounds), faceDiffuse,
                       Float(light(normalX: 0, normalY: 0, gloss: material.plastic.glossPercent / 100).specular),
                       Float(min(max(material.plastic.glossPercent, 0), 100) / 100)]),
              let refraction = kernels.refraction.apply(extent: extent,
                roiCallback: { index, rect in
                    switch index {
                    case 0: rect.insetBy(dx: -4, dy: -4)
                    case 1: tableRect
                    case 3: rect.insetBy(dx:-2,dy:-2)
                    default: heightRect
                    }
                },
                arguments: [surface.field, surface.table, heights] + surface.shape.arguments
                    + [plateThickness, slope])
        else { preconditionFailure("Configured clear plastic kernels must produce an image.") }
        // How far, in pixels, the glass reads the backdrop through its edge.
        let reach = (CGFloat(plateThickness) + CGFloat(surface.dimensions.bevel)) * CGFloat(slope) * 1.05 + 2
        let reflection = reflectionField(surface.field, surface.table, surface.shape, material: material, extent: extent)
        let glass = clear(tint: tint, coverage: coverage, refraction: refraction, reflection: reflection,
                          reach: reach, backdrop: backdrop, contrastImage: contrastImage)
            .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: coverage])
        return overlay.composited(over: glass).cropped(to: extent)
    }

    /// The glass itself. `refraction` is premultiplied: its alpha is how much the edge's refraction
    /// replaces the face, its colour the weighted offset inward in pixels.
    private static func clear(tint: CIImage, coverage: CIImage, refraction: CIImage, reflection: CIImage,
                              reach: CGFloat, backdrop: CIImage, contrastImage: CIImage?) -> CIImage {
        let source = backdrop.clampedToExtent()
        let near = source.applyingGaussianBlur(sigma: 16)
        let table = source.applyingGaussianBlur(sigma: 24)
        let nearReach = reach + 2
        let farReach = farthestReflection + 2
        guard let image = kernels.clear.apply(extent: coverage.extent,
            roiCallback: { index, rect in
                switch index {
                case 4: rect.insetBy(dx: -nearReach, dy: -nearReach)
                case 5: rect.insetBy(dx: -farReach, dy: -farReach)
                default: rect
                }
            },
            arguments: [tint, coverage, refraction, reflection, near, table])
        else { preconditionFailure("Configured clear plastic kernel must produce an image.") }
        guard let reference = contrastImage else { return image }
        let overlap = coverage.extent.intersection(reference.extent)
        guard !overlap.isEmpty else { return image }

        // Use the content that overlaps the glass to choose a fill for its entire face.
        let average = CIFilter.areaAverage()
        average.inputImage = reference.applyingFilter("CISourceInCompositing",
            parameters: [kCIInputBackgroundImageKey: coverage])
        average.extent = overlap
        guard let color = average.outputImage,
              let result = kernels.contrast.apply(extent: coverage.extent,
                roiCallback: { _, rect in rect }, arguments: [image, color.clampedToExtent()])
        else { preconditionFailure("Configured contrast filter and kernel must produce an image.") }
        return result
    }

    // MARK: Kernels

    private struct Kernels {
        let distance: CIKernel
        let body: CIKernel
        let rim: CIKernel
        let reflect: CIKernel
        let pair: CIKernel
        let overlay: CIKernel
        let refraction: CIKernel
        let clear: CIKernel
        let contrast: CIKernel
    }

    private static let kernels = Kernels(
        distance: kernel(distanceSource, named: "distance"),
        body: kernel(bodySource, named: "body"), rim: kernel(rimSource, named: "rim"),
        reflect: kernel(reflectSource, named: "reflection"), pair: kernel(pairSource, named: "pair"),
        overlay: kernel(overlaySource, named: "overlay"),
        refraction: kernel(refractionSource, named: "refraction"), clear: kernel(clearSource, named: "clear"),
        contrast: kernel(contrastSource, named: "contrast"))

    private static func kernel(_ source: String, named name: String) -> CIKernel {
        do {
            guard let kernel = try CIKernel.kernels(withMetalString: header + source + footer).first else {
                preconditionFailure("Missing built-in \(name) kernel.")
            }
            return kernel
        } catch { preconditionFailure("Invalid built-in \(name) kernel: \(error)") }
    }

    private static let header = """
        #include <metal_stdlib>
        #include <CoreImage/CoreImage.h>
        using namespace metal;
        extern "C" { namespace coreimage {

        float walavideoSmoother(float x) {
            x = clamp(x, 0.0f, 1.0f);
            return x * x * x * (x * (x * 6.0f - 15.0f) + 10.0f);
        }

        float3 walavideoEncode(float3 x) {
            x = max(x, 0.0f);
            return select(1.055f * pow(x, 1.0f / 2.4f) - 0.055f, 12.92f * x, x <= 0.0031308f);
        }

        float3 walavideoDecode(float3 x) {
            x = max(x, 0.0f);
            return select(pow((x + 0.055f) / 1.055f, 2.4f), x / 12.92f, x <= 0.04045f);
        }

        float3 walavideoSaturate(float3 c, float amount) {
            float grey = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
            return max(grey + (c - grey) * amount, 0.0f);
        }

        struct WalavideoSurface {
            float3 light;
            float tau;
            float2 gradient;
            float2 normal;
            float width;
            float depth;
            float ridge;
            float cutRamp;
        };

        // Locate the edge on the original distance. The filtered distance supplies only the direction.
        WalavideoSurface walavideoSurface(sampler field, sampler table, float2 p, float reach, float radius,
                                          float bevel, float ease, float ridge, float4 directions,
                                          float4 sx, float4 sy, float4 sz, sampler offsets) {
            float4 here = field.sample(field.transform(p));
            bool cut = ridge > 0.0f;
            float step = clamp(0.12f * radius, 1.0f, 4.0f);
            float right = field.sample(field.transform(p + float2(step, 0))).r;
            float left = field.sample(field.transform(p - float2(step, 0))).r;
            float up = field.sample(field.transform(p + float2(0, step))).r;
            float down = field.sample(field.transform(p - float2(0, step))).r;
            float2 gradient = reach * (0.5f / step) * float2(right - left, up - down);
            float magnitude = length(gradient);
            float depth = reach * here.g;
            float2 outward = magnitude > 0.0001f ? float2(-gradient.x, gradient.y) / magnitude : float2(0.0f);
            float keep = outward.x * outward.x * (outward.x > 0.0f ? directions.x : directions.y)
                + outward.y * outward.y * (outward.y > 0.0f ? directions.z : directions.w);
            float width = min(bevel, max(0.0f, reach * here.b)) * keep;
            float tau = clamp(1.0f - depth / max(width, 0.0001f), 0.0f, 1.0f);
            float sine = min((tau < ease ? tau * tau / (2.0f * ease) : tau - ease * 0.5f) / (1.0f - ease * 0.5f), 0.999942f);
            // Join the flat face to the cut over the first 1.25 pixels of the sloping edge.
            float cutRamp = cut ? smoothstep(0.0f, 1.25f, (tau - ridge) * width) : 1.0f;
            float lean = sine * rsqrt(1.0f - sine * sine) * min(width, 1.0f) * cutRamp;
            float3 normal = normalize(float3(-lean * gradient.x, lean * gradient.y, 1.0f));
            float3 hereOffset = offsets.sample(offsets.transform(p)).rgb;
            float3 tangentRight = float3(sx.x,sy.x,sz.x) + offsets.sample(offsets.transform(p+float2(1,0))).rgb-hereOffset;
            float3 tangentUp = float3(sx.y,sy.y,sz.y) + offsets.sample(offsets.transform(p+float2(0,1))).rgb-hereOffset;
            float3 front = cross(tangentRight,tangentUp);
            tangentRight = length(tangentRight)>0 ? normalize(tangentRight):float3(1,0,0);
            tangentUp = tangentUp-tangentRight*dot(tangentUp,tangentRight);
            tangentUp = length(tangentUp)>0 ? normalize(tangentUp):float3(0,1,0);
            front = length(front)>0 ? normalize(front):float3(0,0,1);
            float3 spatialNormal = normalize(normal.x*tangentRight-normal.y*tangentUp-normal.z*front)*float3(1,-1,-1);
            float2 lookup = (spatialNormal.xy * 0.5f + 0.5f) * 127.0f + 0.5f;
            WalavideoSurface surface;
            surface.light = table.sample(lookup).rgb;
            // A short contact shadow grounds the cut edge, even with no background reflection.
            float contact = 1.0f - smoothstep(0.0f, 2.0f, depth);
            surface.light.r *= 1.0f - 0.3f * contact * min(width, 1.0f) * float(cut);
            surface.light.b = asin(clamp(length(normal.xy), 0.0f, 1.0f)) / (M_PI_F * 0.5f);
            surface.tau = tau;
            surface.gradient = gradient;
            surface.normal = normal.xy;
            surface.width = width;
            surface.depth = depth;
            surface.ridge = ridge;
            surface.cutRamp = cutRamp;
            return surface;
        }

        // The light is a window at a finite distance: it fades toward the right and the bottom.
        float walavideoHighlight(WalavideoSurface surface, float faceSpecular, float gloss, float2 p, float4 box) {
            float x = p.x - box.x;
            float y = box.y - p.y;
            float across = exp(-pow(x - 0.5f * box.z, 2.0f) / pow(max(0.8f * box.z, 1.0f), 2.0f));
            float down = exp(-pow(y - 0.5f * box.w, 2.0f) / pow(max(1.1f * box.w, 40.0f), 2.0f));
            float specular = max(0.0f, surface.light.g - faceSpecular) * across * down * 0.3f;
            if (surface.ridge > 0.0f) {
                float ridgeDepth = surface.width * (1.0f - surface.ridge);
                float spread = 1.0f - smoothstep(0.0f, 2.0f, abs(surface.depth - ridgeDepth));
                // Keep the ridge highlight on the sloping face, with the same transition as its normal.
                specular += 0.13f * (0.4f + 0.6f * gloss) * spread * surface.cutRamp
                    * min(abs(surface.gradient.y), 1.0f) * min(surface.width, 1.0f);
            }
            return specular;
        }

        """

    private static let footer = "\n}}\n"

    private static let pairSource = """
        // The blurred distance, the distance itself and the thickness, side by side.
        float4 walavideoPlasticPair(sampler blurred, sampler exact, sampler thickness,
                                    destination dest) [[ stitchable ]] {
            float2 p = dest.coord();
            return float4(blurred.sample(blurred.transform(p)).r, exact.sample(exact.transform(p)).r,
                          thickness.sample(thickness.transform(p)).r, 1.0f);
        }
        """

    private static let distanceSource = """
        float4 walavideoPlasticDistance(sampler fine, sampler coarse, float fineReach, float reach,
                                       destination dest) [[ stitchable ]] {
            float2 p = dest.coord();
            float near = -fine.sample(fine.transform(p)).r * fineReach;
            float far = -coarse.sample(coarse.transform(p)).r * reach;
            float d = mix(near, far, smoothstep(0.8f * fineReach, 0.95f * fineReach, abs(near))) / reach;
            d -= copysign(0.5f / reach, d);
            return float4(d, d, d, 1.0f);
        }
        """

    private static let bodySource = """
        float4 walavideoPlasticBody(sampler tint, sampler coverage, sampler field, sampler table,
                                    float reach, float radius, float bevel, float ease, float ridge,
                                    float4 directions, float4 sx, float4 sy, float4 sz, sampler offsets, float4 box, float faceSpecular, float faceGlow, float gloss,
                                    destination dest) [[ stitchable ]] {
            float2 p = dest.coord();
            WalavideoSurface surface = walavideoSurface(field, table, p, reach, radius, bevel, ease, ridge,
                                                        directions, sx, sy, sz, offsets);
            float4 paint = tint.sample(tint.transform(p));
            float cover = coverage.sample(coverage.transform(p)).a;
            float3 colour = paint.a > 0.0f ? paint.rgb / paint.a : float3(0.0f);
            float highlight = faceGlow + walavideoHighlight(surface, faceSpecular, gloss, p, box);
            float faceDiffuse = 1.0f - pow((1.59f - 1.0f) / (1.59f + 1.0f), 2.0f);
            float3 base = max(colour * (surface.light.r / faceDiffuse), 0.0f);
            float3 headroom = max(1.0f - base, 0.0f);
            // OKLab L from linear Display P3. Interpolate the two NemUI edge-light
            // strengths over the lightness range of its dark and light surfaces.
            float l = pow(max(dot(colour, float3(0.481379854f, 0.462118370f, 0.056501776f)), 0.0f), 1.0f / 3.0f);
            float m = pow(max(dot(colour, float3(0.228831945f, 0.653216813f, 0.117951242f)), 0.0f), 1.0f / 3.0f);
            float q = pow(max(dot(colour, float3(0.083945756f, 0.224165269f, 0.691888975f)), 0.0f), 1.0f / 3.0f);
            float lightness = 0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * q;
            float theme = smoothstep(0.36f, 0.79f, lightness);
            float edgeStrength = mix(0.48f, 0.19f, theme) * (0.45f + 0.95f * gloss);
            float sine2 = dot(surface.normal, surface.normal);
            float edge = (0.15f * sine2 + 0.69f * surface.normal.y * surface.normal.y) * edgeStrength;
            float brightest = max(max(colour.r, colour.g), max(colour.b, 1.0e-4f));
            float3 edgeColour = 0.3f + 0.7f * colour / brightest;
            float3 illumination = highlight + edge * edgeColour;
            float3 shaded = base + illumination * headroom / (headroom + illumination + 1.0e-8f);
            float shine = clamp(highlight, 0.0f, 1.0f) * cover;
            float alpha = paint.a + (1.0f - paint.a) * shine;
            return float4(shaded * paint.a + (1.0f - paint.a) * shine, alpha);
        }
        """

    private static let rimSource = """
        // Where on the background each pixel reflects, and how strongly: outward from the edge, near
        // the outline and farther the nearer the face.
        float4 walavideoPlasticRim(sampler field, sampler table, float reach, float radius, float bevel,
                                   float ease, float ridge, float4 directions, float4 sx, float4 sy, float4 sz, sampler offsets, float amount,
                                   destination dest) [[ stitchable ]] {
            float2 p = dest.coord();
            WalavideoSurface surface = walavideoSurface(field, table, p, reach, radius, bevel, ease, ridge,
                                                        directions, sx, sy, sz, offsets);
            float magnitude = length(surface.gradient);
            float weight = min(1.0f, surface.light.b * amount) * 0.35f;
            float travel = 70.0f + 310.0f * pow(1.0f - surface.tau, 1.5f);
            float2 offset = magnitude > 0.0001f ? -surface.gradient / magnitude * travel : float2(0.0f);
            return float4(offset * weight, 0.0f, weight);
        }
        """

    private static let overlaySource = """
        // The glass's shine, a white of the body's highlight, and its shade, a black wherever the light
        // on it is less than on the face.
        float4 walavideoClearOverlay(sampler coverage, sampler field, sampler table, float reach, float radius,
                                     float bevel, float ease, float ridge, float4 directions, float4 sx, float4 sy, float4 sz, sampler offsets, float4 box,
                                     float faceDiffuse, float faceSpecular, float gloss, destination dest) [[ stitchable ]] {
            float2 p = dest.coord();
            WalavideoSurface surface = walavideoSurface(field, table, p, reach, radius, bevel, ease, ridge,
                                                        directions, sx, sy, sz, offsets);
            float cover = coverage.sample(coverage.transform(p)).a;
            float sine2 = dot(surface.normal, surface.normal);
            float edge = (0.15f * sine2 + 0.69f * surface.normal.y * surface.normal.y)
                * 0.19f * (0.45f + 0.95f * gloss);
            float shine = min(1.0f, walavideoHighlight(surface, faceSpecular, gloss, p, box) * 2.0f + edge);
            float shade = surface.light.r < faceDiffuse ? (1.0f - surface.light.r / faceDiffuse) * 0.35f : 0.0f;
            return float4(shine, shine, shine, shine + shade * (1.0f - shine)) * cover;
        }
        """

    private static let refractionSource = """
        // Where the edge reads the background: inward by what the plate's thickness and the edge's
        // slope bend it, and how much of the face that replaces.
        float4 walavideoClearRefraction(sampler field, sampler table, sampler heights, float reach, float radius,
                                        float bevel, float ease, float ridge, float4 directions, float4 sx, float4 sy, float4 sz, sampler offsets, float thickness,
                                        float slope, destination dest) [[ stitchable ]] {
            float2 p = dest.coord();
            WalavideoSurface surface = walavideoSurface(field, table, p, reach, radius, bevel, ease, ridge,
                                                        directions, sx, sy, sz, offsets);
            float magnitude = length(surface.gradient);
            float height = heights.sample(float2(surface.tau * 255.0f + 0.5f, 0.5f)).r;
            float shift = (thickness + surface.width) * slope * (1.0f - height);
            float2 offset = magnitude > 0.0001f ? surface.gradient / magnitude * shift : float2(0.0f);
            float ramp = smoothstep(0.0f, 1.0f, surface.tau / 0.3f) * min(surface.width, 1.0f) * surface.cutRamp;
            return float4(offset * ramp, 0.0f, ramp);
        }
        """

    private static let clearSource = """
        // The glass at a place: the background blurred, lifted and a little more saturated, with the
        // colour over it, darker where the background is dark. Premultiplied, in linear values.
        float4 walavideoGlassAt(sampler near, float2 q, float3 colour, float opacity) {
            float4 behind = near.sample(near.transform(q));
            float behindAlpha = clamp(behind.a, 0.0f, 1.0f);
            float3 seen = behindAlpha > 1.0e-4f
                ? walavideoEncode(max(behind.rgb / behindAlpha, 0.0f)) : float3(0.0f);
            float3 lifted = walavideoSaturate(min(0.125f + 0.955f * seen, 1.0f), 1.06f);
            float lightness = clamp(dot(seen, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f, 1.0f) * behindAlpha;
            float3 tinted = walavideoSaturate(colour * (0.6f + 0.4f * lightness), 1.6f);
            float alpha = clamp(opacity + behindAlpha * (1.0f - opacity), 0.0f, 1.0f);
            if (alpha <= 1.0e-4f) { return float4(0.0f); }
            float3 encoded = (tinted * opacity + lifted * behindAlpha * (1.0f - opacity)) / alpha;
            return float4(walavideoDecode(encoded) * alpha, alpha);
        }

        float4 walavideoClearSurface(sampler tint, sampler coverage, sampler refraction, sampler reflection,
                                     sampler near, sampler table, destination dest) [[ stitchable ]] {
            float2 p = dest.coord();
            float4 paint = tint.sample(tint.transform(p));
            float coverAlpha = clamp(coverage.sample(coverage.transform(p)).a, 0.0f, 1.0f);
            float paintAlpha = clamp(paint.a, 0.0f, 1.0f);
            float opacity = (coverAlpha > 1.0e-4f && paintAlpha > 1.0e-4f)
                ? clamp(paintAlpha / coverAlpha, 0.0f, 1.0f) : 0.0f;
            float3 colour = opacity > 0.0f
                ? walavideoEncode(max(paint.rgb / paintAlpha, 0.0f)) : float3(1.0f);
            float4 surface = walavideoGlassAt(near, p, colour, opacity);
            float4 edge = refraction.sample(refraction.transform(p));
            float edgeAlpha = clamp(edge.a, 0.0f, 1.0f);
            if (edgeAlpha > 1.0e-4f) {
                float2 offset = edge.xy / edgeAlpha;
                float2 spread = offset * 0.045f;
                float4 red = walavideoGlassAt(near, p + offset - spread, colour, opacity);
                float4 green = walavideoGlassAt(near, p + offset, colour, opacity);
                float4 blue = walavideoGlassAt(near, p + offset + spread, colour, opacity);
                float refractedAlpha = clamp(max(red.a, max(green.a, blue.a)), 0.0f, 1.0f);
                float4 refracted = float4(red.r, green.g, blue.b, refractedAlpha);
                surface = mix(surface, refracted, edgeAlpha);
            }
            float4 rim = reflection.sample(reflection.transform(p));
            float rimAlpha = clamp(rim.a, 0.0f, 1.0f);
            if (rimAlpha > 1.0e-4f) {
                float4 behind = table.sample(table.transform(p + rim.xy / rimAlpha));
                float behindAlpha = clamp(behind.a, 0.0f, 1.0f);
                if (behindAlpha > 1.0e-4f) {
                    float3 seen = max(behind.rgb / behindAlpha, 0.0f);
                    float3 mirrored = walavideoSaturate(pow(walavideoEncode(seen), 1.8f), 1.25f);
                    float weight = rimAlpha * behindAlpha;
                    float3 surfaceEncoded = surface.a > 1.0e-4f
                        ? walavideoEncode(max(surface.rgb / surface.a, 0.0f)) : float3(0.0f);
                    float3 litOnSurface = walavideoDecode(surfaceEncoded + weight * mirrored) * surface.a;
                    float3 litAdded = walavideoDecode(weight * mirrored) * (1.0f - surface.a);
                    float addedAlpha = clamp(max(max(litAdded.r, litAdded.g), litAdded.b), 0.0f, 1.0f);
                    surface = float4(litOnSurface + litAdded, clamp(surface.a + addedAlpha, 0.0f, 1.0f));
                }
            }
            return surface;
        }
        """

    private static let contrastSource = """
        float4 walavideoPlasticContrast(sampler material, sampler content, destination dest) [[ stitchable ]] {
            float2 p = dest.coord();
            float4 base = material.sample(material.transform(p));
            float4 target = content.sample(content.transform(p));
            float baseAlpha = clamp(base.a, 0.0f, 1.0f);
            float targetAlpha = clamp(target.a, 0.0f, 1.0f);
            if (baseAlpha <= 1.0e-4f || targetAlpha <= 0.0f) { return base; }
            float3 weights = float3(0.2289746f, 0.6917385f, 0.0792869f); // Linear Display P3 luminance.
            float face = dot(base.rgb, weights) / baseAlpha;
            float foreground = clamp(dot(target.rgb, weights) / targetAlpha, 0.0f, 1.0f);
            // NemUI limits the white or black fill to 60%.
            constexpr float fillLimit = 0.6f;
            float brightRequired = min(4.5f * (foreground + 0.05f) - 0.05f, 1.0f);
            float brightAmount = clamp((brightRequired - face) / max(1.0f - face, 1.0e-4f), 0.0f, fillLimit);
            float3 brightRGB = mix(base.rgb, float3(baseAlpha), brightAmount);
            float darkRequired = max((foreground + 0.05f) / 4.5f - 0.05f, 0.0f);
            float darkAmount = clamp((face - darkRequired) / max(face, 1.0e-4f), 0.0f, fillLimit);
            float3 darkRGB = base.rgb * (1.0f - darkAmount);
            float darkChoice = smoothstep(0.11f, 0.25f, foreground);
            return float4(mix(brightRGB, darkRGB, darkChoice), base.a);
        }
        """

    private static let reflectSource = """
        float4 walavideoPlasticReflect(sampler body, sampler field, sampler table,
                                       destination dest) [[ stitchable ]] {
            float2 p = dest.coord();
            float4 base = body.sample(body.transform(p));
            float4 rim = field.sample(field.transform(p));
            if (base.a <= 0.0f || rim.a <= 0.0f) { return base; }
            float4 behind = table.sample(table.transform(p + rim.xy / rim.a));
            float3 seen = behind.a > 0.0f ? behind.rgb / behind.a : float3(0.0f);
            // Only the colour, dark colours hardly at all, and a little more saturated.
            float3 colour = pow(walavideoEncode(seen), 1.8f);
            float grey = dot(colour, float3(0.2126f, 0.7152f, 0.0722f));
            colour = max(grey + (colour - grey) * 1.25f, 0.0f);
            float3 lit = walavideoEncode(base.rgb / base.a) + rim.a * behind.a * colour;
            return float4(walavideoDecode(lit) * base.a, base.a);
        }
        """
}
