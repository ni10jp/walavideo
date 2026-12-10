import CoreAI
import Foundation

/// A dense tensor handed to and from Core AI: values in row-major order and the shape.
public struct Tensor: Sendable {
    public let values: [Float]
    public let shape: [Int]

    public init(_ values: [Float], _ shape: [Int]) {
        precondition(values.count == shape.reduce(1, *), "value count \(values.count) does not match shape \(shape)")
        self.values = values
        self.shape = shape
    }

    public static func zeros(_ shape: [Int]) -> Tensor {
        Tensor([Float](repeating: 0, count: shape.reduce(1, *)), shape)
    }
}

/// One `main` function of an `.aimodel`, loaded through the OS Core AI framework.
final class CoreAIModel: @unchecked Sendable {
    let model: AIModel
    let function: InferenceFunction

    /// - Parameters:
    ///   - preferred: the compute unit Core AI should prefer.
    ///   - dynamicShapes: set for models exported with a dynamic length, as Apple does for diffusion models.
    init(contentsOf url: URL, preferred: ComputeUnitKind, dynamicShapes: Bool = false) async throws {
        var options = SpecializationOptions(preferredComputeUnitKind: preferred)
        options.expectFrequentReshapes = dynamicShapes
        model = try await AIModel(contentsOf: url, options: options)
        guard let function = try model.loadFunction(named: "main") else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        self.function = function
    }

    func run(_ inputs: [String: Tensor]) async throws -> [String: Tensor] {
        var arrays: [String: NDArray] = [:]
        for (name, tensor) in inputs {
            guard case .ndArray(let descriptor) = function.descriptor.inputDescriptor(of: name) else {
                throw CocoaError(.featureUnsupported, userInfo: [NSDebugDescriptionErrorKey: "no input \(name)"])
            }
            var array = NDArray(descriptor: descriptor.resolvingDynamicDimensions(tensor.shape))
            try fill(&array, with: tensor.values)
            arrays[name] = array
        }
        var outputs = try await function.run(inputs: arrays)
        var result: [String: Tensor] = [:]
        for name in function.descriptor.outputNames {
            guard let array = outputs.remove(name)?.ndArray else { throw CocoaError(.fileReadCorruptFile) }
            result[name] = Tensor(try read(array), array.shape)
        }
        return result
    }

    func run(_ inputs: [String: Tensor], output: String) async throws -> Tensor {
        let values = try await run(inputs)
        guard let value = values[output] else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }
}

func fill(_ array: inout NDArray, with data: [Float]) throws {
    switch array.scalarType {
    case .float16:
        array.mutableView(as: Float16.self).withUnsafeMutablePointer { pointer, shape, strides in
            strided(shape, strides) { i, offset in pointer[offset] = Float16(data[i]) }
        }
    case .float32:
        array.mutableView(as: Float.self).withUnsafeMutablePointer { pointer, shape, strides in
            strided(shape, strides) { i, offset in pointer[offset] = data[i] }
        }
    default:
        throw CocoaError(.featureUnsupported)
    }
}

func read(_ array: NDArray) throws -> [Float] {
    let total = array.shape.reduce(1, *)
    var result = [Float](repeating: 0, count: total)
    switch array.scalarType {
    case .float16:
        array.view(as: Float16.self).withUnsafePointer { pointer, shape, strides in
            strided(shape, strides) { i, offset in result[i] = Float(pointer[offset]) }
        }
    case .float32:
        array.view(as: Float.self).withUnsafePointer { pointer, shape, strides in
            strided(shape, strides) { i, offset in result[i] = pointer[offset] }
        }
    default:
        throw CocoaError(.featureUnsupported)
    }
    return result
}

/// Visits every element in row-major order with its linear index and its strided storage offset.
func strided(_ shape: Span<Int>, _ strides: Span<Int>, _ body: (Int, Int) -> Void) {
    let rank = shape.count
    let total = (0..<rank).reduce(1) { $0 * shape[$1] }
    var index = [Int](repeating: 0, count: rank)
    for i in 0..<total {
        var offset = 0
        for d in 0..<rank { offset += index[d] * strides[d] }
        body(i, offset)
        var d = rank - 1
        while d >= 0 {
            index[d] += 1
            if index[d] < shape[d] { break }
            index[d] = 0
            d -= 1
        }
    }
}
