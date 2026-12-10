import Foundation

/// 出力設定。現行の既定値と選択肢名はデザイン責任者の承認済み。
public enum ProjectDynamicRange: String, Codable, Sendable, CaseIterable {
    case sdr
    case hdrHLG

    public var displayName: String {
        switch self {
        case .sdr: "SDR"
        case .hdrHLG: "HDR (HLG)"
        }
    }
}

/// The delivered audio representation, independent of compression quality.
public enum ProjectAudioOutput: String, Codable, Sendable, CaseIterable {
    case stereo, binaural, ambisonics

    public var displayName: String {
        switch self {
        case .stereo: WStrings.stereoOutput
        case .binaural: WStrings.binauralOutput
        case .ambisonics: WStrings.ambisonicOutput
        }
    }
}

public struct VideoSettings: Codable, Sendable, Equatable {
    public var frameRate: Double
    public var dynamicRange: ProjectDynamicRange
    /// 新規に置く全オブジェクトで共通の既定尺。素材種別で特別扱いしない。
    public var defaultObjectDurationSeconds: Double

    public init(frameRate: Double = 60,
                dynamicRange: ProjectDynamicRange = .sdr,
                defaultObjectDurationSeconds: Double = 5) {
        self.frameRate = frameRate
        self.dynamicRange = dynamicRange
        self.defaultObjectDurationSeconds = defaultObjectDurationSeconds
    }

    /// 秒 → フレーム(切り上げ)。
    public func frames(seconds: Double) -> Int {
        Int((seconds * frameRate).rounded())
    }

    /// フレーム → 秒。
    public func seconds(frames: Int) -> Double {
        Double(frames) / frameRate
    }

    public var defaultObjectDurationFrames: Int {
        max(1, frames(seconds: defaultObjectDurationSeconds))
    }

}

/// Walavi のプロジェクト。
public struct Project: Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var settings: VideoSettings
    public var audioOutput: ProjectAudioOutput
    public var spaces: [Space] {
        didSet { reconcileGraphs(from: oldValue) }
    }
    public var rootSpaceID: UUID

    /// Evaluated audio and video outputs on a render snapshot. The document stores their links.
    public var measuredSpaceOutputs: [GraphPort: PreparedGraphValue] = [:]
    public var needsSpaceOutputMeasurements: Bool {
        spaces.contains { space in
            space.graph.links.contains { $0.source.owner == space.id &&
                SpaceOutputMeasurement(rawValue: $0.source.key) != nil && measuredSpaceOutputs[$0.source] == nil }
        }
    }

    public var rootSpace: Space {
        get { spaces[spaceIndex(rootSpaceID)] }
        set { spaces[spaceIndex(rootSpaceID)] = newValue }
    }

    /// The output source. Editing selection belongs to EditorModel.
    public var timeline: Timeline {
        get { spaces[spaceIndex(rootSpaceID)].timeline }
        set { spaces[spaceIndex(rootSpaceID)].timeline = newValue }
    }

    public func spaceIndex(_ id: UUID) -> Int {
        guard let index = spaces.firstIndex(where: { $0.id == id }) else {
            preconditionFailure("Space ID must belong to the project.")
        }
        return index
    }

    /// Links whose ends were removed or changed type go with them. Validation
    /// checks dependencies against the edited timeline, including which objects can supply a layer's boundary.
    private mutating func reconcileGraphs(from oldValue: [Space]) {
        guard spaces.contains(where: { !$0.graph.links.isEmpty }),
              !oldValue.elementsEqual(spaces, by: { $0.id == $1.id && $0.timeline == $1.timeline }) else { return }
        for index in spaces.indices {
            var graph = spaces[index].graph
            graph.removeDetachedParts(in: spaces[index].timeline, spaceID: spaces[index].id)
            if graph != spaces[index].graph { spaces[index].graph = graph }
        }
    }

    public var allObjects: [Object] { spaces.flatMap { $0.timeline.topLevelObjects } }

    public func findObject(_ id: UUID) -> Object? {
        spaces.lazy.flatMap { $0.timeline.layers.lazy.flatMap(\.objects) }.first { $0.id == id }
    }

    @discardableResult
    public mutating func updateObject(_ id: UUID, _ body: (inout Object) -> Void) -> Bool {
        guard let index = spaces.firstIndex(where: { $0.timeline.find(id) != nil }),
              var object = spaces[index].timeline.find(id) else { return false }
        let previous = object
        body(&object)
        let references = object.renderSourceReferences
        if references != previous.renderSourceReferences {
            guard references.allSatisfy(renderSourceExists) else { return false }
        }
        let dependencies = object.drawingRenderSourceDependencies
        if object.supportsDrawing, dependencies != previous.drawingRenderSourceDependencies {
            guard let layerID = spaces[index].timeline.layerID(containingObjectID: id) else { return false }
            let owner = RenderSourceReference.layer(spaceID: spaces[index].id, layerID: layerID)
            guard dependencies.allSatisfy({ canReferenceRenderSource($0.reference, from: owner) }) else { return false }
        }
        spaces[index].timeline.update(id) { $0 = object }
        return true
    }
    public var exportSettings: ExportSettings
    /// A security-scoped bookmark for the AI sound effect folder. The folder's files are the output list.
    public var soundEffectDirectoryBookmark: Data?
    /// 権利・AI・来歴を対象横断で保持する追記型の主張グラフ。
    public var assertionGraph: ProjectAssertionGraph

    public init(id: UUID = UUID(), name: String = WStrings.untitled,
                settings: VideoSettings = VideoSettings(),
                audioOutput: ProjectAudioOutput = .stereo,
                timeline: Timeline = Timeline(),
                spaces: [Space]? = nil,
                rootSpaceID: UUID? = nil,
                exportSettings: ExportSettings = ExportSettings(),
                soundEffectDirectoryBookmark: Data? = nil,
                assertionGraph: ProjectAssertionGraph = ProjectAssertionGraph()) {
        self.id = id
        self.name = name
        self.settings = settings
        self.audioOutput = audioOutput
        let content = spaces ?? [Space(name: WStrings.spaceValue("1"), backgroundColor: .black, timeline: timeline)]
        precondition(!content.isEmpty)
        self.spaces = content
        self.rootSpaceID = rootSpaceID ?? content[0].id
        self.exportSettings = exportSettings
        self.soundEffectDirectoryBookmark = soundEffectDirectoryBookmark
        self.assertionGraph = assertionGraph
        reconcileAssertionGraph()
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, settings, audioOutput, spaces, rootSpaceID, exportSettings, soundEffectDirectoryBookmark, assertionGraph
    }

    /// Space ownership is stored directly; the old timeline format is not migrated.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        settings = try container.decode(VideoSettings.self, forKey: .settings)
        audioOutput = try container.decode(ProjectAudioOutput.self, forKey: .audioOutput)
        spaces = try container.decode([Space].self, forKey: .spaces)
        rootSpaceID = try container.decode(UUID.self, forKey: .rootSpaceID)
        exportSettings = try container.decodeIfPresent(ExportSettings.self, forKey: .exportSettings) ?? ExportSettings()
        soundEffectDirectoryBookmark = try container.decodeIfPresent(Data.self, forKey: .soundEffectDirectoryBookmark)
        assertionGraph = try container.decodeIfPresent(ProjectAssertionGraph.self, forKey: .assertionGraph) ?? ProjectAssertionGraph()
        try validateSpaceReferences()
        reconcileAssertionGraph()
    }

    public func encode(to encoder: Encoder) throws {
        try validateSpaceReferences()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(settings, forKey: .settings)
        try container.encode(audioOutput, forKey: .audioOutput)
        try container.encode(spaces, forKey: .spaces)
        try container.encode(rootSpaceID, forKey: .rootSpaceID)
        try container.encode(exportSettings, forKey: .exportSettings)
        try container.encodeIfPresent(soundEffectDirectoryBookmark, forKey: .soundEffectDirectoryBookmark)
        var graph = assertionGraph
        graph.reconcileStructuralRelations(in: self)
        try container.encode(graph, forKey: .assertionGraph)
    }
}

public extension Project {
    /// UI 確認用のサンプル(レイヤー1 に単色図形、以降は空レイヤー)。
    static var sample: Project {
        let fill = FillEffectSettings(content: .solid(OKLCHColor(lightness: 0.55, chroma: 0.14, hue: 250)))
        let shape = Object(kind: .shape,
                         name: WStrings.backgroundRectangle,
                         startFrame: 0,
                         durationFrame: 300,
                         shape: ShapeSpec(kind: .rectangle, sizeSpec: .widthHeight, width: 1920, height: 1080, cornerRadius: 48),
                         videoEffects: [.fill(settings: fill)])
        var timeline = Timeline(layers: [
            Layer(objects: [shape])
        ])
        timeline.fitLayerCount(10)
        return Project(name: WStrings.sample, timeline: timeline)
    }
}
