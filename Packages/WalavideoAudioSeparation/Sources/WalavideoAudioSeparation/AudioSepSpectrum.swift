import Accelerate
import Foundation

/// AudioSep’s centered Hann STFT and complex mask, as used by the published checkpoint.
final class AudioSepSpectrum {
    let size = 2048, hop = 320, count = 160_000, bins = 1025, frames = 501
    private let analysis: vDSP_DFT_Setup, synthesis: vDSP_DFT_Setup
    private let hann: [Float]
    private let overlap: [Float]
    init() throws {
        guard let analysis = vDSP_DFT_zop_CreateSetup(nil, 2048, .FORWARD) else {
            throw CocoaError(.featureUnsupported)
        }
        guard let synthesis = vDSP_DFT_zop_CreateSetup(nil, 2048, .INVERSE) else {
            vDSP_DFT_DestroySetup(analysis)
            throw CocoaError(.featureUnsupported)
        }
        self.analysis = analysis
        self.synthesis = synthesis
        hann = (0..<2048).map { index in Float(0.5 - 0.5 * cos(2 * Double.pi * Double(index) / 2048)) }
        var overlap = [Float](repeating: 0, count: 162_048)
        for frame in 0..<501 {
            for index in 0..<2048 { overlap[frame * 320 + index] += hann[index] * hann[index] }
        }
        self.overlap = overlap
    }
    deinit {
        vDSP_DFT_DestroySetup(analysis)
        vDSP_DFT_DestroySetup(synthesis)
    }
    func transform(_ pcm: [Float]) throws -> (magnitudes: [Float], reals: [Float], imags: [Float]) {
        guard pcm.count == count else { throw CocoaError(.coderInvalidValue) }
        var reals = [Float](repeating: 0, count: frames * bins)
        var imags = reals
        var magnitudes = reals
        let zeros = [Float](repeating: 0, count: size)
        var input = zeros, outReal = zeros, outImag = zeros
        for frame in 0..<frames {
            try Task.checkCancellation()
            for index in 0..<size {
                let sample = frame * hop + index - size / 2
                let mirrored = sample < 0 ? -sample : sample < count ? sample : 2 * count - 2 - sample
                input[index] = hann[index] * pcm[mirrored]
            }
            vDSP_DFT_Execute(analysis, input, zeros, &outReal, &outImag)
            for bin in 0..<bins {
                let index = frame * bins + bin
                let r = outReal[bin], i = outImag[bin]
                reals[index] = r
                imags[index] = i
                magnitudes[index] = sqrt(max(r*r + i*i, 1e-10))
            }
        }
        return (magnitudes, reals, imags)
    }
    func reconstruct(_ mask: [Float], reals: [Float], imags: [Float]) throws -> [Float] {
        let elements = frames * bins
        guard mask.count == 3 * elements else { throw CocoaError(.coderInvalidValue) }
        var pcm = [Float](repeating: 0, count: count + size)
        var real = [Float](repeating: 0, count: size), imag = real, output = real, discard = real
        for frame in 0..<frames {
            try Task.checkCancellation()
            for bin in 0..<bins {
                let index = frame * bins + bin
                let gain = 1 / (1 + exp(-mask[index]))
                let r = tanh(mask[elements + index]), i = tanh(mask[2 * elements + index])
                let normal = max(sqrt(r*r + i*i), 1e-10)
                let a = reals[index], b = imags[index]
                real[bin] = (a*r - b*i) * gain / normal
                imag[bin] = (a*i + b*r) * gain / normal
                if bin > 0 && bin < size/2 {
                    real[size-bin] = real[bin]
                    imag[size-bin] = -imag[bin]
                }
            }
            imag[0] = 0
            imag[size/2] = 0
            vDSP_DFT_Execute(synthesis, real, imag, &output, &discard)
            for index in 0..<size {
                pcm[frame*hop + index] += output[index] * hann[index] / Float(size)
            }
        }
        return (0..<count).map { index in
            let centered = index + size / 2
            return pcm[centered] / overlap[centered]
        }
    }
}
