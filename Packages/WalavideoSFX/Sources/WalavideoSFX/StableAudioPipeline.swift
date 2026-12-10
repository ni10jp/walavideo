import CoreAI
import Foundation

/// Values the control flow needs, written by walavideo_sa3_coreai_swift_assets.py.
struct PipelineConstants: Decodable, Sendable {
    struct Schedule: Decodable, Sendable {
        let anchor_length: Double, anchor_logsnr: Double, rate: Double, logsnr_end: Double
    }
    struct TimestepFeatures: Decodable, Sendable {
        let dim: Int, min_freq: Double, max_freq: Double, logsnr: Bool
    }
    struct Rope: Decodable, Sendable {
        let inv_freq: [Float], interpolation_factor: Float, prepend_tokens: Int
    }
    struct Decoder: Decodable, Sendable {
        let chunk_size: Int, overlap: Int, model_length: Int, output_seg_size: Int, noise_channels: Int
    }
    struct Encoder: Decodable, Sendable {
        let chunk_size: Int, overlap: Int, model_length: Int, draws_noise: Bool, noise_per_latent: Int, noise_channels: Int
    }
    let sample_rate: Int, io_channels: Int, downsampling_ratio: Int, max_sample_size: Int, latent_align: Int
    let seconds_min: Double, seconds_max: Double
    let schedule: Schedule, timestep_features: TimestepFeatures, rope: Rope, decoder: Decoder, encoder: Encoder
    let dit_asset: String
}

/// Official audio-to-audio: encode the current sound, mix with noise, then rework the whole sound.
public struct AudioToAudio: Sendable {
    /// Stereo, (2, samples) row-major, at the model's sample rate.
    public let audio: Tensor
    public let noiseLevel: Float

    public init(audio: Tensor, noiseLevel: Float) {
        precondition((0...1).contains(noiseLevel))
        self.audio = audio
        self.noiseLevel = noiseLevel
    }
}

/// Stable Audio 3 text-to-audio, as the official `StableAudioModel.generate` with its defaults
/// (pingpong sampler, CFG 1, 6 s of padding, chunked decoding), with every model call on Core AI.
public final class StableAudioPipeline: Sendable {
    static let paddingSeconds = 6.0
    /// Both Stable Audio 3 models work at 44.1 kHz; callers size requests before a model is loaded.
    public static let sampleRate = 44_100
    public var sampleRate: Int { Self.sampleRate }
    public var maximumSampleCount: Int { constants.max_sample_size }
    let constants: PipelineConstants
    let tokenizer: T5GemmaTokenizer
    let embeddings: Data
    let ropeCos: [Float], ropeSin: [Float]
    let textEncoder: CoreAIModel
    let conditioning: CoreAIModel
    let dit: CoreAIModel
    let decoder: CoreAIModel
    let encoder: CoreAIModel

    public init(modelDirectory: URL, textDirectory: URL, ditDirectory: URL, tokenizer: URL) async throws {
        constants = try JSONDecoder().decode(PipelineConstants.self,
                                             from: Data(contentsOf: modelDirectory.appending(path: "constants.json")))
        guard constants.sample_rate == Self.sampleRate else { throw CocoaError(.coderInvalidValue) }
        self.tokenizer = try T5GemmaTokenizer(contentsOf: tokenizer)
        embeddings = try Data(contentsOf: textDirectory.appending(path: "embeddings.f16"), options: .alwaysMapped)
        ropeCos = try Self.halfs(textDirectory.appending(path: "rope_cos.f16"))
        ropeSin = try Self.halfs(textDirectory.appending(path: "rope_sin.f16"))
        textEncoder = try await CoreAIModel(contentsOf: textDirectory.appending(path: "encoder.aimodel"), preferred: .gpu)
        conditioning = try await CoreAIModel(contentsOf: modelDirectory.appending(path: "conditioning.aimodel"), preferred: .gpu)
        dit = try await CoreAIModel(contentsOf: ditDirectory.appending(path: constants.dit_asset), preferred: .gpu,
                                    dynamicShapes: true)
        decoder = try await CoreAIModel(contentsOf: modelDirectory.appending(path: "decoder.aimodel"), preferred: .gpu)
        encoder = try await CoreAIModel(contentsOf: modelDirectory.appending(path: "encoder.aimodel"), preferred: .gpu)
    }

    static func halfs(_ url: URL) throws -> [Float] {
        try Data(contentsOf: url).withUnsafeBytes { $0.bindMemory(to: Float16.self).map(Float.init) }
    }

    // MARK: Conditioning

    /// Cross-attention context (1, 257, 768) and global condition (1, 768) for a prompt and a duration.
    func condition(prompt: String, seconds: Double) async throws -> (context: Tensor, global: Tensor) {
        let length = 256, width = 768
        let (ids, mask) = try tokenizer.encode(prompt, maxLength: length)
        // Embeddings in the encoder's (1, D, 1, S) layout, gathered from the float16 table.
        var embedded = [Float](repeating: 0, count: width * length)
        embeddings.withUnsafeBytes { raw in
            let table = raw.bindMemory(to: Float16.self)
            for (position, id) in ids.enumerated() {
                let row = Int(id) * width
                for channel in 0..<width { embedded[channel * length + position] = Float(table[row + channel]) }
            }
        }
        // Additive key mask, (1, key, 1, query): padded keys are masked for every query.
        var keyMask = [Float](repeating: 0, count: length * length)
        for key in 0..<length where mask[key] == 0 {
            for query in 0..<length { keyMask[key * length + query] = -40000 }
        }
        let encoded = try await textEncoder.run([
            "embeddings": Tensor(embedded, [1, width, 1, length]),
            "cos": Tensor(ropeCos, [1, ropeCos.count / length, 1, length]),
            "sin": Tensor(ropeSin, [1, ropeSin.count / length, 1, length]),
            "mask": Tensor(keyMask, [1, length, 1, length]),
        ], output: "hidden")
        // (1, D, 1, S) -> (1, S, D)
        var hidden = [Float](repeating: 0, count: width * length)
        for channel in 0..<width {
            for position in 0..<length { hidden[position * width + channel] = encoded.values[channel * length + position] }
        }
        let clamped = min(max(seconds, constants.seconds_min), constants.seconds_max)
        let normalized = Float((clamped - constants.seconds_min) / (constants.seconds_max - constants.seconds_min))
        let result = try await conditioning.run([
            "hidden": Tensor(hidden, [1, length, width]),
            "mask": Tensor(mask.map(Float.init), [1, length]),
            "seconds": Tensor([normalized], [1]),
        ])
        guard let context = result["context"], let global = result["global_cond"] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (context, global)
    }

    // MARK: Lengths and schedule

    /// Latent length for a duration: duration + padding, rounded up to the codec's chunk alignment.
    func latentLength(seconds: Double) -> Int {
        let ratio = constants.downsampling_ratio
        var samples = Int((seconds + Self.paddingSeconds) * Double(constants.sample_rate))
        samples = (samples + ratio - 1) / ratio * ratio
        let align = ratio * constants.latent_align
        samples = (samples + align - 1) / align * align
        return min(samples, constants.max_sample_size) / ratio
    }

    /// Latent frames the attention treats as valid: the duration plus the padding headroom.
    func validLength(seconds: Double, latentLength: Int) -> Int {
        let ratio = Double(constants.downsampling_ratio)
        let effective = Int((Double(Int(seconds * Double(constants.sample_rate))) / ratio).rounded(.up))
        let headroom = Int(Self.paddingSeconds * Double(constants.sample_rate) / ratio)
        return min(effective + headroom, latentLength)
    }

    /// The official LogSNRShift schedule over `steps + 1` points, in Float32 like PyTorch.
    func sigmas(steps: Int, effectiveLength: Int, maximum: Float = 1) -> [Float] {
        let s = constants.schedule
        let start = Float(s.anchor_logsnr - s.rate * log2(Double(max(effectiveLength, 1)) / s.anchor_length))
        let end = Float(s.logsnr_end)
        return (0...steps).map { i -> Float in
            // build_schedule restores sigma_max at index 0 after the distribution shift.
            if i == 0 { return maximum }
            let t: Float = i == steps ? 0 : maximum - Float(i) * (maximum / Float(steps))
            if t <= 0 { return 0 }
            let logsnr = end - t * (end - start)
            return 1 / (1 + exp(logsnr))
        }
    }

    /// ExpoFourierFeatures(t): cos and sin of t·f·2π for frequencies spaced exponentially from min to max.
    func timestepFeatures(_ t: Float) -> [Float] {
        let f = constants.timestep_features
        let half = f.dim / 2
        let logMin = Float(log(f.min_freq)), logMax = Float(log(f.max_freq))
        var cosines: [Float] = [], sines: [Float] = []
        for i in 0..<half {
            let ramp = half == 1 ? 0 : Float(i) / Float(half - 1)
            let frequency = exp(ramp * (logMax - logMin) + logMin)
            let argument = t * frequency * 2 * Float.pi
            cosines.append(cos(argument))
            sines.append(sin(argument))
        }
        return cosines + sines
    }

    /// RoPE cos/sin for the DiT sequence (the latent frames plus its prepended tokens), computed in Float32.
    func ropeTable(latentLength: Int) -> Tensor {
        let r = constants.rope
        let length = latentLength + r.prepend_tokens
        let half = r.inv_freq.count
        var cosines = [Float](repeating: 0, count: length * half * 2)
        var sines = cosines
        for position in 0..<length {
            let t = Float(position) / r.interpolation_factor
            for i in 0..<half {
                let angle = t * r.inv_freq[i]
                for copy in 0..<2 {
                    cosines[position * half * 2 + copy * half + i] = cos(angle)
                    sines[position * half * 2 + copy * half + i] = sin(angle)
                }
            }
        }
        return Tensor(cosines + sines, [2, length, half * 2])
    }

    // MARK: Sampling

    func sample(context: Tensor, global: Tensor, seconds: Double, steps: Int, initial: AudioToAudio? = nil,
                       noise: inout some NoiseSource) async throws -> Tensor {
        let channels = constants.io_channels
        let length = latentLength(seconds: seconds)
        let valid = validLength(seconds: seconds, latentLength: length)
        let effective = Int((Double(Int(seconds * Double(constants.sample_rate))) / Double(constants.downsampling_ratio)).rounded(.up))
        let schedule = sigmas(steps: steps, effectiveLength: effective, maximum: initial?.noiseLevel ?? 1)
        let padding = Tensor((0..<length).map { $0 < valid ? 1 : 0 }, [1, length])
        let rope = ropeTable(latentLength: length)
        var x = noise.normal(channels * length)
        // generate() draws initial noise before encoding init audio.
        if let initial {
            let encoded = try await encode(preparedAudio(initial.audio, samples: length * constants.downsampling_ratio),
                                           noise: &noise)
            for j in 0..<x.count {
                x[j] = encoded.values[j] * (1 - initial.noiseLevel) + x[j] * initial.noiseLevel
            }
        }
        let local = Tensor.zeros([1, channels + 1, length])
        for i in 0..<steps {
            try Task.checkCancellation()
            let tCurrent = schedule[i], tNext = schedule[i + 1]
            let velocity = try await dit.run([
                "latents": Tensor(x, [1, channels, length]),
                "t_features": Tensor(timestepFeatures(tCurrent), [1, constants.timestep_features.dim]),
                "context": context, "global_cond": global, "local_cond": local, "padding_mask": padding,
                "rope_cos_sin": rope,
            ], output: "velocity").values
            let fresh = noise.normal(channels * length)
            for j in 0..<x.count {
                let denoised = x[j] - tCurrent * velocity[j]
                x[j] = (1 - tNext) * denoised + tNext * fresh[j]
            }
        }
        return Tensor(x, [1, channels, length])
    }

    /// Official prepare_audio at the model sample rate: crop from the start or pad the end with zeros.
    func preparedAudio(_ source: Tensor, samples: Int) -> Tensor {
        let sourceLength = source.shape[1]
        var audio = [Float](repeating: 0, count: 2 * samples)
        for c in 0..<2 {
            for i in 0..<min(sourceLength, samples) { audio[c * samples + i] = source.values[c * sourceLength + i] }
        }
        return Tensor(audio, [1, 2, samples])
    }

    /// The codec models take a fixed `model_length` latents. A shorter input is zero-padded at the end and the result
    /// cropped; noise is drawn only for the real length (as the official code does) and zero for the padding.
    func padded(_ values: [Float], rows: Int, length: Int, to target: Int) -> [Float] {
        var out = [Float](repeating: 0, count: rows * target)
        for r in 0..<rows { for k in 0..<length { out[r * target + k] = values[r * length + k] } }
        return out
    }

    func encodeChunk(_ audio: [Float], samples: Int, noise: inout some NoiseSource) async throws -> Tensor {
        let ratio = constants.downsampling_ratio, e = constants.encoder
        let latents = samples / ratio, fixed = e.model_length
        var inputs = ["audio": Tensor(padded(audio, rows: 2, length: samples, to: fixed * ratio), [1, 2, fixed * ratio])]
        if e.draws_noise {
            var draw = noise.normal(latents * e.noise_per_latent * e.noise_channels)
            draw += [Float](repeating: 0, count: (fixed - latents) * e.noise_per_latent * e.noise_channels)
            inputs["block_noise"] = Tensor(draw, [fixed, e.noise_per_latent, e.noise_channels])
        }
        let full = try await encoder.run(inputs, output: "latents")
        var out = [Float](repeating: 0, count: constants.io_channels * latents)
        for c in 0..<constants.io_channels { for k in 0..<latents { out[c * latents + k] = full.values[c * fixed + k] } }
        return Tensor(out, [1, constants.io_channels, latents])
    }

    /// The official encode_audio(chunked=True): chunks of `chunk_size` latents with overlap, the last chunk anchored
    /// to the end, half the overlap trimmed from inner edges.
    func encode(_ audio: Tensor, noise: inout some NoiseSource) async throws -> Tensor {
        let channels = constants.io_channels, ratio = constants.downsampling_ratio
        let total = audio.shape[2]
        let size = constants.encoder.chunk_size, overlap = constants.encoder.overlap
        if total < size * ratio { return try await encodeChunk(audio.values, samples: total, noise: &noise) }
        let chunkSamples = size * ratio, hop = (size - overlap) * ratio
        var starts = Array(stride(from: 0, through: total - chunkSamples, by: hop))
        if starts.last != total - chunkSamples { starts.append(total - chunkSamples) }
        let totalLatents = total / ratio, half = overlap / 2
        var output = [Float](repeating: 0, count: channels * totalLatents)
        for (index, start) in starts.enumerated() {
            try Task.checkCancellation()
            var slice = [Float](repeating: 0, count: 2 * chunkSamples)
            for c in 0..<2 {
                for i in 0..<chunkSamples { slice[c * chunkSamples + i] = audio.values[c * total + start + i] }
            }
            let chunk = try await encodeChunk(slice, samples: chunkSamples, noise: &noise)
            let first = index == 0, last = index == starts.count - 1
            let outStart = last ? totalLatents - size : start / ratio
            let left = first ? 0 : half, right = last ? size : size - half
            for c in 0..<channels {
                for k in left..<right { output[c * totalLatents + outStart + k] = chunk.values[c * size + k] }
            }
        }
        return Tensor(output, [1, channels, totalLatents])
    }

    // MARK: Decoding

    func decodeChunk(_ latents: [Float], length: Int, noise: inout some NoiseSource) async throws -> Tensor {
        let d = constants.decoder, channels = constants.io_channels, fixed = d.model_length
        let ratio = constants.downsampling_ratio
        let bottleneck = noise.normal(channels * length)
        var block = noise.normal(length * d.output_seg_size * d.noise_channels)
        block += [Float](repeating: 0, count: (fixed - length) * d.output_seg_size * d.noise_channels)
        let full = try await decoder.run([
            "latents": Tensor(padded(latents, rows: channels, length: length, to: fixed), [1, channels, fixed]),
            "bottleneck_noise": Tensor(padded(bottleneck, rows: channels, length: length, to: fixed), [1, channels, fixed]),
            "block_noise": Tensor(block, [fixed, d.output_seg_size, d.noise_channels]),
        ], output: "audio")
        let samples = length * ratio, fullSamples = fixed * ratio
        var out = [Float](repeating: 0, count: 2 * samples)
        for c in 0..<2 { for k in 0..<samples { out[c * samples + k] = full.values[c * fullSamples + k] } }
        return Tensor(out, [1, 2, samples])
    }

    /// The official decode_audio(chunked=True): fixed-size chunks with overlap, the last chunk anchored to the end,
    /// half the overlap trimmed from inner edges.
    func decode(_ latents: Tensor, noise: inout some NoiseSource) async throws -> Tensor {
        let channels = constants.io_channels
        let total = latents.shape[2]
        let ratio = constants.downsampling_ratio
        let size = constants.decoder.chunk_size, overlap = constants.decoder.overlap
        func slice(_ start: Int, _ count: Int) -> [Float] {
            var out = [Float](repeating: 0, count: channels * count)
            for c in 0..<channels {
                for k in 0..<count { out[c * count + k] = latents.values[c * total + start + k] }
            }
            return out
        }
        if total < size { return try await decodeChunk(latents.values, length: total, noise: &noise) }
        var starts = Array(stride(from: 0, through: total - size, by: size - overlap))
        if starts.last != total - size { starts.append(total - size) }
        let audioChannels = 2
        let totalSamples = total * ratio, chunkSamples = size * ratio, half = (overlap / 2) * ratio
        var output = [Float](repeating: 0, count: audioChannels * totalSamples)
        for (index, start) in starts.enumerated() {
            try Task.checkCancellation()
            let chunk = try await decodeChunk(slice(start, size), length: size, noise: &noise)
            let first = index == 0, last = index == starts.count - 1
            let outStart = last ? totalSamples - chunkSamples : start * ratio
            let left = first ? 0 : half, right = last ? chunkSamples : chunkSamples - half
            for c in 0..<audioChannels {
                for s in left..<right { output[c * totalSamples + outStart + s] = chunk.values[c * chunkSamples + s] }
            }
        }
        return Tensor(output, [1, audioChannels, totalSamples])
    }

    // MARK: Generate

    /// Stereo audio with exactly `sampleCount` samples, at the model's sample rate.
    public func generate(prompt: String, sampleCount: Int, steps: Int = 8, initial: AudioToAudio? = nil,
                         noise: inout some NoiseSource) async throws -> Tensor {
        guard sampleCount > 0, sampleCount <= constants.max_sample_size else { throw CocoaError(.coderInvalidValue) }
        let seconds = Double(sampleCount) / Double(constants.sample_rate)
        try Task.checkCancellation()
        let (context, global) = try await condition(prompt: prompt, seconds: seconds)
        let latents = try await sample(context: context, global: global, seconds: seconds, steps: steps,
                                       initial: initial, noise: &noise)
        let audio = try await decode(latents, noise: &noise)
        // The requested samples are inside the valid region; padding follows this returned segment.
        let total = audio.shape[2]
        let keep = sampleCount
        var out = [Float](repeating: 0, count: 2 * keep)
        for c in 0..<2 {
            for s in 0..<keep {
                let value = audio.values[c * total + s]
                out[c * keep + s] = min(max(value, -1), 1)
            }
        }
        return Tensor(out, [1, 2, keep])
    }

}
