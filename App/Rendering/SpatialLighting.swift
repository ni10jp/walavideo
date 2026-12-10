import CoreImage
import Foundation
import simd
import WalavideoCore

struct ResolvedSpatialLight: Sendable {
    let id: UUID
    let settings: ParallelLightSettings
}

enum SpatialLighting {
    struct Geometry {
        let mapping: CIImage
        let offsets: CIImage
        let coverage: CIImage
        let frontCoverage: CIImage
        let backCoverage: CIImage
        let base: simd_double4x4
        let placement: simd_double4x4
    }
    private struct LightParameters {
        let direction: CIVector
        let color: CIVector

        init(_ settings: ParallelLightSettings) {
            let azimuth = CyclicDegrees.phase(settings.azimuthDegrees) * .pi / 180
            let elevation = CyclicDegrees.phase(settings.elevationDegrees) * .pi / 180
            let horizontal = cos(elevation)
            direction = CIVector(x: sin(azimuth) * horizontal, y: sin(elevation), z: -cos(azimuth) * horizontal)
            let rgb = OKLCHConversion.unmappedLinearRGB(from: settings.color)
            let strength = max(0, settings.brightnessPercent) / 100 * settings.color.alpha
            color = CIVector(x: max(0, rgb.red) * strength, y: max(0, rgb.green) * strength, z: max(0, rgb.blue) * strength)
        }
    }
    private struct Kernels {
        let geometry: CIKernel
        let shadow: CIKernel
        let project: CIKernel
        let light: CIColorKernel
        let paint: CIColorKernel
    }
    private static let kernels: Result<Kernels, Error> = Result {
        guard let url = Bundle.main.url(forResource: "walavideoSpatial.ci", withExtension: "metallib") else { throw CocoaError(.fileReadNoSuchFile) }
        let data = try Data(contentsOf: url)
        return try Kernels(geometry: CIKernel(functionName: "walavideoSurfaceGeometry", fromMetalLibraryData: data, outputPixelFormat: .RGBAf),
            shadow: CIKernel(functionName: "walavideoSurfaceShadow", fromMetalLibraryData: data),
            project: CIKernel(functionName: "walavideoProjectMesh", fromMetalLibraryData: data),
            light: CIColorKernel(functionName: "walavideoSurfaceLight", fromMetalLibraryData: data),
            paint: CIColorKernel(functionName: "walavideoSurfacePaint", fromMetalLibraryData: data))
    }

    static func illuminate(_ planes: [SpatialComposition.Plane], surfaceKeys: [Int]? = nil) throws -> [SpatialComposition.Plane] {
        guard planes.contains(where: { !$0.lights.isEmpty }) else { return planes }
        let k = try kernels.get()
        let geometryRows = planes.map {
            $0.lights.isEmpty ? [] : SpatialSurface.rows($0.geometry.base) + SpatialSurface.rows($0.geometry.placement)
        }
        var castersByLight: [UUID: [Int]] = [:]
        if planes.contains(where: { $0.lights.contains(where: \.settings.castsShadow) }) {
            for (index, plane) in planes.enumerated() {
                for light in plane.lights where castersByLight[light.id]?.last != index {
                    castersByLight[light.id, default: []].append(index)
                }
            }
        }
        var parametersBySettings: [ParallelLightSettings: LightParameters] = [:]
        var selfVisibility: [UUID: [Int: CIImage]] = [:]
        var shadowProjections: [UUID: [Int: SurfaceShadow.Projection]] = [:]
        func shadowProjection(_ geometry: Geometry, index: Int, light: UUID,
                              direction: CIVector) throws -> SurfaceShadow.Projection {
            let key = surfaceKeys?[index] ?? index
            if let cached = shadowProjections[light]?[key] { return cached }
            let determinant = simd_determinant(geometry.placement)
            guard determinant.isFinite, determinant != 0 else { throw CocoaError(.coderInvalidValue) }
            var plane = SpatialPlane(bounds: geometry.coverage.extent)
            plane.matrix = geometry.placement.inverse * geometry.base
            let local = geometry.placement.inverse * SIMD4<Double>(-direction.x, -direction.y, -direction.z, 0)
            let value = try SurfaceShadow.prepare(surface: SpatialSurface(geometry.offsets), plane: plane,
                front: geometry.frontCoverage, back: geometry.backCoverage, direction: SIMD3(local.x, local.y, local.z),
                extent: geometry.coverage.extent)
            shadowProjections[light, default: [:]][key] = value
            return value
        }
        var result = planes
        for (index, plane) in planes.enumerated() where !plane.lights.isEmpty {
            let g = plane.geometry, extent = plane.content.extent
            let args: [Any] = [g.mapping, g.offsets] + geometryRows[index]
            func geometryImage(normals: Bool) throws -> CIImage {
                guard let image = k.geometry.apply(extent: extent,
                    roiCallback: { i, rect in i == 0 ? rect : g.offsets.extent },
                    arguments: args + [Int32(normals ? 1 : 0)]) else { throw CocoaError(.coderInvalidValue) }
                return image
            }
            let normals = try geometryImage(normals: true)
            var positions: CIImage?
            var illumination = CIImage(color: CIColor(red: 0,green: 0,blue: 0)).cropped(to: extent)
            for light in plane.lights {
                let parameters: LightParameters
                if let cached = parametersBySettings[light.settings] {
                    parameters = cached
                } else {
                    parameters = LightParameters(light.settings)
                    parametersBySettings[light.settings] = parameters
                }
                var visibility = CIImage(color: .white).cropped(to: extent)
                if light.settings.castsShadow, !g.offsets.extent.isEmpty {
                    let key = surfaceKeys?[index] ?? index
                    let source: CIImage
                    if let cached = selfVisibility[light.id]?[key] {
                        source = cached
                    } else {
                        let projection = try shadowProjection(g, index: index, light: light.id, direction: parameters.direction)
                        source = try SurfaceShadow.visibility(projection: projection, position: projection.position,
                                                              sameSurface: true, opacity: 1)
                        selfVisibility[light.id, default: [:]][key] = source
                    }
                    guard let projected = k.project.apply(extent: extent, roiCallback: { input, rect in
                        input == 0 ? source.extent : rect
                    }, arguments: [source, g.mapping, 1, CIVector(cgRect: source.extent)])
                    else { throw CocoaError(.coderInvalidValue) }
                    visibility = projected
                }
                if light.settings.castsShadow, let casters = castersByLight[light.id], casters.count > 1 {
                    let receiverPositions = try positions ?? geometryImage(normals: false)
                    positions = receiverPositions
                    var visited = Set<Int>()
                    for otherIndex in casters where otherIndex != index {
                        if let surfaceKeys {
                            let key = surfaceKeys[otherIndex]
                            if key == surfaceKeys[index] || !visited.insert(key).inserted { continue }
                        }
                        let caster = planes[otherIndex]
                        let c = caster.geometry
                        if !c.offsets.extent.isEmpty {
                            let projection = try shadowProjection(c, index: otherIndex, light: light.id, direction: parameters.direction)
                            let position = try SurfaceShadow.receiverPosition(receiverPositions, projection: projection,
                                                                             fromWorld: c.placement.inverse)
                            let shadow = try SurfaceShadow.visibility(projection: projection, position: position,
                                                                      sameSurface: false, opacity: Double(caster.opacity))
                            visibility = visibility.applyingFilter("CIMultiplyCompositing", parameters: [
                                kCIInputBackgroundImageKey: shadow,
                            ])
                            continue
                        }
                        let shadowArgs: [Any] = [visibility, receiverPositions, c.offsets, c.coverage] + geometryRows[otherIndex]
                            + [parameters.direction, Double(caster.opacity), CIVector(cgRect: c.coverage.extent)]
                        guard let shadow = k.shadow.apply(extent: extent, roiCallback: { i, rect in
                            i == 2 ? c.offsets.extent : i == 3 ? c.coverage.extent : rect
                        }, arguments: shadowArgs) else { throw CocoaError(.coderInvalidValue) }
                        visibility = shadow
                    }
                }
                guard let output = k.light.apply(extent: extent,
                    arguments: [illumination, normals, visibility, parameters.direction, parameters.color])
                else { throw CocoaError(.coderInvalidValue) }
                illumination = output
            }
            var drawings = plane.content.drawings
            for i in drawings.indices {
                guard let image = k.paint.apply(extent: extent, arguments: [drawings[i].image,illumination]) else { throw CocoaError(.coderInvalidValue) }
                drawings[i].image = image
            }
            result[index].content = PreparedEffectImage(drawings: drawings,extent: extent,padding:0,dynamicRange:plane.content.dynamicRange)
        }
        return result
    }
}
