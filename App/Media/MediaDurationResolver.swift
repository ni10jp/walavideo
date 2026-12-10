import AVFoundation
import Foundation

/// 動画／音声のコンテナ差を吸収する共通素材尺取得。
enum MediaDurationResolver {
    static func asset(for url: URL) -> AVURLAsset {
        AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
    }

    static func seconds(for url: URL) async -> Double? {
        await seconds(for: asset(for: url))
    }

    static func seconds(for asset: AVAsset) async -> Double? {
        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds > 0 { return seconds }
        }

        guard let tracks = try? await asset.load(.tracks), !tracks.isEmpty else {
            return nil
        }
        var maximumEnd = 0.0
        for track in tracks {
            guard let range = try? await track.load(.timeRange) else { continue }
            let seconds = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
            if seconds.isFinite, seconds > maximumEnd {
                maximumEnd = seconds
            }
        }
        return maximumEnd > 0 ? maximumEnd : nil
    }
}
