import Foundation

public enum ExportFileFormat: String, Codable, Sendable, CaseIterable {
    case mp4, mov

    public var displayName: String {
        switch self {
        case .mp4: "MP4"
        case .mov: "MOV"
        }
    }

    public var pathExtension: String { rawValue }
}

public enum ExportVideoCodec: String, Codable, Sendable, CaseIterable {
    case h264, hevc, proRes422, proRes4444

    public var displayName: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .proRes422: "ProRes 422"
        case .proRes4444: "ProRes 4444"
        }
    }

    /// ProRes has no average bit rate to choose.
    public var hasBitRate: Bool { self == .h264 || self == .hevc }
}

public enum ExportColorGamut: String, Codable, Sendable, CaseIterable {
    case rec709, displayP3, rec2020

    public var displayName: String {
        switch self {
        case .rec709: "Rec. 709"
        case .displayP3: "Display P3"
        case .rec2020: "Rec. 2020"
        }
    }
}

public enum ExportAudioCodec: String, Codable, Sendable, CaseIterable {
    case aac, alac, pcm

    public var displayName: String {
        switch self {
        case .aac: "AAC"
        case .alac: "ALAC"
        case .pcm: "PCM"
        }
    }

    public var hasBitRate: Bool { self == .aac }
}

public struct ExportSettings: Codable, Sendable, Equatable {
    /// App層で生成・解決するsecurity-scoped bookmark。
    public var outputDirectoryBookmark: Data?
    public var outputDirectoryDisplayPath: String?
    public var fileFormat: ExportFileFormat
    public var videoCodec: ExportVideoCodec
    /// 平均ビットレート(Mbps)。nilは自動。
    public var videoBitRateMbps: Double?
    public var colorGamut: ExportColorGamut
    public var preservesAlpha: Bool
    public var audioCodec: ExportAudioCodec
    public var audioBitRateKbps: Int
    public var audioSampleRate: Int

    public static let audioBitRatesKbps = [128, 192, 256, 320]
    public static let audioSampleRates = [44_100, 48_000, 88_200, 96_000]

    public init(outputDirectoryBookmark: Data? = nil, outputDirectoryDisplayPath: String? = nil,
                fileFormat: ExportFileFormat = .mp4, videoCodec: ExportVideoCodec = .h264,
                videoBitRateMbps: Double? = nil, colorGamut: ExportColorGamut = .displayP3,
                preservesAlpha: Bool = false, audioCodec: ExportAudioCodec = .aac,
                audioBitRateKbps: Int = 320, audioSampleRate: Int = 48_000) {
        self.outputDirectoryBookmark = outputDirectoryBookmark
        self.outputDirectoryDisplayPath = outputDirectoryDisplayPath
        self.fileFormat = fileFormat
        self.videoCodec = videoCodec
        self.videoBitRateMbps = videoBitRateMbps
        self.colorGamut = colorGamut
        self.preservesAlpha = preservesAlpha
        self.audioCodec = audioCodec
        self.audioBitRateKbps = audioBitRateKbps
        self.audioSampleRate = audioSampleRate
    }

    /// HDR is 10-bit, which H.264 cannot carry; ProRes lives in MOV.
    public func supportedVideoCodecs(dynamicRange: ProjectDynamicRange) -> [ExportVideoCodec] {
        switch (dynamicRange, fileFormat) {
        case (.hdrHLG, .mp4): [.hevc]
        case (.hdrHLG, .mov): [.hevc, .proRes422]
        case (.sdr, .mp4): [.h264, .hevc]
        case (.sdr, .mov): ExportVideoCodec.allCases
        }
    }

    public func canPreserveAlpha(dynamicRange: ProjectDynamicRange) -> Bool {
        fileFormat == .mov && dynamicRange == .sdr && (videoCodec == .hevc || videoCodec == .proRes4444)
    }

    public var supportedAudioCodecs: [ExportAudioCodec] {
        fileFormat == .mov ? ExportAudioCodec.allCases : [.aac, .alac]
    }

    /// The same values with every choice the format and range cannot carry replaced by its first supported one.
    public func normalized(dynamicRange: ProjectDynamicRange) -> ExportSettings {
        var result = self
        if !result.supportedVideoCodecs(dynamicRange: dynamicRange).contains(result.videoCodec) {
            result.videoCodec = result.supportedVideoCodecs(dynamicRange: dynamicRange)[0]
        }
        if !result.canPreserveAlpha(dynamicRange: dynamicRange) { result.preservesAlpha = false }
        if !result.supportedAudioCodecs.contains(result.audioCodec) { result.audioCodec = .aac }
        return result
    }
}
