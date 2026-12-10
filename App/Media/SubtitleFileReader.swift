import AVFoundation
import Foundation
import UniformTypeIdentifiers
import WalavideoCore

/// Imports source files into the shared editable notation without changing the source.
enum SubtitleFileReader {
    static func subtitle(at url: URL) async throws -> String {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .audiovisualContent) == true {
            return try await captions(of: AVURLAsset(url: url))
        }
        return try await textSubtitle(at: url)
    }

    @concurrent
    private static func textSubtitle(at url: URL) async throws -> String {
        try Task.checkCancellation()
        var encoding = String.Encoding.utf8
        return SubtitleText.imported(try String(contentsOf: url, usedEncoding: &encoding), fileExtension: url.pathExtension)
    }

    /// Whether a file holds timed lines (a subtitle file or a video's captions), not plain text.
    static func isTimed(_ url: URL) -> Bool {
        ["srt", "itt"].contains(url.pathExtension.lowercased())
            || UTType(filenameExtension: url.pathExtension)?.conforms(to: .audiovisualContent) == true
    }

    /// The captions of the first subtitle or caption track, each once with its whole time range.
    static func captions(of asset: AVAsset) async throws -> String {
        var track: AVAssetTrack?
        for type in [AVMediaType.subtitle, .closedCaption, .text] where track == nil {
            track = try await asset.loadTracks(withMediaType: type).first
        }
        guard let track else { throw CocoaError(.fileReadCorruptFile) }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        // The provider adds the output to the reader.
        let provider = reader.outputCaptionProvider(for: output)
        try reader.start()
        var cues: [SubtitleText.Cue] = []
        while let group = try await provider.next() {
            for caption in provider.captionsNotPresentInPreviousGroups(in: group) {
                let start = caption.timeRange.start.seconds
                let end = caption.timeRange.end.seconds
                guard end > start else { continue }
                cues.append(SubtitleText.Cue(range: start..<end, text: caption.text))
            }
        }
        return SubtitleText.notation(cues.sorted { $0.range.lowerBound < $1.range.lowerBound })
    }
}
