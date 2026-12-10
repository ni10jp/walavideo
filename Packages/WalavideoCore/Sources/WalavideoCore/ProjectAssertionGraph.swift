import Foundation

/// 将来追加される権利・来歴情報を失わずに保存するための JSON 値。
///
/// 権利領域では、アプリがまだ理解しないキーもプロジェクトを開いて保存しただけで
/// 消えないことを優先する。通常の UI は必要な文字列だけを扱い、解析機能はこの値を
/// 構造化した内容の格納先として使える。
public indirect enum AssertionValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([AssertionValue])
    case object([String: AssertionValue])

    public var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    public var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AssertionValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: AssertionValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}

/// 既存 UUID を名前空間付きで扱う、権利・来歴情報の汎用的な対象参照。
///
/// `namespace` は意図的に文字列にしている。object / media / effect 以外の対象も、
/// スキーマを増やさずに同じグラフへ参加できる。
public struct AssertionSubject: Codable, Sendable, Equatable, Hashable {
    public var namespace: String
    public var identifier: UUID

    public init(namespace: String, identifier: UUID) {
        self.namespace = namespace
        self.identifier = identifier
    }

    public static func object(_ identifier: UUID) -> Self {
        Self(namespace: "walavideo.object", identifier: identifier)
    }

    public static func media(_ identifier: UUID) -> Self {
        Self(namespace: "walavideo.media", identifier: identifier)
    }
}

/// 主張の根拠。内容・取得元・時点を個別に保持できる。
public struct AssertionEvidence: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var kind: String
    public var content: AssertionValue
    public var sourceReference: String?
    public var recordedAt: Date?
    public var extensions: [String: AssertionValue]

    public init(
        id: UUID = UUID(),
        kind: String,
        content: AssertionValue,
        sourceReference: String? = nil,
        recordedAt: Date? = nil,
        extensions: [String: AssertionValue] = [:]
    ) {
        self.id = id
        self.kind = kind
        self.content = content
        self.sourceReference = sourceReference
        self.recordedAt = recordedAt
        self.extensions = extensions
    }
}

/// 1 件の事実・申告・解析結果。更新は既存主張を変更せず、新しい主張で改訂する。
public struct ProjectAssertion: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var subject: AssertionSubject
    /// 例: `walavideo.rights.origin`。閉じた enum にせず、未知の将来値も保存する。
    public var key: String
    /// 原文とは別に保持する、解釈済みの値。
    public var value: AssertionValue
    /// ユーザー入力や外部メタデータの原文。空文字も改訂として保持する。
    public var rawText: String?
    /// 例: `walavideo.source.user-input` / `walavideo.source.file-metadata`。
    public var source: String
    /// 例: `walavideo.recorder.user` / 将来の `walavideo.recorder.insight`。
    public var recorder: String
    public var confidence: Double?
    public var scope: String?
    public var recordedAt: Date
    public var evidence: [AssertionEvidence]
    public var supersedes: UUID?
    /// このバージョンがまだ理解しない権利領域の JSON もここに残る。
    public var extensions: [String: AssertionValue]

    public init(
        id: UUID = UUID(),
        subject: AssertionSubject,
        key: String,
        value: AssertionValue,
        rawText: String? = nil,
        source: String,
        recorder: String,
        confidence: Double? = nil,
        scope: String? = nil,
        recordedAt: Date = Date(),
        evidence: [AssertionEvidence] = [],
        supersedes: UUID? = nil,
        extensions: [String: AssertionValue] = [:]
    ) {
        self.id = id
        self.subject = subject
        self.key = key
        self.value = value
        self.rawText = rawText
        self.source = source
        self.recorder = recorder
        self.confidence = confidence
        self.scope = scope
        self.recordedAt = recordedAt
        self.evidence = evidence
        self.supersedes = supersedes
        self.extensions = extensions
    }
}

/// 主張対象同士の関係。方向は「この対象が右辺の情報を利用・継承する」。
public struct AssertionRelation: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var from: AssertionSubject
    public var to: AssertionSubject
    /// 例: `walavideo.content.contributes`。将来の関係種別を閉じない。
    public var kind: String
    public var source: String
    public var recordedAt: Date
    public var evidence: [AssertionEvidence]
    public var extensions: [String: AssertionValue]

    public init(
        id: UUID = UUID(),
        from: AssertionSubject,
        to: AssertionSubject,
        kind: String,
        source: String = "walavideo.source.project-structure",
        recordedAt: Date = Date(),
        evidence: [AssertionEvidence] = [],
        extensions: [String: AssertionValue] = [:]
    ) {
        self.id = id
        self.from = from
        self.to = to
        self.kind = kind
        self.source = source
        self.recordedAt = recordedAt
        self.evidence = evidence
        self.extensions = extensions
    }
}

/// What AI reads from an object: its pixels on screen, or its sound.
public enum AIReadingKind: String, Codable, Sendable, CaseIterable {
    case visual
    case audio
}

/// プロジェクト内の権利・AI・来歴に関する追記型の主張グラフ。
public struct ProjectAssertionGraph: Codable, Sendable, Equatable {
    public static let originKey = "walavideo.rights.origin"
    public static let rightsKey = "walavideo.rights.status"
    public static let usageTermsKey = "walavideo.rights.usage-terms"
    public static let aiOutputKey = "walavideo.ai.output"
    public static let aiReadingRefusalKey = "walavideo.ai.reading.refused"
    public static let structuralSource = "walavideo.source.project-structure"
    public static let contributionRelationKind = "walavideo.content.contributes"
    public static let impulseResponseRelationKind = "walavideo.audio.impulse-response"

    public var assertions: [ProjectAssertion]
    public var relations: [AssertionRelation]
    public var extensions: [String: AssertionValue]

    public init(
        assertions: [ProjectAssertion] = [],
        relations: [AssertionRelation] = [],
        extensions: [String: AssertionValue] = [:]
    ) {
        self.assertions = assertions
        self.relations = relations
        self.extensions = extensions
    }

    /// 構造から再構成する関係は UUID と記録時点を永続的な意味として持たない。
    /// それ以外の主張・関係は通常どおり完全一致で比較する。
    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.assertions == rhs.assertions,
              lhs.extensions == rhs.extensions
        else { return false }
        let leftStored = lhs.relations.filter { $0.source != Self.structuralSource }
        let rightStored = rhs.relations.filter { $0.source != Self.structuralSource }
        guard leftStored == rightStored else { return false }
        func structuralKey(_ relation: AssertionRelation) -> String {
            "\(relation.from.namespace):\(relation.from.identifier.uuidString)|\(relation.to.namespace):\(relation.to.identifier.uuidString)|\(relation.kind)"
        }
        return lhs.relations
            .filter { $0.source == Self.structuralSource }
            .map(structuralKey)
            .sorted()
            == rhs.relations
                .filter { $0.source == Self.structuralSource }
                .map(structuralKey)
                .sorted()
    }

    /// 3 つの自由入力の最新原文。空文字は「空欄に更新した」という有効な改訂である。
    public func latestText(for key: String, subject: AssertionSubject) -> String {
        latestAssertion(for: key, subject: subject)?.rawText
            ?? latestAssertion(for: key, subject: subject)?.value.stringValue
            ?? ""
    }

    public func latestAssertion(for key: String, subject: AssertionSubject) -> ProjectAssertion? {
        let superseded = Set(assertions.compactMap(\.supersedes))
        return assertions
            .filter { $0.key == key && $0.subject == subject && !superseded.contains($0.id) }
            .max { lhs, rhs in
                if lhs.recordedAt != rhs.recordedAt { return lhs.recordedAt < rhs.recordedAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    /// 入力を上書きせず、改訂関係を張った新しい主張を追加する。
    public mutating func recordText(
        _ text: String,
        for key: String,
        subject: AssertionSubject,
        recordedAt: Date = Date()
    ) {
        let previous = latestAssertion(for: key, subject: subject)
        assertions.append(ProjectAssertion(
            subject: subject,
            key: key,
            value: .string(text),
            rawText: text,
            source: "walavideo.source.user-input",
            recorder: "walavideo.recorder.user",
            confidence: 1,
            recordedAt: recordedAt,
            supersedes: previous?.id
        ))
    }

    /// One revisable refusal covers the object's content; no record means no refusal.
    public mutating func recordAIReadingRefusal(
        _ refused: Bool, subject: AssertionSubject, recordedAt: Date = Date()
    ) {
        let previous = latestAssertion(for: Self.aiReadingRefusalKey, subject: subject)
        assertions.append(ProjectAssertion(
            subject: subject, key: Self.aiReadingRefusalKey, value: .bool(refused),
            source: "walavideo.source.user-input", recorder: "walavideo.recorder.user",
            confidence: 1, recordedAt: recordedAt, supersedes: previous?.id
        ))
    }

    public func refusesAIReading(subject: AssertionSubject) -> Bool {
        latestAssertion(for: Self.aiReadingRefusalKey, subject: subject)?.value.boolValue ?? false
    }

    /// AI 出力の陽性主張は追記専用。既存の陽性情報を弱める主張は作らない。
    public mutating func recordPossibleAIOutput(
        for subject: AssertionSubject,
        recordedAt: Date = Date()
    ) {
        guard !hasPositiveAIOutput(directlyFor: subject) else { return }
        assertions.append(ProjectAssertion(
            subject: subject,
            key: Self.aiOutputKey,
            value: .bool(true),
            rawText: "AI出力の可能性がある",
            source: "walavideo.source.user-input",
            recorder: "walavideo.recorder.user",
            confidence: 1,
            recordedAt: recordedAt
        ))
    }

    public func hasPositiveAIOutput(directlyFor subject: AssertionSubject) -> Bool {
        assertions.contains { $0.subject == subject && Self.isPositiveAIOutput($0) }
    }

    fileprivate static func isPositiveAIOutput(_ assertion: ProjectAssertion) -> Bool {
        assertion.key == aiOutputKey && assertion.value.boolValue == true
    }

    /// 対象自身と、その対象が寄与先として指す全対象をたどる OR 集約。
    ///
    /// IRの出力経緯は保持するが、本人指定によりAI出力の集約には寄与させない。
    /// その他の関係は従来どおり右辺のAI出力を左辺へ集約する。
    public func hasPositiveAIOutput(for subject: AssertionSubject) -> Bool {
        guard assertions.contains(where: Self.isPositiveAIOutput) else { return false }
        var pending = [subject]
        var visited = Set<AssertionSubject>()
        while let current = pending.popLast() {
            guard visited.insert(current).inserted else { continue }
            if hasPositiveAIOutput(directlyFor: current) { return true }
            pending.append(contentsOf: relations.compactMap { relation in
                relation.from == current && relation.kind != Self.impulseResponseRelationKind ? relation.to : nil
            })
        }
        return false
    }

    fileprivate func aiOutputSubjects() -> (direct: Set<AssertionSubject>, contributing: Set<AssertionSubject>) {
        let direct = Set(assertions.lazy.filter(Self.isPositiveAIOutput).map(\.subject))
        guard !direct.isEmpty else { return (direct, direct) }
        let dependents = Dictionary(grouping: relations.lazy.filter { $0.kind != Self.impulseResponseRelationKind },
                                    by: \.to)
        var contributing = direct
        var pending = Array(direct)
        while let subject = pending.popLast() {
            for relation in dependents[subject] ?? [] where contributing.insert(relation.from).inserted {
                pending.append(relation.from)
            }
        }
        return (direct, contributing)
    }

    /// 選択オブジェクトを別プロジェクトへ貼り付けるため、到達可能な主張・関係だけを抜き出す。
    public func reachableMetadata(from subjects: Set<AssertionSubject>) -> ProjectAssertionGraph {
        var pending = Array(subjects)
        var visited = subjects
        while let current = pending.popLast() {
            for relation in relations where relation.from == current
                || (relation.to == current && relation.source != Self.structuralSource) {
                let other = relation.from == current ? relation.to : relation.from
                if visited.insert(other).inserted { pending.append(other) }
            }
        }
        return ProjectAssertionGraph(
            assertions: assertions.filter { visited.contains($0.subject) },
            relations: relations.filter { visited.contains($0.from) && visited.contains($0.to) },
            extensions: extensions
        )
    }

    /// オブジェクト ID の再採番に合わせて、オブジェクト固有の記録だけを複製する。
    public mutating func importMetadata(
        _ incoming: ProjectAssertionGraph,
        remappingObjectIdentifiers remap: [UUID: UUID]
    ) {
        var assertionIDRemap: [UUID: UUID] = [:]
        let copiedAssertions = incoming.assertions.compactMap { assertion -> ProjectAssertion? in
            guard assertion.subject.namespace == "walavideo.object",
                  let mappedID = remap[assertion.subject.identifier]
            else {
                return assertions.contains(where: { $0.id == assertion.id }) ? nil : assertion
            }
            var copied = assertion
            copied.id = UUID()
            copied.subject.identifier = mappedID
            assertionIDRemap[assertion.id] = copied.id
            copied.supersedes = assertion.supersedes.flatMap { assertionIDRemap[$0] }
            return copied
        }
        for assertion in copiedAssertions where !assertions.contains(where: { $0.id == assertion.id }) {
            assertions.append(assertion)
        }
        for relation in incoming.relations {
            var copied = relation
            if copied.from.namespace == "walavideo.object", let mappedID = remap[copied.from.identifier] {
                copied.from.identifier = mappedID
                copied.id = UUID()
            }
            if copied.to.namespace == "walavideo.object", let mappedID = remap[copied.to.identifier] {
                copied.to.identifier = mappedID
                copied.id = UUID()
            }
            if !relations.contains(where: { $0.id == copied.id }) {
                relations.append(copied)
            }
        }
    }

    /// オブジェクト・素材・エフェクトの既存 ID から構造関係を再構成する。
    public mutating func reconcileStructuralRelations(in project: Project) {
        relations.removeAll { $0.source == Self.structuralSource }
        for space in project.spaces {
            let subject = AssertionSubject(namespace: "walavideo.space", identifier: space.id)
            for media in space.mediaReferences {
                relations.append(AssertionRelation(from: subject, to: .media(media.token),
                    kind: Self.contributionRelationKind, source: Self.structuralSource))
            }
            for object in space.timeline.topLevelObjects {
                relations.append(AssertionRelation(from: subject, to: .object(object.id),
                    kind: Self.contributionRelationKind, source: Self.structuralSource))
                appendStructuralRelations(for: object)
            }
        }
    }

    private mutating func appendStructuralRelations(for object: Object) {
        let objectSubject = AssertionSubject.object(object.id)
        func append(_ subject: AssertionSubject, kind: String = Self.contributionRelationKind) {
            relations.append(AssertionRelation(
                from: objectSubject,
                to: subject,
                kind: kind,
                source: Self.structuralSource
            ))
        }
        for media in object.contentMediaReferences { append(.media(media.token)) }
        for media in object.impulseResponseMediaReferences { append(.media(media.token), kind: Self.impulseResponseRelationKind) }
        for effect in object.videoEffects {
            append(AssertionSubject(namespace: "walavideo.video-effect", identifier: effect.id))
        }
        for effect in object.audioEffects {
            append(AssertionSubject(namespace: "walavideo.audio-effect", identifier: effect.id))
        }
        for effect in object.speedEffects {
            append(AssertionSubject(namespace: "walavideo.speed-effect", identifier: effect.id))
        }
        for id in object.referencedSpaceIDs { append(AssertionSubject(namespace: "walavideo.space", identifier: id)) }
    }
}

public extension Project {
    /// タイムライン変更後に、保存・評価前の構造関係を同期する。
    mutating func reconcileAssertionGraph() {
        var graph = assertionGraph
        graph.reconcileStructuralRelations(in: self)
        assertionGraph = graph
    }

    func rightsText(for objectID: UUID, key: String) -> String {
        assertionGraph.latestText(for: key, subject: .object(objectID))
    }

    /// Keep each source's record independent while presenting their current text together.
    func combinedRightsText(for object: Object, key: String, effects: [ObjectEffect]) -> String {
        let own = rightsText(for: object.id, key: key)
        let contributed = effectRightsText(for: key, effects: effects)
        return [own, contributed].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n---\n\n")
    }

    func effectRightsText(for key: String, effects: [ObjectEffect]) -> String {
        let subjects = effects.map { effect in
            switch effect {
            case .video: AssertionSubject(namespace: "walavideo.video-effect", identifier: effect.id)
            case .audio: AssertionSubject(namespace: "walavideo.audio-effect", identifier: effect.id)
            case .speed: AssertionSubject(namespace: "walavideo.speed-effect", identifier: effect.id)
            }
        }
        return subjects.map { assertionGraph.latestText(for: key, subject: $0) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n---\n\n")
    }

    func allowsAIReading(objectID: UUID) -> Bool {
        !assertionGraph.refusesAIReading(subject: .object(objectID))
    }

    func hasPossibleAIOutput(for objectID: UUID) -> Bool {
        var graph = assertionGraph
        graph.reconcileStructuralRelations(in: self)
        return graph.hasPositiveAIOutput(for: .object(objectID))
    }

    /// 指定フレームで実際に寄与する AI 出力があるとき、書き出し元スペースの透かし位置を返す。
    ///
    /// グループは、そのグループ自身に陽性主張がある場合だけ全体を対象にする。
    /// 子オブジェクト由来の陽性は、可視中の子まで下って判断するため、非表示の子の
    /// 透かしが親グループの全尺へ漏れない。
    func aiWatermarkPlacement(
        atFrame frame: Int,
        shouldInclude: (Object) -> Bool = { _ in true }
    ) -> WatermarkPlacement? {
        aiWatermarkEvaluator()(frame, shouldInclude)
    }

    /// Reuse the same project snapshot for every requested export frame.
    func aiWatermarkEvaluator(
        compositionOrder: ((Space, Int) -> [CompositedObject])? = nil,
        durationFrame: ((Space) -> Int)? = nil
    ) -> (Int, (Object) -> Bool) -> WatermarkPlacement? {
        var graph = assertionGraph
        guard graph.assertions.contains(where: ProjectAssertionGraph.isPositiveAIOutput) else { return { _, _ in nil } }
        graph.reconcileStructuralRelations(in: self)
        let subjects = graph.aiOutputSubjects()
        let placement = rootSpace.aiWatermarkPlacement
        return { frame, shouldInclude in
            let positive = visibleObjects(atFrame: frame, compositionOrder: compositionOrder,
                durationFrame: durationFrame, shouldInclude: shouldInclude).contains { entry in
                let object = entry.object
                let subject = AssertionSubject.object(object.id)
                return object.kind == .spaceReference
                    ? subjects.direct.contains(subject) : subjects.contributing.contains(subject)
            }
            return positive ? placement : nil
        }
    }
}

private struct AssertionCodingKey: CodingKey, Hashable {
    var stringValue: String
    var intValue: Int?

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) {
        self.stringValue = "\(intValue)"
        self.intValue = intValue
    }

    init(_ value: String) {
        stringValue = value
        intValue = nil
    }
}

private func assertionUnknownFields(
    _ container: KeyedDecodingContainer<AssertionCodingKey>,
    excluding known: Set<String>
) throws -> [String: AssertionValue] {
    var result: [String: AssertionValue] = [:]
    for key in container.allKeys where !known.contains(key.stringValue) {
        result[key.stringValue] = try container.decode(AssertionValue.self, forKey: key)
    }
    return result
}

private func encodeAssertionExtensions(
    _ extensions: [String: AssertionValue],
    excluding known: Set<String>,
    into container: inout KeyedEncodingContainer<AssertionCodingKey>
) throws {
    for (name, value) in extensions where !known.contains(name) {
        try container.encode(value, forKey: AssertionCodingKey(name))
    }
}

extension AssertionEvidence {
    private static let knownKeys: Set<String> = [
        "id", "kind", "content", "sourceReference", "recordedAt", "extensions",
    ]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AssertionCodingKey.self)
        id = try container.decodeIfPresent(UUID.self, forKey: AssertionCodingKey("id")) ?? UUID()
        kind = try container.decodeIfPresent(String.self, forKey: AssertionCodingKey("kind")) ?? "walavideo.evidence.unknown"
        content = try container.decodeIfPresent(AssertionValue.self, forKey: AssertionCodingKey("content")) ?? .null
        sourceReference = try container.decodeIfPresent(String.self, forKey: AssertionCodingKey("sourceReference"))
        recordedAt = try container.decodeIfPresent(Date.self, forKey: AssertionCodingKey("recordedAt"))
        extensions = try container.decodeIfPresent([String: AssertionValue].self, forKey: AssertionCodingKey("extensions")) ?? [:]
        extensions.merge(try assertionUnknownFields(container, excluding: Self.knownKeys), uniquingKeysWith: { _, latest in latest })
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AssertionCodingKey.self)
        try container.encode(id, forKey: AssertionCodingKey("id"))
        try container.encode(kind, forKey: AssertionCodingKey("kind"))
        try container.encode(content, forKey: AssertionCodingKey("content"))
        try container.encodeIfPresent(sourceReference, forKey: AssertionCodingKey("sourceReference"))
        try container.encodeIfPresent(recordedAt, forKey: AssertionCodingKey("recordedAt"))
        if !extensions.isEmpty {
            try container.encode(extensions, forKey: AssertionCodingKey("extensions"))
        }
        try encodeAssertionExtensions(extensions, excluding: Self.knownKeys, into: &container)
    }
}

extension ProjectAssertion {
    private static let knownKeys: Set<String> = [
        "id", "subject", "key", "value", "rawText", "source", "recorder", "confidence",
        "scope", "recordedAt", "evidence", "supersedes", "extensions",
    ]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AssertionCodingKey.self)
        id = try container.decodeIfPresent(UUID.self, forKey: AssertionCodingKey("id")) ?? UUID()
        subject = try container.decode(AssertionSubject.self, forKey: AssertionCodingKey("subject"))
        key = try container.decodeIfPresent(String.self, forKey: AssertionCodingKey("key")) ?? "walavideo.unknown"
        value = try container.decodeIfPresent(AssertionValue.self, forKey: AssertionCodingKey("value")) ?? .null
        rawText = try container.decodeIfPresent(String.self, forKey: AssertionCodingKey("rawText"))
        source = try container.decodeIfPresent(String.self, forKey: AssertionCodingKey("source")) ?? "walavideo.source.unknown"
        recorder = try container.decodeIfPresent(String.self, forKey: AssertionCodingKey("recorder")) ?? "walavideo.recorder.unknown"
        confidence = try container.decodeIfPresent(Double.self, forKey: AssertionCodingKey("confidence"))
        scope = try container.decodeIfPresent(String.self, forKey: AssertionCodingKey("scope"))
        recordedAt = try container.decodeIfPresent(Date.self, forKey: AssertionCodingKey("recordedAt")) ?? Date(timeIntervalSince1970: 0)
        evidence = try container.decodeIfPresent([AssertionEvidence].self, forKey: AssertionCodingKey("evidence")) ?? []
        supersedes = try container.decodeIfPresent(UUID.self, forKey: AssertionCodingKey("supersedes"))
        extensions = try container.decodeIfPresent([String: AssertionValue].self, forKey: AssertionCodingKey("extensions")) ?? [:]
        extensions.merge(try assertionUnknownFields(container, excluding: Self.knownKeys), uniquingKeysWith: { _, latest in latest })
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AssertionCodingKey.self)
        try container.encode(id, forKey: AssertionCodingKey("id"))
        try container.encode(subject, forKey: AssertionCodingKey("subject"))
        try container.encode(key, forKey: AssertionCodingKey("key"))
        try container.encode(value, forKey: AssertionCodingKey("value"))
        try container.encodeIfPresent(rawText, forKey: AssertionCodingKey("rawText"))
        try container.encode(source, forKey: AssertionCodingKey("source"))
        try container.encode(recorder, forKey: AssertionCodingKey("recorder"))
        try container.encodeIfPresent(confidence, forKey: AssertionCodingKey("confidence"))
        try container.encodeIfPresent(scope, forKey: AssertionCodingKey("scope"))
        try container.encode(recordedAt, forKey: AssertionCodingKey("recordedAt"))
        try container.encode(evidence, forKey: AssertionCodingKey("evidence"))
        try container.encodeIfPresent(supersedes, forKey: AssertionCodingKey("supersedes"))
        if !extensions.isEmpty {
            try container.encode(extensions, forKey: AssertionCodingKey("extensions"))
        }
        try encodeAssertionExtensions(extensions, excluding: Self.knownKeys, into: &container)
    }
}

extension AssertionRelation {
    private static let knownKeys: Set<String> = [
        "id", "from", "to", "kind", "source", "recordedAt", "evidence", "extensions",
    ]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AssertionCodingKey.self)
        id = try container.decodeIfPresent(UUID.self, forKey: AssertionCodingKey("id")) ?? UUID()
        from = try container.decode(AssertionSubject.self, forKey: AssertionCodingKey("from"))
        to = try container.decode(AssertionSubject.self, forKey: AssertionCodingKey("to"))
        kind = try container.decodeIfPresent(String.self, forKey: AssertionCodingKey("kind")) ?? "walavideo.relation.unknown"
        source = try container.decodeIfPresent(String.self, forKey: AssertionCodingKey("source")) ?? "walavideo.source.unknown"
        recordedAt = try container.decodeIfPresent(Date.self, forKey: AssertionCodingKey("recordedAt")) ?? Date(timeIntervalSince1970: 0)
        evidence = try container.decodeIfPresent([AssertionEvidence].self, forKey: AssertionCodingKey("evidence")) ?? []
        extensions = try container.decodeIfPresent([String: AssertionValue].self, forKey: AssertionCodingKey("extensions")) ?? [:]
        extensions.merge(try assertionUnknownFields(container, excluding: Self.knownKeys), uniquingKeysWith: { _, latest in latest })
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AssertionCodingKey.self)
        try container.encode(id, forKey: AssertionCodingKey("id"))
        try container.encode(from, forKey: AssertionCodingKey("from"))
        try container.encode(to, forKey: AssertionCodingKey("to"))
        try container.encode(kind, forKey: AssertionCodingKey("kind"))
        try container.encode(source, forKey: AssertionCodingKey("source"))
        try container.encode(recordedAt, forKey: AssertionCodingKey("recordedAt"))
        try container.encode(evidence, forKey: AssertionCodingKey("evidence"))
        if !extensions.isEmpty {
            try container.encode(extensions, forKey: AssertionCodingKey("extensions"))
        }
        try encodeAssertionExtensions(extensions, excluding: Self.knownKeys, into: &container)
    }
}

extension ProjectAssertionGraph {
    private static let knownKeys: Set<String> = ["assertions", "relations", "extensions"]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AssertionCodingKey.self)
        assertions = try container.decodeIfPresent([ProjectAssertion].self, forKey: AssertionCodingKey("assertions")) ?? []
        relations = try container.decodeIfPresent([AssertionRelation].self, forKey: AssertionCodingKey("relations")) ?? []
        extensions = try container.decodeIfPresent([String: AssertionValue].self, forKey: AssertionCodingKey("extensions")) ?? [:]
        extensions.merge(try assertionUnknownFields(container, excluding: Self.knownKeys), uniquingKeysWith: { _, latest in latest })
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AssertionCodingKey.self)
        try container.encode(assertions, forKey: AssertionCodingKey("assertions"))
        try container.encode(relations, forKey: AssertionCodingKey("relations"))
        if !extensions.isEmpty {
            try container.encode(extensions, forKey: AssertionCodingKey("extensions"))
        }
        try encodeAssertionExtensions(extensions, excluding: Self.knownKeys, into: &container)
    }
}
