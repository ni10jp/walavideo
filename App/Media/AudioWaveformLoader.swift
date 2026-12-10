import AVFoundation
import CoreMedia
import Foundation
import simd

/// The largest absolute sample of every channel per fixed bin of source time, read from every sample.
/// Volume, mute and pan are not applied: it describes the source itself.
struct AudioWaveform: Sendable, Equatable {
    /// Sample frames per bin: about 1.3 ms at 48 kHz, finer than one point at the timeline's zoom.
    static let framesPerBin = 64

    let binDuration: Double
    let peaks: [Float]
    private static let peakGroupSize = 32
    private let groupPeaks: [Float]
    private let blockPeaks: [Float]

    init(binDuration: Double, peaks: [Float]) {
        self.binDuration = binDuration
        self.peaks = peaks
        groupPeaks = Self.peakGroups(peaks)
        blockPeaks = Self.peakGroups(groupPeaks)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.binDuration == rhs.binDuration && lhs.peaks == rhs.peaks
    }

    private static func peakGroups(_ values: [Float]) -> [Float] {
        stride(from: 0, to: values.count, by: peakGroupSize).map { start in
            values[start..<min(start + peakGroupSize, values.count)].max() ?? 0
        }
    }

    var isEmpty: Bool { peaks.isEmpty }

    /// The largest peak in source seconds `start..<end`; at least the bin containing `start`.
    func peak(from start: Double, to end: Double) -> Float {
        guard !peaks.isEmpty, binDuration > 0 else { return 0 }
        // Trimming and looping can reach the same sample boundary through different
        // additions or remainders. Keep roundoff from including a neighbouring bin.
        func position(_ seconds: Double) -> Double {
            let index = min(Double(peaks.count), max(0, seconds / binDuration))
            let nearest = index.rounded()
            return abs(index - nearest) <= 4 * index.ulp ? nearest : index
        }
        let first = min(peaks.count - 1, Int(position(start)))
        let last = max(first + 1, Int(position(end).rounded(.up)))
        if last - first < 2 * Self.peakGroupSize {
            var peak = peaks[first]
            for index in (first + 1)..<last { peak = max(peak, peaks[index]) }
            return peak
        }
        return indexedPeak(from: first, to: last)
    }

    private func indexedPeak(from first: Int, to last: Int) -> Float {
        let groupSize = Self.peakGroupSize
        let firstGroup = (first + groupSize - 1) / groupSize
        let lastGroup = last / groupSize
        // Only complete groups can contribute their stored peak.
        let head = peaks[first..<(firstGroup * groupSize)].max() ?? 0
        let tail = peaks[(lastGroup * groupSize)..<last].max() ?? 0
        let firstBlock = (firstGroup + groupSize - 1) / groupSize
        let lastBlock = lastGroup / groupSize
        guard firstBlock < lastBlock else {
            return max(head, tail, groupPeaks[firstGroup..<lastGroup].max() ?? 0)
        }
        return max(head, tail,
                   groupPeaks[firstGroup..<(firstBlock * groupSize)].max() ?? 0,
                   groupPeaks[(lastBlock * groupSize)..<lastGroup].max() ?? 0,
                   blockPeaks[firstBlock..<lastBlock].max() ?? 0)
    }

    /// Estimates the strongest repeating pulse from changes in the amplitude envelope.
    /// A pulse can correspond to a subdivision or a multiple of the musical beat.
    func estimatedBeatsPerMinute() -> Double? {
        guard binDuration > 0, binDuration <= 0.01, Double(peaks.count) * binDuration >= 4 else { return nil }
        let binsPerStep = Int((0.01 / binDuration).rounded())
        let step = Double(binsPerStep) * binDuration
        var previous: Float = 0
        let onsets = stride(from: 0, to: peaks.count - binsPerStep + 1, by: binsPerStep).map { index in
            let level = peaks[index..<(index + binsPerStep)].max() ?? 0
            defer { previous = level }
            return Double(max(0, level - previous))
        }

        // Search periods from 60 to 200 BPM. Normalize each lag for the energy in its overlap.
        let shortest = Int((0.3 / step).rounded(.up))
        let longest = Int((1 / step).rounded(.down))
        let correlations = ((shortest - 1)...(longest + 1)).map { lag in
            var cross = 0.0
            var energy = 0.0
            var delayedEnergy = 0.0
            var repeatedOnsets = 0
            for index in 0..<(onsets.count - lag) {
                let current = onsets[index]
                let delayed = onsets[index + lag]
                cross += current * delayed
                energy += current * current
                delayedEnergy += delayed * delayed
                if current > 0.01, delayed > 0.01 { repeatedOnsets += 1 }
            }
            let normalization = (energy * delayedEnergy).squareRoot()
            return normalization > 0 && repeatedOnsets >= 4 ? cross / normalization : 0
        }
        guard let strongest = correlations.dropFirst().dropLast().max(), strongest >= 0.25,
              let peak = (1..<(correlations.count - 1)).first(where: {
                  correlations[$0] >= strongest * 0.9 &&
                      correlations[$0] > correlations[$0 - 1] && correlations[$0] >= correlations[$0 + 1]
              }) else { return nil }
        return 60 / (Double(shortest + peak - 1) * step)
    }
}

actor AudioWaveformLoader {
    static let shared = AudioWaveformLoader()

    private nonisolated struct FileVersion: Equatable {
        let identity: AnyHashable?
        let generation: AnyHashable?
        let modified: Date?
        let size: Int?
    }

    private var cache: [URL: (version: FileVersion, task: Task<AudioWaveform, Error>)] = [:]
    private var lastLoad: Task<AudioWaveform, Error>?

    func estimatedBeatsPerMinute(for url: URL) async throws -> Double? {
        let waveform = try await waveform(for: url, cacheResult: false)
        try Task.checkCancellation()
        return waveform.estimatedBeatsPerMinute()
    }

    func waveform(for url: URL, cacheResult: Bool = true) async throws -> AudioWaveform {
        var source = url
        source.removeAllCachedResourceValues()
        let values = try source.resourceValues(forKeys: [
            .fileResourceIdentifierKey, .generationIdentifierKey, .contentModificationDateKey, .fileSizeKey
        ])
        let version = FileVersion(identity: values.fileResourceIdentifier as? AnyHashable,
                                  generation: values.generationIdentifier as? AnyHashable,
                                  modified: values.contentModificationDate, size: values.fileSize)
        if let cached = cache[url], cached.version == version { return try await cached.task.value }
        let previous = lastLoad
        let task = Task {
            if let previous { _ = await previous.result }
            return try await Self.load(url)
        }
        lastLoad = task
        if cacheResult { cache[url] = (version, task) }
        do {
            return try await task.value
        } catch {
            if cache[url]?.task == task { cache[url] = nil }
            throw error
        }
    }

    private static func load(_ url: URL) async throws -> AudioWaveform {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            return AudioWaveform(binDuration: 0, peaks: [])
        }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        let provider = reader.outputProvider(for: output)
        try reader.start()

        var peaks: [Float] = []
        var current: Float = 0
        var framesInBin = 0
        var sampleRate = 0.0
        while let sample = try await provider.next() {
            guard let pcm = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(sample),
                  let format = CMAudioFormatDescriptionGetStreamBasicDescription(pcm.formatDescription)?.pointee,
                  format.mChannelsPerFrame > 0 else { continue }
            sampleRate = format.mSampleRate
            let channels = Int(format.mChannelsPerFrame)
            let block = pcm.content
            func collect(_ raw: UnsafeRawBufferPointer) {
                let frameBytes = channels * MemoryLayout<Float>.size
                let frameCount = raw.count / frameBytes
                var frame = 0
                while frame < frameCount {
                    let count = min(AudioWaveform.framesPerBin - framesInBin, frameCount - frame)
                    let end = (frame + count) * frameBytes
                    var offset = frame * frameBytes
                    var maximum = SIMD4<Float>.zero
                    while offset + MemoryLayout<SIMD4<Float>>.size <= end {
                        let magnitude = simd_abs(raw.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self))
                        let finite = magnitude .< SIMD4<Float>(repeating: .infinity)
                        maximum = simd_max(maximum, magnitude.replacing(with: SIMD4<Float>.zero, where: .!finite))
                        offset += MemoryLayout<SIMD4<Float>>.size
                    }
                    current = max(current, maximum.max())
                    while offset < end {
                        let value = raw.loadUnaligned(fromByteOffset: offset, as: Float.self)
                        if value.isFinite { current = max(current, abs(value)) }
                        offset += MemoryLayout<Float>.size
                    }
                    frame += count
                    framesInBin += count
                    if framesInBin == AudioWaveform.framesPerBin {
                        peaks.append(min(1, current))
                        current = 0
                        framesInBin = 0
                    }
                }
            }
            let borrowed = block.withContiguousStorageIfAvailable { (bytes: UnsafeRawBufferPointer) -> Bool in
                collect(bytes)
                return true
            }
            if borrowed == nil {
                Data(block).withUnsafeBytes(collect)
            }
        }
        if framesInBin > 0 { peaks.append(min(1, current)) }
        guard sampleRate > 0 else { return AudioWaveform(binDuration: 0, peaks: []) }
        return AudioWaveform(binDuration: Double(AudioWaveform.framesPerBin) / sampleRate, peaks: peaks)
    }
}
