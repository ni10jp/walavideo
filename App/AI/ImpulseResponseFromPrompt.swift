import Foundation
import FoundationModels
import WalavideoCore

/// Physical conditions returned by Foundation Models. Walavi computes the impulse response from these conditions.
@Generable
private struct AcousticConditionsOutput {
    @Generable enum Boundary { case enclosed, open }
    @Generable struct Point {
        var x: Double
        var y: Double
        var z: Double
        var acousticPoint: AcousticPoint { .init(x: x, y: y, z: z) }
    }
    @Generable struct Surface {
        @Guide(.minimumCount(3)) var vertices: [Int]
        @Guide(description: "Energy absorption, matching the frequency bands in count and order.",
               .minimumCount(1), .element(.range(0...1))) var absorption: [Double]
        @Guide(.range(0...1)) var scattering: Double
    }
    @Generable struct Source {
        var position: Point
        var forward: Point
        @Guide(description: "Zero is omnidirectional; a positive exponent narrows a cardioid-derived pattern.",
               .minimum(0)) var directivityExponent: Double
    }
    var boundary: Boundary
    var vertices: [Point]
    var surfaces: [Surface]
    @Guide(.minimumCount(1)) var sources: [Source]
    var receiver: Point
    @Guide(description: "Strictly ascending frequency band centres in Hz, above zero and below 24000.",
           .minimumCount(1)) var bandCentersHz: [Double]
    @Guide(description: "IR duration in seconds, including propagation delay and the audible decay.",
           .minimum(0)) var durationSeconds: Double
    @Guide(description: "Air attenuation matching the frequency bands in count and order.",
           .minimumCount(1), .element(.minimum(0))) var airAbsorptionDecibelsPerMeter: [Double]
    @Guide(.minimum(0)) var speedOfSound: Double

    func recipe(inputLayout: SpatialAudioLayout, order: Int, seed: UInt64) -> ImpulseResponseRecipe {
        ImpulseResponseRecipe(vertices: vertices.map(\.acousticPoint),
            surfaces: surfaces.map { .init(vertices: $0.vertices, absorption: $0.absorption, scattering: $0.scattering) },
            sources: sources.map { .init(position: $0.position.acousticPoint, forward: $0.forward.acousticPoint,
                                        directivityExponent: $0.directivityExponent) },
            inputLayout: inputLayout, receiver: receiver.acousticPoint, bandCentersHz: bandCentersHz,
            airAbsorptionDecibelsPerMeter: airAbsorptionDecibelsPerMeter, durationSeconds: durationSeconds,
            speedOfSound: speedOfSound, ambisonicOrder: order, seed: seed,
            boundary: boundary == .open ? .open : .enclosed)
    }
}

/// Computes and saves an impulse response using acoustic conditions from a model.
enum ImpulseResponseFromPrompt {
    static var isAvailable: Bool { WalavideoLanguageModels.isAvailable }

    static func create(prompt: String, model: WalavideoAIModel, inputLayout: SpatialAudioLayout, order: Int, seed: UInt64,
                       store: ImpulseResponseAssetStore, progress: Progress,
                       confirmSending: @MainActor @Sendable (WalavideoExternalSending) async -> Bool) async throws -> ImpulseResponseAsset {
        let inputs = try inputLayout.channelCount
        _ = try SpatialAudioLayout.ambisonics(order: order).channelCount
        await MainActor.run {
            progress.totalUnitCount = -1
        }
        let conditions = try await WalavideoLanguageModels.respond(model: model, instructions: """
            Design physically plausible geometric acoustic conditions for an impulse response.
            Coordinates are metres: x right, y forward, z up. Polygons must be finite, planar,
            convex and ordered around their edges. Vertex indices are zero-based. Sources and
            receiver must not lie on a surface or coincide. Forward vectors must be nonzero.
            Enclosed scenes must form one closed convex polyhedron and contain the sources and
            receiver strictly inside. Open scenes contain only actual reflecting surfaces: rays
            can escape through openings. Do not invent an enclosing wall for outdoor scenes.
            Choose band-dependent absorption and scattering appropriate to the requested sound.
            The renderer supports geometric reflection and occlusion, not diffraction or room
            eigenmodes. Design conditions within that model; do not produce audio samples or code.
            """, prompt: """
            Source layout: \(String(describing: inputLayout)). Supply exactly \(inputs) sources,
            in that channel order. Output is ACN/SN3D order \(order).
            User's requested acoustic scene:
            \(prompt)
            """, output: AcousticConditionsOutput.self, confirmSending: confirmSending)
        try Task.checkCancellation()
        let recipe = conditions.recipe(inputLayout: inputLayout, order: order, seed: seed)
        return try await renderAndSave(prompt: prompt, conditionsModel: model.recordedName, recipe: recipe,
                                       store: store, progress: progress)
    }

    static func renderAndSave(prompt: String, conditionsModel: String, recipe: ImpulseResponseRecipe,
                              store: ImpulseResponseAssetStore, progress: Progress) async throws -> ImpulseResponseAsset {
        // Native computation and file IO stay off the UI actor. Cancellation is
        // forwarded explicitly because a detached task does not inherit it.
        // Progress KVO notifications are delivered synchronously on the mutating thread
        // (NSProgress.h), so updates observed by SwiftUI's ProgressView run on MainActor.
        let rendering = Task.detached(priority: .userInitiated) {
            var lastReportedCompleted: Int64 = -1
            let samples = try ImpulseResponseGenerator.generate(recipe) { completed, total in
                let reportStep = max(1, total / 200)
                guard completed == 0 || completed == total || completed - lastReportedCompleted >= reportStep else { return }
                lastReportedCompleted = completed
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if completed == 0 { progress.totalUnitCount = total + 1 }
                        progress.completedUnitCount = completed
                    }
                }
            }
            try Task.checkCancellation()
            let evidence = AssertionEvidence(kind: "walavideo.evidence.impulse-response-generation",
                content: .object([
                    "prompt": .string(prompt),
                    "conditionsModel": .string(conditionsModel),
                    "renderer": .string("walavideo.impulse-response-generator"),
                    "recipeJSON": .string(String(decoding: try JSONEncoder().encode(recipe), as: UTF8.self))
                ]), recordedAt: .now)
            let asset = try store.save(samples, name: prompt, recipe: recipe, generation: evidence)
            await MainActor.run {
                progress.completedUnitCount = progress.totalUnitCount
            }
            return asset
        }
        return try await withTaskCancellationHandler {
            try await rendering.value
        } onCancel: {
            rendering.cancel()
        }
    }
}
