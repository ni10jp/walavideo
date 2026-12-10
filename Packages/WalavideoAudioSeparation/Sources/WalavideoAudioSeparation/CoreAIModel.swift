import CoreAI
import Foundation

struct ModelInput {
    enum Values { case floats([Float]), integers([Int32]) }
    let values: Values
    let shape: [Int]

    static func floats(_ values: [Float], _ shape: [Int]) -> Self { Self(values: .floats(values), shape: shape) }
    static func integers(_ values: [Int32], _ shape: [Int]) -> Self { Self(values: .integers(values), shape: shape) }
}

/// Owned by the pipeline actor; model calls stay on its executor across awaits.
final class CoreAIModel {
    let model: AIModel
    let function: InferenceFunction
    let output: String

    nonisolated(nonsending) init(url: URL, output: String) async throws {
        let options = SpecializationOptions(preferredComputeUnitKind: .gpu)
        model = try await AIModel(contentsOf: url, options: options)
        guard let function = try model.loadFunction(named: "main") else { throw CocoaError(.fileReadCorruptFile) }
        self.function = function
        self.output = output
    }

    nonisolated(nonsending) func run(_ inputs: [String: ModelInput]) async throws -> [Float] {
        try Task.checkCancellation()
        var arrays: [String: NDArray] = [:]
        for (name, input) in inputs {
            guard case .ndArray(let descriptor) = function.descriptor.inputDescriptor(of: name) else {
                throw CocoaError(.coderInvalidValue)
            }
            var array = NDArray(descriptor: descriptor.resolvingDynamicDimensions(input.shape))
            guard array.shape == input.shape else { throw CocoaError(.coderInvalidValue) }
            let count = input.shape.reduce(1, *)
            switch input.values {
            case .floats(let values):
                guard array.scalarType == .float32, values.count == count else { throw CocoaError(.coderInvalidValue) }
                array.mutableView(as: Float.self).withUnsafeMutablePointer { pointer, shape, strides in
                    if Self.isDense(shape, strides) {
                        values.withUnsafeBytes { bytes in
                            UnsafeMutableRawBufferPointer(start: pointer, count: bytes.count).copyMemory(from: bytes)
                        }
                    } else {
                        Self.offsets(shape, strides) { index, offset in pointer[offset] = values[index] }
                    }
                }
            case .integers(let values):
                guard array.scalarType == .int32, values.count == count else { throw CocoaError(.coderInvalidValue) }
                array.mutableView(as: Int32.self).withUnsafeMutablePointer { pointer, shape, strides in
                    Self.offsets(shape, strides) { index, offset in pointer[offset] = values[index] }
                }
            }
            arrays[name] = array
        }
        var outputs = try await function.run(inputs: arrays)
        guard let array = outputs.remove(output)?.ndArray, array.scalarType == .float32 else {
            throw CocoaError(.coderInvalidValue)
        }
        var values = [Float](repeating: 0, count: array.shape.reduce(1, *))
        array.view(as: Float.self).withUnsafePointer { pointer, shape, strides in
            if Self.isDense(shape, strides) {
                values.withUnsafeMutableBytes { bytes in
                    bytes.copyMemory(from: UnsafeRawBufferPointer(start: pointer, count: bytes.count))
                }
            } else {
                Self.offsets(shape, strides) { index, offset in values[index] = pointer[offset] }
            }
        }
        guard values.allSatisfy(\.isFinite) else { throw CocoaError(.coderInvalidValue) }
        return values
    }

    /// Dense storage can use one native copy. Singleton dimensions may have
    /// padded strides; dimensions with multiple elements must be contiguous.
    private static func isDense(_ shape: Span<Int>, _ strides: Span<Int>) -> Bool {
        var expected = 1
        for dimension in (0..<shape.count).reversed() {
            if shape[dimension] > 1, strides[dimension] != expected { return false }
            expected *= shape[dimension]
        }
        return true
    }

    private static func offsets(_ shape: Span<Int>, _ strides: Span<Int>, _ body: (Int, Int) -> Void) {
        let count = (0..<shape.count).reduce(1) { $0 * shape[$1] }
        var position = [Int](repeating: 0, count: shape.count)
        for index in 0..<count {
            let offset = position.indices.reduce(0) { $0 + position[$1] * strides[$1] }
            body(index, offset)
            for dimension in position.indices.reversed() {
                position[dimension] += 1
                if position[dimension] < shape[dimension] { break }
                position[dimension] = 0
            }
        }
    }
}
