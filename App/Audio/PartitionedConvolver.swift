import Accelerate
import Foundation

/// Owns a split-complex buffer; render-time mutation never triggers Array copy-on-write.
private final class ComplexAudioBuffer {
    let count: Int
    let real: UnsafeMutablePointer<Float>
    let imaginary: UnsafeMutablePointer<Float>

    init(count: Int) {
        self.count = count
        real = .allocate(capacity: count)
        imaginary = .allocate(capacity: count)
        real.initialize(repeating: 0, count: count)
        imaginary.initialize(repeating: 0, count: count)
    }

    deinit {
        real.deinitialize(count: count)
        imaginary.deinitialize(count: count)
        real.deallocate()
        imaginary.deallocate()
    }

    var split: DSPSplitComplex { DSPSplitComplex(realp: real, imagp: imaginary) }

    func clear() {
        real.update(repeating: 0, count: count)
        imaginary.update(repeating: 0, count: count)
    }
}

/// Immutable, partitioned MIMO response, indexed by output, input, then partition.
/// Preparation and destruction belong outside the audio render callback.
fileprivate final class PreparedUniformImpulseResponse {
    let inputCount: Int
    let outputCount: Int
    let frameCount: Int
    let blockSize: Int
    let partitionCount: Int
    fileprivate let transformSize: Int
    fileprivate let log2Size: vDSP_Length
    fileprivate let setup: FFTSetup
    fileprivate let spectra: [ComplexAudioBuffer]

    /// Responses are output-major: responses[output * inputCount + input][sample].
    init(inputCount: Int, outputCount: Int, responses: [[Float]], blockSize: Int = 256) throws {
        // The public preparation boundary has validated dimensions and samples.
        let paths = inputCount * outputCount
        let length = responses[0].count
        self.inputCount = inputCount
        self.outputCount = outputCount
        frameCount = length
        self.blockSize = blockSize
        transformSize = blockSize * 2
        log2Size = vDSP_Length(transformSize.trailingZeroBitCount)
        partitionCount = 1 + (length - 1) / blockSize
        let (spectrumCount, spectrumOverflow) = paths.multipliedReportingOverflow(by: partitionCount)
        guard !spectrumOverflow else { throw CocoaError(.coderInvalidValue) }
        guard let plan = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2)) else {
            throw CocoaError(.coderInvalidValue)
        }
        setup = plan
        var prepared: [ComplexAudioBuffer] = []
        prepared.reserveCapacity(spectrumCount)
        let timeDomain = UnsafeMutablePointer<Float>.allocate(capacity: transformSize)
        timeDomain.initialize(repeating: 0, count: transformSize)
        defer { timeDomain.deinitialize(count: transformSize); timeDomain.deallocate() }
        for response in responses {
            for partition in 0..<partitionCount {
                let buffer = ComplexAudioBuffer(count: blockSize)
                let start = partition * blockSize
                let count = min(blockSize, length - start)
                timeDomain.update(repeating: 0, count: transformSize)
                response.withUnsafeBufferPointer { samples in
                    timeDomain.update(from: samples.baseAddress! + start, count: count)
                }
                var split = buffer.split
                timeDomain.withMemoryRebound(to: DSPComplex.self, capacity: blockSize) {
                    vDSP_ctoz($0, 2, &split, 1, vDSP_Length(blockSize))
                }
                vDSP_fft_zrip(setup, &split, 1, log2Size, FFTDirection(kFFTDirection_Forward))
                // vDSP's real forward transform is twice the conventional DFT.
                // Normalize the immutable kernel once; retain input FFT scaling.
                var half: Float = 0.5
                vDSP_vsmul(buffer.real, 1, &half, buffer.real, 1, vDSP_Length(blockSize))
                vDSP_vsmul(buffer.imaginary, 1, &half, buffer.imaginary, 1, vDSP_Length(blockSize))
                prepared.append(buffer)
            }
        }
        spectra = prepared
    }

    deinit { vDSP_destroy_fftsetup(setup) }
}

/// Streaming overlap-add. Each instance owns all history, even when the response is shared.
fileprivate final class UniformPartitionedConvolver {
    let response: PreparedUniformImpulseResponse
    private let history: [ComplexAudioBuffer]
    private let accumulator: ComplexAudioBuffer
    private let overlap: UnsafeMutablePointer<Float>
    private let timeDomain: UnsafeMutablePointer<Float>
    private var slot = 0
    private var outputIndex: Int
    private var productIndex = 0

    var isProcessing: Bool { outputIndex < response.outputCount }

    init(response: PreparedUniformImpulseResponse) {
        self.response = response
        outputIndex = response.outputCount
        history = (0..<(response.inputCount * response.partitionCount)).map { _ in
            ComplexAudioBuffer(count: response.blockSize)
        }
        accumulator = ComplexAudioBuffer(count: response.blockSize)
        timeDomain = .allocate(capacity: response.transformSize)
        timeDomain.initialize(repeating: 0, count: response.transformSize)
        overlap = .allocate(capacity: response.outputCount * response.blockSize)
        overlap.initialize(repeating: 0, count: response.outputCount * response.blockSize)
    }

    deinit {
        overlap.deinitialize(count: response.outputCount * response.blockSize)
        overlap.deallocate()
        timeDomain.deinitialize(count: response.transformSize)
        timeDomain.deallocate()
    }

    /// Take a complete tier input before its collection buffer is reused.
    func begin(input: UnsafeBufferPointer<UnsafePointer<Float>>) {
        precondition(!isProcessing)
        let size = response.blockSize
        let partitions = response.partitionCount
        for channel in 0..<response.inputCount {
            let buffer = history[channel * partitions + slot]
            timeDomain.update(from: input[channel], count: size)
            (timeDomain + size).update(repeating: 0, count: size)
            var split = buffer.split
            timeDomain.withMemoryRebound(to: DSPComplex.self, capacity: size) {
                vDSP_ctoz($0, 2, &split, 1, vDSP_Length(size))
            }
            vDSP_fft_zrip(response.setup, &split, 1, response.log2Size, FFTDirection(kFFTDirection_Forward))
        }
        outputIndex = 0
        productIndex = 0
        accumulator.clear()
    }

    /// Spread the actual products across the available base callbacks. The whole
    /// tier must finish before its first output sample is due, not at its input FFT.
    func process(maximumProducts: Int, output: UnsafeBufferPointer<UnsafeMutablePointer<Float>>) -> Bool {
        let partitions = response.partitionCount
        let productsPerOutput = response.inputCount * partitions
        var remaining = maximumProducts
        while remaining > 0 && isProcessing {
            let source = productIndex / partitions
            let partition = productIndex % partitions
            let historySlot = (slot + partitions - partition) % partitions
            let x = history[source * partitions + historySlot]
            let h = response.spectra[(outputIndex * response.inputCount + source) * partitions + partition]
            // Packed element zero contains two independent REAL bins: DC in
            // real[0], Nyquist in imaginary[0]. They are not a complex pair.
            accumulator.real[0] += x.real[0] * h.real[0]
            accumulator.imaginary[0] += x.imaginary[0] * h.imaginary[0]
            if response.blockSize > 1 {
                var interiorX = DSPSplitComplex(realp: x.real + 1, imagp: x.imaginary + 1)
                var interiorH = DSPSplitComplex(realp: h.real + 1, imagp: h.imaginary + 1)
                var interiorSum = DSPSplitComplex(realp: accumulator.real + 1, imagp: accumulator.imaginary + 1)
                vDSP_zvma(&interiorX, 1, &interiorH, 1, &interiorSum, 1, &interiorSum, 1,
                          vDSP_Length(response.blockSize - 1))
            }
            productIndex += 1
            remaining -= 1
            if productIndex == productsPerOutput {
                var sum = accumulator.split
                vDSP_fft_zrip(response.setup, &sum, 1, response.log2Size, FFTDirection(kFFTDirection_Inverse))
                timeDomain.withMemoryRebound(to: DSPComplex.self, capacity: response.blockSize) {
                    vDSP_ztoc(&sum, 1, $0, 2, vDSP_Length(response.blockSize))
                }
                var scale = 1 / (2 * Float(response.transformSize))
                vDSP_vsmul(timeDomain, 1, &scale, timeDomain, 1, vDSP_Length(response.transformSize))
                let size = response.blockSize
                let tail = overlap + outputIndex * size
                vDSP_vadd(timeDomain, 1, tail, 1, output[outputIndex], 1, vDSP_Length(size))
                tail.update(from: timeDomain + size, count: size)
                outputIndex += 1
                productIndex = 0
                accumulator.clear()
            }
        }
        if !isProcessing { slot = (slot + 1) % partitions; return true }
        return false
    }
}

/// Shared response preparation. Successively larger blocks cover the later IR;
/// the offset of each tier gives enough time to collect its longer input block.
final class PreparedImpulseResponse {
    let inputCount: Int
    let outputCount: Int
    let frameCount: Int
    let blockSize: Int
    fileprivate struct Tier {
        let offset: Int
        let kernel: PreparedUniformImpulseResponse
    }
    fileprivate let tiers: [Tier]

    init(inputCount: Int, outputCount: Int, responses: [[Float]], blockSize: Int = 256) throws {
        let (paths, overflow) = inputCount.multipliedReportingOverflow(by: outputCount)
        guard inputCount > 0, outputCount > 0, !overflow, responses.count == paths,
              let length = responses.first?.count, length > 0,
              responses.allSatisfy({ $0.count == length && $0.allSatisfy(\.isFinite) }),
              blockSize > 0, blockSize.nonzeroBitCount == 1, blockSize <= Int.max / 2 else {
            throw CocoaError(.coderInvalidValue)
        }
        self.inputCount = inputCount
        self.outputCount = outputCount
        frameCount = length
        self.blockSize = blockSize
        // Uniform partitions cost paths × length ÷ block products per sample. Measured
        // with the 17 s response: 32768 nearly halved 8192's time; larger blocks gained
        // little while their memory and largest single block grew.
        let maximumSize = max(blockSize, 32_768)
        var offset = 0
        var size = blockSize
        var prepared: [Tier] = []
        while offset < length {
            let count = size == maximumSize ? length - offset : min(length - offset, size * 2)
            let paths = responses.map { Array($0[offset..<(offset + count)]) }
            let kernel = try PreparedUniformImpulseResponse(inputCount: inputCount, outputCount: outputCount,
                                                           responses: paths, blockSize: size)
            prepared.append(Tier(offset: offset, kernel: kernel))
            offset += count
            if size < maximumSize { size = min(maximumSize, size * 2) }
        }
        tiers = prepared
    }
}

private final class ConvolutionPlanarBuffer {
    let frames: Int
    let channels: Int
    let storage: UnsafeMutablePointer<Float>
    let writable: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    let readable: UnsafeMutablePointer<UnsafePointer<Float>>

    init(channels: Int, frames: Int) {
        self.frames = frames
        self.channels = channels
        storage = .allocate(capacity: channels * frames)
        storage.initialize(repeating: 0, count: channels * frames)
        writable = .allocate(capacity: channels)
        readable = .allocate(capacity: channels)
        for channel in 0..<channels {
            (writable + channel).initialize(to: storage + channel * frames)
            (readable + channel).initialize(to: UnsafePointer(storage + channel * frames))
        }
    }

    deinit {
        storage.deinitialize(count: channels * frames)
        storage.deallocate()
        writable.deinitialize(count: channels); writable.deallocate()
        readable.deinitialize(count: channels); readable.deallocate()
    }
}

/// Every instance owns its input collection, convolution history and future sum.
/// Larger tiers add their results into the future ring before those samples are
/// emitted. No look-ahead, extra signal delay, allocation or worker wait is added.
final class PartitionedConvolver {
    let response: PreparedImpulseResponse
    private final class TierState {
        let tier: PreparedImpulseResponse.Tier
        let processor: UniformPartitionedConvolver
        let input: ConvolutionPlanarBuffer
        let output: ConvolutionPlanarBuffer
        let productsPerCallback: Int
        var filled = 0
        var outputStart = 0

        init(_ tier: PreparedImpulseResponse.Tier, baseSize: Int) {
            self.tier = tier
            processor = UniformPartitionedConvolver(response: tier.kernel)
            input = ConvolutionPlanarBuffer(channels: tier.kernel.inputCount, frames: tier.kernel.blockSize)
            output = ConvolutionPlanarBuffer(channels: tier.kernel.outputCount, frames: tier.kernel.blockSize)
            let callbacks = tier.kernel.blockSize / baseSize
            productsPerCallback = 1 + (tier.kernel.spectra.count - 1) / callbacks
        }
    }
    private let tiers: [TierState]
    private let future: ConvolutionPlanarBuffer
    private var time = 0

    init(response: PreparedImpulseResponse) {
        self.response = response
        tiers = response.tiers.map { TierState($0, baseSize: response.blockSize) }
        let frames = response.tiers.map { $0.offset + $0.kernel.blockSize }.max()! + response.blockSize
        future = ConvolutionPlanarBuffer(channels: response.outputCount, frames: frames)
    }

    func process(input: UnsafeBufferPointer<UnsafePointer<Float>>,
                 output: UnsafeBufferPointer<UnsafeMutablePointer<Float>>) {
        precondition(input.count == response.inputCount && output.count == response.outputCount)
        let size = response.blockSize
        for state in tiers {
            for channel in 0..<response.inputCount {
                (state.input.writable[channel] + state.filled).update(from: input[channel], count: size)
            }
            state.filled += size
            let tierSize = state.tier.kernel.blockSize
            if state.filled == tierSize {
                state.processor.begin(input: UnsafeBufferPointer(start: state.input.readable, count: response.inputCount))
                state.outputStart = time + size - tierSize + state.tier.offset
                state.filled = 0
            }
            if state.processor.isProcessing && state.processor.process(maximumProducts: state.productsPerCallback,
                output: UnsafeBufferPointer(start: state.output.writable, count: response.outputCount)) {
                let start = state.outputStart % future.frames
                let first = min(tierSize, future.frames - start)
                for channel in 0..<response.outputCount {
                    let signal = state.output.readable[channel]
                    let sum = future.writable[channel]
                    vDSP_vadd(signal, 1, sum + start, 1, sum + start, 1, vDSP_Length(first))
                    if first < tierSize {
                        vDSP_vadd(signal + first, 1, sum, 1, sum, 1, vDSP_Length(tierSize - first))
                    }
                }
            }
        }
        let start = time % future.frames
        for channel in 0..<response.outputCount {
            let sum = future.writable[channel] + start
            output[channel].update(from: sum, count: size)
            sum.update(repeating: 0, count: size)
        }
        time += size
    }
}
