import Foundation
import CoreGraphics

/// オブジェクトの種別。
public enum ObjectKind: String, Codable, Sendable, CaseIterable {
    case video
    case audio
    case soundEffect
    case image
    case vectorImage
    case text
    case shape       // 図形(Apple 純正の連続角丸で描画)
    case variable
    case computation
    case random
    case branch
    case tableCell
    case character   // キャラクター
    case spaceReference
    case partialEffect
    case screenCopy
    case camera
    case parallelLight
    case groupControl

    /// Character layers are created by the folder operation.
    public var canInsertEmpty: Bool { self != .character }

    /// Created only with the values of its settings, never from an empty object: no default exists.
    public var requiresExplicitValues: Bool { self == .groupControl }

    public static let valueObjectKinds: [Self] = [.computation, .random, .branch, .tableCell, .variable]

    /// The type's label when the object has no name of its own.
    public var displayName: String {
        switch self {
        case .spaceReference: WStrings.spaceReference
        case .video: WStrings.video
        case .image: WStrings.image
        case .vectorImage: WStrings.vectorImage
        case .shape: WStrings.shape
        case .partialEffect: WStrings.partialEffect
        case .screenCopy: WStrings.screenCopy
        case .camera: WStrings.spatialCamera
        case .parallelLight: WStrings.parallelLight
        case .groupControl: WStrings.groupControl
        case .audio: WStrings.unnamedAudio
        case .soundEffect: WStrings.aiSoundEffect
        case .text: WStrings.unnamedText
        case .computation: WStrings.computation
        case .random: WStrings.random
        // No label is written for these kinds. A name comes from whoever creates the object, and no
        // screen shows this one.
        case .branch: WStrings.conditionalBranch
        case .tableCell: WStrings.extractTableCell
        case .variable: WStrings.variable
        case .character: WStrings.unnamedCharacter
        }
    }
}

/// Separate image inputs, evaluated by the same effect pipeline.
public enum EffectScope: Sendable, Equatable {
    case image
    case region
    case textPartCustomization(UUID)
    /// The effects each target of a group control receives before the targets are composited.
    case groupInterior
}

/// レイヤー上に載るオブジェクト。時間はフレーム(Int)基準([docs/features/object-model.md])。
///
/// 種別ごとに使うペイロードが異なる(未使用のものは nil):
/// - `.shape`: `shape` + `videoEffects`
/// - `.text`: `text`
/// - `.video`: `media` + `mediaParams`(速度/ループ)
/// - `.image`: `media`
/// - `.vectorImage`: `media`（SVG）
/// - `.spaceReference`: a reference to content owned by Project.
public struct Object: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var kind: ObjectKind
    /// オブジェクト名(自由入力)。インスペクタ／クリップ表示用。
    public var name: String
    /// オブジェクトの色(タイムライン表示色。塗り色とは別)。
    public var color: OKLCHColor
    /// メモ(自由入力)。
    public var memo: String
    /// 開始位置(フレーム)。アニメーション非対応。
    public var startFrame: Int
    /// 長さ(フレーム)。アニメーション非対応。動画/音声など元長が決まる素材は伸長不可(制御は M3)。
    public var durationFrame: Int
    /// 合成モード。
    public var blendMode: BlendMode
    /// 非表示。
    public var isHidden: Bool
    public var participatesInGroupControl: Bool
    public var boundaryCornerRadius: Double?
    public var spaceID: UUID?
    public var spacePlayback: SpacePlayback?

    // 種別ごとのペイロード(未使用は nil)
    public var shape: ShapeSpec?
    public var media: MediaRef?
    public var mediaParams: MediaParams?
    public var mediaParamsValue: MediaParams {
        get { mediaParams ?? MediaParams() }
        set { mediaParams = newValue }
    }
    public var tachie: TachiePlayback?
    /// 文字列と範囲別テキスト書式。`.text` 以外では nil。
    public var text: TextSpec?
    public var soundEffect: SoundEffectSpec?
    public var partialEffect: PartialEffectSettings?
    public var groupControl: GroupControlSettings?
    public var screenCopy: ScreenCopySettings?
    /// The single value supplied by a variable object.
    public var variableValue: GraphValue?
    public var calculation: GraphCalculation.Settings?

    public var graphCalculation: GraphCalculation? {
        calculation.map { GraphCalculation(id: id, kind: $0.kind, inputs: $0.inputs) }
    }
    /// オブジェクト共通・整数フレーム基準キーフレーム。
    public var animationTimeline: ObjectAnimationTimeline?
    /// The authoritative effect order for the image input (backdrop for a partial effect).
    public var effects: [ObjectEffect]
    /// Effects on the partial effect's region image, whose alpha is the final mask.
    public var regionEffects: [ObjectEffect]
    /// The interior list of a group control. Its body list is `effects`.
    public var interiorEffects: [ObjectEffect]
    public var allEffects: [ObjectEffect] {
        var result = effects + regionEffects + interiorEffects
        forEachTextEffectList { result.append(contentsOf: $0.lazy.map(ObjectEffect.video)) }
        return result
    }
    public var effectScopes: [EffectScope] {
        [.image, .region, .groupInterior] + (text?.partCustomizations.map { .textPartCustomization($0.id) } ?? [])
    }

    public func effectScope(containing id: UUID) -> EffectScope? {
        effectScopes.first { self[effects: $0].contains { $0.id == id } }
    }
    public subscript(effects scope: EffectScope) -> [ObjectEffect] {
        get {
            switch scope {
            case .image: effects
            case .region: regionEffects
            case .groupInterior: interiorEffects
            case let .textPartCustomization(id):
                text?.partCustomizations.first { $0.id == id }?.effects.map(ObjectEffect.video) ?? []
            }
        }
        set {
            switch scope {
            case .image: effects = newValue
            case .region: regionEffects = newValue
            case .groupInterior: interiorEffects = newValue
            case let .textPartCustomization(id):
                guard let index = text?.partCustomizations.firstIndex(where: { $0.id == id }) else { return }
                text?.partCustomizations[index].effects = newValue.compactMap(\.video)
            }
        }
    }
    public var imageVideoEffects: [VideoEffect] { effects.compactMap(\.video) }
    public var boundaryVideoEffects: [VideoEffect] {
        kind == .partialEffect ? regionEffects.compactMap(\.video) : imageVideoEffects
    }
    public var measuresObjectBoundary: Bool {
        boundaryVideoEffects.contains { $0.isEnabled && $0.measuresContour }
    }

    /// Typed editors and reference/animation walkers visit both chains without moving their slots.
    /// Rendering evaluates imageVideoEffects and regionEffects separately.
    public var videoEffects: [VideoEffect] {
        get {
            var result = imageVideoEffects
            for case let .video(effect) in regionEffects + interiorEffects { result.append(effect) }
            return result
        }
        set { replaceEffects(where: { $0.video != nil }, with: newValue.map(ObjectEffect.video)) }
    }
    /// The timelines address effects by UUID, including those evaluated while preparing text.
    public var allVideoEffects: [VideoEffect] {
        var result = videoEffects
        forEachTextEffectList { result.append(contentsOf: $0) }
        return result
    }

    /// The source evaluates effects of its own, or carries drawings of the space it shows, so that
    /// what is drawn can lie outside what its boundary and its effect list say.
    public var sourceDrawsBeyondBoundary: Bool {
        kind == .spaceReference
            || text?.partCustomizations.contains(where: { $0.effects.contains(where: \.isEnabled) }) == true
    }

    private func forEachTextEffectList(_ visit: ([VideoEffect]) -> Void) {
        guard let parts = text?.partCustomizations else { return }
        var firstEffects: [UUID: [VideoEffect]] = [:]
        for part in parts {
            // Resolve a repeated scope ID to its first customization, as the scope subscript does.
            let list = firstEffects[part.id, default: part.effects]
            firstEffects[part.id] = list
            visit(list)
        }
    }

    mutating func updateVideoEffectValues(_ update: (inout VideoEffect) -> Void) {
        for scope in effectScopes {
            var effects = self[effects: scope]
            for index in effects.indices {
                guard var video = effects[index].video else { continue }
                update(&video)
                effects[index] = .video(video)
            }
            self[effects: scope] = effects
        }
    }

    mutating func updateEffectValues(id: UUID, _ update: (inout ObjectEffect) -> Void) {
        for scope in effectScopes {
            var effects = self[effects: scope]
            var updated = false
            for index in effects.indices where effects[index].id == id {
                update(&effects[index])
                updated = true
            }
            if updated { self[effects: scope] = effects }
        }
    }

    public var audioEffects: [AudioEffect] {
        get { effects.compactMap(\.audio) }
        set { replaceEffects(where: { $0.audio != nil }, with: newValue.map(ObjectEffect.audio)) }
    }
    public var speedEffects: [SpeedEffect] {
        get { effects.compactMap(\.speed) }
        set { replaceEffects(where: { $0.speed != nil }, with: newValue.map(ObjectEffect.speed)) }
    }

    // Typed property editors replace their own slots, preserving the shared list order.
    private mutating func replaceEffects(where matches: (ObjectEffect) -> Bool, with values: [ObjectEffect]) {
        var remaining = values.makeIterator()
        for scope in [EffectScope.image, .region, .groupInterior] {
            self[effects: scope] = self[effects: scope].compactMap { effect in
                matches(effect) ? remaining.next() : effect
            }
        }
        effects.append(contentsOf: remaining)
    }
    public var camera: CameraSettings?
    public var parallelLight: ParallelLightSettings?
    public var mapCamera: MapCameraSettings?

    public init(id: UUID = UUID(),
                kind: ObjectKind,
                name: String = "",
                color: OKLCHColor = .defaultObjectColor,
                memo: String = "",
                startFrame: Int = 0,
                durationFrame: Int = 60,
                blendMode: BlendMode = .normal,
                isHidden: Bool = false,
                participatesInGroupControl: Bool = true,
                spaceID: UUID? = nil,
                spacePlayback: SpacePlayback? = nil,
                shape: ShapeSpec? = nil,
                media: MediaRef? = nil,
                mediaParams: MediaParams? = nil,
                tachie: TachiePlayback? = nil,
                text: TextSpec? = nil,
                soundEffect: SoundEffectSpec? = nil,
                partialEffect: PartialEffectSettings? = nil,
                groupControl: GroupControlSettings? = nil,
                screenCopy: ScreenCopySettings? = nil,
                variableValue: GraphValue? = nil,
                animationTimeline: ObjectAnimationTimeline? = nil,
                videoEffects: [VideoEffect] = [],
                audioEffects: [AudioEffect] = [],
                effects: [ObjectEffect]? = nil,
                regionEffects: [ObjectEffect] = [],
                interiorEffects: [ObjectEffect] = []) {
        self.id = id
        self.kind = kind
        self.name = name
        self.color = color
        self.memo = memo
        self.startFrame = startFrame
        self.durationFrame = durationFrame
        self.blendMode = blendMode
        self.isHidden = isHidden
        self.participatesInGroupControl = participatesInGroupControl
        self.spaceID = spaceID
        self.spacePlayback = spacePlayback
        self.shape = shape
        self.media = media
        self.mediaParams = mediaParams
        self.tachie = tachie
        self.text = text
        self.soundEffect = soundEffect
        self.partialEffect = partialEffect
        self.groupControl = groupControl
        self.screenCopy = screenCopy
        self.variableValue = variableValue
        switch kind {
        case .computation: calculation = GraphCalculation(.add).settings
        case .random: calculation = GraphCalculation(.random(usesMaximum: false, usesMinimum: false)).settings
        case .branch: calculation = GraphCalculation(.defaultBranch).settings
        case .tableCell: calculation = GraphCalculation(.tableCell).settings
        default: break
        }
        self.animationTimeline = animationTimeline
        self.effects = effects ?? (videoEffects.map(ObjectEffect.video) + audioEffects.map(ObjectEffect.audio))
        self.regionEffects = regionEffects
        self.interiorEffects = interiorEffects
        self.camera = kind == .camera ? CameraSettings() : nil
        self.parallelLight = kind == .parallelLight ? ParallelLightSettings() : nil
        self.mapCamera = nil
    }

    /// 表示終了(フレーム、排他的)。
    public var endFrame: Int { startFrame + durationFrame }

    /// Sets the length. The keyframes of the animation end with the object, so they follow it.
    public mutating func setDurationFrame(_ frames: Int) {
        let frames = max(1, frames)
        durationFrame = frames
        if var timeline = animationTimeline, !timeline.keyframes.isEmpty {
            timeline.keyframes[timeline.keyframes.count - 1].frame = frames
            timeline.normalize(durationFrame: frames)
            animationTimeline = timeline
        }
    }

    /// 映像の描画・選択境界を持つオブジェクト。
    public var hasSourceBlendMode: Bool {
        supportsDrawing && kind != .shape && kind != .text && kind != .partialEffect
    }

    /// A group control carries effects but draws nothing of its own.
    public var supportsDrawing: Bool { kind.supportsVideoEffects && kind != .groupControl }

    /// The composition behind this object provides its source drawing.
    public var drawsFromBackdrop: Bool { kind == .partialEffect || kind == .screenCopy }

    /// 指定フレームで可視か(時間範囲 + 非表示フラグ)。
    public func isVisible(atFrame frame: Int) -> Bool {
        !isHidden && frame >= startFrame && frame < endFrame
    }

    // MARK: Codable

    enum CodingKeys: String, CodingKey {
        case id, kind, name, color, memo, startFrame, durationFrame
        case blendMode, isHidden, participatesInGroupControl, boundaryCornerRadius
        case spaceID, spacePlayback
        case shape, media, mediaParams, tachie, text, soundEffect, partialEffect, groupControl, screenCopy, variableValue, calculation, animationTimeline
        case effects, regionEffects, interiorEffects, mapCamera, camera, parallelLight
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(ObjectKind.self, forKey: .kind)
        name = try c.decode(String.self, forKey: .name)
        color = try c.decode(OKLCHColor.self, forKey: .color)
        memo = try c.decode(String.self, forKey: .memo)
        startFrame = try c.decode(Int.self, forKey: .startFrame)
        durationFrame = try c.decode(Int.self, forKey: .durationFrame)
        blendMode = try c.decode(BlendMode.self, forKey: .blendMode)
        isHidden = try c.decode(Bool.self, forKey: .isHidden)
        participatesInGroupControl = try c.decode(Bool.self, forKey: .participatesInGroupControl)
        boundaryCornerRadius = try c.decodeIfPresent(Double.self, forKey: .boundaryCornerRadius)
        spaceID = try c.decodeIfPresent(UUID.self, forKey: .spaceID)
        spacePlayback = try c.decodeIfPresent(SpacePlayback.self, forKey: .spacePlayback)
        shape = try c.decodeIfPresent(ShapeSpec.self, forKey: .shape)
        media = try c.decodeIfPresent(MediaRef.self, forKey: .media)
        mediaParams = try c.decodeIfPresent(MediaParams.self, forKey: .mediaParams)
        tachie = try c.decodeIfPresent(TachiePlayback.self, forKey: .tachie)
        text = try c.decodeIfPresent(TextSpec.self, forKey: .text)
        soundEffect = try c.decodeIfPresent(SoundEffectSpec.self, forKey: .soundEffect)
        partialEffect = try c.decodeIfPresent(PartialEffectSettings.self, forKey: .partialEffect)
        groupControl = try c.decodeIfPresent(GroupControlSettings.self, forKey: .groupControl)
        screenCopy = try c.decodeIfPresent(ScreenCopySettings.self, forKey: .screenCopy)
        calculation = try c.decodeIfPresent(GraphCalculation.Settings.self, forKey: .calculation)
        // A variable is empty until a field is first linked to it.
        variableValue = kind == .variable ? try c.decodeIfPresent(GraphValue.self, forKey: .variableValue) : nil
        animationTimeline = try c.decodeIfPresent(ObjectAnimationTimeline.self, forKey: .animationTimeline)
        effects = try c.decode([ObjectEffect].self, forKey: .effects)
        regionEffects = try c.decodeIfPresent([ObjectEffect].self, forKey: .regionEffects) ?? []
        interiorEffects = try c.decodeIfPresent([ObjectEffect].self, forKey: .interiorEffects) ?? []
        camera = try c.decodeIfPresent(CameraSettings.self, forKey: .camera)
        parallelLight = try c.decodeIfPresent(ParallelLightSettings.self, forKey: .parallelLight)
        mapCamera = try c.decodeIfPresent(MapCameraSettings.self, forKey: .mapCamera)

        guard effects.allSatisfy({ $0.groupID.supports(self, in: .image) }) else {
            throw DecodingError.dataCorruptedError(forKey: .effects, in: c,
                                                   debugDescription: "Unsupported effect group for object kind.")
        }
        guard regionEffects.allSatisfy({ $0.groupID.supports(self, in: .region) }) else {
            throw DecodingError.dataCorruptedError(forKey: .regionEffects, in: c,
                                                   debugDescription: "Region effects require a partial effect and visual effects.")
        }
        guard interiorEffects.allSatisfy({ $0.groupID.supports(self, in: .groupInterior) }) else {
            throw DecodingError.dataCorruptedError(forKey: .interiorEffects, in: c,
                                                   debugDescription: "Interior effects require a group control and visual effects.")
        }
        guard hasValidGroupControlSettings else {
            throw DecodingError.dataCorruptedError(forKey: .groupControl, in: c,
                                                   debugDescription: "Only a group control has group control settings.")
        }
        let effectIDs = allEffects.map(\.id)
        guard Set(effectIDs).count == effectIDs.count else {
            throw DecodingError.dataCorruptedError(
                forKey: .effects,
                in: c,
                debugDescription: "オブジェクト内のエフェクトUUIDが重複しています。"
            )
        }
        if let animationTimeline {
            let validEffectIDs = Set(effectIDs)
            let animationKeys = Array(animationTimeline.properties.keys)
                + Array(animationTimeline.colorModels.keys)
            guard animationKeys.allSatisfy({ key in
                guard EffectAnimationKey.isEffectKey(key) else { return true }
                guard let effectID = EffectAnimationKey.referencedEffectID(in: key) else {
                    return false
                }
                return validEffectIDs.contains(effectID)
            }) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .animationTimeline,
                    in: c,
                    debugDescription: "アニメーションが存在しないエフェクトを参照しています。"
                )
            }
        }
    }

    var hasValidGroupControlSettings: Bool {
        (kind == .groupControl) == (groupControl != nil)
    }

    public func encode(to encoder: Encoder) throws {
        guard hasValidGroupControlSettings else {
            throw EncodingError.invalidValue(self, .init(
                codingPath: encoder.codingPath + [CodingKeys.groupControl],
                debugDescription: "Only a group control has group control settings."
            ))
        }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(name, forKey: .name)
        try c.encode(color, forKey: .color)
        try c.encode(memo, forKey: .memo)
        try c.encode(startFrame, forKey: .startFrame)
        try c.encode(durationFrame, forKey: .durationFrame)
        try c.encode(blendMode, forKey: .blendMode)
        try c.encode(isHidden, forKey: .isHidden)
        try c.encode(participatesInGroupControl, forKey: .participatesInGroupControl)
        try c.encodeIfPresent(boundaryCornerRadius, forKey: .boundaryCornerRadius)
        try c.encodeIfPresent(spaceID, forKey: .spaceID)
        try c.encodeIfPresent(spacePlayback, forKey: .spacePlayback)
        try c.encodeIfPresent(shape, forKey: .shape)
        try c.encodeIfPresent(media, forKey: .media)
        try c.encodeIfPresent(mediaParams, forKey: .mediaParams)
        try c.encodeIfPresent(tachie, forKey: .tachie)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(soundEffect, forKey: .soundEffect)
        try c.encodeIfPresent(partialEffect, forKey: .partialEffect)
        try c.encodeIfPresent(groupControl, forKey: .groupControl)
        try c.encodeIfPresent(screenCopy, forKey: .screenCopy)
        try c.encodeIfPresent(calculation, forKey: .calculation)
        try c.encodeIfPresent(variableValue, forKey: .variableValue)
        try c.encodeIfPresent(animationTimeline, forKey: .animationTimeline)
        try c.encode(effects, forKey: .effects)
        try c.encode(regionEffects, forKey: .regionEffects)
        try c.encode(interiorEffects, forKey: .interiorEffects)
        try c.encodeIfPresent(camera, forKey: .camera)
        try c.encodeIfPresent(parallelLight, forKey: .parallelLight)
        try c.encodeIfPresent(mapCamera, forKey: .mapCamera)
    }
}

// MARK: - オブジェクト生成ファクトリ

public extension Object {

    /// A group control made of the values its creator supplies; `WalavideoAPI.makeGroupControl` validates them.
    static func groupControl(_ settings: GroupControlSettings, startFrame: Int, durationFrame: Int) -> Object {
        Object(kind: .groupControl, startFrame: startFrame, durationFrame: durationFrame, groupControl: settings)
    }

    /// ツールバー等から挿入する空オブジェクト。素材は後から紐づける。
    /// An empty name shows the kind's name (`WalavideoObjectDisplayName`), so no language's name is stored.
    static func empty(kind: ObjectKind,
                      name: String? = nil,
                      startFrame: Int = 0,
                      durationFrame: Int = 60,
                      projectSize: CGSize = CGSize(width: 1920, height: 1080),
                      text: TextSpec? = nil) -> Object {
        switch kind {
        case .camera:
            var object = Object(kind: kind, name: name ?? "",
                            startFrame: startFrame, durationFrame: durationFrame)
            object.camera = CameraSettings(spaceHeight: projectSize.height)
            return object
        case .parallelLight:
            return Object(kind: kind, name: name ?? "",
                        startFrame: startFrame, durationFrame: durationFrame)
        case .shape:
            return Object(
                kind: .shape,
                name: name ?? "",
                startFrame: startFrame,
                durationFrame: durationFrame,
                shape: ShapeSpec(),
                videoEffects: [.fill()]
            )
        case .spaceReference:
            return Object(kind: .spaceReference, name: name ?? "",
                        startFrame: startFrame, durationFrame: durationFrame,
                        spacePlayback: SpacePlayback())
        case .image:
            return Object(
                kind: .image,
                name: name ?? "",
                startFrame: startFrame,
                durationFrame: durationFrame
            )
        case .vectorImage:
            return Object(
                kind: .vectorImage,
                name: name ?? "",
                startFrame: startFrame,
                durationFrame: durationFrame
            )
        case .video:
            return Object(
                kind: .video,
                name: name ?? "",
                startFrame: startFrame,
                durationFrame: durationFrame,
                mediaParams: MediaParams()
            )
        case .text:
            return Object(
                kind: .text,
                name: name ?? "",
                startFrame: startFrame,
                durationFrame: durationFrame,
                text: text ?? .defaultValue(projectSize: projectSize)
            )
        case .partialEffect:
            return Object(
                kind: kind,
                name: name ?? "",
                startFrame: startFrame,
                durationFrame: durationFrame,
                partialEffect: PartialEffectSettings()
            )
        case .screenCopy:
            return Object(
                kind: kind,
                name: name ?? "",
                startFrame: startFrame,
                durationFrame: durationFrame,
                screenCopy: ScreenCopySettings()
            )
        case .groupControl:
            // Its settings are the creator's: `requiresExplicitValues` sends creation to `groupControl(_:startFrame:durationFrame:)`.
            // No value is made up here, so this carries none and is no usable control.
            return Object(kind: kind, startFrame: startFrame, durationFrame: durationFrame)
        case .audio:
            return Object(
                kind: .audio,
                name: name ?? "",
                startFrame: startFrame,
                durationFrame: durationFrame,
                mediaParams: MediaParams()
            )
        case .soundEffect:
            return Object(kind: kind, name: name ?? "",
                        startFrame: startFrame, durationFrame: durationFrame,
                        mediaParams: MediaParams(), soundEffect: SoundEffectSpec())
        case .computation, .random, .branch, .tableCell, .variable:
            return Object(kind: kind, name: name ?? "",
                          startFrame: startFrame, durationFrame: durationFrame)
        case .character:
            return Object(
                kind: kind,
                name: name ?? "",
                startFrame: startFrame,
                durationFrame: durationFrame
            )
        }
    }

}

public extension Object {
    /// The colour parts of this object, each under the name its keyframes use.
    var colorParts: [(target: AnimatedColorTarget, content: ColorContent)] {
        var parts = allVideoEffects.compactMap { effect in
            effect.settings.colorContent.map { (EffectAnimationKey.colorTarget(effect.id), $0) }
        }
        if case let .color(content) = variableValue {
            parts.append((AnimatedColorTarget(rawValue: GraphFieldKey.variableValue), content))
        }
        return parts
    }

    func baseColor(for target: AnimatedColorTarget) -> OKLCHColor? {
        if target == ParallelLightSettings.colorTarget { return parallelLight?.color }
        for part in colorParts {
            if part.target == target { return part.content.color }
            if let stopID = part.target.gradientStopID(of: target) {
                return part.content.gradient.stops.first { $0.id == stopID }?.color
            }
            if let index = part.target.patternColorIndex(of: target),
               let colors = part.content.pattern?.colors, colors.indices.contains(index) {
                return colors[index]
            }
        }
        // A single colour that is not a colour part: the key colour and the suppressed colour.
        if let effect = videoEffects.first(where: { EffectAnimationKey.darkColorTarget($0.id) == target }),
           case let .binarize(settings) = effect.settings {
            return settings.darkColor
        }
        guard let effect = videoEffects.first(where: { EffectAnimationKey.colorTarget($0.id) == target }) else { return nil }
        switch effect.settings {
        case let .binarize(settings): return settings.brightColor
        case let .glow(settings): return settings.color
        case let .chromaKey(settings): return settings.color
        case let .spillSuppression(settings): return settings.color
        default: return nil
        }
    }

    func colorContent(for target: AnimatedColorTarget) -> ColorContent? {
        colorParts.first { $0.target == target }?.content
    }

    /// Replaces the colour part named `target`; nothing changes when the object has none.
    mutating func setColorContent(_ content: ColorContent, for target: AnimatedColorTarget) {
        if target.rawValue == GraphFieldKey.variableValue {
            if case .color = variableValue { variableValue = .color(content) }
            return
        }
        updateVideoEffectValues { effect in
            if EffectAnimationKey.colorTarget(effect.id) == target {
                effect.settings.colorContent = content
            }
        }
    }

    /// 単位を替えても現在の形を保つため、静的値と共有キーフレーム列を同じ倍率で換算する。
    /// 変換に使うのはエフェクト適用前のローカルなオブジェクト境界であり、後続エフェクトや配置は参照しない。
    mutating func convertGradientUnit(
        _ destination: FillGradientUnit,
        target: AnimatedColorTarget,
        objectBounds: CGSize
    ) {
        guard var content = colorContent(for: target), content.gradient.unit != destination else { return }
        var gradient = content.gradient

        let width = max(Double(objectBounds.width), 1)
        let height = max(Double(objectBounds.height), 1)
        let shortEdge = min(width, height)
        let scales: (centerX: Double, centerY: Double, width: Double, height: Double)
        switch (gradient.unit, destination) {
        case (.percentage, .pixels):
            scales = (width / 100, height / 100, shortEdge / 100, height / 100)
        case (.pixels, .percentage):
            scales = (100 / width, 100 / height, 100 / shortEdge, 100 / height)
        case (.percentage, .percentage), (.pixels, .pixels):
            return
        }

        gradient.centerX *= scales.centerX
        gradient.centerY *= scales.centerY
        gradient.width = max(0, gradient.width * scales.width)
        gradient.height = max(0, gradient.height * scales.height)
        gradient.unit = destination
        content.gradient = gradient
        setColorContent(content, for: target)

        guard var timeline = animationTimeline else { return }
        let keys: [(String, Double)] = [
            (target.gradientCenterX, scales.centerX),
            (target.gradientCenterY, scales.centerY),
            (target.gradientWidth, scales.width),
            (target.gradientHeight, scales.height),
        ]
        for (key, scale) in keys {
            guard var track = timeline.properties[key] else { continue }
            for valueIndex in track.values.indices {
                track.values[valueIndex].value *= scale
            }
            timeline.properties[key] = track
        }
        animationTimeline = timeline
    }

    mutating func removeGradientStop(target part: AnimatedColorTarget, stopID: UUID) {
        guard var content = colorContent(for: part),
              content.gradient.stops.count > 1,
              content.gradient.stops.contains(where: { $0.id == stopID })
        else { return }
        content.gradient.stops.removeAll { $0.id == stopID }
        setColorContent(content, for: part)

        let target = part.gradientStopColor(stopID)
        let position = part.gradientStopPosition(stopID)
        animationTimeline?.properties.removeValue(forKey: position)
        animationTimeline?.properties.removeValue(forKey: target.alphaPropertyKey)
        for model in AnimatedColorModel.allCases {
            for key in model.propertyKeys(for: target) {
                animationTimeline?.properties.removeValue(forKey: key)
            }
        }
        animationTimeline?.colorModels.removeValue(forKey: target.rawValue)
    }

    static func animationComponents(
        for color: OKLCHColor,
        model: AnimatedColorModel
    ) -> [Double] {
        switch model {
        case .oklch:
            return [color.lightness, color.chroma, color.hue]
        case .hsb:
            var hsb = color.hsb
            hsb.hue = CyclicDegrees.nearestEquivalent(of: hsb.hue, to: color.hue)
            return [hsb.hue, hsb.saturation, hsb.brightness]
        case .rgb:
            let unmapped = OKLCHConversion.unmappedDisplayRGB(from: color)
            let headroom = max(1, unmapped.maxComponent)
            let rgb = OKLCHConversion.displayRGB(from: color, headroom: headroom)
            return [rgb.red, rgb.green, rgb.blue]
        }
    }

    static func color(
        fromAnimationComponents components: [Double],
        model: AnimatedColorModel,
        alpha: Double
    ) -> OKLCHColor {
        precondition(components.count == 3)
        switch model {
        case .oklch:
            return OKLCHColor(
                lightness: max(components[0], 0),
                chroma: max(components[1], 0),
                hue: components[2],
                alpha: alpha.clamped(to: 0...1)
            )
        case .hsb:
            return OKLCHColor(hsb: HSBColor(
                hue: components[0],
                saturation: components[1].clamped(to: 0...1),
                brightness: max(components[2], 0),
                alpha: alpha.clamped(to: 0...1)
            ))
        case .rgb:
            return OKLCHConversion.oklch(
                fromDisplayRGB: DisplayRGB(
                    red: max(components[0], 0),
                    green: max(components[1], 0),
                    blue: max(components[2], 0)
                ),
                alpha: alpha.clamped(to: 0...1)
            )
        }
    }

    /// 選択中の色モデルとアルファを、共通フレーム列で評価する。
    func resolvedAnimatedColor(
        for target: AnimatedColorTarget,
        atLocalFrame localFrame: Double
    ) -> OKLCHColor? {
        guard let base = baseColor(for: target) else { return nil }
        guard let animationTimeline else { return base }
        return Self.resolvedAnimatedColor(base, for: target, in: animationTimeline) { key, fallback in
            animationTimeline.value(for: key, at: localFrame, fallback: fallback)
        }
    }

    static func resolvedAnimatedColor(_ base: OKLCHColor, for target: AnimatedColorTarget,
                                      in timeline: ObjectAnimationTimeline,
                                      value: (String, Double) -> Double) -> OKLCHColor {
        let model = timeline.colorModel(for: target)
        let keys = model.propertyKeys(for: target)
        let alphaKey = target.alphaPropertyKey
        guard timeline.properties[alphaKey] != nil
                || keys.contains(where: { timeline.properties[$0] != nil }) else { return base }
        let baseComponents = Self.animationComponents(for: base, model: model)
        let components = zip(keys, baseComponents).map { value($0.0, $0.1) }
        return Self.color(
            fromAnimationComponents: components,
            model: model,
            alpha: value(alphaKey, base.alpha)
        )
    }

    /// 未使用モデルを初めて選んだときだけ、現在色を全共有点へ換算して直線トラックを作る。
    mutating func selectAnimatedColorModel(
        _ model: AnimatedColorModel,
        for target: AnimatedColorTarget
    ) {
        var timeline = animationTimeline ?? ObjectAnimationTimeline(durationFrame: durationFrame)
        timeline.normalize(durationFrame: durationFrame)
        let keys = model.propertyKeys(for: target)
        let modelWasUsed = keys.contains { timeline.properties[$0] != nil }

        let sourceKeys = timeline.colorModel(for: target).propertyKeys(for: target)
        let usedIDs = Set(sourceKeys.flatMap { timeline.properties[$0]?.values.map(\.keyframeID) ?? [] })
        let points = timeline.keyframes.filter { usedIDs.contains($0.id) }
        if !modelWasUsed, points.count >= 2 {
            let colors = points.map { keyframe in
                resolvedAnimatedColor(for: target, atLocalFrame: Double(keyframe.frame))
                    ?? baseColor(for: target)
                    ?? .clear
            }
            for (componentIndex, propertyKey) in keys.enumerated() {
                timeline.properties[propertyKey] = ObjectPropertyAnimation(
                    values: zip(points, colors).map { pair in
                        let (keyframe, color) = pair
                        return ObjectKeyframeValue(
                            keyframeID: keyframe.id,
                            value: Self.animationComponents(for: color, model: model)[componentIndex],
                            mode: .manual
                        )
                    },
                    intervals: points.dropLast().map {
                        ObjectAnimationInterval(fromKeyframeID: $0.id, preset: .linear)
                    }
                )
            }
        }
        timeline.setColorModel(model, for: target)
        animationTimeline = timeline
    }

    mutating func ensureAnimationProperty(_ property: AnimatedProperty, fallback: Double) {
        ensureAnimationProperty(property.rawValue, fallback: fallback)
    }

    mutating func ensureAnimationProperty(_ propertyKey: String, fallback: Double) {
        if animationTimeline == nil {
            animationTimeline = ObjectAnimationTimeline(durationFrame: durationFrame)
        }
        animationTimeline?.ensureProperty(
            propertyKey,
            fallback: fallback,
            durationFrame: durationFrame
        )
    }

    /// Volume-only contribution for waveform-based analysis, using the same effect values.
    func audioVolumeGain(atLocalFrame frame: Double) -> Double {
        audioEffects.reduce(1) { gain, effect in
            guard effect.isEnabled, case let .volume(settings) = effect.settings else { return gain }
            let value = animationTimeline?.value(for: EffectAnimationKey.volume(effect.id),
                at: frame, fallback: settings.volumePercent) ?? settings.volumePercent
            return gain * max(0, value) / 100
        }
    }

    /// The one mapping from object-local time to source time, before loop / tail handling.
    /// Video, audio, splitting and natural-length snapping all read this with the speed curve
    /// prepared by the graph evaluation of the object's space.
    func unwrappedMediaSourceTime(
        localTime: Double,
        durationSeconds: Double,
        speed: SpeedCurve
    ) -> Double {
        integratedSourceTime(localTime: localTime, durationSeconds: durationSeconds,
            offset: spacePlayback?.sourceOffsetSeconds ?? mediaParams?.sourceOffsetSeconds ?? 0,
            isConstant: speed.isConstant) { speed.factor(atLocalFrame: $0) }
    }

    /// Integrates a source-rate factor over object-local time from `offset`.
    func integratedSourceTime(localTime: Double, durationSeconds: Double, offset: Double,
                              isConstant: Bool, factor: (Double) -> Double) -> Double {
        if isConstant { return max(0, offset + max(0, localTime) * factor(0)) }
        // フレーム基準の保存値を秒で積分する。固定分割でプレビューと書き出しを一致させる。
        let clampedTime = localTime.clamped(to: 0...max(0, durationSeconds))
        let count = max(2, min(512, Int(ceil(clampedTime * 60)) * 2))
        let step = clampedTime / Double(count)
        var sum = 0.0
        for index in 0...count {
            let time = Double(index) * step
            let localFrame = durationSeconds > 0
                ? time / durationSeconds * Double(max(1, durationFrame)) : 0
            let weight = index == 0 || index == count ? 1 : (index.isMultiple(of: 2) ? 2 : 4)
            sum += Double(weight) * factor(localFrame)
        }
        return max(0, offset + sum * step / 3)
    }

    /// 速度トラックを積分し、オブジェクト開始から `localTime` 秒時点の素材時刻を返す。
    /// オブジェクト尺は変えず、素材末尾だけを `tailMode` に従って処理する。
    func mediaSourceTime(localTime: Double,
                         durationSeconds: Double,
                         sourceDurationSeconds: Double?,
                         speed: SpeedCurve) -> Double {
        let elapsed = unwrappedMediaSourceTime(
            localTime: localTime,
            durationSeconds: durationSeconds,
            speed: speed
        )
        guard let sourceDurationSeconds, sourceDurationSeconds > 0 else {
            return elapsed
        }
        if (mediaParams ?? MediaParams()).tailMode == .loop {
            let wrapped = elapsed.truncatingRemainder(dividingBy: sourceDurationSeconds)
            return wrapped < 0 ? wrapped + sourceDurationSeconds : wrapped
        }
        // 素材尺ちょうどから読み出すとフレームが無いため、末尾直前へ固定する。
        return min(max(0, elapsed), max(0, sourceDurationSeconds - 1.0 / 600.0))
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

/// The enabled speed effects of one object, with each speed as the graph evaluation of its space
/// gives it: its keyframes or the value its link carries. Each value is limited only by its own
/// range; the values are multiplied as they are.
public struct SpeedCurve: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        let speed: PreparedGraphValue
        let preservesPitch: Bool
    }
    let entries: [Entry]
    /// The object's start in its space, in seconds, and the project frame rate.
    let startTime: Double
    let frameRate: Double

    /// True when no speed changes over time.
    public var isConstant: Bool { entries.allSatisfy(\.speed.isConstant) }

    public func factors(atLocalFrame frame: Double) -> (preservingPitch: Double, changingPitch: Double) {
        let time = startTime + frame / frameRate
        var preserving = 1.0
        var changing = 1.0
        for entry in entries {
            let factor = min(max(entry.speed.number(at: time), SpeedEffect.speedPercentRange.lowerBound),
                             SpeedEffect.speedPercentRange.upperBound) / 100
            if entry.preservesPitch { preserving *= factor } else { changing *= factor }
        }
        return (preserving, changing)
    }

    public func factor(atLocalFrame frame: Double) -> Double {
        let factors = factors(atLocalFrame: frame)
        return factors.preservingPitch * factors.changingPitch
    }
}
