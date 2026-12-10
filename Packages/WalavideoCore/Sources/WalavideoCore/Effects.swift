import CoreGraphics
import CoreImage
import Foundation
import simd
import Synchronization

/// コンパイル時に収録するエフェクトの安定した種類ID。
public struct EffectTypeID: RawRepresentable, Codable, Sendable, Hashable, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    public static let fill: EffectTypeID = "dev.walavideo.video.fill"
    public static let outline: EffectTypeID = "dev.walavideo.video.outline"
    public static let shadow: EffectTypeID = "dev.walavideo.video.shadow"
    public static let contourMorph: EffectTypeID = "dev.walavideo.video.contourMorph"
    public static let displacementMap: EffectTypeID = "dev.walavideo.video.displacementMap"
    public static let fold: EffectTypeID = "dev.walavideo.video.fold"
    public static let adhesion: EffectTypeID = "dev.walavideo.video.adhesion"
    public static let vectorFieldWarp: EffectTypeID = "dev.walavideo.video.vectorFieldWarp"
    public static let meshWarp: EffectTypeID = "dev.walavideo.video.meshWarp"
    public static let shapeCutout: EffectTypeID = "dev.walavideo.video.shapeCutout"
    public static let contourBoundary: EffectTypeID = "dev.walavideo.video.contourBoundary"
    public static let clipping: EffectTypeID = "dev.walavideo.video.clipping"
    public static let glow: EffectTypeID = "dev.walavideo.video.glow"
    public static let blur: EffectTypeID = "dev.walavideo.video.blur"
    public static let blendWithBackground: EffectTypeID = "dev.walavideo.video.blendWithBackground"
    public static let directionalBlur: EffectTypeID = "dev.walavideo.video.directionalBlur"
    public static let lensBlur: EffectTypeID = "dev.walavideo.video.lensBlur"
    public static let radialBlur: EffectTypeID = "dev.walavideo.video.radialBlur"
    public static let mosaic: EffectTypeID = "dev.walavideo.video.mosaic"
    public static let noise: EffectTypeID = "dev.walavideo.video.noise"
    public static let colorAdjustment: EffectTypeID = "dev.walavideo.video.colorAdjustment"
    public static let luminanceKey: EffectTypeID = "dev.walavideo.video.luminanceKey"
    public static let binarize: EffectTypeID = "dev.walavideo.video.binarize"
    public static let chromaKey: EffectTypeID = "dev.walavideo.video.chromaKey"
    public static let pixelScale: EffectTypeID = "dev.walavideo.video.pixelScale"
    public static let chromaticAberration: EffectTypeID = "dev.walavideo.video.chromaticAberration"
    public static let spillSuppression: EffectTypeID = "dev.walavideo.video.spillSuppression"
    public static let applyScale: EffectTypeID = "dev.walavideo.video.applyScale"
    public static let placement: EffectTypeID = "dev.walavideo.video.placement"
    public static let enclosure: EffectTypeID = "dev.walavideo.video.enclosure"
    public static let position: EffectTypeID = "dev.walavideo.video.position"
    public static let randomMove: EffectTypeID = "dev.walavideo.video.randomMove"
    public static let volume: EffectTypeID = "dev.walavideo.audio.volume"
    public static let echo: EffectTypeID = "dev.walavideo.audio.echo"
    public static let audioSourceSeparation: EffectTypeID = "dev.walavideo.audio.source-separation"
    public static let equalizer: EffectTypeID = "dev.walavideo.audio.equalizer"
    public static let pitchShift: EffectTypeID = "dev.walavideo.audio.pitchShift"
    public static let vibrato: EffectTypeID = "dev.walavideo.audio.vibrato"
    public static let notch: EffectTypeID = "dev.walavideo.audio.notch"
    public static let highShelf: EffectTypeID = "dev.walavideo.audio.highShelf"
    public static let highPass: EffectTypeID = "dev.walavideo.audio.highPass"
    public static let bandPass: EffectTypeID = "dev.walavideo.audio.bandPass"
    public static let peak: EffectTypeID = "dev.walavideo.audio.peak"
    public static let lowShelf: EffectTypeID = "dev.walavideo.audio.lowShelf"
    public static let lowPass: EffectTypeID = "dev.walavideo.audio.lowPass"
    public static let spatialAudio: EffectTypeID = "dev.walavideo.audio.spatial"
    public static let speed: EffectTypeID = "dev.walavideo.speed"
    public static let opacity: EffectTypeID = "dev.walavideo.video.opacity"
    public static let flip: EffectTypeID = "dev.walavideo.video.flip"
    public static let afterimage: EffectTypeID = "dev.walavideo.video.afterimage"
}

/// Catalog categories. Both visual categories use the same effect input and output.
public enum EffectGroup: String, Codable, Sendable, CaseIterable {
    case decoration
    case drawing
    case audio
    case speed

    public var displayName: String {
        switch self {
        case .decoration: WStrings.decoration
        case .drawing: WStrings.rendering
        case .audio: WStrings.audio
        case .speed: WStrings.playbackSpeed
        }
    }

    public func supports(_ kind: ObjectKind) -> Bool {
        switch self {
        case .decoration, .drawing:
            switch kind {
            case .shape, .image, .vectorImage, .video, .text, .spaceReference, .partialEffect, .screenCopy, .groupControl: true
            case .audio, .soundEffect, .character, .variable, .computation, .random, .branch, .tableCell, .camera, .parallelLight: false
            }
        case .audio, .speed:
            switch kind {
            case .audio, .soundEffect, .video, .spaceReference: true
            case .shape, .image, .vectorImage, .text, .character, .partialEffect, .screenCopy, .groupControl, .variable, .computation, .random, .branch, .tableCell, .camera, .parallelLight: false
            }
        }
    }

    public func supports(_ object: Object, in scope: EffectScope) -> Bool {
        guard supports(object.kind) else { return false }
        switch scope {
        case .image:
            return true
        case .region:
            return object.kind == .partialEffect && (self == .drawing || self == .decoration)
        case .groupInterior:
            return object.kind == .groupControl && (self == .drawing || self == .decoration)
        case .textPartCustomization:
            return object.effectScopes.contains(scope) && (self == .drawing || self == .decoration)
        }
    }
}

/// レジストリが公開する、UIや保存形式に依存しない定義情報。
public struct EffectDefinitionDescriptor: Identifiable, Codable, Sendable, Equatable {
    public var id: EffectTypeID { typeID }
    public let typeID: EffectTypeID
    public let groupID: EffectGroup
    public var group: String { groupID.displayName }
    public let displayName: String
    public let searchTerms: [String]
    public let editableChoiceOptions: [String: [String]]
    /// `映像エフェクト` 定義だけが持つ型付きの既定設定。
    public let defaultVideoSettings: VideoEffectSettings?
    /// `音声エフェクト` 定義だけが持つ型付きの既定設定。
    public let defaultAudioSettings: AudioEffectSettings?
    /// `再生速度` 定義だけが持つ既定値。
    public let defaultSpeedEffect: SpeedEffect?

    public init(
        typeID: EffectTypeID,
        groupID: EffectGroup,
        displayName: String,
        searchTerms: [String],
        editableChoiceOptions: [String: [String]] = [:],
        defaultVideoSettings: VideoEffectSettings? = nil,
        defaultAudioSettings: AudioEffectSettings? = nil,
        defaultSpeedEffect: SpeedEffect? = nil
    ) {
        self.typeID = typeID
        self.groupID = groupID
        self.displayName = displayName
        self.searchTerms = searchTerms
        self.editableChoiceOptions = editableChoiceOptions
        self.defaultVideoSettings = defaultVideoSettings
        self.defaultAudioSettings = defaultAudioSettings
        self.defaultSpeedEffect = defaultSpeedEffect
    }

    func makeEffect() -> ObjectEffect? {
        switch groupID {
        case .decoration, .drawing: defaultVideoSettings.map { .video(VideoEffect(settings: $0)) }
        case .audio: defaultAudioSettings.map { .audio(AudioEffect(settings: $0)) }
        case .speed: defaultSpeedEffect.map { .speed(SpeedEffect(speedPercent: $0.speedPercent, preservesPitch: $0.preservesPitch)) }
        }
    }
}

/// 初期収録エフェクトのコンパイル時レジストリ。
/// App層はこの配列を検索・グループ化し、種類IDからプロパティUIと処理定義を引く。
public enum EffectDefinitionRegistry {
    public static let all: [EffectDefinitionDescriptor] = [
        EffectDefinitionDescriptor(
            typeID: .fill,
            groupID: .decoration,
            displayName: WStrings.fill,
            searchTerms: [],
            defaultVideoSettings: .fill(FillEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .outline,
            groupID: .decoration,
            displayName: WStrings.outline,
            searchTerms: [],
            defaultVideoSettings: .outline(OutlineEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .shadow,
            groupID: .decoration,
            displayName: WStrings.shadow,
            searchTerms: [],
            defaultVideoSettings: .shadow(ShadowEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .glow, groupID: .decoration,
            displayName: WStrings.glow, searchTerms: [],
            defaultVideoSettings: .glow(GlowEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .blur,
            groupID: .decoration,
            displayName: WStrings.blur,
            searchTerms: [],
            defaultVideoSettings: .blur(BlurEffectSettings())
        ),
        EffectDefinitionDescriptor(typeID: .directionalBlur, groupID: .decoration, displayName: WStrings.directionalBlur, searchTerms: [], defaultVideoSettings: .directionalBlur(DirectionalBlurSettings())),
        EffectDefinitionDescriptor(typeID: .lensBlur, groupID: .decoration, displayName: WStrings.lensBlur, searchTerms: [], defaultVideoSettings: .lensBlur(LensBlurSettings())),
        EffectDefinitionDescriptor(typeID: .radialBlur, groupID: .decoration, displayName: WStrings.radialBlur, searchTerms: [], defaultVideoSettings: .radialBlur(RadialBlurSettings())),
        EffectDefinitionDescriptor(typeID: .mosaic, groupID: .decoration, displayName: WStrings.mosaic, searchTerms: [],
            editableChoiceOptions: Dictionary(uniqueKeysWithValues: MosaicSettings.editableChoiceDefinitions.map { ($0.key, $0.choices) }),
            defaultVideoSettings: .mosaic(MosaicSettings())),
        EffectDefinitionDescriptor(typeID: .noise, groupID: .decoration, displayName: WStrings.noise, searchTerms: [], defaultVideoSettings: .noise(NoiseSettings())),
        EffectDefinitionDescriptor(
            typeID: .blendWithBackground, groupID: .decoration,
            displayName: WStrings.blendWithBackground, searchTerms: [],
            defaultVideoSettings: .blendWithBackground(BlendWithBackgroundEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .colorAdjustment,
            groupID: .decoration,
            displayName: WStrings.colorAdjustment,
            searchTerms: [],
            defaultVideoSettings: .colorAdjustment(ColorAdjustmentEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .luminanceKey, groupID: .decoration,
            displayName: WStrings.luminanceKey, searchTerms: [],
            defaultVideoSettings: .luminanceKey(LuminanceKeySettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .binarize, groupID: .decoration,
            displayName: WStrings.binarize, searchTerms: [],
            defaultVideoSettings: .binarize(BinarizeSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .chromaKey, groupID: .decoration,
            displayName: WStrings.chromaKey, searchTerms: [],
            defaultVideoSettings: .chromaKey(ChromaKeyEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .pixelScale, groupID: .drawing,
            displayName: WStrings.pixelScale, searchTerms: [],
            defaultVideoSettings: .pixelScale(PixelScaleSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .chromaticAberration, groupID: .decoration,
            displayName: WStrings.chromaticAberration, searchTerms: [],
            defaultVideoSettings: .chromaticAberration(ChromaticAberrationSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .spillSuppression, groupID: .decoration,
            displayName: WStrings.spillSuppression, searchTerms: [],
            defaultVideoSettings: .spillSuppression(SpillSuppressionEffectSettings())
        ),
        EffectDefinitionDescriptor(typeID: .contourMorph, groupID: .decoration, displayName: WStrings.contourMorph, searchTerms: [], defaultVideoSettings: .contourMorph(ContourMorphSettings())),
        EffectDefinitionDescriptor(typeID: .vectorFieldWarp, groupID: .decoration, displayName: WStrings.vectorFieldWarp, searchTerms: [], defaultVideoSettings: .vectorFieldWarp(VectorFieldWarpSettings())),
        EffectDefinitionDescriptor(typeID: .meshWarp, groupID: .decoration, displayName: WStrings.meshWarp, searchTerms: [], defaultVideoSettings: .meshWarp(MeshWarpSettings())),
        EffectDefinitionDescriptor(
            typeID: .displacementMap, groupID: .decoration,
            displayName: WStrings.displacementMap, searchTerms: [],
            defaultVideoSettings: .displacementMap(DisplacementMapSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .shapeCutout, groupID: .decoration,
            displayName: WStrings.shapeCutout, searchTerms: [],
            defaultVideoSettings: .shapeCutout(ShapeCutoutSettings(shape: ShapeSpec(width: 0, height: 0)))
        ),
        EffectDefinitionDescriptor(
            typeID: .clipping, groupID: .decoration,
            displayName: WStrings.clipping, searchTerms: [],
            defaultVideoSettings: .clipping(ClippingSettings())
        ),
        EffectDefinitionDescriptor(typeID: .contourBoundary, groupID: .drawing,
            displayName: WStrings.contourBoundary, searchTerms: [], defaultVideoSettings: .contourBoundary(.init())),
        EffectDefinitionDescriptor(typeID: .applyScale, groupID: .drawing,
            displayName: WStrings.applyScale, searchTerms: [], defaultVideoSettings: .applyScale),
        EffectDefinitionDescriptor(typeID: .placement, groupID: .drawing,
            displayName: WStrings.placement, searchTerms: [], defaultVideoSettings: .placement(PlacementEffectSettings())),
        EffectDefinitionDescriptor(typeID: .enclosure, groupID: .drawing,
            displayName: WStrings.enclosure, searchTerms: []),
        EffectDefinitionDescriptor(
            typeID: .position,
            groupID: .drawing,
            displayName: WStrings.moveScaleRotate,
            searchTerms: [],
            defaultVideoSettings: .position(PositionEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .randomMove, groupID: .drawing,
            displayName: WStrings.randomMove, searchTerms: [],
            defaultVideoSettings: .randomMove(RandomMoveEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .opacity,
            groupID: .decoration,
            displayName: WStrings.opacity,
            searchTerms: [],
            defaultVideoSettings: .opacity(OpacityEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .flip,
            groupID: .drawing,
            displayName: WStrings.invert,
            searchTerms: [],
            defaultVideoSettings: .flip(FlipEffectSettings())
        ),
        EffectDefinitionDescriptor(typeID: .fold, groupID: .decoration, displayName: WStrings.bookFold, searchTerms: []),
        EffectDefinitionDescriptor(typeID: .adhesion, groupID: .decoration, displayName: WStrings.adhesion, searchTerms: []),
        EffectDefinitionDescriptor(
            typeID: .volume, groupID: .audio,
            displayName: WStrings.volume, searchTerms: [],
            defaultAudioSettings: .volume(VolumeEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .echo, groupID: .audio,
            displayName: WStrings.echo, searchTerms: [],
            defaultAudioSettings: .echo(EchoEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .pitchShift, groupID: .audio, displayName: WStrings.pitchShift, searchTerms: [],
            defaultAudioSettings: .pitchShift(PitchShiftEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .vibrato, groupID: .audio, displayName: WStrings.vibrato, searchTerms: [],
            defaultAudioSettings: .vibrato(VibratoEffectSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .audioSourceSeparation, groupID: .audio, displayName: WStrings.audioSourceSeparation, searchTerms: [],
            defaultAudioSettings: .sourceSeparation(AudioSourceSeparationSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .equalizer, groupID: .audio, displayName: WStrings.audioEqualizer, searchTerms: [],
            defaultAudioSettings: .equalizer(AudioEqualizerSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .notch, groupID: .audio, displayName: WStrings.audioNotch, searchTerms: [],
            defaultAudioSettings: .frequencyFilter(FrequencyFilterSettings(kind: .notch))
        ),
        EffectDefinitionDescriptor(
            typeID: .highShelf, groupID: .audio, displayName: WStrings.audioHighShelf, searchTerms: [],
            defaultAudioSettings: .frequencyFilter(FrequencyFilterSettings(kind: .highShelf))
        ),
        EffectDefinitionDescriptor(
            typeID: .highPass, groupID: .audio, displayName: WStrings.audioHighPass, searchTerms: [],
            defaultAudioSettings: .frequencyFilter(FrequencyFilterSettings(kind: .highPass))
        ),
        EffectDefinitionDescriptor(
            typeID: .bandPass, groupID: .audio, displayName: WStrings.audioBandPass, searchTerms: [],
            defaultAudioSettings: .frequencyFilter(FrequencyFilterSettings(kind: .bandPass))
        ),
        EffectDefinitionDescriptor(
            typeID: .peak, groupID: .audio, displayName: WStrings.audioPeak, searchTerms: [],
            defaultAudioSettings: .frequencyFilter(FrequencyFilterSettings(kind: .peak))
        ),
        EffectDefinitionDescriptor(
            typeID: .lowShelf, groupID: .audio, displayName: WStrings.audioLowShelf, searchTerms: [],
            defaultAudioSettings: .frequencyFilter(FrequencyFilterSettings(kind: .lowShelf))
        ),
        EffectDefinitionDescriptor(
            typeID: .lowPass, groupID: .audio, displayName: WStrings.audioLowPass, searchTerms: [],
            defaultAudioSettings: .frequencyFilter(FrequencyFilterSettings(kind: .lowPass))
        ),
        EffectDefinitionDescriptor(
            typeID: .spatialAudio, groupID: .audio,
            displayName: WStrings.spatialAudio, searchTerms: [],
            defaultAudioSettings: .spatial(SpatialAudioSettings())
        ),
        EffectDefinitionDescriptor(
            typeID: .speed, groupID: .speed,
            displayName: WStrings.playbackSpeed, searchTerms: [],
            defaultSpeedEffect: SpeedEffect()
        ),
    ]

    public static let video = all.filter { $0.groupID == .decoration || $0.groupID == .drawing }
    public static let audio = all.filter { $0.groupID == .audio }

    public static func definition(for typeID: EffectTypeID) -> EffectDefinitionDescriptor? {
        all.first { $0.typeID == typeID }
    }

    static func makeDefaultVideoEffect(for typeID: EffectTypeID) -> VideoEffect? {
        definition(for: typeID)?.makeEffect()?.video
    }

    static func makeDefaultSpeedEffect(for typeID: EffectTypeID) -> SpeedEffect? {
        definition(for: typeID)?.makeEffect()?.speed
    }

    static func makeDefaultAudioEffect(for typeID: EffectTypeID) -> AudioEffect? {
        definition(for: typeID)?.makeEffect()?.audio
    }
}

/// `塗り` が使う描画種類。
public enum FillKind: String, Codable, Sendable, CaseIterable, Hashable {
    case solid
    case gradient
    case pattern
    /// An image or a video as a texture, apart from image and video objects.
    case media
    case material

    public var displayName: String {
        switch self {
        case .solid: WStrings.solidColour
        case .gradient: WStrings.gradient
        case .pattern: WStrings.colorPattern
        case .media: WStrings.imageVideo
        case .material: WStrings.material
        }
    }
}

/// How a texture's video runs over the object's time.
public enum MediaRepetition: String, Codable, Sendable, CaseIterable, Hashable {
    /// Stops at the last frame.
    case lastFrame
    /// Fits the whole video to the object's length.
    case objectLength
    /// Starts again from the beginning.
    case loop
    /// Plays backwards from the end, then forwards again, and so on.
    case reverse

    public var displayName: String {
        switch self {
        case .lastFrame: WStrings.lastFrame
        case .objectLength: WStrings.objectLength
        case .loop: WStrings.loop
        case .reverse: WStrings.reversePlayback
        }
    }

    /// Seconds of the source at `local` seconds of the object, before the source is read.
    public func sourceTime(local: Double, objectDuration: Double, sourceDuration: Double, speedPercent: Double) -> Double {
        guard sourceDuration > 0 else { return 0 }
        let played = max(0, local) * speedPercent / 100
        switch self {
        case .lastFrame: return min(played, sourceDuration)
        case .objectLength: return objectDuration > 0 ? min(max(0, local) / objectDuration, 1) * sourceDuration : 0
        case .loop: return played.truncatingRemainder(dividingBy: sourceDuration)
        case .reverse:
            let cycle = played.truncatingRemainder(dividingBy: 2 * sourceDuration)
            return cycle < sourceDuration ? cycle : 2 * sourceDuration - cycle
        }
    }
}

/// How a texture's source is extended past its edges, so that a frame wider than the source is
/// filled. Without one, the outside of the source stays transparent.
public enum MediaExtensionMethod: String, Codable, Sendable, Hashable {
    /// The edge pixels stretched outwards without end.
    case edges
}

/// Where a texture's frame sits on its image or video. The frame always has the object's aspect
/// ratio: at a zoom of one it is the largest such frame inside the source, and the zoom makes it
/// smaller around its centre, or larger below one. So any change of the object's size keeps one rule.
public struct MediaCrop: Codable, Sendable, Equatable, Hashable {
    /// The frame's centre on the turned and flipped source, 0 to 1 across the source on each axis
    /// and beyond it outside.
    public var centerX: Double
    public var centerY: Double
    public var zoom: Double
    /// Straightening, from -45 to 45 degrees, after the quarter turns.
    public var rotationDegrees: Double
    /// Quarter turns to the right, 0 to 3.
    public var quarterTurns: Int
    public var flipsHorizontally: Bool
    public var flipsVertically: Bool
    public var extensionMethod: MediaExtensionMethod?

    public init(centerX: Double = 0.5, centerY: Double = 0.5, zoom: Double = 1, rotationDegrees: Double = 0,
                quarterTurns: Int = 0, flipsHorizontally: Bool = false, flipsVertically: Bool = false,
                extensionMethod: MediaExtensionMethod? = nil) {
        self.centerX = centerX
        self.centerY = centerY
        self.zoom = zoom
        self.rotationDegrees = rotationDegrees
        self.quarterTurns = quarterTurns
        self.flipsHorizontally = flipsHorizontally
        self.flipsVertically = flipsVertically
        self.extensionMethod = extensionMethod
    }
}

/// The image or video a colour part paints with, its crop and its time.
public struct ColorMedia: Codable, Sendable, Equatable, Hashable {
    public var media: MediaRef?
    public var crop: MediaCrop
    public var repetition: MediaRepetition
    public var speedPercent: Double

    public init(media: MediaRef? = nil, crop: MediaCrop = MediaCrop(), repetition: MediaRepetition = .loop,
                speedPercent: Double = 100) {
        self.media = media
        self.crop = crop
        self.repetition = repetition
        self.speedPercent = speedPercent
    }
}

public enum FillGradientShape: String, Codable, Sendable, CaseIterable, Hashable {
    case linear
    case radial
    case conic
    case diamond
    case reflected

    public var displayName: String {
        switch self {
        case .linear: WStrings.linear2
        case .radial: WStrings.radial
        case .conic: WStrings.conic
        case .diamond: WStrings.diamond
        case .reflected: WStrings.symmetric
        }
    }
}

public enum FillGradientUnit: String, Codable, Sendable, CaseIterable, Hashable {
    case percentage
    case pixels

    public var displayName: String {
        switch self {
        case .percentage: WStrings.percentage
        case .pixels: "px"
        }
    }
}

public enum FillGradientRepeat: String, Codable, Sendable, CaseIterable, Hashable {
    case none
    case repeatGradient
    case reflect

    public var displayName: String {
        switch self {
        case .none: WStrings.none
        case .repeatGradient: WStrings.enabled
        case .reflect: WStrings.invert
        }
    }
}

public enum FillGradientColorSpace: String, Codable, Sendable, CaseIterable, Hashable {
    case oklch
    case oklab
    case sRGB
    case linearSRGB
    case displayP3
    case linearDisplayP3
    case bt2020
    case linearBT2020

    public var displayName: String {
        switch self {
        case .oklch: "OKLCH"
        case .oklab: "OKLab"
        case .sRGB: "sRGB"
        case .linearSRGB: WStrings.linearSrgb
        case .displayP3: "Display P3"
        case .linearDisplayP3: WStrings.linearDisplayP3
        case .bt2020: "BT.2020"
        case .linearBT2020: WStrings.linearBt2020
        }
    }
}

public enum FillGradientColorCurveKind: String, Codable, Sendable, CaseIterable, Hashable {
    case none
    case linear
    case smooth
    case custom

    public var displayName: String {
        switch self {
        case .none: WStrings.none
        case .linear: WStrings.linear2
        case .smooth: WStrings.smooth
        case .custom: WStrings.custom
        }
    }
}

/// 全ストップ間で共有する色補間の進行カーブ。
public struct FillGradientColorCurve: Codable, Sendable, Equatable, Hashable {
    public var kind: FillGradientColorCurveKind
    /// `kind == .custom` のときだけ使う。標準カーブへ戻しても保持する。
    public var customCurve: MotionCurve?

    public init(
        kind: FillGradientColorCurveKind = .linear,
        customCurve: MotionCurve? = nil
    ) {
        self.kind = kind
        self.customCurve = customCurve
    }
}

public struct FillGradientStop: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    /// 0...100 の正規化済み位置。順序は配列順を正典とし、同位置では後の停止点を採用する。
    public var positionPercent: Double
    public var color: OKLCHColor

    public init(
        id: UUID = UUID(),
        positionPercent: Double,
        color: OKLCHColor
    ) {
        self.id = id
        self.positionPercent = min(max(positionPercent, 0), 100)
        self.color = color
    }
}

public struct FillGradientSettings: Codable, Sendable, Equatable, Hashable {
    public var shape: FillGradientShape
    /// オブジェクト境界の中心を原点にした中心。単位は `unit` で決まる。
    public var centerX: Double
    public var centerY: Double
    public var angleDegrees: Double
    public var width: Double
    public var height: Double
    public var unit: FillGradientUnit
    public var stops: [FillGradientStop]
    public var repetition: FillGradientRepeat
    public var colorSpace: FillGradientColorSpace
    public var colorCurve: FillGradientColorCurve

    public init(
        shape: FillGradientShape = .linear,
        centerX: Double = 0,
        centerY: Double = 0,
        angleDegrees: Double = 0,
        width: Double = 100,
        height: Double = 100,
        unit: FillGradientUnit = .percentage,
        stops: [FillGradientStop],
        repetition: FillGradientRepeat = .none,
        colorSpace: FillGradientColorSpace = .oklch,
        colorCurve: FillGradientColorCurve = FillGradientColorCurve()
    ) {
        self.shape = shape
        self.centerX = centerX
        self.centerY = centerY
        self.angleDegrees = angleDegrees
        self.width = max(0, width)
        self.height = max(0, height)
        self.unit = unit
        self.stops = stops.isEmpty
            ? [FillGradientStop(positionPercent: 0, color: .white)]
            : stops
        self.repetition = repetition
        self.colorSpace = colorSpace
        self.colorCurve = colorCurve
    }

    /// 同じ位置は配列の後の値を採用する。保存済み配列は変えず、GPUへ渡す評価値だけを
    /// 一意にして、テクスチャ精度や走査順に意味を委ねない。
    public var evaluationStops: [FillGradientStop] {
        var result: [FillGradientStop] = []
        for stop in stops {
            if let index = result.lastIndex(where: { $0.positionPercent == stop.positionPercent }) {
                result[index] = stop
            } else {
                result.append(stop)
            }
        }
        return result
    }

    public static func uniform(_ color: OKLCHColor) -> Self {
        Self(stops: [
            FillGradientStop(positionPercent: 0, color: color),
            FillGradientStop(positionPercent: 100, color: color),
        ])
    }

}

public enum ColorPaintKind: String, Codable, Sendable, CaseIterable, Hashable {
    case solid, gradient, pattern, media

    fileprivate var fillKind: FillKind {
        switch self {
        case .solid: .solid
        case .gradient: .gradient
        case .pattern: .pattern
        case .media: .media
        }
    }

    public var displayName: String { fillKind.displayName }
}

public struct ColorPaint: Codable, Sendable, Equatable, Hashable {
    public var kind: ColorPaintKind
    public var color: OKLCHColor
    public var gradient: FillGradientSettings
    public var media: ColorMedia
    public var pattern: ColorPattern?

    fileprivate init(kind: ColorPaintKind = .solid, color: OKLCHColor,
                     gradient: FillGradientSettings? = nil, media: ColorMedia = .init()) {
        self.kind = kind
        self.color = color
        self.gradient = gradient ?? .uniform(color)
        self.media = media
    }

    fileprivate var isVisible: Bool {
        switch kind {
        case .solid: color.alpha > 0
        case .gradient: gradient.stops.contains { $0.color.alpha > 0 }
        case .pattern: pattern.map { $0.colors.prefix($0.kind.colorCount).contains { $0.alpha > 0 } } ?? false
        case .media: media.media != nil
        }
    }
}

public enum ColorMaterialPreset: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case frostedGlass, plastic, mica, acrylic

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .frostedGlass: WStrings.frostedGlass
        case .plastic: WStrings.plastic
        case .mica: WStrings.mica
        case .acrylic: WStrings.acrylic
        }
    }

    public var isFluent: Bool { self == .mica || self == .acrylic }

    public var parameters: [ColorMaterialParameter] {
        switch self {
        case .frostedGlass: [.transparency, .grain]
        case .mica, .acrylic: []
        case .plastic:
            [.gloss, .bevelProfile, .bevelXPositive, .bevelXNegative, .bevelYPositive, .bevelYNegative, .reflection]
        }
    }
}

public enum ColorMaterialParameter: String, Codable, Sendable, Hashable, Identifiable {
    case transparency, grain, gloss, bevelProfile, reflection
    /// How much of the bevel an edge keeps by the direction it faces (x to the right, y downward).
    case bevelXPositive, bevelXNegative, bevelYPositive, bevelYNegative

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .transparency: WStrings.materialTransparency
        case .grain: WStrings.materialGrain
        case .gloss: WStrings.materialGloss
        case .bevelProfile: WStrings.materialBevelProfile
        case .reflection: WStrings.materialReflection
        case .bevelXPositive: WStrings.materialBevelXPositive
        case .bevelXNegative: WStrings.materialBevelXNegative
        case .bevelYPositive: WStrings.materialBevelYPositive
        case .bevelYNegative: WStrings.materialBevelYNegative
        }
    }

    public var range: ClosedRange<Double> { 0...100 }
    public var suffix: String { self == .bevelProfile ? "px" : "%" }

    var keyPath: WritableKeyPath<ColorMaterial, Double> {
        switch self {
        case .transparency: \.frostedGlass.transparencyPercent
        case .grain: \.frostedGlass.grainPercent
        case .gloss: \.plastic.glossPercent
        case .bevelProfile: \.plastic.bevelThickness
        case .reflection: \.plastic.reflectionPercent
        case .bevelXPositive: \.plastic.bevelXPositivePercent
        case .bevelXNegative: \.plastic.bevelXNegativePercent
        case .bevelYPositive: \.plastic.bevelYPositivePercent
        case .bevelYNegative: \.plastic.bevelYNegativePercent
        }
    }

    /// The keyframe key of this number in the colour part `target`.
    public func animationKey(for target: AnimatedColorTarget) -> String {
        "\(target.rawValue).material.\(rawValue)"
    }

    public func value(in material: ColorMaterial) -> Double {
        material[keyPath: keyPath]
    }

    public func setValue(_ value: Double, in material: inout ColorMaterial) {
        guard material.preset.parameters.contains(self), value.isFinite else { return }
        material[keyPath: keyPath] = min(max(value, range.lowerBound), range.upperBound)
    }
}

public struct ColorMaterial: Codable, Sendable, Equatable, Hashable {
    public var preset: ColorMaterialPreset = .frostedGlass
    public struct FrostedGlass: Codable, Sendable, Equatable, Hashable {
        public var transparencyPercent: Double = 50
        public var grainPercent: Double = 0
    }

    public struct Plastic: Codable, Sendable, Equatable, Hashable {
        public var isTransparent = false
        public var diamondCut = false
        public var adjustsContrast = false
        public var contentLayer: Int? = nil
        public var glossPercent: Double = 55
        public var bevelThickness: Double = 6
        public var reflectionPercent: Double = 50
        public var bevelXPositivePercent: Double = 100
        public var bevelXNegativePercent: Double = 100
        public var bevelYPositivePercent: Double = 100
        public var bevelYNegativePercent: Double = 100
    }

    public var fluent = FluentMaterialSettings()
    public var frostedGlass = FrostedGlass()
    public var plastic = Plastic()
    public var paint = ColorPaint(color: .init(lightness: 1, chroma: 0, hue: 0, alpha: 0.18))
}

/// A shared colour part. Switching kinds keeps each paint and the material's settings.
public struct ColorContent: Codable, Sendable, Equatable, Hashable {
    private var usesMaterial = false
    private var plainPaint: ColorPaint
    public var material = ColorMaterial()

    public var kind: FillKind {
        get { usesMaterial ? .material : plainPaint.kind.fillKind }
        set {
            usesMaterial = newValue == .material
            switch newValue {
            case .solid: plainPaint.kind = .solid
            case .gradient: plainPaint.kind = .gradient
            case .pattern: plainPaint.kind = .pattern
            case .media: plainPaint.kind = .media
            case .material: break
            }
        }
    }

    public var paint: ColorPaint {
        get { usesMaterial ? material.paint : plainPaint }
        set {
            if usesMaterial { material.paint = newValue }
            else { plainPaint = newValue }
        }
    }

    public var color: OKLCHColor {
        get { paint.color }
        set { paint.color = newValue }
    }

    public var gradient: FillGradientSettings {
        get { paint.gradient }
        set { paint.gradient = newValue }
    }

    public var media: ColorMedia {
        get { paint.media }
        set { paint.media = newValue }
    }

    public var pattern: ColorPattern? {
        get { paint.pattern }
        set { paint.pattern = newValue }
    }

    public init(kind: FillKind = .solid, color: OKLCHColor, gradient: FillGradientSettings? = nil,
                media: ColorMedia = ColorMedia()) {
        plainPaint = ColorPaint(color: color, gradient: gradient, media: media)
        self.kind = kind
        if usesMaterial { material.paint = plainPaint }
    }

    public static func solid(_ color: OKLCHColor) -> Self { Self(color: color) }

    public var isValidForEditing: Bool { paint.kind != .pattern || pattern != nil }

    public var isVisible: Bool {
        guard usesMaterial else { return plainPaint.isVisible }
        switch material.preset {
        case .frostedGlass:
            return material.frostedGlass.transparencyPercent < 100 || material.frostedGlass.grainPercent > 0
                || material.paint.isVisible
        case .mica, .acrylic: return true
        case .plastic: return material.plastic.isTransparent || material.plastic.glossPercent > 0 || material.paint.isVisible
        }
    }

    public var mediaReferences: [MediaRef] {
        [plainPaint.media.media, material.paint.media.media, material.fluent.source.media].compactMap { $0 }
    }

    mutating func mutateMediaReferences(_ body: (inout MediaRef) throws -> Void) rethrows {
        if var reference = material.fluent.source.media {
            try body(&reference)
            material.fluent.source.media = reference
        }
        if var reference = plainPaint.media.media {
            try body(&reference)
            plainPaint.media.media = reference
        }
        if var reference = material.paint.media.media {
            try body(&reference)
            material.paint.media.media = reference
        }
    }
}

/// `塗り` の型付き設定。
public struct FillEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var content: ColorContent
    public var isInverted: Bool
    public var effectStrengthPercent: Double
    /// 塗りの前景を直前段の画像へ重ねるときの合成モード。
    public var blendMode: BlendMode

    public init(
        content: ColorContent = .solid(.white),
        isInverted: Bool = false,
        effectStrengthPercent: Double = 100,
        blendMode: BlendMode = .normal
    ) {
        self.content = content
        self.isInverted = isInverted
        self.effectStrengthPercent = effectStrengthPercent
        self.blendMode = blendMode
    }
}

/// `縁取り` の型付き設定。
public struct OutlineEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var content: ColorContent
    public var width: Double
    public var position: StrokePosition
    public var lineJoin: StrokeLineJoin
    public var miterLimitAngleDegrees: Double
    public var includesInObjectBounds: Bool
    public var effectStrengthPercent: Double
    public var blendMode: BlendMode

    public init(
        content: ColorContent = .solid(.black),
        width: Double = 2,
        position: StrokePosition = .outside,
        lineJoin: StrokeLineJoin = .miter,
        miterLimitAngleDegrees: Double = 30,
        includesInObjectBounds: Bool = false,
        effectStrengthPercent: Double = 100,
        blendMode: BlendMode = .normal
    ) {
        self.content = content
        self.width = max(0, width)
        self.position = position
        self.lineJoin = lineJoin
        self.miterLimitAngleDegrees = min(max(miterLimitAngleDegrees, 0.1), 179.9)
        self.includesInObjectBounds = includesInObjectBounds
        self.effectStrengthPercent = effectStrengthPercent
        self.blendMode = blendMode
    }
}

public enum ShadowKind: String, Codable, Sendable, CaseIterable, Hashable {
    case drop
    case inner

    public var displayName: String {
        switch self {
        case .drop: WStrings.dropShadow
        case .inner: WStrings.innerShadow
        }
    }
}

public struct ShadowEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var kind: ShadowKind
    public var content: ColorContent
    public var x: Double
    public var y: Double
    public var radius: Double
    public var spread: Double
    public var locksAlpha: Bool
    public var effectStrengthPercent: Double
    public var blendMode: BlendMode
    public var includesInObjectBounds: Bool

    public init(
        kind: ShadowKind = .drop,
        content: ColorContent = .solid(OKLCHColor(lightness: 0, chroma: 0, hue: 0, alpha: 0.5)),
        x: Double = 5, y: Double = 5, radius: Double = 5, spread: Double = 0,
        locksAlpha: Bool = false, effectStrengthPercent: Double = 100, blendMode: BlendMode = .normal,
        includesInObjectBounds: Bool = false
    ) {
        self.kind = kind
        self.content = content
        self.x = x
        self.y = y
        self.radius = max(0, radius)
        self.spread = spread
        self.locksAlpha = locksAlpha
        self.effectStrengthPercent = effectStrengthPercent
        self.blendMode = blendMode
        self.includesInObjectBounds = includesInObjectBounds
    }
}

/// Where earlier appearances are drawn relative to the current drawings.
public enum AfterimagePlacement: String, Codable, Sendable, CaseIterable, Hashable {
    case front
    case behind
    case afterimageOnly
}

/// The drawings above this effect, evaluated again at earlier times of the same object.
/// No frame history is kept, so seeking, preview and export give the same result.
public struct AfterimageEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var count: Int
    public var intervalSeconds: Double
    /// Opacity halves after this many seconds.
    public var halfLifeSeconds: Double
    public var placement: AfterimagePlacement
    /// `nil` keeps each drawing's own blend mode.
    public var blendMode: BlendMode?

    public init(count: Int, intervalSeconds: Double, halfLifeSeconds: Double,
                placement: AfterimagePlacement, blendMode: BlendMode?) {
        self.count = max(0, count)
        self.intervalSeconds = max(0, intervalSeconds)
        self.halfLifeSeconds = max(0, halfLifeSeconds)
        self.placement = placement
        self.blendMode = blendMode
    }

    /// Earlier object-local frames to evaluate, newest first, with their opacity.
    /// Rendering is frame-based, so each time is rounded to a frame and its actual age sets the opacity.
    /// Times before the object starts are omitted because the object did not exist yet.
    public func samples(atLocalFrame frame: Int, frameRate: Double) -> [(localFrame: Int, opacity: Double)] {
        let rate = max(1, frameRate)
        guard count > 0 else { return [] }
        return (1...count).compactMap { index in
            let offset = (Double(index) * intervalSeconds * rate).rounded()
            guard let earlier = Int(exactly: Double(frame) - offset), earlier >= 0 else { return nil }
            let age = Double(frame - earlier) / rate
            return (earlier, halfLifeSeconds > 0 ? pow(0.5, age / halfLifeSeconds) : (age > 0 ? 0 : 1))
        }
    }
}

public struct BlurEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var radius: Double
    public var extendsEdges: Bool

    public init(radius: Double = 10, extendsEdges: Bool = false) {
        self.radius = max(0, radius)
        self.extendsEdges = extendsEdges
    }
}

/// Light from behind the object falling onto its edges: the backdrop blurred by `radius`,
/// over the coverage within `radius` of the edge.
public struct BlendWithBackgroundEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var radius: Double
    public var effectStrengthPercent: Double
    public var blendMode: BlendMode

    public init(radius: Double = 10, effectStrengthPercent: Double = 100, blendMode: BlendMode = .screen) {
        self.radius = max(0, radius)
        self.effectStrengthPercent = effectStrengthPercent
        self.blendMode = blendMode
    }
}

public struct GlowEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var intensityPercent: Double
    public var radius: Double
    public var threshold: Double
    public var color: OKLCHColor

    public init(intensityPercent: Double = 100, radius: Double = 20,
                threshold: Double = 0, color: OKLCHColor = .white) {
        self.intensityPercent = intensityPercent
        self.radius = radius
        self.threshold = threshold
        self.color = color
    }
}

public enum GlowParameter: String, CaseIterable, Sendable {
    case intensityPercent, radius, threshold
    public var keyPath: WritableKeyPath<GlowEffectSettings, Double> {
        switch self {
        case .intensityPercent: \.intensityPercent
        case .radius: \.radius
        case .threshold: \.threshold
        }
    }
    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "glow." + rawValue
    }
}

public struct ColorAdjustmentEffectSettings: Codable, Sendable, Equatable, Hashable {
    public static let neutralTemperatureKelvin: Double = 6500
    public static let temperatureRangeKelvin: ClosedRange<Double> = 2000...11000

    public var exposureEV: Double
    public var contrastPercent: Double
    public var saturationPercent: Double
    public var hueDegrees: Double
    public var temperatureKelvin: Double

    public init(
        exposureEV: Double = 0,
        contrastPercent: Double = 100,
        saturationPercent: Double = 100,
        hueDegrees: Double = 0,
        temperatureKelvin: Double = Self.neutralTemperatureKelvin
    ) {
        self.exposureEV = exposureEV
        self.contrastPercent = contrastPercent
        self.saturationPercent = saturationPercent
        self.hueDegrees = hueDegrees
        self.temperatureKelvin = temperatureKelvin
    }
}

public enum LuminanceKeyMode: Int, Codable, CaseIterable, Sendable {
    case dark, bright, extremes, extremesHard, reference, referenceHard
}

public struct LuminanceKeySettings: Codable, Sendable, Equatable, Hashable {
    public var reference: Double = 2048
    public var range: Double = 512
    public var mode: LuminanceKeyMode = .dark
    public init() {}
}

public enum LuminanceKeyParameter: String, CaseIterable, Sendable {
    case reference, range
    public var keyPath: WritableKeyPath<LuminanceKeySettings, Double> {
        switch self {
        case .reference: \.reference
        case .range: \.range
        }
    }
    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "luminanceKey." + rawValue
    }
}

/// What the threshold is compared with: the luminance or one channel of linear Display P3.
public enum BinarizeBasis: Int, Codable, CaseIterable, Sendable {
    case luminance, red, green, blue
}

public struct BinarizeSettings: Codable, Sendable, Equatable, Hashable {
    public var threshold: Double = 2048
    public var basis: BinarizeBasis = .luminance
    public var brightColor: OKLCHColor = .white
    public var darkColor: OKLCHColor = .black
    public init() {}
}

public enum BinarizeParameter: String, CaseIterable, Sendable {
    case threshold
    public var keyPath: WritableKeyPath<BinarizeSettings, Double> { \.threshold }
    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "binarize." + rawValue
    }
}

/// Color-based transparency. Values are independent of the object and its other effects.
public struct ChromaKeyEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var color: OKLCHColor
    public var hueToleranceDegrees: Double
    public var saturationTolerancePercent: Double
    public var softnessPercent: Double

    public init(color: OKLCHColor = OKLCHConversion.oklch(fromDisplayRGB: .init(red: 0, green: 1, blue: 0)),
                hueToleranceDegrees: Double = 18,
                saturationTolerancePercent: Double = 50, softnessPercent: Double = 5) {
        self.color = color
        self.hueToleranceDegrees = hueToleranceDegrees
        self.saturationTolerancePercent = saturationTolerancePercent
        self.softnessPercent = softnessPercent
    }
}

/// Removes the selected chromatic component without changing transparency.
public struct SpillSuppressionEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var color: OKLCHColor
    public var strengthPercent: Double

    public init(color: OKLCHColor = OKLCHConversion.oklch(fromDisplayRGB: .init(red: 0, green: 1, blue: 0)),
                strengthPercent: Double = 50) {
        self.color = color
        self.strengthPercent = strengthPercent
    }
}

public struct PositionEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var z: Double
    public var rotationXDegrees: Double
    public var rotationYDegrees: Double
    public var rotationDegrees: Double
    public var scalePercent: Double
    public var scaleXPercent: Double
    public var scaleYPercent: Double
    public var scaleZPercent: Double
    public var center: CGPoint
    public var centerZ: Double
    public var centerUnit: RadialBlurCenterUnit
    /// Whether the object boundary follows this effect's move, scale and rotation. The drawing
    /// follows all of them either way.
    public var boundaryFollowsMovement: Bool
    public var boundaryFollowsScale: Bool
    public var boundaryFollowsRotation: Bool

    public init(
        x: Double = 0,
        y: Double = 0,
        z: Double = 0,
        rotationXDegrees: Double = 0,
        rotationYDegrees: Double = 0,
        rotationDegrees: Double = 0,
        scalePercent: Double = 100,
        scaleXPercent: Double = 100,
        scaleYPercent: Double = 100,
        scaleZPercent: Double = 100,
        center: CGPoint = CGPoint(x: 0.5, y: 0.5),
        centerZ: Double = 0,
        centerUnit: RadialBlurCenterUnit = .percentage,
        boundaryFollowsMovement: Bool = true,
        boundaryFollowsScale: Bool = true,
        boundaryFollowsRotation: Bool = true
    ) {
        self.x = x
        self.y = y
        self.z = z
        self.rotationXDegrees = rotationXDegrees
        self.rotationYDegrees = rotationYDegrees
        self.rotationDegrees = rotationDegrees
        self.scalePercent = scalePercent
        self.scaleXPercent = scaleXPercent
        self.scaleYPercent = scaleYPercent
        self.scaleZPercent = scaleZPercent
        self.center = center
        self.centerZ = centerZ
        self.centerUnit = centerUnit
        self.boundaryFollowsMovement = boundaryFollowsMovement
        self.boundaryFollowsScale = boundaryFollowsScale
        self.boundaryFollowsRotation = boundaryFollowsRotation
    }

    /// The same effect without the parts the object boundary does not follow.
    public var boundaryPart: PositionEffectSettings {
        var part = self
        if !boundaryFollowsMovement { (part.x, part.y, part.z) = (0, 0, 0) }
        if !boundaryFollowsScale {
            (part.scalePercent, part.scaleXPercent, part.scaleYPercent, part.scaleZPercent) = (100, 100, 100, 100)
        }
        if !boundaryFollowsRotation { (part.rotationXDegrees, part.rotationYDegrees, part.rotationDegrees) = (0, 0, 0) }
        return part
    }

    public var centerX: Double { get { Double(center.x) } set { center.x = newValue } }
    public var centerY: Double { get { Double(center.y) } set { center.y = newValue } }

    public func normalizedCenter(in bounds: CGRect) -> CGPoint {
        guard centerUnit == .pixels else { return center }
        return CGPoint(x: bounds.width == 0 ? 0.5 : 0.5 + center.x / bounds.width,
                       y: bounds.height == 0 ? 0.5 : 0.5 + center.y / bounds.height)
    }
}

public struct OpacityEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var opacityPercent: Double

    public init(opacityPercent: Double = 100) {
        self.opacityPercent = opacityPercent
    }
}

/// `ランダム移動`：周期ごとに振れ幅の位置を一つ決め、次の位置まで周期いっぱいをかけてなめらかに移る。
public struct RandomMoveEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var amplitudeX: Double
    public var amplitudeY: Double
    public var amplitudeZ: Double
    public var periodSeconds: Double
    public var amplitudeToleranceX: Double
    public var amplitudeToleranceY: Double
    public var amplitudeToleranceZ: Double
    public var followsObjectBounds: Bool
    public var isComplex: Bool

    public init(
        amplitudeX: Double = 10,
        amplitudeY: Double = 10,
        amplitudeZ: Double = 0,
        periodSeconds: Double = 0.1,
        amplitudeToleranceX: Double = 0,
        amplitudeToleranceY: Double = 0,
        amplitudeToleranceZ: Double = 0,
        followsObjectBounds: Bool = false,
        isComplex: Bool = true
    ) {
        self.amplitudeX = amplitudeX
        self.amplitudeY = amplitudeY
        self.amplitudeZ = amplitudeZ
        self.periodSeconds = periodSeconds
        self.amplitudeToleranceX = amplitudeToleranceX
        self.amplitudeToleranceY = amplitudeToleranceY
        self.amplitudeToleranceZ = amplitudeToleranceZ
        self.followsObjectBounds = followsObjectBounds
        self.isComplex = isComplex
    }

    /// The move at `time` seconds from the object's start; `id` fixes the numbers.
    /// Each period swings by the amplitude ± a random part of the tolerance: alternately to
    /// either side, or to a random side on each axis when complex.
    public func position(id: UUID, time: Double, frameRate: Double) -> PositionEffectSettings {
        func offset(_ amplitude: Double, _ tolerance: Double, stream: UInt64) -> Double {
            SteppedRandom.value(time: time, interval: periodSeconds, frameRate: frameRate) { index in
                let size = amplitude + tolerance * (2 * SteppedRandom.unit(id: id, stream: stream, index: index) - 1)
                let isNegative = isComplex
                    ? SteppedRandom.unit(id: id, stream: stream + 1, index: index) < 0.5
                    : index.truncatingRemainder(dividingBy: 2) != 0
                return isNegative ? -size : size
            }
        }
        return PositionEffectSettings(
            x: offset(amplitudeX, amplitudeToleranceX, stream: 1),
            y: offset(amplitudeY, amplitudeToleranceY, stream: 3),
            z: offset(amplitudeZ, amplitudeToleranceZ, stream: 5),
            boundaryFollowsMovement: followsObjectBounds
        )
    }
}

public struct FlipEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var flipHorizontal: Bool
    public var flipVertical: Bool
    /// このエフェクトへ入るオブジェクト境界内にある正規化中心。
    public var center: CGPoint

    public init(
        flipHorizontal: Bool = false,
        flipVertical: Bool = false,
        center: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) {
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        self.center = center
    }
}

public extension OutlineEffectSettings {
    /// The ratio of the miter length to the stroke width at which a miter join is cut.
    var coreGraphicsMiterLimit: Double {
        let radians = min(max(miterLimitAngleDegrees, 0.1), 179.9) * .pi / 180
        return 1 / max(sin(radians / 2), 0.000_001)
    }
}

/// エフェクト列の描画範囲とオブジェクト境界を同じ順序で評価する幾何状態。
public struct VideoEffectGeometry: Equatable {
    // Preserve the rectangle's original coordinates, before CGRect standardizes its size.
    private struct GaussianExtentKey: Hashable {
        let x: UInt64
        let y: UInt64
        let width: UInt64
        let height: UInt64
        let sigma: UInt64

        init(_ bounds: CGRect, sigma: Double) {
            x = Double(bounds.origin.x).bitPattern
            y = Double(bounds.origin.y).bitPattern
            width = Double(bounds.size.width).bitPattern
            height = Double(bounds.size.height).bitPattern
            self.sigma = sigma.bitPattern
        }
    }

    private static let gaussianExtents = Mutex<[GaussianExtentKey: CGRect]>([:])
    private static let transparentImage = CIImage(color: .clear)

    /// Core Image's output bounds for the supplied drawing rectangle, including its rounding.
    public static func gaussianBlurExtent(of bounds: CGRect, sigma: Double) -> CGRect {
        let key = GaussianExtentKey(bounds, sigma: sigma)
        if let extent = gaussianExtents.withLock({ $0[key] }) { return extent }

        let extent = transparentImage.cropped(to: bounds).applyingGaussianBlur(sigma: sigma).extent
        gaussianExtents.withLock {
            // Animated rectangles and radii can introduce a new entry at each frame.
            if $0.count >= 256 { $0.removeAll(keepingCapacity: true) }
            $0[key] = extent
        }
        return extent
    }

    public private(set) var spatialBoundary: SpatialObjectBoundary
    public private(set) var hasSpatialDeformation = false
    public private(set) var spatialPlane: SpatialPlane
    public private(set) var drawingBounds: CGRect
    public private(set) var boundaryRect: CGRect
    /// Where the source's own local origin sits in boundary coordinates; later boundary changes do not move it.
    public let sourceOrigin: CGPoint
    public var boundaryCornerRadius: Double { spatialBoundary.cornerRadius }
    public private(set) var boundaryTransform: CGAffineTransform
    public private(set) var evaluationBounds: CGRect
    public private(set) var syncedRotationDegrees: Double
    public private(set) var syncsObjectBounds: Bool
    /// How far a sharp join of an outline reaches beyond its width, at the scale of the current stage.
    private var joinAllowance: CGFloat = 0
    /// The largest allowance any stage so far has had; the drawing must make room for it.
    public private(set) var evaluatedJoinAllowance: CGFloat = 0

    private let yAxisPointsDown: Bool
    private var sourceCenter: CGPoint
    private var drawingPolygon: [CGPoint]

    public var objectBoundary: ObjectBoundary {
        ObjectBoundary(rect: boundaryRect).applying(boundaryTransform)
    }

    /// Nil once cuts leave nothing to draw.
    public var drawingBoundary: ObjectBoundary? {
        drawingPolygon.isEmpty ? nil : ObjectBoundary(points: drawingPolygon)
    }

    public var objectBounds: CGRect { objectBoundary.bounds }

    /// Rebase a calculation surface without applying an authored transform effect.
    public mutating func translate(by offset: CGPoint) {
        let transform = CGAffineTransform(translationX: offset.x, y: offset.y)
        sourceCenter.x += offset.x
        sourceCenter.y += offset.y
        spatialBoundary.apply(SpatialGeometry.affine(transform))
        spatialPlane.apply(imageTransform: transform)
        drawingPolygon = drawingPolygon.map { $0.applying(transform) }
        drawingBounds = drawingBounds.offsetBy(dx: offset.x, dy: offset.y)
        boundaryTransform = boundaryTransform.concatenating(transform)
        evaluationBounds = evaluationBounds.offsetBy(dx: offset.x, dy: offset.y)
    }

    /// The mask is positioned in the current boundary's own coordinate system.
    public func shapeCutoutRect(_ settings: ShapeCutoutSettings, projectSize: CGSize) -> CGRect {
        let size = ObjectPlacement.shapeSize(settings.shape, projectSize: projectSize)
        guard size.width > 0, size.height > 0 else { return .null }
        return CGRect(x: boundaryRect.midX + settings.x - size.width / 2,
                      y: boundaryRect.midY + (yAxisPointsDown ? settings.y : -settings.y) - size.height / 2,
                      width: size.width, height: size.height)
    }

    public func clippingRect(_ settings: ClippingSettings) -> CGRect {
        let width = boundaryRect.width - settings.left - settings.right
        let height = boundaryRect.height - settings.top - settings.bottom
        guard width > 0, height > 0 else { return .null }
        return CGRect(x: boundaryRect.minX + settings.left,
                      y: boundaryRect.minY + (yAxisPointsDown ? settings.top : settings.bottom),
                      width: width, height: height)
    }

    /// Replace the boundary in its local coordinates, keeping the drawing plane and pixels.
    public mutating func setContourBoundary(_ measurement: ContourBoundaryMeasurement) {
        let measured = measurement.rect
        let top = yAxisPointsDown ? boundaryRect.minY + measured.minY : boundaryRect.maxY - measured.maxY
        boundaryRect = CGRect(x: boundaryRect.minX + measured.minX, y: top,
                              width: measured.width, height: measured.height)
        refreshSpatialBoundary()
        if let radius = measurement.cornerRadius { setBoundaryCornerRadius(radius) }
        evaluationBounds = evaluationBounds.union(boundaryRect.applying(boundaryTransform))
    }

    public mutating func setBoundaryCornerRadius(_ value: Double) {
        spatialBoundary.setCornerRadius(value, in: boundaryRect.size)
    }

    /// Replaces the boundary with the outline enclosing the references, and the drawing with that outline.
    /// The references lie in the containing space; the frame of this stage is the one placement uses,
    /// with the source's centre at the centre of the space.
    private mutating func enclose(_ settings: EnclosureEffectSettings, references: [SpatialObjectBoundary],
                                  projectSize: CGSize) {
        guard let outline = settings.boundary(enclosing: references) else { return }
        let direction = yAxisPointsDown ? 1.0 : -1.0
        let toFrame = SpatialGeometry.translation(Double(sourceCenter.x), Double(sourceCenter.y), 0)
            * SpatialGeometry.scale(1, direction, 1)
            * SpatialGeometry.translation(-Double(projectSize.width / 2), -Double(projectSize.height / 2), 0)
        let center = SpatialGeometry.point(outline.point(at: SIMD3(repeating: 0.5)), applying: toFrame)
        let degrees = outline.rotationDegrees.z * direction
        boundaryRect = CGRect(x: -outline.size.x / 2, y: -outline.size.y / 2, width: outline.size.x, height: outline.size.y)
        boundaryTransform = CGAffineTransform(translationX: CGFloat(center.x), y: CGFloat(center.y))
            .rotated(by: CGFloat(degrees * .pi / 180))
        // The spatial boundary is the outline itself, moved into this frame. It does not go through the
        // drawing plane, whose tilt belongs to the drawing and stays as it is.
        let axes = SpatialGeometry.scale(1, direction, 1)
        var placed = outline
        placed.apply(toFrame, rotation: simd_quatd(axes * simd_double4x4(outline.orientation) * axes)
                        * outline.orientation.inverse)
        // In a frame whose Y axis points up, the outline's top is the frame's positive Y end.
        let radii = outline.cornerRadii
        placed.setCorners(yAxisPointsDown ? radii : BoundaryCornerRadii(
            minXMinY: radii.minXMaxY, maxXMinY: radii.maxXMaxY, minXMaxY: radii.minXMinY, maxXMaxY: radii.maxXMinY),
            continuous: outline.usesContinuousCorners)
        spatialBoundary = placed
        syncedRotationDegrees = spatialBoundary.rotationDegrees.z
        syncsObjectBounds = true
        drawingPolygon = Self.corners(of: boundaryRect).map { $0.applying(boundaryTransform) }
        drawingBounds = Self.bounds(of: drawingPolygon)
        evaluationBounds = evaluationBounds.union(boundaryRect.applying(boundaryTransform))
    }

    /// A cut changes drawing coverage, never placement or pixels required by earlier effects.
    public mutating func clipDrawingBounds(to bounds: CGRect) {
        drawingBounds = drawingBounds.intersection(bounds)
        drawingPolygon = Self.corners(of: drawingBounds)
    }

    public init(
        bounds: CGRect,
        yAxisPointsDown: Bool
    ) {
        self.init(
            drawingBounds: bounds,
            objectBounds: bounds,
            yAxisPointsDown: yAxisPointsDown
        )
    }

    public init(
        drawingBounds: CGRect,
        objectBounds: CGRect,
        yAxisPointsDown: Bool
    ) {
        spatialBoundary = SpatialObjectBoundary(size: SIMD3(Double(objectBounds.width), Double(objectBounds.height), 0),
            transform: SpatialGeometry.translation(Double(objectBounds.midX), Double(objectBounds.midY), 0))
        self.drawingBounds = drawingBounds
        sourceCenter = CGPoint(x: objectBounds.midX, y: objectBounds.midY)
        spatialPlane = SpatialPlane(bounds: objectBounds)
        boundaryRect = objectBounds
        sourceOrigin = objectBounds.origin
        boundaryTransform = .identity
        evaluationBounds = drawingBounds.union(objectBounds)
        syncedRotationDegrees = 0
        syncsObjectBounds = false
        self.yAxisPointsDown = yAxisPointsDown
        drawingPolygon = Self.corners(of: drawingBounds)
    }

    @discardableResult
    public mutating func apply(_ settings: VideoEffectSettings, projectSize: CGSize = .zero,
                               includesPositionOffsets: Bool = true, externalImageBounds: CGRect? = nil, originImageBounds: CGRect? = nil,
                               valueRange: ClosedRange<Double>? = nil,
                               placementBoundary: SpatialObjectBoundary? = nil,
                               contourMeasurement: ContourBoundaryMeasurement? = nil,
                               enclosureBoundaries: [SpatialObjectBoundary] = []) -> CGAffineTransform? {
        let stage = Self.stage(for: settings, projectSize: projectSize, includesPositionOffsets: includesPositionOffsets,
                               externalImageBounds: externalImageBounds, originImageBounds: originImageBounds,
                               valueRange: valueRange, placementBoundary: placementBoundary,
                               contourMeasurement: contourMeasurement, enclosureBoundaries: enclosureBoundaries)
        let transform = stage.apply(&self)
        evaluatedJoinAllowance = max(evaluatedJoinAllowance, joinAllowance)
        return transform
    }

    private mutating func applySampledBlur(_ sampling: BlurSampling, projectSize: CGSize, originImageBounds: CGRect?) {
        guard !sampling.isIdentity, !drawingBounds.isEmpty, !sampling.fixesDrawingBounds else { return }
        let originBounds = sampling.origin.bounds(in: boundaryRect, transform: boundaryTransform,
            referenceTransform: sampling.origin.referenceTransform(in: self),
            projectSize: projectSize, imageBounds: originImageBounds, yAxisPointsDown: yAxisPointsDown)
        expandDrawingBounds(by: sampling.padding(in: drawingBounds, originBounds: originBounds))
    }

    /// Adds the support required by the current drawing operation without moving the object boundary.
    public mutating func expandDrawingBounds(by padding: CGFloat) {
        guard padding.isFinite, !drawingBounds.isEmpty else { return }
        drawingBounds = drawingBounds.insetBy(dx: -padding, dy: -padding)
        drawingPolygon = Self.corners(of: drawingBounds)
        evaluationBounds = evaluationBounds.union(drawingBounds)
    }

    struct BoundaryImpact {
        var changesBoundary = false
        var changesDrawingBounds = false
        var fitsDrawingBounds = false
        var measuresContour = false
        // Geometry dependencies may be narrower than pixel dependencies. Keep all fields
        // where the stage's geometry and drawing conditions have not been separated.
        var geometryUses: (UUID, String) -> Bool = { _, _ in true }
    }

    static func boundaryImpact(of settings: VideoEffectSettings) -> BoundaryImpact {
        stage(for: settings).impact
    }
}

public extension VideoEffect {
    /// Whether the effect sets the boundary from the measured contour of its input, as its own geometry stage
    /// declares. The shared evaluator asks this instead of knowing which effect does it.
    var measuresContour: Bool { VideoEffectGeometry.boundaryImpact(of: settings).measuresContour }
}

extension VideoEffectGeometry {

    private static func stage(
        for settings: VideoEffectSettings, projectSize: CGSize = .zero, includesPositionOffsets: Bool = true,
        externalImageBounds: CGRect? = nil, originImageBounds: CGRect? = nil,
        valueRange: ClosedRange<Double>? = nil, placementBoundary: SpatialObjectBoundary? = nil,
        contourMeasurement: ContourBoundaryMeasurement? = nil, enclosureBoundaries: [SpatialObjectBoundary] = []
    ) -> (impact: BoundaryImpact, apply: (inout Self) -> CGAffineTransform?) {
        typealias Role = BoundaryImpact
        let drawingBounds = Role(changesDrawingBounds: true)
        func fitting(_ include: Bool, changesDrawingBounds: Bool = true) -> Role {
            Role(changesBoundary: include, changesDrawingBounds: changesDrawingBounds, fitsDrawingBounds: include)
        }
        func transformation(fitsDrawingBounds: Bool = false) -> Role {
            Role(changesBoundary: true, changesDrawingBounds: true, fitsDrawingBounds: fitsDrawingBounds)
        }

        // Declare the boundary impact beside the operation. Validation uses the authored mode,
        // since animated or linked values can turn an identity into an operation.
        switch settings {
        case let .enclosure(settings):
            return (Role(changesBoundary: true), { geometry in
                geometry.enclose(settings, references: enclosureBoundaries, projectSize: projectSize)
                return nil
            })
        case .contourBoundary:
            return (Role(changesBoundary: true, measuresContour: true), { geometry in
                if let contourMeasurement { geometry.setContourBoundary(contourMeasurement) }
                return nil
            })
        case .applyScale:
            return (Role(changesBoundary: true), { geometry in
                geometry.spatialBoundary.applyScale()
                return nil
            })
        case let .shapeCutout(settings):
            let role = Role(changesDrawingBounds: !settings.isInverted)
            return (role, { geometry in
                if role.changesDrawingBounds {
                    geometry.clipDrawingBounds(to: geometry.shapeCutoutRect(settings, projectSize: projectSize).applying(geometry.boundaryTransform))
                }
                return nil
            })
        case let .clipping(settings):
            return (Role(changesBoundary: true, changesDrawingBounds: true), { geometry in
                let local = geometry.clippingRect(settings)
                // The cut rectangle is the object's boundary, as the other effects that change it; a
                // rectangle whose edges cross leaves nothing to draw and the boundary as it was.
                if !local.isNull {
                    geometry.boundaryRect = local
                    geometry.refreshSpatialBoundary()
                }
                // Extended edges fill the whole rectangle with what is drawn; nothing drawn stays nothing.
                if settings.extendsEdges, !geometry.drawingBounds.isEmpty, !local.isNull {
                    geometry.drawingPolygon = Self.corners(of: local).map { $0.applying(geometry.boundaryTransform) }
                    geometry.drawingBounds = Self.bounds(of: geometry.drawingPolygon)
                    geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                } else {
                    geometry.clipDrawingBounds(to: local.applying(geometry.boundaryTransform))
                }
                return nil
            })
        // A random move is drawn as the move its time resolves to (`Object.resolvedAnimation`).
        case let .randomMove(settings):
            return (transformation(fitsDrawingBounds: settings.followsObjectBounds), { _ in nil })
        case let .contourMorph(settings):
            return (drawingBounds, { geometry in
                guard settings.amount != 0 || settings.timeShiftSeconds != 0 else { return nil }
                let target = settings.targetKind == .shape ? settings.targetRect(in: geometry.boundaryRect, projectSize: projectSize)
                    : (externalImageBounds ?? CGRect(origin: .zero, size: projectSize)).offsetBy(dx:geometry.boundaryRect.minX,dy:geometry.boundaryRect.minY)
                let transform = settings.targetTransform(source:geometry.boundaryRect,target:target,yAxisPointsDown:geometry.yAxisPointsDown)
                    .concatenating(geometry.boundaryTransform)
                var box = target.applying(transform)
                for pair in settings.pointPairs where settings.method == .correspondence && settings.pointPairStrength != 0 {
                    let y = geometry.yAxisPointsDown ? geometry.boundaryRect.minY + pair.target.y : geometry.boundaryRect.maxY - pair.target.y
                    let point = CGPoint(x:geometry.boundaryRect.minX + pair.target.x,y:y).applying(geometry.boundaryTransform)
                    box = box.union(CGRect(origin:point,size:CGSize(width:1,height:1)))
                }
                if settings.method == .correspondence && settings.allowsTopologyChanges {
                    let point=CGPoint(x:geometry.boundaryRect.midX+settings.convergenceX,
                        y:geometry.boundaryRect.midY+(geometry.yAxisPointsDown ? settings.convergenceY : -settings.convergenceY)).applying(geometry.boundaryTransform)
                    box=box.union(CGRect(origin:point,size:CGSize(width:1,height:1)))
                }
                let blur=ceil(max(0,settings.outlineBlur)*3)
                let span=geometry.drawingBounds.union(box).insetBy(dx:-blur,dy:-blur)
                let lower=min(settings.amount,valueRange?.lowerBound ?? settings.amount)/100
                let upper=max(settings.amount,valueRange?.upperBound ?? settings.amount)/100
                var gains=[1.0]
                if settings.amountMap.kind != .none {
                    let ordinates=settings.distribution.points.flatMap {point in
                        [point.anchor.y,point.incomingHandle?.y,point.outgoingHandle?.y].compactMap {$0}
                    }
                    gains += ordinates.map {1+($0-1)*settings.amountMapStrength/100}
                }
                let amounts=gains.flatMap {[$0*lower,$0*upper]}
                let extra=max(0,-(amounts.min() ?? lower),(amounts.max() ?? upper)-1)
                let reach=max(span.width,span.height)*extra
                geometry.drawingBounds=span.insetBy(dx:-reach,dy:-reach)
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                return nil
            })
        case let .displacementMap(settings):
            return (.init(), { geometry in
                geometry.hasSpatialDeformation = geometry.hasSpatialDeformation
                    || (settings.method == .translation && settings.displacementZ != 0 && settings.source?.isSelected == true)
                return nil
            })
        case .fold, .adhesion:
            return (Role(changesDrawingBounds: settings.surfaceDistanceBlur?.isEnabled == true), { geometry in
                geometry.hasSpatialDeformation = true
                if let blur = settings.surfaceDistanceBlur, blur.isEnabled, blur.maximumRadius > 0, blur.maximumRadius.isFinite,
                   !geometry.drawingBounds.isEmpty {
                    let padding = ceil(blur.maximumRadius) + 1
                    geometry.drawingBounds = geometry.drawingBounds.insetBy(dx: -padding, dy: -padding)
                    geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                    geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                }
                return nil
            })
        case let .vectorFieldWarp(settings):
            let role = fitting(settings.includesInObjectBounds)
            return (role, { geometry in
                guard !geometry.drawingBounds.isEmpty else { return nil }
                let settings = settings.resolved(in: geometry.objectBounds, yAxisPointsDown: geometry.yAxisPointsDown)
                let reach = VectorFieldWarp.maximumTravel(points: settings.points, amount: settings.amount / 100,
                                                           maximum: settings.maximumDisplacement)
                guard reach.isFinite else { return nil }
                if reach == 0 {
                    if role.fitsDrawingBounds {
                        geometry.fitBoundary(to: geometry.drawingPolygon)
                        geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.objectBounds)
                    }
                    return nil
                }
                let fittedPolygon = role.fitsDrawingBounds
                    ? VectorFieldWarp.mappedBoundary(geometry.drawingPolygon, settings: settings) : []
                geometry.drawingBounds = geometry.drawingBounds.insetBy(dx: -reach, dy: -reach)
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                if role.fitsDrawingBounds {
                    geometry.fitBoundary(to: fittedPolygon)
                    geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.objectBounds)
                }
                return nil
            })
        case let .meshWarp(settings):
            let role = fitting(settings.includesInObjectBounds)
            return (role, { geometry in
                guard settings.hasValidDimensions, !geometry.drawingBounds.isEmpty else { return nil }
                let bounds = geometry.drawingBounds
                let resolved = settings.renderingValues(yAxisPointsDown: geometry.yAxisPointsDown)
                if resolved.isIdentity {
                    geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                    geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                    if role.fitsDrawingBounds { geometry.fitBoundary(to: geometry.drawingPolygon) }
                    return nil
                }
                let vertices = MeshWarp.triangles(settings: resolved, origin: SIMD2(bounds.minX, bounds.minY),
                                                   size: SIMD2(bounds.width, bounds.height))
                geometry.drawingBounds = MeshWarp.bounds(of: vertices)
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                if role.fitsDrawingBounds { geometry.fitBoundary(to: geometry.drawingPolygon) }
                return nil
            })
        case .opacity, .colorAdjustment, .luminanceKey, .binarize, .chromaKey, .chromaticAberration,
             .spillSuppression, .afterimage, .blendWithBackground, .noise:
            return (.init(), { _ in nil })
        case let .fill(settings):
            let role = Role(changesDrawingBounds: settings.isInverted)
            return (role, { geometry in
                guard role.changesDrawingBounds, settings.effectStrengthPercent != 0 else { return nil }
                geometry.drawingBounds = geometry.drawingBounds.union(geometry.objectBounds)
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                return nil
            })
        case let .glow(settings):
            let role = Role(changesDrawingBounds: true, geometryUses: { id, key in
                key == GlowParameter.intensityPercent.animationKey(id) || key == GlowParameter.radius.animationKey(id)
            })
            return (role, { geometry in
                guard !geometry.drawingBounds.isEmpty, settings.intensityPercent > 0 else { return nil }
                geometry.drawingBounds = Self.gaussianBlurExtent(of: geometry.drawingBounds, sigma: max(0, settings.radius))
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                return nil
            })
        case let .blur(settings):
            let role = Role(changesDrawingBounds: !settings.extendsEdges)
            return (role, { geometry in
                guard !geometry.drawingBounds.isEmpty, role.changesDrawingBounds, settings.radius >= 0.16 else { return nil }
                geometry.drawingBounds = Self.gaussianBlurExtent(of: geometry.drawingBounds, sigma: settings.radius)
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                return nil
            })
        case let .directionalBlur(settings):
            let role = Role(changesDrawingBounds: !settings.fixesDrawingBounds)
            return (role, { geometry in
                guard !geometry.drawingBounds.isEmpty, role.changesDrawingBounds, settings.intensity > 0 else { return nil }
                if settings.directionMap.media != nil || settings.directionMap.reference != nil {
                    geometry.drawingBounds = geometry.drawingBounds.insetBy(dx: -settings.intensity, dy: -settings.intensity)
                } else {
                    geometry.drawingBounds = settings.apply(to: CIImage(color: .clear).cropped(to: geometry.drawingBounds), yAxisPointsDown: geometry.yAxisPointsDown).extent
                }
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                return nil
            })
        case let .lensBlur(settings):
            return (Role(changesDrawingBounds: !settings.sampling.fixesDrawingBounds), { geometry in
                geometry.applySampledBlur(settings.sampling, projectSize: projectSize, originImageBounds: originImageBounds)
                return nil
            })
        case let .radialBlur(settings):
            return (Role(changesDrawingBounds: !settings.fixesDrawingBounds), { geometry in
                if settings.origin.kind != .point {
                    geometry.applySampledBlur(settings.sampling, projectSize: projectSize, originImageBounds: originImageBounds)
                    return nil
                }
                guard !geometry.drawingBounds.isEmpty, !settings.fixesDrawingBounds, settings.intensity > 0 else { return nil }
                geometry.drawingBounds = settings.apply(to: CIImage(color: .clear).cropped(to: geometry.drawingBounds), boundaryRect: geometry.boundaryRect, boundaryTransform: geometry.boundaryTransform, yAxisPointsDown: geometry.yAxisPointsDown).extent
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                return nil
            })
        case let .mosaic(settings):
            let role = Role(changesDrawingBounds: !settings.fixesDrawingBounds)
            return (role, { geometry in
                guard !geometry.drawingBounds.isEmpty, role.changesDrawingBounds else { return nil }
                geometry.drawingBounds = settings.apply(to: CIImage(color: .clear).cropped(to: geometry.drawingBounds), boundaryRect: geometry.boundaryRect, boundaryTransform: geometry.boundaryTransform, yAxisPointsDown: geometry.yAxisPointsDown).extent
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                return nil
            })
        case let .shadow(settings):
            let role = fitting(settings.includesInObjectBounds, changesDrawingBounds: settings.kind == .drop)
            return (role, { geometry in
                guard !geometry.drawingBounds.isEmpty, settings.content.isVisible, settings.effectStrengthPercent > 0 else { return nil }
                if settings.kind == .drop {
                    let spread = CGFloat(settings.spread)
                    let shadowBounds = Self.gaussianBlurExtent(of: geometry.drawingBounds.insetBy(dx: -spread, dy: -spread),
                        sigma: max(0, settings.radius)).offsetBy(dx: settings.x, dy: geometry.yAxisPointsDown ? settings.y : -settings.y)
                    geometry.drawingBounds = geometry.drawingBounds.union(shadowBounds)
                    geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                }
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                if role.fitsDrawingBounds {
                    geometry.fitBoundary(to: geometry.drawingPolygon)
                    geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.objectBounds)
                }
                return nil
            })
        case let .outline(settings):
            var impact = fitting(settings.includesInObjectBounds)
            // The miter angle affects join padding and pixels, but neither the support polygon
            // nor fitting to it. Keep the fields that can gate the drawing and boundary update.
            impact.geometryUses = { id, key in key != EffectAnimationKey.miterLimitAngle(id) }
            let role = impact
            return (role, { geometry in
                let width = CGFloat(max(0, settings.width))
                let expansion: CGFloat = switch settings.position {
                case .outside: width
                case .center: width / 2
                case .inside: 0
                }
                let miterMultiplier = settings.lineJoin == .miter ? CGFloat(settings.coreGraphicsMiterLimit) : 1
                geometry.joinAllowance += expansion * max(0, miterMultiplier - 1)
                guard !geometry.drawingBounds.isEmpty else { return nil }
                geometry.drawingBounds = geometry.drawingBounds.insetBy(dx: -expansion, dy: -expansion)
                geometry.drawingPolygon = Self.corners(of: geometry.drawingBounds)
                geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.drawingBounds)
                if role.fitsDrawingBounds {
                    geometry.fitBoundary(to: geometry.drawingPolygon)
                    geometry.evaluationBounds = geometry.evaluationBounds.union(geometry.objectBounds)
                }
                return nil
            })
        case let .pixelScale(settings):
            let role = transformation(fitsDrawingBounds: true)
            return (role, { geometry in
                let bounds = geometry.objectBounds
                guard let scale = settings.fit.scale(source: bounds.size, target: CGSize(width: settings.width, height: settings.height)) else { return nil }
                let anchor = geometry.resolvedCenter(settings.anchor)
                let transform = geometry.affineTransform(center: anchor, scaleX: scale.width, scaleY: scale.height)
                let cropRect = geometry.pixelScaleCropRect(settings)
                let result = geometry.apply(transform, includesInObjectBounds: role.fitsDrawingBounds, boundaryRotation: .identity,
                    boundaryScale: SIMD3(Double(scale.width), Double(scale.height), 1))
                if settings.clipsOverflow {
                    geometry.clipDrawingBounds(to: cropRect)
                    geometry.fitBoundary(to: geometry.drawingPolygon)
                }
                return result
            })
        case let .placement(settings):
            return (transformation(), { geometry in
                guard let placementBoundary else {
                    preconditionFailure("Placement requires a resolved boundary input.")
                }
                let stage = geometry.placementTransform(settings, reference: placementBoundary, projectSize: projectSize)
                let result = geometry.apply(stage.image, includesInObjectBounds: false, boundaryRotation: .identity,
                    spatialTransform: stage.spatial, boundaryScale: stage.scale, boundaryOrientation: stage.orientation)
                geometry.syncedRotationDegrees = geometry.spatialBoundary.rotationDegrees.z
                return result
            })
        case let .position(settings):
            return (transformation(), { geometry in
                // Both are resolved from the boundary entering this stage.
                let drawing = geometry.positionTransform(settings, includesPositionOffsets: includesPositionOffsets)
                let boundary = geometry.positionTransform(settings.boundaryPart, includesPositionOffsets: includesPositionOffsets)
                let result = geometry.apply(drawing.image, spatialTransform: drawing.spatial, movingBoundaryBy: boundary)
                if settings.boundaryFollowsRotation {
                    geometry.syncedRotationDegrees = geometry.spatialBoundary.rotationDegrees.z
                    geometry.syncsObjectBounds = true
                }
                return result
            })
        case let .flip(settings):
            return (transformation(), { geometry in
                return geometry.apply(
                    geometry.affineTransform(
                        center: geometry.resolvedCenter(settings.center),
                        scaleX: settings.flipHorizontal ? -1 : 1,
                        scaleY: settings.flipVertical ? -1 : 1
                    ),
                    includesInObjectBounds: false,
                    boundaryRotation: .identity
                )
            })
        }
    }

    /// Both pixel evaluation and geometry evaluation consume this same resolved stage transform.
    public func positionTransform(_ settings: PositionEffectSettings, includesPositionOffsets: Bool = true)
        -> (image: CGAffineTransform, spatial: simd_double4x4, scale: SIMD3<Double>, orientation: simd_quatd) {
        let ownScale = SIMD3(settings.scaleXPercent, settings.scaleYPercent, settings.scaleZPercent)
            * (settings.scalePercent / 10000)
        let ownRotation = simd_quatd(SpatialGeometry.rotation(x: settings.rotationXDegrees,
            y: settings.rotationYDegrees, z: settings.rotationDegrees))
        let yDirection = yAxisPointsDown ? 1.0 : -1.0
        let axes = SpatialGeometry.scale(1, yDirection, 1)
        let basis = axes * simd_double4x4(spatialBoundary.orientation) * axes
        let pivot: SIMD3<Double>
        if settings.centerUnit == .percentage {
            pivot = spatialBoundary.point(at: SIMD3(Double(settings.center.x),
                yAxisPointsDown ? Double(settings.center.y) : 1 - Double(settings.center.y), 0.5))
                + SpatialGeometry.point(SIMD3(0, 0, settings.centerZ), applying: basis)
        } else {
            pivot = spatialBoundary.point(at: SIMD3(repeating: 0.5))
                + SpatialGeometry.point(SIMD3(Double(settings.center.x), yDirection * Double(settings.center.y),
                    settings.centerZ), applying: basis)
        }
        let own = SpatialGeometry.translation(pivot.x, pivot.y, pivot.z)
            * basis * axes * simd_double4x4(ownRotation)
            * SpatialGeometry.scale(ownScale.x, ownScale.y, ownScale.z) * axes * basis.transpose
            * SpatialGeometry.translation(-pivot.x, -pivot.y, -pivot.z)
        let rotationDelta = spatialBoundary.orientation * ownRotation * spatialBoundary.orientation.inverse
        let offset = includesPositionOffsets
            ? SpatialGeometry.translation(settings.x, yAxisPointsDown ? settings.y : -settings.y, settings.z)
            : matrix_identity_double4x4
        let spatial = offset * own
        let image = CGAffineTransform(a: spatial.columns.0.x, b: spatial.columns.0.y,
            c: spatial.columns.1.x, d: spatial.columns.1.y,
            tx: spatial.columns.3.x, ty: spatial.columns.3.y)
        return (image, spatial, ownScale, rotationDelta)
    }

    public func placementTransform(_ settings: PlacementEffectSettings, reference: SpatialObjectBoundary,
                                   projectSize: CGSize)
        -> (image: CGAffineTransform, spatial: simd_double4x4, scale: SIMD3<Double>, orientation: simd_quatd) {
        let frame = SpatialGeometry.translation(Double(projectSize.width / 2), Double(projectSize.height / 2), 0)
            * SpatialGeometry.scale(1, yAxisPointsDown ? 1 : -1, 1)
            * SpatialGeometry.translation(-Double(sourceCenter.x), -Double(sourceCenter.y), 0)
        var input = spatialBoundary
        input.apply(frame)
        var placement = settings
        if !yAxisPointsDown {
            placement.anchor.y = placement.anchorUnit == .percentage ? 1 - placement.anchor.y : -placement.anchor.y
        }
        // The coordinate frame is invertible even when the input boundary is collapsed.
        let spatial = frame.inverse * placement.transform(input: input, reference: reference) * frame
        let image = CGAffineTransform(a: spatial.columns.0.x, b: spatial.columns.0.y,
            c: spatial.columns.1.x, d: spatial.columns.1.y,
            tx: spatial.columns.3.x, ty: spatial.columns.3.y)
        return (image, spatial, settings.inheritedScale(from: reference), settings.inheritedRotation(from: reference))
    }

    private mutating func apply(
        _ transform: CGAffineTransform,
        includesInObjectBounds: Bool,
        boundaryRotation: CGAffineTransform,
        spatialTransform: simd_double4x4? = nil,
        boundaryScale: SIMD3<Double> = SIMD3(repeating: 1),
        boundaryOrientation: simd_quatd = simd_quatd(angle: 0, axis: SIMD3(0, 0, 1))
    ) -> CGAffineTransform {
        if includesInObjectBounds, !drawingPolygon.isEmpty {
            let normalized: [SIMD3<Double>] = [.init(0, 0, 0.5), .init(1, 0, 0.5),
                                               .init(1, 1, 0.5), .init(0, 1, 0.5)]
            let boundary = normalized.map { spatialBoundary.point(at: $0) }
            let drawing = drawingPolygon.map {
                SpatialGeometry.point(SIMD3(Double($0.x), Double($0.y), 0), applying: spatialPlane.matrix)
            }
            // Opting in at this stage includes earlier output, while a transform of the
            // existing boundary keeps its authored dimensions and separate scale.
            if !zip(drawing, boundary).allSatisfy({ simd_length($0 - $1) < 1e-9 }) {
                fitBoundary(to: drawingPolygon)
            }
        }
        joinAllowance *= max(abs(transform.a) + abs(transform.c), abs(transform.b) + abs(transform.d))
        spatialBoundary.apply(spatialTransform ?? SpatialGeometry.affine(transform), scale: boundaryScale,
                              rotation: boundaryOrientation)
        spatialPlane.apply(imageTransform: transform, spatialTransform: spatialTransform)
        let outputPolygon = drawingPolygon.map { $0.applying(transform) }
        let nextBoundaryTransform = boundaryTransform.concatenating(boundaryRotation)
        if includesInObjectBounds {
            fitBoundary(to: outputPolygon, relativeTo: nextBoundaryTransform, updatesSpatialBoundary: false)
        }
        boundaryTransform = nextBoundaryTransform
        drawingPolygon = outputPolygon
        drawingBounds = Self.bounds(of: drawingPolygon)
        evaluationBounds = evaluationBounds.union(drawingBounds).union(objectBounds)
        return transform
    }

    /// Moves the drawing by `transform` and the object boundary by `boundary`, the part of the same
    /// stage that the boundary follows. Nothing is cut to the boundary.
    private mutating func apply(
        _ transform: CGAffineTransform,
        spatialTransform: simd_double4x4,
        movingBoundaryBy boundary: (image: CGAffineTransform, spatial: simd_double4x4, scale: SIMD3<Double>, orientation: simd_quatd)
    ) -> CGAffineTransform {
        joinAllowance *= max(abs(transform.a) + abs(transform.c), abs(transform.b) + abs(transform.d))
        spatialBoundary.apply(boundary.spatial, scale: boundary.scale, rotation: boundary.orientation)
        spatialPlane.apply(imageTransform: transform, spatialTransform: spatialTransform)
        boundaryTransform = boundaryTransform.concatenating(boundary.image)
        drawingPolygon = drawingPolygon.map { $0.applying(transform) }
        drawingBounds = Self.bounds(of: drawingPolygon)
        evaluationBounds = evaluationBounds.union(drawingBounds).union(objectBounds)
        return transform
    }

    private mutating func fitBoundary(
        to polygon: [CGPoint],
        relativeTo transform: CGAffineTransform? = nil,
        updatesSpatialBoundary: Bool = true
    ) {
        guard !polygon.isEmpty else { return }
        let inverse = (transform ?? boundaryTransform).inverted()
        boundaryRect = Self.bounds(of: polygon.map { $0.applying(inverse) })
        if updatesSpatialBoundary { refreshSpatialBoundary() }
    }

    private mutating func refreshSpatialBoundary() {
        spatialBoundary.reframe(boundaryRect,
            imageToSpace: spatialPlane.matrix * SpatialGeometry.affine(boundaryTransform))
    }

    private static func corners(of rect: CGRect) -> [CGPoint] {
        guard !rect.isNull else { return [] }
        return [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY),
        ]
    }

    private static func bounds(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public func pixelScaleCropRect(_ settings: PixelScaleSettings) -> CGRect {
        let anchor = resolvedCenter(settings.anchor)
        let y = yAxisPointsDown ? settings.anchor.y : 1 - settings.anchor.y
        return CGRect(x: anchor.x - settings.width * settings.anchor.x,
                      y: anchor.y - settings.height * y,
                      width: settings.width, height: settings.height)
    }

    private func resolvedCenter(_ center: CGPoint) -> CGPoint {
        objectBoundary.point(
            at: CGPoint(
                x: center.x,
                y: yAxisPointsDown ? center.y : 1 - center.y
            )
        )
    }

    private func affineTransform(center: CGPoint, scaleX: Double = 1, scaleY: Double = 1) -> CGAffineTransform {
        let a = CGFloat(scaleX), d = CGFloat(scaleY)
        return CGAffineTransform(a: a, b: 0, c: 0, d: d, tx: center.x - a * center.x, ty: center.y - d * center.y)
    }
}

/// 映像エフェクトの設定。関連値は種類ごとの型から外へ漏らさない。
public enum VideoEffectSettings: Codable, Sendable, Equatable, Hashable {
    case fill(FillEffectSettings)
    case outline(OutlineEffectSettings)
    case shadow(ShadowEffectSettings)
    case shapeCutout(ShapeCutoutSettings)
    case clipping(ClippingSettings)
    case contourBoundary(ContourBoundarySettings)
    case contourMorph(ContourMorphSettings)
    case displacementMap(DisplacementMapSettings)
    case fold(FoldEffectSettings)
    case adhesion(AdhesionEffectSettings)
    case vectorFieldWarp(VectorFieldWarpSettings)
    case meshWarp(MeshWarpSettings)
    case glow(GlowEffectSettings)
    case blur(BlurEffectSettings)
    case blendWithBackground(BlendWithBackgroundEffectSettings)
    case directionalBlur(DirectionalBlurSettings)
    case lensBlur(LensBlurSettings)
    case radialBlur(RadialBlurSettings)
    case mosaic(MosaicSettings)
    case noise(NoiseSettings)
    case colorAdjustment(ColorAdjustmentEffectSettings)
    case luminanceKey(LuminanceKeySettings)
    case binarize(BinarizeSettings)
    case chromaKey(ChromaKeyEffectSettings)
    case pixelScale(PixelScaleSettings)
    case chromaticAberration(ChromaticAberrationSettings)
    case spillSuppression(SpillSuppressionEffectSettings)
    case applyScale
    case placement(PlacementEffectSettings)
    case enclosure(EnclosureEffectSettings)
    case position(PositionEffectSettings)
    case randomMove(RandomMoveEffectSettings)
    case opacity(OpacityEffectSettings)
    case flip(FlipEffectSettings)
    case afterimage(AfterimageEffectSettings)

    public var typeID: EffectTypeID {
        switch self {
        case .fill: .fill
        case .outline: .outline
        case .shadow: .shadow
        case .shapeCutout: .shapeCutout
        case .clipping: .clipping
        case .contourBoundary: .contourBoundary
        case .contourMorph: .contourMorph
        case .displacementMap: .displacementMap
        case .fold: .fold
        case .adhesion: .adhesion
        case .vectorFieldWarp: .vectorFieldWarp
        case .meshWarp: .meshWarp
        case .glow: .glow
        case .blur: .blur
        case .blendWithBackground: .blendWithBackground
        case .directionalBlur: .directionalBlur
        case .lensBlur: .lensBlur
        case .radialBlur: .radialBlur
        case .mosaic: .mosaic
        case .noise: .noise
        case .colorAdjustment: .colorAdjustment
        case .luminanceKey: .luminanceKey
        case .binarize: .binarize
        case .chromaKey: .chromaKey
        case .pixelScale: .pixelScale
        case .chromaticAberration: .chromaticAberration
        case .spillSuppression: .spillSuppression
        case .applyScale: .applyScale
        case .placement: .placement
        case .enclosure: .enclosure
        case .position: .position
        case .randomMove: .randomMove
        case .opacity: .opacity
        case .flip: .flip
        case .afterimage: .afterimage
        }
    }
}

/// オブジェクトの `映像エフェクト` 欄に並ぶ1要素。
public struct VideoEffect: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var isEnabled: Bool
    public var settings: VideoEffectSettings

    public var typeID: EffectTypeID { settings.typeID }

    public init(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        settings: VideoEffectSettings
    ) {
        self.id = id
        self.isEnabled = isEnabled
        self.settings = settings
    }

    public static func fill(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        settings: FillEffectSettings = FillEffectSettings()
    ) -> VideoEffect {
        VideoEffect(id: id, isEnabled: isEnabled, settings: .fill(settings))
    }

    public static func outline(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        settings: OutlineEffectSettings = OutlineEffectSettings()
    ) -> VideoEffect {
        VideoEffect(id: id, isEnabled: isEnabled, settings: .outline(settings))
    }

    public static func shadow(
        id: UUID = UUID(), isEnabled: Bool = true,
        settings: ShadowEffectSettings = ShadowEffectSettings()
    ) -> VideoEffect {
        VideoEffect(id: id, isEnabled: isEnabled, settings: .shadow(settings))
    }

    public static func blur(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        settings: BlurEffectSettings = BlurEffectSettings()
    ) -> VideoEffect {
        VideoEffect(id: id, isEnabled: isEnabled, settings: .blur(settings))
    }

    public static func colorAdjustment(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        settings: ColorAdjustmentEffectSettings = ColorAdjustmentEffectSettings()
    ) -> VideoEffect {
        VideoEffect(id: id, isEnabled: isEnabled, settings: .colorAdjustment(settings))
    }

    public static func placement(
        id: UUID = UUID(), isEnabled: Bool = true, settings: PlacementEffectSettings = PlacementEffectSettings()
    ) -> VideoEffect {
        VideoEffect(id: id, isEnabled: isEnabled, settings: .placement(settings))
    }

    public static func position(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        settings: PositionEffectSettings = PositionEffectSettings()
    ) -> VideoEffect {
        VideoEffect(id: id, isEnabled: isEnabled, settings: .position(settings))
    }

    public static func opacity(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        settings: OpacityEffectSettings = OpacityEffectSettings()
    ) -> VideoEffect {
        VideoEffect(id: id, isEnabled: isEnabled, settings: .opacity(settings))
    }

    public static func flip(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        settings: FlipEffectSettings = FlipEffectSettings()
    ) -> VideoEffect {
        VideoEffect(id: id, isEnabled: isEnabled, settings: .flip(settings))
    }

    public var displayName: String {
        EffectDefinitionRegistry.definition(for: typeID)?.displayName ?? typeID.rawValue
    }

    public func duplicated() -> VideoEffect {
        var copy = self
        copy.id = UUID()
        return copy
    }

}

public struct VolumeEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var volumePercent: Double
    public init(volumePercent: Double = 100) { self.volumePercent = volumePercent }
}

public struct EchoEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var intervalSeconds: Double
    public var feedbackPercent: Double
    public var volumePercent: Double
    public init(intervalSeconds: Double = 0.3, feedbackPercent: Double = 50, volumePercent: Double = 50) {
        self.intervalSeconds = intervalSeconds
        self.feedbackPercent = feedbackPercent
        self.volumePercent = volumePercent
    }
}

public struct PitchShiftEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var cents: Double
    public init(cents: Double = 0) { self.cents = cents }
}

public struct VibratoEffectSettings: Codable, Sendable, Equatable, Hashable {
    public var intensityPercent: Double
    public var widthMilliseconds: Double
    public var rateHz: Double
    public init(intensityPercent: Double = 50, widthMilliseconds: Double = 2, rateHz: Double = 5) {
        self.intensityPercent = intensityPercent
        self.widthMilliseconds = widthMilliseconds
        self.rateHz = rateHz
    }
}

public enum FrequencyFilterKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case notch, highShelf, highPass, bandPass, peak, lowShelf, lowPass

    public var typeID: EffectTypeID {
        switch self {
        case .notch: .notch
        case .highShelf: .highShelf
        case .highPass: .highPass
        case .bandPass: .bandPass
        case .peak: .peak
        case .lowShelf: .lowShelf
        case .lowPass: .lowPass
        }
    }

    public var hasGain: Bool {
        switch self {
        case .highShelf, .peak, .lowShelf: true
        case .notch, .highPass, .bandPass, .lowPass: false
        }
    }
}

public struct FrequencyFilterSettings: Codable, Sendable, Equatable, Hashable {
    public let kind: FrequencyFilterKind
    public var frequency: Double
    public var q: Double
    public var gain: Double?

    public init(kind: FrequencyFilterKind, frequency: Double = 1000, q: Double = 1, gain: Double? = nil) {
        self.kind = kind
        self.frequency = frequency
        self.q = q
        self.gain = kind.hasGain ? (gain ?? 0) : nil
    }
}

public enum AudioEffectSettings: Codable, Sendable, Equatable, Hashable {
    case volume(VolumeEffectSettings)
    case echo(EchoEffectSettings)
    case frequencyFilter(FrequencyFilterSettings)
    case sourceSeparation(AudioSourceSeparationSettings)
    case equalizer(AudioEqualizerSettings)
    case pitchShift(PitchShiftEffectSettings)
    case vibrato(VibratoEffectSettings)
    case spatial(SpatialAudioSettings)

    public var typeID: EffectTypeID {
        switch self { case .volume: .volume; case .echo: .echo; case let .frequencyFilter(settings): settings.kind.typeID; case .sourceSeparation: .audioSourceSeparation; case .equalizer: .equalizer; case .pitchShift: .pitchShift; case .vibrato: .vibrato; case .spatial: .spatialAudio }
    }

    /// Numeric fields are identified individually, independently of the effect
    /// instance's position in the shared list. No primary scalar is assumed.
    public func numericValues(effectID: UUID) -> [String: Double] {
        var copy = self
        var values: [String: Double] = [:]
        copy.updateNumericValues(effectID: effectID) { key, value in values[key] = value }
        return values
    }

    public mutating func updateNumericValues(effectID: UUID, _ update: (String, inout Double) -> Void) {
        switch self {
        case var .volume(settings):
            update(EffectAnimationKey.volume(effectID), &settings.volumePercent)
            self = .volume(settings)
        case var .echo(settings):
            update(EffectAnimationKey.interval(effectID), &settings.intervalSeconds)
            update(EffectAnimationKey.echoFeedback(effectID), &settings.feedbackPercent)
            update(EffectAnimationKey.echoVolume(effectID), &settings.volumePercent)
            self = .echo(settings)
        case var .frequencyFilter(settings):
            update(EffectAnimationKey.frequency(effectID), &settings.frequency)
            update(EffectAnimationKey.filterQ(effectID), &settings.q)
            if var gain = settings.gain {
                update(EffectAnimationKey.filterGain(effectID), &gain)
                settings.gain = gain
            }
            self = .frequencyFilter(settings)
        case var .sourceSeparation(settings):
            settings.updateNumericValues(effectID: effectID, update)
            self = .sourceSeparation(settings)
        case var .equalizer(settings):
            settings.updateNumericValues(effectID: effectID, update)
            self = .equalizer(settings)
        case var .pitchShift(settings):
            update(EffectAnimationKey.pitchShift(effectID), &settings.cents)
            self = .pitchShift(settings)
        case var .vibrato(settings):
            update(EffectAnimationKey.vibratoIntensity(effectID), &settings.intensityPercent)
            update(EffectAnimationKey.vibratoWidth(effectID), &settings.widthMilliseconds)
            update(EffectAnimationKey.vibratoRate(effectID), &settings.rateHz)
            self = .vibrato(settings)
        case var .spatial(settings):
            settings.updateNumericValues(effectID: effectID, update)
            self = .spatial(settings)
        }
    }
}

extension AudioEffectSettings {
    /// The name, unit and ranges each number shows with, read by the inspector, the field links and Insight.
    /// Units and ranges are of the stored values; the inspector shows seconds of an echo or a response in ms.
    func numericPresentations(effectID id: UUID) -> [String: WalavideoAPI.NumericPresentation] {
        func shown(_ name: String, _ unit: String = "", slider: ClosedRange<Double>? = nil,
                   tracks: Bool = false) -> WalavideoAPI.NumericPresentation {
            .init(name: name, unit: unit, sliderRange: slider, integer: false, sliderTracksValue: tracks, requiresPositive: false)
        }
        switch self {
        case .volume:
            return [EffectAnimationKey.volume(id): shown(EffectDefinitionRegistry.definition(for: typeID)?.displayName ?? "", "%")]
        case .echo:
            return [EffectAnimationKey.interval(id): shown(WStrings.echoInterval, WStrings.sec, slider: 0.0001...2),
                    EffectAnimationKey.echoFeedback(id): shown(WStrings.echoFeedback, "%", slider: 0...99.9),
                    EffectAnimationKey.echoVolume(id): shown(WStrings.echoVolume, "%", slider: 0...100, tracks: true)]
        case let .equalizer(settings):
            let format = { (frequency: Double) in frequency.formatted(.number.precision(.significantDigits(1...16))) }
            var result = [EffectAnimationKey.equalizerGain(id, boundaryID: nil):
                            shown(WStrings.audioBandLowest(format(settings.boundaries[0].frequency)), "dB", slider: -24...24, tracks: true)]
            for (index, boundary) in settings.boundaries.enumerated() {
                let name = index + 1 < settings.boundaries.count
                    ? WStrings.audioBandRange(format(boundary.frequency), format(settings.boundaries[index + 1].frequency))
                    : WStrings.audioBandHighest(format(boundary.frequency))
                result[EffectAnimationKey.equalizerGain(id, boundaryID: boundary.id)] = shown(name, "dB", slider: -24...24, tracks: true)
            }
            return result
        case .pitchShift:
            return [EffectAnimationKey.pitchShift(id): shown(WStrings.pitchShiftAmount, "cent", slider: -1200...1200, tracks: true)]
        case .vibrato:
            return [EffectAnimationKey.vibratoIntensity(id): shown(WStrings.vibratoIntensity, "%", slider: 0...100),
                    EffectAnimationKey.vibratoWidth(id): shown(WStrings.vibratoWidth, "ms", slider: 0...100),
                    EffectAnimationKey.vibratoRate(id): shown(WStrings.vibratoRate, "Hz", slider: 0...20, tracks: true)]
        case .frequencyFilter:
            return [EffectAnimationKey.frequency(id): shown(WStrings.audioFrequency, "Hz", slider: 20...Double(Float(24000).nextDown)),
                    EffectAnimationKey.filterQ(id): shown(WStrings.audioFilterQ, slider: 0.01...10, tracks: true),
                    EffectAnimationKey.filterGain(id): shown(WStrings.audioFilterGain, "dB", slider: -24...24, tracks: true)]
        case .spatial:
            let key = { (parameter: SpatialAudioParameter) in parameter.animationKey(id) }
            return [key(.amount): shown(WStrings.responseAmount, "%", slider: 0...100),
                    key(.delay): shown(WStrings.responseDelay, WStrings.sec, slider: 0...1, tracks: true),
                    key(.azimuth): shown(WStrings.spatialAzimuth, "°", slider: -180...180, tracks: true),
                    key(.elevation): shown(WStrings.spatialElevation, "°", slider: -90...90),
                    key(.roll): shown(WStrings.spatialRoll, "°", slider: -180...180, tracks: true),
                    key(.spread): shown(WStrings.spatialSpread, "°", slider: 0...180)]
        case .sourceSeparation:
            return [:]
        }
    }
}

/// One audio processing step in the shared effect list.
public struct AudioEffect: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var isEnabled: Bool
    public var settings: AudioEffectSettings

    public var typeID: EffectTypeID { settings.typeID }

    public init(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        settings: AudioEffectSettings
    ) {
        self.id = id
        self.isEnabled = isEnabled
        self.settings = settings
    }

    public var displayName: String {
        EffectDefinitionRegistry.definition(for: typeID)?.displayName ?? typeID.rawValue
    }

    public func duplicated() -> AudioEffect {
        var copy = self
        copy.id = UUID()
        return copy
    }

}

/// Source-time rate of the object it is attached to. It knows neither the object nor other effects.
public struct SpeedEffect: Identifiable, Codable, Sendable, Equatable, Hashable {
    /// The edit-rate range supported by Apple's time-pitch algorithms (AVAudioProcessingSettings.h).
    public static let speedPercentRange: ClosedRange<Double> = 100.0 / 32...100.0 * 32

    public var id: UUID
    public var isEnabled: Bool
    public var speedPercent: Double
    public var preservesPitch: Bool

    public var typeID: EffectTypeID { .speed }

    public init(id: UUID = UUID(), isEnabled: Bool = true,
                speedPercent: Double = 100, preservesPitch: Bool = true) {
        self.id = id
        self.isEnabled = isEnabled
        self.speedPercent = speedPercent
        self.preservesPitch = preservesPitch
    }

    public var displayName: String {
        EffectDefinitionRegistry.definition(for: typeID)?.displayName ?? typeID.rawValue
    }
}

/// エフェクト共通キーフレーム列の安定したキー。
public enum EffectAnimationKey {
    public static func prefix(_ effectID: UUID) -> String {
        "effect.\(effectID.uuidString)."
    }

    /// The effect a key belongs to, nil for a key of anything else.
    public static func effectID(in key: String) -> UUID? {
        let parts = key.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "effect" else { return nil }
        return UUID(uuidString: String(parts[1]))
    }

    /// The same item of another effect.
    public static func key(_ key: String, of effectID: UUID, movedTo other: UUID) -> String {
        guard key.hasPrefix(prefix(effectID)) else { return key }
        return prefix(other) + key.dropFirst(prefix(effectID).count)
    }

    public static func colorTarget(_ target: AnimatedColorTarget, of effectID: UUID,
                                   movedTo other: UUID) -> AnimatedColorTarget {
        AnimatedColorTarget(rawValue: key(target.rawValue, of: effectID, movedTo: other))
    }

    public static func colorTarget(_ effectID: UUID) -> AnimatedColorTarget {
        AnimatedColorTarget(rawValue: prefix(effectID) + "color")
    }

    public static func darkColorTarget(_ effectID: UUID) -> AnimatedColorTarget {
        AnimatedColorTarget(rawValue: prefix(effectID) + "darkColor")
    }

    public static func width(_ effectID: UUID) -> String { prefix(effectID) + "width" }
    public static func spread(_ effectID: UUID) -> String { prefix(effectID) + "spread" }
    public static func radius(_ effectID: UUID) -> String { prefix(effectID) + "radius" }
    public static func exposure(_ effectID: UUID) -> String { prefix(effectID) + "exposure" }
    public static func contrast(_ effectID: UUID) -> String { prefix(effectID) + "contrast" }
    public static func saturation(_ effectID: UUID) -> String { prefix(effectID) + "saturation" }
    public static func hue(_ effectID: UUID) -> String { prefix(effectID) + "hue" }
    public static func temperature(_ effectID: UUID) -> String { prefix(effectID) + "temperature" }
    public static func strength(_ effectID: UUID) -> String { prefix(effectID) + "strength" }
    public static func hueTolerance(_ effectID: UUID) -> String { prefix(effectID) + "hueTolerance" }
    public static func saturationTolerance(_ effectID: UUID) -> String { prefix(effectID) + "saturationTolerance" }
    public static func softness(_ effectID: UUID) -> String { prefix(effectID) + "softness" }
    public static func interval(_ effectID: UUID) -> String { prefix(effectID) + "interval" }
    public static func halfLife(_ effectID: UUID) -> String { prefix(effectID) + "halfLife" }
    public static func miterLimitAngle(_ effectID: UUID) -> String {
        prefix(effectID) + "miterLimitAngle"
    }

    public static func gradientCenterX(_ effectID: UUID) -> String { colorTarget(effectID).gradientCenterX }
    public static func gradientCenterY(_ effectID: UUID) -> String { colorTarget(effectID).gradientCenterY }
    public static func gradientAngle(_ effectID: UUID) -> String { colorTarget(effectID).gradientAngle }
    public static func gradientWidth(_ effectID: UUID) -> String { colorTarget(effectID).gradientWidth }
    public static func gradientHeight(_ effectID: UUID) -> String { colorTarget(effectID).gradientHeight }
    public static func positionX(_ effectID: UUID) -> String {
        prefix(effectID) + "position.x"
    }
    public static func positionY(_ effectID: UUID) -> String {
        prefix(effectID) + "position.y"
    }
    public static func amplitudeX(_ effectID: UUID) -> String { prefix(effectID) + "amplitude.x" }
    public static func amplitudeY(_ effectID: UUID) -> String { prefix(effectID) + "amplitude.y" }
    public static func period(_ effectID: UUID) -> String { prefix(effectID) + "period" }
    public static func amplitudeToleranceX(_ effectID: UUID) -> String { prefix(effectID) + "amplitudeTolerance.x" }
    public static func amplitudeToleranceY(_ effectID: UUID) -> String { prefix(effectID) + "amplitudeTolerance.y" }
    public static func equalizerGain(_ effectID: UUID, boundaryID: UUID?) -> String {
        prefix(effectID) + "equalizer.gain." + (boundaryID?.uuidString ?? "lowest")
    }
    public static func frequency(_ effectID: UUID) -> String { prefix(effectID) + "frequency" }
    public static func filterQ(_ effectID: UUID) -> String { prefix(effectID) + "q" }
    public static func filterGain(_ effectID: UUID) -> String { prefix(effectID) + "gain" }
    public static func echoFeedback(_ effectID: UUID) -> String { prefix(effectID) + "feedback" }
    public static func echoVolume(_ effectID: UUID) -> String { prefix(effectID) + "echoVolume" }
    public static func pitchShift(_ effectID: UUID) -> String { prefix(effectID) + "pitchShift" }
    public static func vibratoIntensity(_ effectID: UUID) -> String { prefix(effectID) + "vibratoIntensity" }
    public static func vibratoWidth(_ effectID: UUID) -> String { prefix(effectID) + "vibratoWidth" }
    public static func vibratoRate(_ effectID: UUID) -> String { prefix(effectID) + "vibratoRate" }
    public static func volume(_ effectID: UUID) -> String { prefix(effectID) + "volume" }
    public static func speed(_ effectID: UUID) -> String { prefix(effectID) + "speed" }

    public static func opacity(_ effectID: UUID) -> String {
        prefix(effectID) + "opacity"
    }
    public static func rotation(_ effectID: UUID) -> String {
        prefix(effectID) + "rotation"
    }
    public static func scale(_ effectID: UUID) -> String {
        prefix(effectID) + "scale"
    }
    public static func scaleX(_ effectID: UUID) -> String {
        prefix(effectID) + "scale.x"
    }
    public static func scaleY(_ effectID: UUID) -> String {
        prefix(effectID) + "scale.y"
    }
    public static func gradientStopPosition(_ effectID: UUID, stopID: UUID) -> String {
        colorTarget(effectID).gradientStopPosition(stopID)
    }

    public static func referencedEffectID(in key: String) -> UUID? {
        let prefix = "effect."
        guard key.hasPrefix(prefix) else { return nil }
        let remainder = key.dropFirst(prefix.count)
        guard let separator = remainder.firstIndex(of: ".") else { return nil }
        return UUID(uuidString: String(remainder[..<separator]))
    }

    public static func isEffectKey(_ key: String) -> Bool {
        key.hasPrefix("effect.")
    }
}

public extension ObjectKind {
    var supportsVideoEffects: Bool { EffectGroup.decoration.supports(self) }
    var supportsAudioEffects: Bool { EffectGroup.audio.supports(self) }
    var supportsSpeedEffects: Bool { EffectGroup.speed.supports(self) }

    func supports(_ definition: EffectDefinitionDescriptor) -> Bool {
        definition.groupID.supports(self)
    }

    func supports(_ effect: ObjectEffect) -> Bool {
        effect.groupID.supports(self)
    }
}

/// The single ordered collection stored by an object. Processing still uses typed settings.
public enum ObjectEffect: Codable, Sendable, Equatable, Hashable, Identifiable {
    case video(VideoEffect)
    case audio(AudioEffect)
    case speed(SpeedEffect)

    public var id: UUID {
        get {
            switch self {
            case .video(let effect): effect.id
            case .audio(let effect): effect.id
            case .speed(let effect): effect.id
            }
        }
        set {
            switch self {
            case .video(var effect): effect.id = newValue; self = .video(effect)
            case .audio(var effect): effect.id = newValue; self = .audio(effect)
            case .speed(var effect): effect.id = newValue; self = .speed(effect)
            }
        }
    }
    public var isEnabled: Bool {
        get {
            switch self {
            case .video(let effect): effect.isEnabled
            case .audio(let effect): effect.isEnabled
            case .speed(let effect): effect.isEnabled
            }
        }
        set {
            switch self {
            case .video(var effect): effect.isEnabled = newValue; self = .video(effect)
            case .audio(var effect): effect.isEnabled = newValue; self = .audio(effect)
            case .speed(var effect): effect.isEnabled = newValue; self = .speed(effect)
            }
        }
    }
    public var typeID: EffectTypeID {
        switch self {
        case .video(let effect): effect.typeID
        case .audio(let effect): effect.typeID
        case .speed(let effect): effect.typeID
        }
    }
    public var displayName: String {
        switch self {
        case .video(let effect): effect.displayName
        case .audio(let effect): effect.displayName
        case .speed(let effect): effect.displayName
        }
    }
    public var groupID: EffectGroup {
        switch self {
        case .video: EffectDefinitionRegistry.definition(for: typeID)?.groupID ?? .decoration
        case .audio: .audio
        case .speed: .speed
        }
    }
    public var video: VideoEffect? { if case .video(let effect) = self { effect } else { nil } }
    public var audio: AudioEffect? { if case .audio(let effect) = self { effect } else { nil } }
    public var speed: SpeedEffect? { if case .speed(let effect) = self { effect } else { nil } }
}

public struct EffectTransfer: Codable, Sendable, Equatable {
    public var effects: [ObjectEffect]
    public var animationTimeline: ObjectAnimationTimeline?

    public init(effects: [ObjectEffect], animationTimeline: ObjectAnimationTimeline?) {
        self.effects = effects
        self.animationTimeline = animationTimeline
    }
}

private enum EffectTransferError: Error {
    case animationKeyOutsideTransfer
    case duplicateRemappedAnimationKey
}

/// 専用クリップボードに含められるのは、同じペイロード内のエフェクトを
/// `effect.<UUID>.` で参照するトラックだけ。外部から細工された共通オブジェクトキーを
/// 貼り付けたり、再マップ後の辞書キーを衝突させたりしない。
private func remappedEffectTimeline(
    _ source: ObjectAnimationTimeline?,
    idPairs: [(source: UUID, destination: UUID)]
) throws -> ObjectAnimationTimeline? {
    guard var source else { return nil }

    func remappedKey(_ key: String) throws -> String {
        guard let pair = idPairs.first(where: {
            key.hasPrefix(EffectAnimationKey.prefix($0.source))
        }) else {
            throw EffectTransferError.animationKeyOutsideTransfer
        }
        let sourcePrefix = EffectAnimationKey.prefix(pair.source)
        return EffectAnimationKey.prefix(pair.destination)
            + String(key.dropFirst(sourcePrefix.count))
    }

    var properties: [String: ObjectPropertyAnimation] = [:]
    for (key, value) in source.properties {
        let key = try remappedKey(key)
        guard properties.updateValue(value, forKey: key) == nil else {
            throw EffectTransferError.duplicateRemappedAnimationKey
        }
    }
    var colorModels: [String: AnimatedColorModel] = [:]
    for (key, value) in source.colorModels {
        let key = try remappedKey(key)
        guard colorModels.updateValue(value, forKey: key) == nil else {
            throw EffectTransferError.duplicateRemappedAnimationKey
        }
    }
    guard !properties.isEmpty || !colorModels.isEmpty else { return nil }
    source.properties = properties
    source.colorModels = colorModels
    return source
}

public extension VideoEffectGeometry {
    /// Applies the enabled effects in their order. Every caller that follows a chain of effects
    /// goes through here, so that the arguments a stage receives do not depend on the caller.
    /// Returns what the stages did to the surface, composed in order.
    @discardableResult
    mutating func applyEnabled(_ effects: [VideoEffect], projectSize: CGSize = .zero,
                               includesPositionOffsets: Bool = true,
                               placementBoundaries: [UUID: SpatialObjectBoundary] = [:],
                               contourMeasurements: [UUID: ContourBoundaryMeasurement] = [:],
                               enclosureBoundaries: [UUID: [SpatialObjectBoundary]] = [:]) -> CGAffineTransform {
        var transform = CGAffineTransform.identity
        for effect in effects where effect.isEnabled {
            if let stage = apply(effect.settings, projectSize: projectSize,
                                 includesPositionOffsets: includesPositionOffsets,
                                 placementBoundary: placementBoundaries[effect.id],
                                 contourMeasurement: contourMeasurements[effect.id],
                                 enclosureBoundaries: enclosureBoundaries[effect.id] ?? []) {
                transform = transform.concatenating(stage)
            }
        }
        return transform
    }
}

public extension Object {
    /// エフェクト適用前の境界から、列全体の幾何を一度だけ評価する。
    func videoEffectGeometry(from baseBounds: CGRect, projectSize: CGSize = .zero,
                             includesPositionOffsets: Bool = true, placementBoundaries: [UUID: SpatialObjectBoundary] = [:],
                             contourMeasurements: [UUID: ContourBoundaryMeasurement] = [:],
                             enclosureBoundaries: [UUID: [SpatialObjectBoundary]] = [:],
                             followedBy stageEffects: [VideoEffect] = []) -> VideoEffectGeometry {
        var geometry = VideoEffectGeometry(
            bounds: baseBounds,
            yAxisPointsDown: true
        )
        geometry.setBoundaryCornerRadius(boundaryCornerRadius ?? 0)
        geometry.applyEnabled(boundaryVideoEffects + stageEffects, projectSize: projectSize,
                              includesPositionOffsets: includesPositionOffsets, placementBoundaries: placementBoundaries,
                              contourMeasurements: contourMeasurements, enclosureBoundaries: enclosureBoundaries)
        return geometry
    }

    func videoEffectObjectBounds(from baseBounds: CGRect, projectSize: CGSize = .zero,
                               placementBoundaries: [UUID: SpatialObjectBoundary] = [:]) -> CGRect {
        videoEffectGeometry(from: baseBounds, projectSize: projectSize, placementBoundaries: placementBoundaries).objectBounds
    }

    func effectTransfer(effectIDs: Set<UUID>) -> EffectTransfer {
        let selected = allEffects.filter { effectIDs.contains($0.id) }
        let prefixes = selected.map { EffectAnimationKey.prefix($0.id) }
        guard let animationTimeline else {
            return EffectTransfer(effects: selected, animationTimeline: nil)
        }
        let properties = animationTimeline.properties.filter { key, _ in
            prefixes.contains(where: key.hasPrefix)
        }
        let colorModels = animationTimeline.colorModels.filter { key, _ in
            prefixes.contains(where: key.hasPrefix)
        }
        let timeline = properties.isEmpty && colorModels.isEmpty ? nil : ObjectAnimationTimeline(
            keyframes: animationTimeline.keyframes,
            properties: properties,
            colorModels: colorModels
        )
        return EffectTransfer(effects: selected, animationTimeline: timeline)
    }

    /// 設定・表示状態・アニメーションだけを複製し、新しいUUIDで挿入する。
    @discardableResult
    mutating func insertEffectTransfer(
        _ transfer: EffectTransfer,
        at insertionIndex: Int,
        scope: EffectScope = .image
    ) -> [UUID] {
        let sourceIDs = transfer.effects.map(\.id)
        guard !transfer.effects.isEmpty,
              Set(sourceIDs).count == sourceIDs.count,
              transfer.effects.allSatisfy({ $0.groupID.supports(self, in: scope) })
        else { return [] }
        let idPairs = transfer.effects.map { (source: $0.id, destination: UUID()) }
        let remappedTimeline: ObjectAnimationTimeline?
        do {
            remappedTimeline = try remappedEffectTimeline(
                transfer.animationTimeline,
                idPairs: idPairs
            )
        } catch {
            return []
        }
        let copies = zip(transfer.effects, idPairs).map { source, pair -> ObjectEffect in
            var copy = source
            copy.id = pair.destination
            return copy
        }
        let index = min(max(0, insertionIndex), self[effects: scope].count)
        self[effects: scope].insert(contentsOf: copies, at: index)

        if let incoming = remappedTimeline {
            if var timeline = animationTimeline {
                timeline.mergeProperties(
                    from: incoming,
                    durationFrame: durationFrame
                )
                animationTimeline = timeline
            } else {
                var timeline = incoming
                timeline.normalize(durationFrame: durationFrame)
                animationTimeline = timeline
            }
        }

        return copies.map(\.id)
    }

    mutating func removeEffects(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        effects.removeAll { ids.contains($0.id) }
        regionEffects.removeAll { ids.contains($0.id) }
        interiorEffects.removeAll { ids.contains($0.id) }
        if var text {
            for index in text.partCustomizations.indices {
                text.partCustomizations[index].effects.removeAll { ids.contains($0.id) }
            }
            self.text = text
        }
        let prefixes = ids.map(EffectAnimationKey.prefix)
        if var timeline = animationTimeline {
            timeline.properties = timeline.properties.filter { key, _ in
                !prefixes.contains(where: key.hasPrefix)
            }
            timeline.colorModels = timeline.colorModels.filter { key, _ in
                !prefixes.contains(where: key.hasPrefix)
            }
            animationTimeline = timeline
        }
    }

    /// 選択中の相対順を保った一塊として移動する。
    mutating func moveEffects(ids: Set<UUID>, to destination: Int, scope: EffectScope = .image) {
        var effects = self[effects: scope]
        let selected = effects.filter { ids.contains($0.id) }
        guard !selected.isEmpty else { return }
        let beforeDestination = effects.prefix(min(max(0, destination), effects.count))
            .filter { ids.contains($0.id) }.count
        effects.removeAll { ids.contains($0.id) }
        let adjusted = min(max(0, destination - beforeDestination), effects.count)
        effects.insert(contentsOf: selected, at: adjusted)
        self[effects: scope] = effects
    }

}

extension VideoEffect {
    mutating func visitAnimatedNumbers(_ access: inout AnimatedNumberAccess) {
        let prefix = EffectAnimationKey.prefix(id) + "shape."
        /// The one name, unit and ranges a number shows with, read by the inspector, the field links and Insight.
        func shown(_ name: @autoclosure () -> String, _ unit: String = "", slider: ClosedRange<Double>? = nil,
                   tracks: Bool = false, positive: Bool = false,
                   input: ClosedRange<Double>? = nil) -> WalavideoAPI.NumericPresentation? {
            access.presentation(name(), unit, slider: slider, tracks: tracks, positive: positive, input: input)
        }
        func strength() -> WalavideoAPI.NumericPresentation? { shown(WStrings.effectStrength, "%", slider: 0...100) }
        if var content = settings.colorContent {
            access.colorContent(&content, target: EffectAnimationKey.colorTarget(id))
            settings.colorContent = content
        }
        if var origin = settings.storedBlurOrigin {
            for parameter in BlurOriginParameter.allCases {
                let unit = switch parameter {
                case .centerX, .centerY: origin.centerUnit == .percentage ? "%" : "px"
                case .aspectRatio, .polygonSides: ""
                default: "px"
                }
                access.number(&origin, parameter.animationKey(id), parameter.keyPath, presentation: shown(
                    parameter == .width && origin.shape.sizeSpec == .aspectRatio ? WStrings.size : parameter.displayName, unit))
            }
            // Inactive geometry keeps its stored values and can be evaluated on a drawing copy.
            if case .read = access.operation {
                if origin.usesShape { access.path(&origin.shape, prefix: prefix) }
            } else {
                access.path(&origin.shape, prefix: prefix)
            }
            settings.blurOrigin = origin
        }
        switch settings {
        case .applyScale, .contourBoundary: break
        case .fill(var s):
            access.number(&s, EffectAnimationKey.strength(id), \.effectStrengthPercent, presentation: strength())
            settings = .fill(s)
        case .outline(var s):
            access.number(&s, EffectAnimationKey.strength(id), \.effectStrengthPercent, presentation: strength())
            access.number(&s, EffectAnimationKey.width(id), \.width, minimum: 0, presentation: shown(WStrings.lineWidth, "px"))
            access.number(&s, EffectAnimationKey.miterLimitAngle(id), \.miterLimitAngleDegrees,
                          presentation: shown(WStrings.miterLimitAngle, "°", slider: 0.1...179.9))
            settings = .outline(s)
        case .shadow(var s):
            access.number(&s, EffectAnimationKey.strength(id), \.effectStrengthPercent, presentation: strength())
            access.number(&s, EffectAnimationKey.positionX(id), \.x, presentation: shown(WStrings.axisX, "px"))
            access.number(&s, EffectAnimationKey.positionY(id), \.y, presentation: shown(WStrings.axisY, "px"))
            access.number(&s, EffectAnimationKey.radius(id), \.radius, minimum: 0, storageMinimum: 0,
                          presentation: shown(WStrings.blurRadius, "px", slider: 0...100, tracks: true))
            access.number(&s, EffectAnimationKey.spread(id), \.spread,
                          presentation: shown(WStrings.shadowSpread, "px", slider: -100...100, tracks: true))
            settings = .shadow(s)
        case .shapeCutout(var s):
            for p in ShapeCutoutParameter.allCases {
                let range: ClosedRange<Double>? = switch p {
                case .width, .height: 0...1000
                case .cornerRadius, .cornerRadiusTopLeft, .cornerRadiusTopRight, .cornerRadiusBottomLeft,
                     .cornerRadiusBottomRight: 0...100
                case .polygonSides: 3...24
                case .x, .y: -1000...1000
                case .aspectRatio: nil
                }
                access.number(&s, p.animationKey(id), p.keyPath, presentation: shown(
                    p == .width && s.shape.sizeSpec == .aspectRatio ? WStrings.size : p.displayName,
                    p == .aspectRatio || p == .polygonSides ? "" : "px", slider: range, tracks: range != nil))
            }
            access.path(&s.shape, prefix: prefix)
            settings = .shapeCutout(s)
        case .clipping(var s):
            for p in ClippingParameter.allCases {
                access.number(&s, p.animationKey(id), p.keyPath,
                              presentation: shown(p.displayName, "px", slider: -1000...1000, tracks: true))
            }
            settings = .clipping(s)
        case .contourMorph(var s):
            for p in ContourMorphParameter.allCases {
                let unit = switch p {
                case .amountMapStrength, .amount, .scalePercent, .speedPercent, .startOffset, .pointPairStrength,
                     .cornerRetention, .smoothness, .areaPreservation, .patternUniformity, .fixedStrength: "%"
                case .rotationDegrees: "°"
                case .timeShiftSeconds, .referenceSeconds, .timeOffsetSeconds: WStrings.sec
                case .threshold, .aspect, .aspectRatio, .polygonSides, .mergeTarget: ""
                case .minimumRegion: "px²"
                default: "px"
                }
                access.number(&s, p.animationKey(id), p.keyPath, presentation: shown(
                    p == .width && s.shape.sizeSpec == .aspectRatio ? WStrings.size : p.displayName, unit))
            }
            s.visitPointScalars(effectID: id, &access)
            access.path(&s.shape, prefix: prefix)
            settings = .contourMorph(s)
        case .vectorFieldWarp(var s):
            s.visitAnimatedNumbers(effectID: id, &access)
            settings = .vectorFieldWarp(s)
        case .meshWarp(var s):
            s.visitAnimatedNumbers(effectID: id, &access)
            settings = .meshWarp(s)
        case .displacementMap(var s):
            for p in DisplacementParameter.allCases {
                let unit = switch p {
                case .displacementX, .displacementY, .displacementZ, .x, .y, .size, .blurRadius: "px"
                case .scaleAmount, .speedPercent: "%"
                case .scaleAspect, .rotationAmount, .aspect: ""
                case .sourceOffsetSeconds: WStrings.sec
                case .rotationDegrees: "°"
                }
                access.number(&s, p.animationKey(id), p.keyPath,
                              presentation: shown(p.displayName, unit, slider: p == .blurRadius ? 0...100 : nil))
            }
            settings = .displacementMap(s)
        case .fold(var s):
            func presentation(_ name: @autoclosure () -> String, _ unit: String = "") -> WalavideoAPI.NumericPresentation? {
                guard case .definitions = access.operation else { return nil }
                return .init(name: name(), unit: unit, sliderRange: nil, integer: false,
                             sliderTracksValue: false, requiresPositive: false)
            }
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.amount", \.amountPercent,
                minimum: -100, maximum: 100, storageMinimum: -100, storageMaximum: 100,
                presentation: presentation(WStrings.foldOpening, "%"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.creaseX", \.creaseX,
                presentation: presentation(WStrings.foldCreaseX, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.creaseY", \.creaseY,
                presentation: presentation(WStrings.foldCreaseY, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.creaseAngle", \.creaseAngleDegrees,
                presentation: presentation(WStrings.angle, "°"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.curvatureWidth", \.curvatureWidth,
                presentation: presentation(WStrings.foldCurvature, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.perspective", \.perspective,
                presentation: presentation(WStrings.foldPerspective))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.backBrightness", \.backBrightnessPercent,
                presentation: presentation(WStrings.foldBackBrightness, "%"))
            // The back's place and size use the same names as the other positions and sizes (2026-12-06, the design lead).
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.backPositionX", \.backPositionX,
                presentation: presentation(WStrings.foldCreaseX, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.backPositionY", \.backPositionY,
                presentation: presentation(WStrings.foldCreaseY, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.backSize", \.backSizePercent,
                presentation: presentation(WStrings.size, "%"), unit: "%")
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.opacityStrength", \.opacity.strengthPercent,
                presentation: presentation(WStrings.depthFadeStrength, "%"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.opacityStart", \.opacity.startDistance,
                presentation: presentation(WStrings.depthFadeStart, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.opacityEnd", \.opacity.endDistance,
                presentation: presentation(WStrings.depthFadeEnd, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.blurStrength", \.lensBlur.strengthPercent,
                presentation: presentation(WStrings.surfaceLensStrength, "%"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.blurStart", \.lensBlur.startDistance,
                presentation: presentation(WStrings.surfaceLensStart, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "fold.blurMaximum", \.lensBlur.maximumDistance,
                presentation: presentation(WStrings.surfaceLensMaximum, "px"))
            settings = .fold(s)
        case .adhesion(var s):
            func presentation(_ name: @autoclosure () -> String, _ unit: String = "") -> WalavideoAPI.NumericPresentation? {
                guard case .definitions = access.operation else { return nil }
                return .init(name: name(), unit: unit, sliderRange: nil, integer: false,
                             sliderTracksValue: false, requiresPositive: false)
            }
            access.number(&s, EffectAnimationKey.prefix(id) + "adhesion.amount", \.amountPercent,
                minimum: 0, maximum: 100, storageMinimum: 0, storageMaximum: 100,
                presentation: presentation(WStrings.adhesionAmount, "%"))
            access.number(&s, EffectAnimationKey.prefix(id) + "adhesion.strength", \.strength,
                presentation: presentation(WStrings.effectStrength, "%"))
            access.number(&s, EffectAnimationKey.prefix(id) + "adhesion.opacityStrength", \.opacity.strengthPercent,
                presentation: presentation(WStrings.depthFadeStrength, "%"))
            access.number(&s, EffectAnimationKey.prefix(id) + "adhesion.opacityStart", \.opacity.startDistance,
                presentation: presentation(WStrings.depthFadeStart, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "adhesion.opacityEnd", \.opacity.endDistance,
                presentation: presentation(WStrings.depthFadeEnd, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "adhesion.blurStrength", \.lensBlur.strengthPercent,
                presentation: presentation(WStrings.surfaceLensStrength, "%"))
            access.number(&s, EffectAnimationKey.prefix(id) + "adhesion.blurStart", \.lensBlur.startDistance,
                presentation: presentation(WStrings.surfaceLensStart, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "adhesion.blurMaximum", \.lensBlur.maximumDistance,
                presentation: presentation(WStrings.surfaceLensMaximum, "px"))
            if case let .map(source, storedPlayback, storedPlacement) = s.contact {
                var playback = storedPlayback
                var placement = storedPlacement
                access.number(&playback, EffectAnimationKey.prefix(id) + "adhesion.sourceOffsetSeconds", \.sourceOffsetSeconds)
                access.number(&playback, EffectAnimationKey.prefix(id) + "adhesion.speedPercent", \.speedPercent, unit: "%")
                access.number(&placement, EffectAnimationKey.prefix(id) + "adhesion.mapX", \.x,
                    presentation: presentation(WStrings.adhesionOriginX, "px"))
                access.number(&placement, EffectAnimationKey.prefix(id) + "adhesion.mapY", \.y,
                    presentation: presentation(WStrings.adhesionOriginY, "px"))
                access.number(&placement, EffectAnimationKey.prefix(id) + "adhesion.mapAngle", \.rotationDegrees,
                    presentation: presentation(WStrings.adhesionOriginRotation, "°"))
                access.number(&placement, EffectAnimationKey.prefix(id) + "adhesion.mapSize", \.size)
                access.number(&placement, EffectAnimationKey.prefix(id) + "adhesion.mapAspect", \.aspect)
                s.contact = .map(source, playback: playback, placement: placement)
            } else if case let .shape(storedShape, x, y, angle) = s.contact {
                var shape = storedShape
                var positionX = x, positionY = y, rotation = angle
                access.number(&positionX, EffectAnimationKey.prefix(id) + "adhesion.contactX", \.self,
                    presentation: presentation(WStrings.adhesionOriginX, "px"))
                access.number(&positionY, EffectAnimationKey.prefix(id) + "adhesion.contactY", \.self,
                    presentation: presentation(WStrings.adhesionOriginY, "px"))
                access.number(&rotation, EffectAnimationKey.prefix(id) + "adhesion.contactAngle", \.self,
                    presentation: presentation(WStrings.adhesionOriginRotation, "°"))
                shape.visitAnimatedNumbers(&access, prefix: EffectAnimationKey.prefix(id) + "shape.")
                s.contact = .shape(shape, positionX: positionX, positionY: positionY, rotationDegrees: rotation)
            }
            settings = .adhesion(s)
        case .glow(var s):
            access.color(&s.color, target: EffectAnimationKey.colorTarget(id))
            for p in GlowParameter.allCases {
                let presentation = switch p {
                case .intensityPercent: shown(p.displayName, "%", slider: 0...400, tracks: true)
                case .radius: shown(p.displayName, "px")
                case .threshold: shown(p.displayName)
                }
                access.number(&s, p.animationKey(id), p.keyPath, presentation: presentation)
            }
            settings = .glow(s)
        case .lensBlur(var s):
            for p in LensBlurParameter.allCases {
                let presentation: WalavideoAPI.NumericPresentation? = switch p {
                case .radius: shown(WStrings.blurRadius, "px", slider: 0...100)
                case .flowAmount: shown(WStrings.lensBlurFlowAmount,
                                        s.flow == .radial && s.flowUnit == .percentage ? "%" : "px", slider: 0...100)
                case .angleDegrees: shown(WStrings.blurDirection, "°")
                case .distance: shown(WStrings.lensBlurDistanceAmount, "px", slider: 1...1000)
                }
                access.number(&s, p.animationKey(id), p.keyPath, presentation: presentation)
            }
            settings = .lensBlur(s)
        case .blur(var s):
            access.number(&s, EffectAnimationKey.radius(id), \.radius, minimum: 0, storageMinimum: 0,
                          presentation: shown(WStrings.blurRadius, "px", slider: 0...100, tracks: true))
            settings = .blur(s)
        case .blendWithBackground(var s):
            access.number(&s, EffectAnimationKey.radius(id), \.radius, minimum: 0, storageMinimum: 0,
                          presentation: shown(WStrings.blendWithBackgroundBlurRadius, "px", slider: 0...100, tracks: true))
            access.number(&s, EffectAnimationKey.strength(id), \.effectStrengthPercent, presentation: strength())
            settings = .blendWithBackground(s)
        case .directionalBlur(var s):
            for p in DirectionalBlurParameter.allCases {
                access.number(&s, p.animationKey(id), p.keyPath, presentation: shown(p.displayName, p == .intensity ? "px" : "°"))
            }
            settings = .directionalBlur(s)
        case .radialBlur(var s):
            for p in RadialBlurParameter.allCases {
                access.number(&s, p.animationKey(id), p.keyPath, presentation: shown(
                    p.displayName, p == .intensity ? "px" : (s.centerUnit == .percentage ? "%" : "px")))
            }
            settings = .radialBlur(s)
        case .mosaic(var s):
            for p in MosaicParameter.allCases {
                let unit = switch p {
                case .size: s.sizeUnit == .percentage ? "%" : "px"
                case .ratio: "%"
                case .centerX, .centerY: s.centerUnit == .percentage ? "%" : "px"
                }
                access.number(&s, p.animationKey(id), p.keyPath,
                              presentation: shown(p.displayName, unit, positive: p == .size || p == .ratio))
            }
            settings = .mosaic(s)
        case .noise(var s):
            access.number(&s, EffectAnimationKey.strength(id), \.effectStrengthPercent, presentation: strength())
            let centerUnit = s.centerUnit == .percentage ? "%" : "px"
            for p in NoiseParameter.allCases {
                let presentation: WalavideoAPI.NumericPresentation? = switch p {
                case .grainSize: shown(WStrings.noiseGrainSize, "px", positive: true)
                case .centerX: shown(WStrings.noiseCenterX, centerUnit)
                case .centerY: shown(WStrings.noiseCenterY, centerUnit)
                case .switchInterval: shown(WStrings.noiseSwitchInterval, WStrings.frames)
                }
                access.number(&s, p.animationKey(id), p.keyPath, presentation: presentation)
            }
            settings = .noise(s)
        case .colorAdjustment(var s):
            access.number(&s, EffectAnimationKey.exposure(id), \.exposureEV,
                          presentation: shown(WStrings.exposure, "EV", slider: -5...5, tracks: true))
            access.number(&s, EffectAnimationKey.contrast(id), \.contrastPercent,
                          presentation: shown(WStrings.contrast, "%", slider: 0...200, tracks: true))
            access.number(&s, EffectAnimationKey.saturation(id), \.saturationPercent,
                          presentation: shown(WStrings.saturation, "%", slider: 0...200, tracks: true))
            access.number(&s, EffectAnimationKey.hue(id), \.hueDegrees,
                          presentation: shown(WStrings.hue, "°", slider: 0...360, tracks: true))
            let temperatures = ColorAdjustmentEffectSettings.temperatureRangeKelvin
            access.number(&s, EffectAnimationKey.temperature(id), \.temperatureKelvin,
                          presentation: shown(WStrings.colorTemperature, "K", slider: temperatures, input: temperatures))
            settings = .colorAdjustment(s)
        case .luminanceKey(var s):
            for p in LuminanceKeyParameter.allCases {
                access.number(&s, p.animationKey(id), p.keyPath, presentation: shown(p.displayName, slider: 0...4096, tracks: true))
            }
            settings = .luminanceKey(s)
        case .binarize(var s):
            access.color(&s.brightColor, target: EffectAnimationKey.colorTarget(id))
            access.color(&s.darkColor, target: EffectAnimationKey.darkColorTarget(id))
            for p in BinarizeParameter.allCases {
                access.number(&s, p.animationKey(id), p.keyPath,
                              presentation: shown(WStrings.binarizeThreshold, slider: 0...4096, tracks: true))
            }
            settings = .binarize(s)
        case .chromaKey(var s):
            access.color(&s.color, target: EffectAnimationKey.colorTarget(id))
            access.number(&s, EffectAnimationKey.hueTolerance(id), \.hueToleranceDegrees,
                          presentation: shown(WStrings.chromaKeyHueTolerance, "°", slider: 0...180, tracks: true))
            access.number(&s, EffectAnimationKey.saturationTolerance(id), \.saturationTolerancePercent,
                          presentation: shown(WStrings.chromaKeySaturationTolerance, "%", slider: 0...100, tracks: true))
            access.number(&s, EffectAnimationKey.softness(id), \.softnessPercent,
                          presentation: shown(WStrings.chromaKeySoftness, "%", slider: 0...100, tracks: true))
            settings = .chromaKey(s)
        case .pixelScale(var s):
            for p in PixelScaleParameter.allCases {
                access.number(&s, p.animationKey(id), p.keyPath, presentation: shown(p.displayName, "px", positive: true))
            }
            settings = .pixelScale(s)
        case .chromaticAberration(var s):
            for p in ChromaticAberrationParameter.allCases {
                let unit = switch p {
                case .redX, .greenX, .blueX, .redY, .greenY, .blueY: "px"
                case .redScale, .greenScale, .blueScale: "%"
                case .centerX, .centerY: s.centerUnit == .percentage ? "%" : "px"
                }
                access.number(&s, p.animationKey(id), p.keyPath, presentation: shown(
                    p.displayName, unit, positive: p == .redScale || p == .greenScale || p == .blueScale))
            }
            settings = .chromaticAberration(s)
        case .spillSuppression(var s):
            access.color(&s.color, target: EffectAnimationKey.colorTarget(id))
            access.number(&s, EffectAnimationKey.strength(id), \.strengthPercent,
                          presentation: shown(WStrings.spillSuppressionAmount, "%", slider: 0...100, tracks: true))
            settings = .spillSuppression(s)
        case .placement(var s):
            // Named here; the inspector shows these in percent or pixels by the effect's unit setting.
            for p in PlacementParameter.allCases { access.number(&s, p.animationKey(id), p.keyPath, presentation: shown(p.displayName)) }
            settings = .placement(s)
        case .enclosure(var s):
            for p in EnclosureParameter.allCases {
                access.number(&s, p.animationKey(id), p.keyPath, minimum: p.minimum, storageMinimum: p.minimum,
                              presentation: shown(p.displayName, p.unit))
            }
            settings = .enclosure(s)
        case .position(var s):
            for p in PositionParameter.allCases { access.number(&s, p.animationKey(id), p.keyPath, presentation: shown(p.displayName)) }
            settings = .position(s)
        case .randomMove(var s):
            access.number(&s, EffectAnimationKey.amplitudeX(id), \.amplitudeX, presentation: shown(WStrings.randomMoveAmplitudeX, "px"))
            access.number(&s, EffectAnimationKey.amplitudeY(id), \.amplitudeY, presentation: shown(WStrings.randomMoveAmplitudeY, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "amplitude.z", \.amplitudeZ,
                          presentation: shown(WStrings.randomMoveAmplitudeZ, "px"))
            access.number(&s, EffectAnimationKey.period(id), \.periodSeconds,
                          presentation: shown(WStrings.randomMovePeriod, WStrings.sec, slider: 0...10, tracks: true))
            access.number(&s, EffectAnimationKey.amplitudeToleranceX(id), \.amplitudeToleranceX,
                          presentation: shown(WStrings.randomMoveAmplitudeToleranceX, "px"))
            access.number(&s, EffectAnimationKey.amplitudeToleranceY(id), \.amplitudeToleranceY,
                          presentation: shown(WStrings.randomMoveAmplitudeToleranceY, "px"))
            access.number(&s, EffectAnimationKey.prefix(id) + "amplitudeTolerance.z", \.amplitudeToleranceZ,
                          presentation: shown(WStrings.randomMoveAmplitudeToleranceZ, "px"))
            settings = .randomMove(s)
        case .opacity(var s):
            access.number(&s, EffectAnimationKey.opacity(id), \.opacityPercent,
                          presentation: shown(WStrings.opacity, "%", slider: 0...100))
            settings = .opacity(s)
        case .afterimage(var s):
            access.number(&s, EffectAnimationKey.interval(id), \.intervalSeconds, minimum: 0)
            access.number(&s, EffectAnimationKey.halfLife(id), \.halfLifeSeconds, minimum: 0)
            settings = .afterimage(s)
        case .flip: break
        }
    }
}
