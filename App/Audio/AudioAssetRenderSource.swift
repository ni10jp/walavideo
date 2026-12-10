import AVFoundation
import WalavideoCore

/// One sequential native reader per source instance. The caller supplies the
/// track/mix output, including native time mapping, PCM format and channel meaning.
/// Reading suspends the non-realtime producer; it never blocks the device callback.
final class AudioAssetRenderSource: AudioPCMSource {
    private let channelCount: AVAudioChannelCount
    private let ambisonicTag: AudioChannelLayoutTag?
    private let view: UnsafeMutableAudioBufferListPointer
    private let reader: AVAssetReader
    /// Owns temporary completed-space PCM until this reader finishes using it.
    private let resource: AnyObject?
    private let provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
    private var pending: CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>?
    private var pendingStart: Int64 = 0
    private var offset = 0
    private var ended = false
    private var nextFrame: Int64

    init(reader: AVAssetReader, output: AVAssetReaderOutput, channelCount: AVAudioChannelCount,
         ambisonicTag: AudioChannelLayoutTag? = nil, startFrame: Int64 = 0, retaining resource: AnyObject? = nil) throws {
        view = AudioBufferList.allocate(maximumBuffers: Int(channelCount))
        self.reader = reader
        self.resource = resource
        self.channelCount = channelCount
        self.ambisonicTag = ambisonicTag
        nextFrame = startFrame
        provider = reader.outputProvider(for: output)
        try reader.start()
    }

    // A read retains this instance across suspension. Destruction therefore
    // cancels read-ahead only after the outstanding native read has returned.
    deinit {
        reader.cancelReading()
        free(view.unsafeMutablePointer)
    }

    static func operation(reader: AVAssetReader, output: AVAssetReaderOutput, layout: SpatialAudioLayout,
                          startFrame: Int64 = 0, retaining resource: AnyObject? = nil) throws -> AudioRenderPlan.Operation {
        let channels = AVAudioChannelCount(try layout.channelCount)
        let tag: AudioChannelLayoutTag?
        if case .ambisonics = layout { tag = kAudioChannelLayoutTag_HOA_ACN_SN3D | channels }
        else { tag = nil }
        return .source(layout: layout, reader: try AudioAssetRenderSource(
            reader: reader, output: output, channelCount: channels, ambisonicTag: tag,
            startFrame: startFrame, retaining: resource))
    }

    /// Import the track's declared representation. A four-channel count alone
    /// never declares an Ambisonic field; the native layout must name ACN/SN3D.
    static func operation(asset: AVAsset, track: AVAssetTrack, startFrame: Int64 = 0) async throws
        -> AudioRenderPlan.Operation {
        let descriptions = try await track.load(.formatDescriptions)
        guard let description = descriptions.first, let format = AVAudioFormat(formatDescription: description) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let layout = try declaredLayout(of: format)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: true, AVSampleRateKey: 48_000])
        return try operation(reader: reader, output: output, layout: layout, startFrame: startFrame)
    }

    static func declaredLayout(of format: AVAudioFormat) throws -> SpatialAudioLayout {
        if let tag = format.channelLayout?.layoutTag {
            if tag & 0xffff0000 == kAudioChannelLayoutTag_HOA_ACN_SN3D {
                for order in 0...3 where format.channelCount == UInt32((order + 1) * (order + 1)) {
                    return .ambisonics(order: order)
                }
            } else if tag == kAudioChannelLayoutTag_Binaural {
                return .binaural
            } else if tag == kAudioChannelLayoutTag_Mono {
                return .mono
            } else if tag == kAudioChannelLayoutTag_Stereo {
                return .stereo
            }
        }
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
    }

    func read(frame: Int64, into buffer: AVAudioPCMBuffer,
              isolation: isolated (any Actor)?) async throws {
        try Task.checkCancellation()
        let count = Int(buffer.frameLength)
        let (end, overflow) = frame.addingReportingOverflow(Int64(count))
        // An inactive object's interval is skipped by the PCM plan. Forward
        // reads discard earlier packets; moving backwards needs a fresh reader.
        guard frame >= nextFrame, !overflow,
              buffer.format.channelCount == channelCount,
              let channels = buffer.floatChannelData else { throw CocoaError(.coderInvalidValue) }
        for channel in 0..<Int(buffer.format.channelCount) {
            channels[channel].update(repeating: 0, count: count)
        }
        var written = 0
        while written < count {
            try Task.checkCancellation()
            if pending == nil {
                if ended { break }
                let sample = try await provider.next()
                try Task.checkCancellation()
                guard let sample else { ended = true; break }
                // Native outputs can supply zero-sample markers with no data buffer.
                if sample.withUnsafeSampleBuffer({ CMSampleBufferGetNumSamples($0) }) == 0 { continue }
                guard let audio = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(sample),
                      audio.presentationTimeStamp.isNumeric,
                      let format = AVAudioFormat(formatDescription: audio.formatDescription),
                      format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
                      format.sampleRate == 48_000, format.channelCount == buffer.format.channelCount else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if let ambisonicTag {
                    guard format.channelLayout?.layoutTag == ambisonicTag else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
                pending = audio
                let position = CMTimeConvertScale(audio.presentationTimeStamp, timescale: 48_000,
                                                  method: .roundHalfAwayFromZero)
                guard position.isNumeric else { throw CocoaError(.fileReadCorruptFile) }
                pendingStart = position.value
                offset = 0
            }
            let audio = pending!
            let remaining = audio.sampleCount - offset
            let (position, positionOverflow) = pendingStart.addingReportingOverflow(Int64(offset))
            guard !positionOverflow else { throw CocoaError(.fileReadCorruptFile) }
            let requested = frame + Int64(written)
            if position > requested {
                // Real gaps and negative preroll are zero input, not EOF.
                let (gap, gapOverflow) = position.subtractingReportingOverflow(requested)
                guard !gapOverflow else { throw CocoaError(.coderInvalidValue) }
                written += Int(min(Int64(count - written), gap))
                continue
            }
            if position < requested {
                let (skip, skipOverflow) = requested.subtractingReportingOverflow(position)
                guard !skipOverflow else { throw CocoaError(.coderInvalidValue) }
                offset += Int(min(Int64(remaining), skip))
            } else {
                let copied = min(count - written, remaining)
                try copy(audio, range: offset..<(offset + copied), to: buffer, at: written)
                written += copied
                offset += copied
            }
            if offset == audio.sampleCount { pending = nil }
        }
        nextFrame = end
    }

    /// A preallocated descriptor view into the destination PCM. The owning
    /// AVAudioPCMBuffer's list, pointers and frame length are never modified.
    private func copy(_ sample: CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>, range: Range<Int>,
                      to buffer: AVAudioPCMBuffer, at offset: Int) throws {
        let channels = buffer.floatChannelData!
        for channel in view.indices {
            view[channel] = AudioBuffer(mNumberChannels: 1,
                mDataByteSize: UInt32(range.count) * UInt32(MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(channels[channel] + offset))
        }
        try sample.copyPCMData(fromRange: range, into: view.unsafeMutablePointer)
    }
}
