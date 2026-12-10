import AppKit
import SwiftUI
import Observation
import UniformTypeIdentifiers
import AVFoundation
import Combine
import WalavideoCore
import WalavideoUI
import WalavideoSFX

/// A drag's detached snapshot of an object at its destination row.
struct TimelineResolvedObjectPlacement: Sendable {
    var layerIndex: Int
    var object: Object

    func timing(comparedTo current: Object) -> TimelineObjectTiming {
        let offset = object.mediaParams?.sourceOffsetSeconds
        return TimelineObjectTiming(id: current.id, layerIndex: layerIndex, startFrame: object.startFrame,
            durationFrame: object.durationFrame == current.durationFrame ? nil : object.durationFrame,
            sourceOffsetSeconds: offset == current.mediaParamsValue.sourceOffsetSeconds ? nil : offset)
    }
}

struct TimelineObjectDragResolution {
    var anchorID: UUID
    var placements: [TimelineResolvedObjectPlacement]

    var anchor: TimelineResolvedObjectPlacement? {
        placements.first { $0.object.id == anchorID }
    }
}

/// Immutable selection and interval index for the current drag inputs.
struct TimelineDragResolver {
    let anchorID: UUID
    let mode: MultipleResizeMode
    private let originals: [(Int, Object)]
    private let anchorIndex: Int?
    private let earliestStart: Int
    private let firstLayer: Int
    private let previousKeyframeMaxima: [Int?]
    private let occupied: [[(start: Int, maximumEnd: Int)]]
    private let magicRows: Set<Int>

    private let frameRate: Double
    private let sourceEndTimes: [UUID: Double]
    private let speedCurve: (Object) -> SpeedCurve

    init(anchorID: UUID, ids: Set<UUID>, mode: MultipleResizeMode, project: Project, spaceID: UUID,
         mediaPixelSize: @escaping (MediaRef) -> CGSize? = { _ in nil }) {
        let layers = project.spaces[project.spaceIndex(spaceID)].timeline.layers
        let fps = max(1, project.settings.frameRate)
        frameRate = fps
        let curve = SpaceGraphEvaluator.speedCurveEvaluator(project: project, spaceID: spaceID) { candidate in
            AppObjectPlacementResolver.graphEvaluator(project: candidate, spaceID: spaceID, time: 0,
                mediaPixelSize: mediaPixelSize).boundaryResolver
        }
        speedCurve = curve
        self.anchorID = anchorID
        self.mode = mode
        magicRows = Set(layers.indices.filter { layers[$0].magicParentID != nil })
        originals = layers.enumerated().flatMap { index, layer in
            layer.objects.compactMap { ids.contains($0.id) ? (index, $0) : nil }
        }
        sourceEndTimes = Dictionary(uniqueKeysWithValues: originals.compactMap { _, object in
            guard object.media?.kind == .audio || object.media?.kind == .video else { return nil }
            let seconds = Double(object.durationFrame) / fps
            return (object.id, object.unwrappedMediaSourceTime(localTime: seconds, durationSeconds: seconds,
                                                               speed: curve(object)))
        })
        anchorIndex = originals.firstIndex { $0.1.id == anchorID }
        earliestStart = originals.lazy.map { $0.1.startFrame }.min() ?? 0
        firstLayer = originals.first?.0 ?? 0
        previousKeyframeMaxima = originals.map {
            $0.1.animationTimeline?.keyframes.dropLast().lazy.map(\.frame).max()
        }
        occupied = layers.map { layer in
            var maximumEnd = Int.min
            return layer.objects.filter { !ids.contains($0.id) }
                .sorted { $0.startFrame < $1.startFrame }
                .map { object in
                    maximumEnd = max(maximumEnd, object.startFrame + max(1, object.durationFrame))
                    return (object.startFrame, maximumEnd)
                }
        }
    }

    /// Prefix end maxima also preserve the former scan's result for overlapping input ranges.
    private func hasTimeOverlap(layer: Int, start: Int, duration: Int, allowsMagicRow: Bool) -> Bool {
        if magicRows.contains(layer) { return !allowsMagicRow }
        guard occupied.indices.contains(layer) else { return false }
        let intervals = occupied[layer]
        let end = start + max(1, duration)
        var lower = 0
        var upper = intervals.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if intervals[middle].start < end { lower = middle + 1 }
            else { upper = middle }
        }
        return lower > 0 && intervals[lower - 1].maximumEnd > start
    }

    // Occupancy can change the destination layer but keeps the resolved frame.
    func canAlignMove(startFrame: Int) -> Bool {
        guard let anchorIndex else { return false }
        let anchorStart = originals[anchorIndex].1.startFrame
        return anchorStart + moveFrameDelta(to: startFrame, from: anchorStart) == startFrame
    }

    private func moveFrameDelta(to startFrame: Int, from anchorStart: Int) -> Int {
        let requestedDelta = TimelineMath.snapFrame(startFrame) - anchorStart
        return max(-earliestStart, requestedDelta)
    }

    func move(startFrame: Int, targetLayerNumber: Int) -> TimelineObjectDragResolution? {
        guard let anchorIndex else { return nil }
        let (anchorLayer, anchor) = originals[anchorIndex]
        let frameDelta = moveFrameDelta(to: startFrame, from: anchor.startFrame)
        let layerDelta = targetLayerNumber - 1 - anchorLayer

        var additional = max(0, -(firstLayer + layerDelta))
        while true {
            let collides = originals.contains { original in
                let target = original.0 + layerDelta + additional
                return hasTimeOverlap(layer: target,
                    start: original.1.startFrame + frameDelta,
                    duration: original.1.durationFrame, allowsMagicRow: additional == 0
                )
            }
            if !collides { break }
            additional += 1
        }

        let placements = originals.map { original in
            var object = original.1
            object.startFrame += frameDelta
            let target = original.0 + layerDelta + additional
            return TimelineResolvedObjectPlacement(layerIndex: target, object: object)
        }
        return TimelineObjectDragResolution(
            anchorID: anchorID,
            placements: placements
        )
    }

    private struct DirectResizeCandidate {
        var layer: Int
        var start: Int
        var duration: Int
        var sourceOffset: Double?
    }

    /// The retained end of the recording is fixed, including when resizing changes its speed curve.
    private func sourceOffset(for object: Object, start: Int, duration: Int) -> Double? {
        guard start != object.startFrame, let endTime = sourceEndTimes[object.id] else { return nil }
        var candidate = object
        candidate.startFrame = start
        candidate.setDurationFrame(duration)
        candidate.mediaParamsValue.sourceOffsetSeconds = 0
        let seconds = Double(duration) / frameRate
        let consumed = candidate.unwrappedMediaSourceTime(localTime: seconds, durationSeconds: seconds,
                                                         speed: speedCurve(candidate))
        let offset = endTime - consumed
        return abs(offset) <= max(endTime.ulp, consumed.ulp) * 4 ? 0 : offset
    }

    private func resizeCandidates(
        resizeStart: Bool, requestedBoundary: Int
    ) -> [DirectResizeCandidate]? {
        guard let anchorIndex else { return nil }
        let anchor = originals[anchorIndex].1
        let originalBoundary = resizeStart ? anchor.startFrame : anchor.endFrame
        let requestedDelta = TimelineMath.snapFrame(requestedBoundary) - originalBoundary

        func proposals(delta: Int) -> [DirectResizeCandidate] {
            let anchorDuration = max(1, anchor.durationFrame + (resizeStart ? -delta : delta))
            let ratio = Double(anchorDuration) / Double(max(1, anchor.durationFrame))
            return originals.map { layer, object in
                let newDuration = mode == .frame
                    ? max(1, object.durationFrame + (resizeStart ? -delta : delta))
                    : max(1, Int((Double(object.durationFrame) * ratio).rounded()))
                let start = resizeStart ? object.endFrame - newDuration : object.startFrame
                return DirectResizeCandidate(layer: layer, start: start, duration: newDuration,
                    sourceOffset: sourceOffset(for: object, start: start, duration: newDuration))
            }
        }

        func intrinsicallyValid(_ candidates: [DirectResizeCandidate]) -> Bool {
            for (candidate, previousMaximum) in zip(candidates, previousKeyframeMaxima) {
                guard candidate.start >= 0, (candidate.sourceOffset ?? 0) >= 0 else { return false }
                // A retained frame at or beyond the new endpoint leaves an intermediate
                // at or beyond the duration once normalization assigns the last frame.
                if let previousMaximum, candidate.duration <= previousMaximum { return false }
            }
            for firstIndex in candidates.indices {
                for secondIndex in (firstIndex + 1)..<candidates.count {
                    let first = candidates[firstIndex]
                    let second = candidates[secondIndex]
                    if first.layer == second.layer, !magicRows.contains(first.layer),
                       TimelineMath.rangesOverlap(
                           aStart: first.start,
                           aDuration: first.duration,
                           bStart: second.start,
                           bDuration: second.duration
                       ) {
                        return false
                    }
                }
            }
            return true
        }

        let unchanged = proposals(delta: 0)
        guard intrinsicallyValid(unchanged) else { return nil }

        let requested = proposals(delta: requestedDelta)
        if intrinsicallyValid(requested) { return requested }

        // 有効範囲は現在位置(0)を含む連続区間。大きなオーバードラッグも二分探索で止める。
        var validDelta = 0
        var invalidDelta = requestedDelta
        var valid = unchanged
        while abs(invalidDelta - validDelta) > 1 {
            let middle = validDelta + (invalidDelta - validDelta) / 2
            let middleCandidates = proposals(delta: middle)
            if intrinsicallyValid(middleCandidates) {
                validDelta = middle
                valid = middleCandidates
            } else {
                invalidDelta = middle
            }
        }
        return valid
    }

    func canAlignResize(resizeStart: Bool, boundary: Int) -> Bool {
        guard let anchorIndex,
              let candidates = resizeCandidates(resizeStart: resizeStart, requestedBoundary: boundary)
        else { return false }
        let candidate = candidates[anchorIndex]
        return (resizeStart ? candidate.start : candidate.start + candidate.duration) == boundary
    }

    func resize(resizeStart: Bool, requestedBoundary: Int) -> TimelineObjectDragResolution? {
        guard let candidates = resizeCandidates(resizeStart: resizeStart, requestedBoundary: requestedBoundary)
        else { return nil }

        var additionalLayer = 0
        while true {
            let collides = candidates.contains { candidate in
                let target = candidate.layer + additionalLayer
                return hasTimeOverlap(layer: target,
                    start: candidate.start,
                    duration: candidate.duration, allowsMagicRow: additionalLayer == 0
                )
            }
            if !collides { break }
            additionalLayer += 1
        }

        let placements = zip(originals, candidates).map { original, candidate in
            var object = original.1
            object.startFrame = candidate.start
            object.setDurationFrame(candidate.duration)
            if let offset = candidate.sourceOffset {
                object.mediaParamsValue.sourceOffsetSeconds = offset
            }
            return TimelineResolvedObjectPlacement(
                layerIndex: candidate.layer + additionalLayer,
                object: object
            )
        }
        return TimelineObjectDragResolution(
            anchorID: anchorID,
            placements: placements
        )
    }
}

enum TimelineMagnetTarget: Hashable, Comparable {
    case playhead
    case mediaEnd(UUID)
    case object(UUID)

    static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.playhead, .playhead): false
        case (.playhead, _), (.mediaEnd, .object): true
        case let (.mediaEnd(first), .mediaEnd(second)),
             let (.object(first), .object(second)): first < second
        default: false
        }
    }
}

struct TimelineMagnetEditPoint: Hashable {
    var target: TimelineMagnetTarget
    var frame: Int
}

struct PresentedApplicationError: Identifiable, Equatable {
    let id = UUID()
    let error: NSError
    var message: String { error.localizedDescription }

    init(_ error: Error) {
        self.error = error as NSError
    }
}

extension NSPasteboard.PasteboardType {
    static let walavideoObjects = NSPasteboard.PasteboardType("dev.walavideo.objects")
}

/// MainActor の deinit から Objective-C の通知トークンへ触れずに済むよう、
/// 通知センターの解除責務をトークン自身へ閉じ込める。
private final class NotificationObserverBox: @unchecked Sendable {
    private let token: NSObjectProtocol

    init(token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

/// エディタの状態と操作。プロジェクト、選択、再生位置、素材ドロップを一元管理する。
///
/// メディアの実体アクセスは security-scoped bookmark + セッションURLキャッシュで扱う
/// ([docs/features/drag-and-drop.md])。
@Observable
@MainActor
final class EditorModel: Document {
    let insight = WalavideoInsightConversation()
    @ObservationIgnored var magicObservers: [UUID: MagicFolderObserver] = [:]
    @ObservationIgnored var magicReloads: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var magicInitialReads: [UUID: MagicInitialRead] = [:]
    @ObservationIgnored var voiceLayerFill: Task<Void, Never>?
    @ObservationIgnored var voiceLayerFillIsStale = false
    @ObservationIgnored var magicFileOperation = false
    struct LinkTarget: Hashable {
        let spaceID: UUID
        let field: GraphPort
        let title: String
    }
    var linkTarget: LinkTarget?
    var layerSettingsTarget: LayerSettingsTarget?
    private(set) var project: Project {
        didSet {
            cachedTimelineDragSnapshot = nil
            cachedEditingTimelineGaps = nil
            cachedEditingTimelineEnd = nil
            cachedTimelineGapPath = nil
            if !project.spaces.contains(where: { $0.id == editingSpaceID }),
               let oldIndex = oldValue.spaces.firstIndex(where: { $0.id == editingSpaceID }) {
                let surviving = Set(project.spaces.map(\.id))
                let left = oldValue.spaces[..<oldIndex].last { surviving.contains($0.id) }
                let right = oldValue.spaces[(oldIndex + 1)...].first { surviving.contains($0.id) }
                if let neighbor = left ?? right { selectSpace(neighbor.id) }
            }
        }
    }
    private(set) var editingSpaceID: UUID {
        didSet {
            cachedEditingTimelineGaps = nil
            cachedEditingTimelineEnd = nil
            cachedTimelineGapPath = nil
        }
    }
    private var spaceFrames: [UUID: Int] = [:]
    private struct TimelineDragSnapshot {
        let spaceID: UUID
        let selection: [UUID]
        let resolver: TimelineDragResolver
        let objectPoints: [TimelineMagnetEditPoint]
    }
    @ObservationIgnored private var cachedTimelineDragSnapshot: TimelineDragSnapshot?
    @ObservationIgnored private var cachedEditingTimelineGaps: [Range<Int>]?
    @ObservationIgnored private var cachedEditingTimelineEnd: Int?
    @ObservationIgnored private var cachedTimelineGapPath: (width: CGFloat, scale: CGFloat, path: Path)?

    var editingSpace: Space {
        guard let space = WalavideoAPI.space(editingSpaceID).value(in: project) else {
            preconditionFailure("Space ID must belong to the project.")
        }
        return space
    }

    var editingTimeline: Timeline { editingSpace.timeline }

    var editingTimelineGaps: [Range<Int>] {
        // Register the project and editing-space reads even on a cache hit.
        let timeline = editingTimeline
        if let cachedEditingTimelineGaps { return cachedEditingTimelineGaps }
        let gaps = timeline.gaps
        cachedEditingTimelineGaps = gaps
        return gaps
    }

    var editingTimelineEnd: Int {
        let timeline = editingTimeline
        if let cachedEditingTimelineEnd { return cachedEditingTimelineEnd }
        let end = timeline.durationFrame
        cachedEditingTimelineEnd = end
        return end
    }

    func timelineGapPath(width: CGFloat, pxPerFrame: CGFloat) -> Path {
        let gaps = editingTimelineGaps
        let end = editingTimelineEnd
        if let cachedTimelineGapPath, cachedTimelineGapPath.width == width,
           cachedTimelineGapPath.scale == pxPerFrame {
            return cachedTimelineGapPath.path
        }
        let path = TimelineGapShape.makePath(gaps: gaps, endFrame: end, pxPerFrame: pxPerFrame, width: width)
        cachedTimelineGapPath = (width, pxPerFrame, path)
        return path
    }

    var editingProjectSnapshot: Project {
        var snapshot = evaluatedProjectSnapshot
        snapshot.rootSpaceID = editingSpaceID
        return snapshot
    }

    @ObservationIgnored private var measurementTask: Task<Void, Never>?
    @ObservationIgnored private var measurementInput: Project?
    private struct MeasurementMedia: Equatable {
        var urls: [UUID: URL]
        var sizes: [UUID: CGSize]
        var waveforms: [UUID: AudioWaveform]
        var durations: [UUID: Double]
    }

    private var measurementMedia: MeasurementMedia {
        MeasurementMedia(urls: sessionURLs, sizes: mediaPixelSizes, waveforms: audioWaveforms, durations: mediaDurations)
    }

    @ObservationIgnored private var measuredMedia: MeasurementMedia?
    private var measuredProject: Project?

    var evaluatedProjectSnapshot: Project {
        guard var measured = measuredProject, measurementInput == project, measuredMedia == measurementMedia else { return project }
        measured.rootSpaceID = project.rootSpaceID
        return measured
    }

    private func prepareLiveMeasurements() -> Bool {
        guard project.needsSpaceOutputMeasurements else {
            measurementTask?.cancel()
            measurementTask = nil
            measurementInput = nil
            measuredMedia = nil
            if measuredProject != nil { measuredProject = nil }
            return true
        }
        let sources = measurementMedia
        if measurementInput == project, measuredMedia == sources {
            return measuredProject != nil
        }
        measurementTask?.cancel()
        measuredProject = nil
        let input = project
        measurementInput = input
        measuredMedia = sources
        let media = ProjectFrameRenderer.MediaResolver(urlForMedia: { sources.urls[$0.token] },
            pixelSizeForMedia: { sources.sizes[$0.token] }, waveformForMedia: { sources.waveforms[$0.token] },
            durationForMedia: { sources.durations[$0.token] })
        measurementTask = Task {
            do {
                var snapshot = input
                for space in input.spaces where space.graph.links.contains(where: {
                    $0.source.owner == space.id && SpaceOutputMeasurement(rawValue: $0.source.key) != nil
                }) {
                    snapshot = try await WalavideoAPI.preparingSpaceOutputs(in: snapshot, spaceID: space.id, media: media)
                }
                try Task.checkCancellation()
                guard project == input, measurementMedia == sources else { return }
                measuredProject = snapshot
                invalidatePreview()
                ensureTimelineClock()
            } catch is CancellationError {
            } catch { if !Task.isCancelled { presentError(error) } }
        }
        return false
    }

    private struct BoundaryRead: Hashable {
        let spaceID: UUID
        let request: BoundaryRenderRequest
    }

    @ObservationIgnored private var boundaryReadInput: Project?
    @ObservationIgnored private var boundaryReadMedia: MeasurementMedia?
    @ObservationIgnored private var boundaryReadTasks: [BoundaryRead: Task<Void, Never>] = [:]
    @ObservationIgnored private var boundaryReadGeneration = UUID()
    private var boundaryReads: [BoundaryRead: (UUID, Result<ProjectFrameRenderer.BoundaryEvaluation, Error>)] = [:]

    func boundaryMeasurements(in spaceID: UUID) -> AppObjectPlacementResolver.BoundaryMeasurements {
        { request in
            let input = self.evaluatedProjectSnapshot
            let media = self.measurementMedia
            let key = BoundaryRead(spaceID: spaceID, request: request)
            let cached = self.boundaryReads[key]
            if self.boundaryReadInput == input, self.boundaryReadMedia == media,
               let (generation, value) = cached, generation == self.boundaryReadGeneration {
                return try value.get().measurements
            }
            self.scheduleBoundaryRead(key, input: input, media: media)
            throw request
        }
    }

    private func renderedBoundary(in spaceID: UUID) -> (BoundaryRenderRequest) -> SpatialObjectBoundary? {
        { request in
            let input = self.evaluatedProjectSnapshot
            if let frame = self.previewSurface.value, frame.request.spaceID == spaceID,
               frame.request.frame == request.frame, frame.request.project == input,
               frame.request.sizes == self.mediaPixelSizes, frame.request.revision == self.previewRevision,
               let output = frame.objectBoundaries.first(where: { $0.objectID == request.objectID }) {
                return output.boundary.spatial
            }
            let key = BoundaryRead(spaceID: spaceID, request: request)
            let cached = self.boundaryReads[key]
            guard self.boundaryReadInput == input, self.boundaryReadMedia == self.measurementMedia,
                  let (generation, result) = cached, generation == self.boundaryReadGeneration,
                  case let .success(value) = result else { return nil }
            return value.spatial
        }
    }

    func boundaryMeasurements(for objectID: UUID, effects: [VideoEffect], frame: Int,
                              spaceID: UUID) throws -> [UUID: ContourBoundaryMeasurement] {
        guard effects.contains(where: { $0.isEnabled && $0.measuresContour }) else { return [:] }
        return try boundaryMeasurements(in: spaceID)(BoundaryRenderRequest(objectID: objectID, frame: frame))
    }

    private func scheduleBoundaryRead(_ key: BoundaryRead, input: Project, media sources: MeasurementMedia) {
        if boundaryReadInput != input || boundaryReadMedia != sources {
            for task in boundaryReadTasks.values { task.cancel() }
            boundaryReadTasks.removeAll()
            boundaryReadGeneration = UUID()
            boundaryReadInput = input
            boundaryReadMedia = sources
        }
        guard boundaryReadTasks[key] == nil else { return }
        let generation = boundaryReadGeneration
        let media = ProjectFrameRenderer.MediaResolver(urlForMedia: { sources.urls[$0.token] },
            pixelSizeForMedia: { sources.sizes[$0.token] }, waveformForMedia: { sources.waveforms[$0.token] },
            durationForMedia: { sources.durations[$0.token] })
        boundaryReadTasks[key] = Task { [weak self] in
            let result: Result<ProjectFrameRenderer.BoundaryEvaluation, Error>
            do {
                result = .success(try await ProjectFrameRenderer.boundaryEvaluation(for: key.request,
                    in: input, spaceID: key.spaceID, media: media))
            } catch { result = .failure(error) }
            guard let self, !Task.isCancelled, self.boundaryReadGeneration == generation else { return }
            self.boundaryReadTasks[key] = nil
            if self.boundaryReads.count >= 128 { self.boundaryReads.removeAll(keepingCapacity: true) }
            self.boundaryReads[key] = (generation, result)
        }
    }

    func referenceableSpaces(for objectID: UUID) -> [Space] {
        guard let owner = project.spaces.first(where: { $0.timeline.find(objectID) != nil }) else { return [] }
        return project.spaces.filter { project.canReferenceSpace($0.id, from: owner.id) }
    }

    func previewFrame(forObjectID id: UUID) -> Int? {
        guard let owner = project.spaces.first(where: { $0.timeline.find(id) != nil }) else { return nil }
        return previewFrame(inSpaceID: owner.id)
    }

    func previewFrame(inSpaceID id: UUID) -> Int {
        id == editingSpaceID ? currentFrame : spaceFrames[id] ?? 0
    }

    func selectSpace(_ id: UUID) {
        guard id != editingSpaceID else { return }
        spaceFrames[editingSpaceID] = currentFrame
        timelinePlayer.pause()
        isPlaying = false
        editingSpaceID = id
        selectedObjectIDs = []
        clockSignature = nil
        clockResumeRate = nil
        invalidatePreview()
        ensureTimelineClock()
        setPlayhead(frame: spaceFrames[id] ?? 0)
    }

    @discardableResult
    func createSpace(name: String, onFailure: ((Error) -> Void)? = nil) -> UUID? {
        let space = Space(name: name)
        return edit(mutations: [WalavideoAPI.insertSpace(space)], actionName: WStrings.createSpace,
                    onFailure: onFailure) ? space.id : nil
    }

    var canDeleteEditingSpace: Bool { canDeleteSpace(editingSpaceID) }

    func canDeleteSpace(_ id: UUID) -> Bool {
        guard id != project.rootSpaceID, let space = WalavideoAPI.space(id).value(in: project) else { return false }
        let owned = Set(space.timeline.topLevelObjects.map(\.id))
        return !project.allObjects.contains { !owned.contains($0.id) && $0.referencedSpaceIDs.contains(id) }
    }

    func deleteEditingSpace() { deleteSpace(editingSpaceID) }

    @discardableResult
    func deleteSpace(_ id: UUID, onFailure: ((Error) -> Void)? = nil) -> Bool {
        guard canDeleteSpace(id) else { return false }
        let before = project
        let previousSpace = editingSpaceID
        let previousSelection = selectedObjectIDs
        let frame = currentFrame
        do {
            guard applyProjectEdit(try WalavideoAPI.prepareEdit(project, mutations: [WalavideoAPI.removeSpace(id)]))
            else { return false }
        } catch { onFailure?(error); return false }
        registerUndo(previousProject: before, previousSelection: previousSelection,
                     previousSpaceID: previousSpace, previousFrame: frame, actionName: WStrings.deleteSpace)
        return true
    }

    @discardableResult
    func setRootSpace(_ id: UUID, onFailure: ((Error) -> Void)? = nil) -> Bool {
        guard project.rootSpaceID != id, WalavideoAPI.space(id).value(in: project) != nil else { return false }
        return edit([WalavideoAPI.rootSpaceID], onFailure: onFailure) { $0 = id }
    }

    /// The windows that belong to this document find it by this id (`OpenDocuments`).
    let documentID = UUID()
    /// False once the document's window has closed, so the windows that belong to it close too.
    var isDocumentWindowOpen = true
    weak var documentWindow: NSWindow?
    /// The document system's description of this project's file; `nil` for a model made without one.
    @ObservationIgnored var documentConfiguration: URLDocumentConfiguration?
    /// 開いているプロジェクトファイル（`.wvi` / `.wvix`）。未保存時は `nil`。
    var projectFileURL: URL? { documentConfiguration?.fileURL }
    /// 利用者へ表示する失敗。開く・保存・プロキシ・書き出しで同じ表示経路を使う。
    var presentedError: PresentedApplicationError?
    var missingFontUsages: [MissingFontUsage] = []
    var isMissingFontRepairPresented = false
    /// 選択順を保持し、末尾を基準オブジェクトとする。
    var selectedObjectIDs: [UUID] = [] {
        didSet { cachedSelectedObjectIDs = nil }
    }
    @ObservationIgnored private var cachedSelectedObjectIDs: Set<UUID>?
    /// ドラッグ中だけ、選択中の全オブジェクトの表示位置を揃えるための解決結果。
    var timelineDragResolution: TimelineObjectDragResolution? {
        didSet { cachedDragPlacementIndices = nil }
    }
    @ObservationIgnored private var cachedDragPlacementIndices: [UUID: Int]?
    /// NSTextViewが報告したUTF-16選択。部分書式の対象決定に使う。
    var textSelectionByObjectID: [UUID: TextUTF16Range] = [:]
    /// The selection order also determines insertion after the last selected effect.
    var effectSelectionByObjectID: [UUID: [UUID]] = [:]
    /// The text part customization chosen in each text object's list, kept like the effect selection.
    var textPartCustomizationSelectionByObjectID: [UUID: UUID] = [:]
    var manipulationTarget: WalavideoManipulationTarget? {
        didSet {
            if manipulationTarget?.objectID != oldValue?.objectID
                || manipulationTarget?.effectID != oldValue?.effectID {
                selectedManipulationKeyframeID = nil
            }
        }
    }
    var selectedManipulationKeyframeID: UUID?
    /// The line whose points the path view edits. It follows the selection.
    var pathViewTarget: ShapeEditAddress? {
        didSet { if pathViewTarget != oldValue { selectedPathHandle = nil } }
    }
    var selectedPathHandle: PathHandle?
    /// Insight may request all boundaries without a second edit model or a new user setting.
    var showsAllManipulationBoundaries = false
    /// Native surfaces share the main preview buffer; publishing does not invalidate SwiftUI per frame.
    @ObservationIgnored let previewSurface = CurrentValueSubject<ProjectPreviewFrame?, Never>(nil)
    private typealias EffectSelectionSnapshot = [UUID: [UUID]]
    var selectedObjectID: UUID? {
        get { selectedObjectIDs.last }
        set {
            if let newValue { selectedObjectIDs = [newValue] }
            else { selectedObjectIDs = [] }
        }
    }
    var currentFrame: Int = 0
    var isPlaying: Bool = false
    /// The preview is covered while playback waits for its audio to be prepared.
    var isWaitingForAudio = false
    /// Whether the shared preview is currently presented in its own window.
    var isPreviewDetached = false
    /// タイムライン横ズーム（px / frame）。ピンチ・拡大縮小操作で変更。
    var timelinePxPerFrame: CGFloat = TimelineLayout.defaultPxPerFrame
    /// 生メディアの元ピクセルサイズ（向き適用済み）。キーは `MediaRef.token`。
    /// 描画は同期I/Oを避けてこのキャッシュを読み、未取得なら `loadPixelSizeIfNeeded` が非同期で埋める。
    var mediaPixelSizes: [UUID: CGSize] = [:]

    /// タイムライン時計。純正 `AVPlayerView` がこのプレイヤーを操作する。
    let timelinePlayer = AVPlayer()

    enum ExportPhase: Equatable {
        case choosingDestination, writing, reviewing, warnings(String)
    }
    private(set) var exportPhase: ExportPhase?
    private(set) var exportStatus: ProjectMovieExporter.Progress?
    /// 計測できない準備・解析・最終保存中は不定進捗。
    var exportProgress: Double? { exportStatus?.fractionCompleted }
    var animationSpacingRequest: WalavideoAnimationSpacingRequest?
    var isProjectSettingsPresented = false
    var exportSheet: ExportSheetKind?
    let fileLoading = FileLoadingProgress()
    var effectCatalogRequest: EffectCatalogRequest?
    /// The colour part whose image or video the crop editor shows. Cockpit Mode presents it as a
    /// sheet; Walavi Insight shows the same editor in its input field.
    var mediaCropTarget: MediaCropTarget?
    /// 元素材の実サンプルから生成した表示用ピーク。キーは `MediaRef.token`。
    var audioWaveforms: [UUID: AudioWaveform] = [:]
    /// 素材尺。末尾保持とループの時刻写像に使う。
    var mediaDurations: [UUID: Double] = [:]
    /// 手動生成済みプロキシ。プレビューだけが使用し、書き出しには渡さない。
    var proxyURLs: [UUID: URL] = [:]
    var proxyGeneratingTokens: Set<UUID> = []
    /// 設定ウインドウでの GenAI 切替をプレビューへ伝える観測用の世代。
    private(set) var genAIStateRefresh = 0

    /// セッション中に解決したライブ URL(token → URL)。
    @ObservationIgnored private var sessionURLs: [UUID: URL] = [:]
    @ObservationIgnored private var extractedMedia: ProjectFileStore.ExtractedMedia?
    /// startAccessingSecurityScopedResource 済みで、終了時に stop するURL。
    @ObservationIgnored private var accessedURLs: [URL] = []
    @ObservationIgnored private var soundEffectPipelines: [SoundEffectModel: StableAudioPipeline] = [:]
    /// Track the active seek separately from the newest requested destination.
    private var timelineSeekID: UUID?
    private var timelineSeekTarget: (time: CMTime, completion: (@MainActor () -> Void)?)?
    var isSeekingTimelinePlayer: Bool { timelineSeekTarget != nil }
    private(set) var previewRevision = UUID()
    private struct TimelineClockConfiguration: Equatable {
        let durationFrame: Int
        let fps: Double
        let width: Int
        let height: Int
        var audio: [ExportCompositionBuilder.AudioClip]
        let audioOutput: ProjectAudioOutput
        let urls: [UUID: URL]

        var usesSourceSeparation: Bool {
            audio.contains { clip in
                guard let media = clip.object.media, urls[media.token] != nil else { return false }
                return clip.effectInputs.contains { input in
                    input.effects.contains { effect in
                        guard case let .sourceSeparation(settings) = effect.settings else { return false }
                        return !settings.sources.isEmpty
                    }
                }
            }
        }
    }
    private var activeSourceSeparation: (progress: AudioSourcePreparation, cancellation: [WalavideoAPI.Mutation])?
    var sourceSeparationPreparation: AudioSourcePreparation? { activeSourceSeparation?.progress }
    var isPreparingSourceSeparation: Bool { sourceSeparationPreparation != nil }
    @ObservationIgnored private var preparedClockProject: Project?
    @ObservationIgnored private var preparedClock: TimelineClockItem.Prepared?
    @ObservationIgnored private var clockSignature: TimelineClockConfiguration?
    @ObservationIgnored private var clockTask: Task<Void, Never>?
    /// The rate playback had when a rebuilt clock replaced the object, until its seek restores it.
    @ObservationIgnored private var clockResumeRate: Float?
    @ObservationIgnored private var clockItemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var clockPlaybackInterruption: AnyCancellable?
    @ObservationIgnored private var clockAudioErrors: [AudioProcessingStatus] = []
    /// Responses and completed spaces of the latest preview preparation, reused only for
    /// unchanged inputs: an edit elsewhere does not recompute a long child space or reverb.
    @ObservationIgnored private let audioReuse = ProjectAudioReuse()
    /// The clock object's audio: the shared PCM tree, started only where it is prepared.
    @ObservationIgnored private lazy var timelineAudio = TimelineAudioPlayback(player: timelinePlayer, isSeeking: { [weak self] in
        self?.isSeekingTimelinePlayer ?? false
    }, failed: { [weak self] in self?.checkTimelineAudioProcessing() },
       waitingChanged: { [weak self] in self?.isWaitingForAudio = $0 })
    @MainActor private final class PixelSizeLoad {
        let url: URL
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<CGSize?, Error>] = [:]

        init(url: URL) { self.url = url }
    }
    @ObservationIgnored private var pixelSizeLoads: [UUID: PixelSizeLoad] = [:]
    /// 同じオブジェクトへ続けて素材を選んだとき、古い非同期結果を捨てるための世代。
    @ObservationIgnored private var mediaAssignmentOperations: [UUID: UUID] = [:]
    @ObservationIgnored private var activeExporter: ProjectMovieExporter?
    @ObservationIgnored private var exportTask: Task<Bool, Never>?
    @ObservationIgnored private var exportWarningResponse: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?
    @ObservationIgnored weak var undoManager: UndoManager? {
        didSet {
            guard oldValue !== undoManager else { return }
            pendingFileUndos.removeAll()
            undoGroupObservers = undoManager.map { manager in
                [
                    NotificationObserverBox(token: NotificationCenter.default.addObserver(
                        forName: .NSUndoManagerDidOpenUndoGroup, object: manager, queue: nil
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            if self?.undoManager?.groupingLevel == 1 { self?.pendingFileUndos.removeAll() }
                        }
                    }),
                    NotificationObserverBox(token: NotificationCenter.default.addObserver(
                        forName: .NSUndoManagerWillCloseUndoGroup, object: manager, queue: nil
                    ) { [weak self] _ in
                        MainActor.assumeIsolated { self?.closeFileUndoGroup() }
                    })
                ]
            } ?? []
        }
    }
    @ObservationIgnored private var undoGroupObservers: [NotificationObserverBox] = []
    @ObservationIgnored private var pendingFileUndos: [MagicFileEdit] = []
    @ObservationIgnored private var inverseFileUndos: [MagicFileEdit] = []
    private(set) var fileUndoHistoryRevision = 0
    private static let fileUndoKey = UndoManager.UserInfoKey(rawValue: "dev.walavideo.fileEdits")
    @ObservationIgnored private var suppressUndoRegistration = false
    @ObservationIgnored private var editGestureDepth = 0
    @ObservationIgnored private var editGestureStartProject: Project?
    @ObservationIgnored private var contextualAnalysisID = UUID()
    @ObservationIgnored private var genAISettingObserver: NotificationObserverBox?

    init(project: Project = Project(), configuration: URLDocumentConfiguration? = nil) {
        self.project = project
        self.preparedClockProject = project
        self.editingSpaceID = project.rootSpaceID
        self.documentConfiguration = configuration
        timelinePlayer.actionAtItemEnd = .pause
        let genAISettingNotificationToken = NotificationCenter.default.addObserver(
            forName: .walavideoGenAISettingChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.genAIStateRefresh &+= 1
                self.ensureTimelineClock()
            }
        }
        genAISettingObserver = NotificationObserverBox(token: genAISettingNotificationToken)
        hydrateMediaCaches()
        refreshContextualBreakProfilesInBackground()
        OpenDocuments.register(self)
    }

    /// 古いプロジェクトはまず通常改行で表示し、文脈候補を別タスクで補う。
    /// 解析中に本文や書式が変わった場合はスナップショット一致に失敗し、
    /// 古い結果をプロジェクトへ戻さない。
    private func refreshContextualBreakProfilesInBackground() {
        let analysisID = UUID()
        contextualAnalysisID = analysisID
        let snapshot = project
        Task.detached(priority: .utility) {
            let profiles = TextContextualBreakAnalyzer.renewedProfiles(in: snapshot)
            guard !profiles.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.contextualAnalysisID == analysisID,
                      self.project == snapshot else { return }
                do {
                    try self.applyUnrecorded(mutations: [WalavideoAPI.setTextContextualBreakProfiles(profiles)])
                } catch {
                    self.presentError(error)
                }
            }
        }
    }

    /// ウィンドウタイトル／Path Control 用の表示名。
    var projectDisplayName: String {
        if let window = documentWindow, let document = NSDocumentController.shared.document(for: window) {
            return document.displayName
        }
        if let projectFileURL {
            return projectFileURL.deletingPathExtension().lastPathComponent
        }
        return project.name
    }

    // MARK: プロジェクトファイル（`Document`）

    /// The document system opens, saves, autosaves and asks about unsaved changes. A new document
    /// is an empty project; opening a file hands this model what the reader read.
    nonisolated static let readableContentTypes: [UTType] = [
        ProjectFileStore.Format.externalProject.contentType,
        ProjectFileStore.Format.bundledProject.contentType,
    ]

    nonisolated func reader(configuration: sending ReadConfiguration) -> sending ProjectDocumentReader {
        ProjectDocumentReader(format: .init(contentType: configuration.contentType))
    }

    nonisolated func writer(configuration: sending WriteConfiguration) -> sending ProjectDocumentWriter {
        ProjectDocumentWriter(configuration: configuration)
    }

    func snapshot(contentType: UTType) async throws -> sending ProjectFileStore.Snapshot {
        try ProjectFileStore.snapshot(
            project: project,
            as: ProjectFileStore.Format(contentType: contentType),
            extractedMedia: extractedMedia,
            resolveMediaURL: { self.resolvedURL(for: $0) }
        )
    }

    func apply(snapshot: sending ProjectFileStore.LoadedProject,
               previous: sending ProjectFileStore.LoadedProject?) async throws {
        releaseFileAccess()
        editingSpaceID = snapshot.project.rootSpaceID
        project = snapshot.project
        spaceFrames = [:]
        sessionURLs = snapshot.bundledMediaURLs
        extractedMedia = snapshot.extractedMedia
        selectedObjectID = nil
        effectSelectionByObjectID = [:]
        textPartCustomizationSelectionByObjectID = [:]
        currentFrame = 0
        invalidatePreview()
        discardTimelineClockItem()
        clockTask?.cancel()
        clockSignature = nil
        clockResumeRate = nil
        activeSourceSeparation = nil
        preparedClockProject = project
        mediaPixelSizes = [:]
        audioWaveforms = [:]
        mediaDurations = [:]
        proxyURLs = [:]
        let oldLoads = pixelSizeLoads
        pixelSizeLoads = [:]
        for load in oldLoads.values {
            load.task?.cancel()
            let waiters = load.waiters.values
            load.waiters.removeAll()
            for waiter in waiters { waiter.resume(throwing: CancellationError()) }
        }
        hydrateMediaCaches()
        inspectMissingFonts(presentIfNeeded: true)
        refreshContextualBreakProfilesInBackground()
    }

    /// Files that could not be read are left out and reported together.
    func presentUnreadableFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = WStrings.cannotAddFiles(urls.count.formatted())
        // The names, with their extensions, in a list that scrolls when it is long.
        let names = urls.map(\.lastPathComponent)
        let list = NSHostingView(rootView: List(names, id: \.self) { Text($0) }.frame(width: 320, height: 160))
        list.frame = NSRect(x: 0, y: 0, width: 320, height: 160)
        alert.accessoryView = list
        Task { _ = await WalavideoAlert.run(alert, for: documentWindow) }
    }

    func presentError(_ error: Error) {
        let next = PresentedApplicationError(error)
        guard presentedError?.error != next.error else { return }
        presentedError = next
    }

    /// The send to another company's model that is waiting for the person's answer. Insight and
    /// every AI operation ask through here, one at a time; the view that shows it answers with
    /// `answerExternalSending`.
    private(set) var pendingExternalSending: WalavideoExternalSending?
    @ObservationIgnored private var externalSendingWaiting: [(sending: WalavideoExternalSending, answer: CheckedContinuation<Bool, Never>)] = []

    func confirmExternalSending(_ sending: WalavideoExternalSending) async -> Bool {
        guard isDocumentWindowOpen, !Task.isCancelled else { return false }
        if !sending.requiresConfirmation,
           UserDefaults.standard.bool(forKey: WalavideoPreferenceKey.skipsExternalSendingConfirmation(sending.provider)) { return true }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                externalSendingWaiting.append((sending, continuation))
                if pendingExternalSending == nil { pendingExternalSending = sending }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelExternalSending(sending.id) }
        }
    }

    private func cancelExternalSending(_ id: UUID) {
        guard let index = externalSendingWaiting.firstIndex(where: { $0.sending.id == id }) else { return }
        externalSendingWaiting.remove(at: index).answer.resume(returning: false)
        pendingExternalSending = externalSendingWaiting.first?.sending
    }

    func cancelPendingExternalSending() {
        let waiting = externalSendingWaiting
        externalSendingWaiting.removeAll()
        pendingExternalSending = nil
        for request in waiting { request.answer.resume(returning: false) }
    }

    func answerExternalSending(_ id: UUID, allowed: Bool, skipsConfirmation: Bool = false) {
        guard let first = externalSendingWaiting.first, first.sending.id == id else { return }
        let provider = first.sending.provider
        externalSendingWaiting.removeFirst()
        if allowed, skipsConfirmation, !first.sending.requiresConfirmation {
            UserDefaults.standard.set(true, forKey: WalavideoPreferenceKey.skipsExternalSendingConfirmation(provider))
            externalSendingWaiting.removeAll { waiting in
                guard waiting.sending.provider == provider, !waiting.sending.requiresConfirmation else { return false }
                waiting.answer.resume(returning: true)
                return true
            }
        }
        pendingExternalSending = externalSendingWaiting.first?.sending
        first.answer.resume(returning: allowed)
    }

    /// プロジェクト読込時のみシートを開き、以後はフォント構成変更に応じて未解決行だけを更新する。
    func inspectMissingFonts(presentIfNeeded: Bool) {
        var result: [MissingFontUsage] = []
        func visit(_ object: Object) {
            if let text = object.text {
                let nsText = text.content as NSString
                for span in text.spans {
                    let lower = min(max(0, span.range.location), nsText.length)
                    let upper = min(max(lower, span.range.upperBound), nsText.length)
                    let raw = nsText.substring(with: NSRange(location: lower, length: upper - lower))
                    let compact = raw.replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let snippet = compact.isEmpty ? WStrings.emptyText : String(compact.prefix(24))
                    if !TextFontCatalog.isInstalled(span.style.font) {
                        result.append(MissingFontUsage(
                            objectID: object.id,
                            targetID: span.id,
                            target: .span,
                            reference: span.style.font,
                            objectName: WalavideoObjectDisplayName.displayName(for: object),
                            snippet: snippet
                        ))
                    }
                }
                for group in text.characterGroups where !TextFontCatalog.isInstalled(group.typography.font) {
                    result.append(MissingFontUsage(
                        objectID: object.id,
                        targetID: group.id,
                        target: .group,
                        reference: group.typography.font,
                        objectName: WalavideoObjectDisplayName.displayName(for: object),
                        snippet: group.kinds.map(\.unicodeName).joined(separator: WStrings.characterKindSeparator)
                    ))
                }
            }
        }
        for object in project.allObjects { visit(object) }
        missingFontUsages = result
        if presentIfNeeded, !result.isEmpty { isMissingFontRepairPresented = true }
        if result.isEmpty { isMissingFontRepairPresented = false }
    }

    func setTextAutomaticLineHeight(_ enabled: Bool, in id: UUID, range: TextUTF16Range,
                                    resolvedText: TextSpec) {
        edit(mutations: [WalavideoAPI.setTextAutomaticLineHeight(enabled, range: range, resolvedText: resolvedText, in: id)])
    }

    func setTextWrapMode(_ mode: TextWrapMode, in id: UUID, range: TextUTF16Range,
                         automaticDimensions: TextInspectorAutomaticDimensions) {
        edit(mutations: [WalavideoAPI.setTextWrapMode(
            mode, range: range,
            automaticInline: automaticDimensions.inline, automaticBlock: automaticDimensions.block,
            breakProfile: TextContextualBreakAnalyzer.updatedProfile(for:), in: id)])
    }

    func applyTextFontPreset(_ preset: InstalledFontPreset, to ids: [UUID], range: TextUTF16Range,
                             updatesAnimation: Bool) {
        let axisBounds = TextFontCatalog.axisBounds(for: preset.reference)
        edit(mutations: ids.map {
            WalavideoAPI.applyTextFontPreset(preset.reference, axisValues: preset.axisValues, axisBounds: axisBounds,
                                             range: range, updatesAnimation: updatesAnimation, in: $0)
        })
    }

    func replaceMissingFont(
        _ usage: MissingFontUsage,
        with reference: TextFontReference,
        variationAxes: [UInt32: Double]? = nil
    ) {
        switch usage.target {
        case .span:
            edit(mutations: [WalavideoAPI.replaceTextSpanFont(
                usage.targetID, with: reference, variationAxes: variationAxes,
                axisBounds: TextFontCatalog.axisBounds(for: reference), in: usage.objectID)],
                 actionName: WStrings.replaceFont)
        case .group:
            edit([WalavideoAPI.textTypography(group: usage.targetID, in: usage.objectID)], actionName: WStrings.replaceFont) {
                $0.variationAxes = variationAxes ?? TextFontCatalog.clampedAxes($0.variationAxes, for: reference)
                $0.font = reference
            }
        }
        TextLayoutEngine.invalidateCaches()
        inspectMissingFonts(presentIfNeeded: false)
    }

    func fontSetDidChange() {
        TextLayoutEngine.invalidateCaches()
        inspectMissingFonts(presentIfNeeded: false)
    }

    @discardableResult
    private func beginFileAccessIfNeeded(for url: URL) -> Bool {
        if accessedURLs.contains(url) { return true }
        guard url.startAccessingSecurityScopedResource() else { return false }
        accessedURLs.append(url)
        return true
    }

    private func releaseFileAccess() {
        for url in accessedURLs { url.stopAccessingSecurityScopedResource() }
        accessedURLs = []
        sessionURLs = [:]
    }

    func closeWindowResources() {
        measurementTask?.cancel()
        cancelPendingExternalSending()
        for task in magicReloads.values { task.cancel() }
        magicReloads.removeAll()
        magicObservers.removeAll()
        releaseFileAccess()
    }

    // MARK: 選択

    var selectedObject: Object? {
        selectedObjectID.flatMap { editingTimeline.find($0) }
    }

    func select(_ id: UUID?) { selectedObjectID = id }

    func selectObjectsAtPlayhead(toRight: Bool, selectedLayersOnly: Bool = false) {
        selectedObjectIDs = layersForObjectSelection(selectedLayersOnly: selectedLayersOnly).flatMap(\.objects).filter {
            toRight ? $0.endFrame > currentFrame : $0.startFrame < currentFrame
        }.map(\.id)
    }

    func selectAllObjects(selectedLayersOnly: Bool = false) {
        selectedObjectIDs = layersForObjectSelection(selectedLayersOnly: selectedLayersOnly).flatMap(\.objects).map(\.id)
    }

    private func layersForObjectSelection(selectedLayersOnly: Bool) -> [Layer] {
        let layers = editingTimeline.layers
        guard selectedLayersOnly else { return layers }
        let selected = selectedObjectIDSet
        return layers.filter { layer in
            layer.objects.contains { selected.contains($0.id) }
        }
    }

    func toggleSelection(_ id: UUID) {
        if let index = selectedObjectIDs.firstIndex(of: id) {
            selectedObjectIDs.remove(at: index)
        } else {
            selectedObjectIDs.append(id)
        }
    }

    private var selectedObjectIDSet: Set<UUID> {
        // Register the selection read even when the lookup set is already available.
        let ordered = selectedObjectIDs
        if let cachedSelectedObjectIDs { return cachedSelectedObjectIDs }
        let ids = Set(ordered)
        cachedSelectedObjectIDs = ids
        return ids
    }

    func isSelected(_ id: UUID) -> Bool { selectedObjectIDSet.contains(id) }

    func timelineDragPlacement(forPeer id: UUID) -> TimelineResolvedObjectPlacement? {
        guard let resolution = timelineDragResolution, resolution.anchorID != id else { return nil }
        if cachedDragPlacementIndices == nil {
            cachedDragPlacementIndices = Dictionary(
                resolution.placements.enumerated().lazy.map { ($0.element.object.id, $0.offset) },
                uniquingKeysWith: { first, _ in first })
        }
        return cachedDragPlacementIndices?[id].map { resolution.placements[$0] }
    }

    func clearSelection() { selectedObjectID = nil }

    // MARK: オブジェクトのクリップボード

    func canCopySelectedObjects() -> Bool {
        let layers = editingTimeline.layers
        let selected = selectedObjectIDSet
        return layers.contains { layer in
            layer.objects.contains { selected.contains($0.id) }
        }
    }

    @discardableResult
    func copySelectedObjects(
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        let layers = editingTimeline.layers
        let selection = selectedObjectIDs
        guard !selection.isEmpty else { return false }
        let locations = Dictionary(uniqueKeysWithValues: layers.enumerated().flatMap { layerIndex, layer in
            layer.objects.map { ($0.id, (layerIndex, $0)) }
        })
        var entries = selection.compactMap { id -> ObjectClipboardEntry? in
            guard let (layerIndex, object) = locations[id] else { return nil }
            return ObjectClipboardEntry(
                object: object,
                sourceLayerIndex: layerIndex,
                sourceLayerID: layers[layerIndex].id
            )
        }
        var spaces = clipboardSpaces(for: entries.map(\.object))
        do {
            for index in entries.indices { try prepareClipboardMedia(&entries[index].object) }
            for space in spaces.indices {
                for layer in spaces[space].timeline.layers.indices {
                    for object in spaces[space].timeline.layers[layer].objects.indices {
                        try prepareClipboardMedia(&spaces[space].timeline.layers[layer].objects[object])
                    }
                }
            }
        } catch { presentError(error); return false }
        guard !entries.isEmpty,
              let data = try? JSONEncoder().encode(ObjectClipboardPayload(
                  sourceProjectID: project.id,
                  sourceSpaceID: editingSpaceID,
                  spaces: spaces,
                  entries: entries,
                  links: project.spaces[project.spaceIndex(editingSpaceID)].graph.links.filter { link in
                      entries.contains { $0.object.id == link.destination.owner }
                  },
                  assertionGraph: project.assertionGraph.reachableMetadata(
                    from: Set(entries.map { AssertionSubject.object($0.object.id) })
                  )
              )) else { return false }
        pasteboard.clearContents()
        return pasteboard.setData(data, forType: .walavideoObjects)
    }

    private func clipboardSpaces(for objects: [Object]) -> [Space] {
        var ids: Set<UUID> = []
        func visit(_ id: UUID) {
            guard ids.insert(id).inserted else { return }
            project.spaces[project.spaceIndex(id)].timeline.topLevelObjects.flatMap(\.referencedSpaceIDs).forEach(visit)
        }
        objects.flatMap(\.referencedSpaceIDs).forEach(visit)
        return project.spaces.filter { ids.contains($0.id) }
    }

    private func prepareClipboardMedia(_ object: inout Object) throws {
        try object.mutateMediaReferences { media in
            guard let url = resolvedURL(for: media) else { return }
            let persistent = try extractedMedia?.persistentURL(for: url) ?? url
            media.bookmark = try persistent.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    func canPasteObjects(from pasteboard: NSPasteboard = .general) -> Bool {
        guard let data = pasteboard.data(forType: .walavideoObjects),
              let payload = try? JSONDecoder().decode(ObjectClipboardPayload.self, from: data)
        else { return false }
        return !payload.entries.isEmpty
    }

    @discardableResult
    func pasteObjects(
        from pasteboard: NSPasteboard = .general
    ) -> [UUID] {
        guard let data = pasteboard.data(forType: .walavideoObjects),
              let payload = try? JSONDecoder().decode(ObjectClipboardPayload.self, from: data),
              !payload.entries.isEmpty
        else { return [] }

        var pasted: ObjectPasteResult?
        let applied = commitEdit(actionName: WStrings.pasteObjects, onFailure: { _ in }) {
            pasted = try WalavideoAPI.pasteObjects(payload, into: editingSpaceID, from: currentFrame, project: project)
            return pasted?.edit
        }
        guard applied, let pasted else { return [] }

        selectedObjectIDs = pasted.insertedIDs
        TextLayoutEngine.invalidateCaches()
        inspectMissingFonts(presentIfNeeded: false)
        hydrateMediaCaches(for: pasted.importedObjects)
        return pasted.insertedIDs
    }

    @discardableResult
    func cutSelectedObjects(
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard copySelectedObjects(to: pasteboard) else { return false }
        return deleteObjects(selectedObjectIDs)
    }

    /// タイムライン横ズームを設定する。
    func setTimelineZoom(_ pxPerFrame: CGFloat) {
        timelinePxPerFrame = TimelineLayout.clampPxPerFrame(pxPerFrame)
    }

    func adjustTimelineZoom(factor: CGFloat) {
        setTimelineZoom(timelinePxPerFrame * factor)
    }

    /// 選択中のオブジェクト（所属トップレベル）を削除する。
    func deleteSelectedObject() {
        deleteObjects(selectedObjectIDs)
    }

    @discardableResult
    func deleteObjects(_ ids: [UUID], onFailure: ((Error) -> Void)? = nil) -> Bool {
        let before = project
        let beforeSelection = selectedObjectIDs
        let beforeEffectSelection = effectSelectionSnapshot
        guard !ids.isEmpty, ids.allSatisfy({ project.findObject($0) != nil }) else { return false }
        if deleteMagicSelection(ids, onFailure: onFailure) { return project != before }
        do {
            guard applyProjectEdit(try WalavideoAPI.prepareEdit(project, mutations: [WalavideoAPI.removeObjects(ids)]))
            else { return false }
        } catch {
            if let onFailure { onFailure(error) } else { presentError(error) }
            return false
        }
        selectedObjectIDs.removeAll { ids.contains($0) }
        pruneEffectSelections()
        registerUndo(
            previousProject: before,
            previousSelection: beforeSelection,
            previousEffectSelection: beforeEffectSelection,
            actionName: WStrings.deleteObjects
        )
        return true
    }

    static var isEditingTextInput: Bool {
        isTextInputResponder(NSApp.keyWindow?.firstResponder)
    }

    static func isTextInputResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if responder is NSTextView { return true }
        if responder is NSTextField { return true }
        return responder is NSTextInputClient
    }

    func presentEffectCatalog(primaryObjectID: UUID?, scope: EffectScope? = nil) {
        guard !selectedObjectIDs.isEmpty else { return }
        let insertionAfterEffectID: UUID?
        if let scope, let primaryObjectID, let object = project.findObject(primaryObjectID) {
            insertionAfterEffectID = selectedEffectIDs(in: object, scope: scope).last
        } else {
            insertionAfterEffectID = rememberedEffectInsertionAfter()
        }
        effectCatalogRequest = EffectCatalogRequest(
            primaryObjectID: primaryObjectID, insertionAfterEffectID: insertionAfterEffectID,
            scope: scope ?? effectScope(primaryObjectID: primaryObjectID, effectID: insertionAfterEffectID))
    }

    private func effectScope(primaryObjectID: UUID?, effectID: UUID?) -> EffectScope {
        guard let primaryObjectID, let effectID,
              let object = project.findObject(primaryObjectID) else { return .image }
        return object.effectScope(containing: effectID) ?? .image
    }

    func effectTargetObjectIDs(primaryObjectID: UUID?, scope: EffectScope = .image) -> [UUID] {
        var ids = selectedObjectIDs
        if case .textPartCustomization = scope {
            ids = primaryObjectID.map { [$0] } ?? []
        } else if let primaryObjectID, !ids.contains(primaryObjectID) {
            ids.append(primaryObjectID)
        }
        return ids.filter { id in
            guard let object = project.findObject(id) else { return false }
            return EffectGroup.allCases.contains { $0.supports(object, in: scope) }
        }
    }

    func availableEffectDefinitions(primaryObjectID: UUID?, scope: EffectScope = .image) -> [EffectDefinitionDescriptor] {
        availableEffectDefinitions(targetObjectIDs: effectTargetObjectIDs(primaryObjectID: primaryObjectID, scope: scope),
                                   scope: scope)
    }

    func availableEffectDefinitions(targetObjectIDs: [UUID], scope: EffectScope = .image) -> [EffectDefinitionDescriptor] {
        let targets = targetObjectIDs.compactMap { project.findObject($0) }
        return WalavideoAPI.effectDefinitions.filter { definition in
            targets.contains { definition.groupID.supports($0, in: scope) }
        }
    }

    /// Evaluate the target effect's boundary at an explicit frame without changing selection.
    func effectBoundaryGeometry(objectID: UUID, effectID: UUID, atFrame frame: Int,
                                onFailure: ((Error) -> Void)? = nil) -> VideoEffectGeometry? {
        guard let source = project.findObject(objectID),
              let owner = project.spaces.first(where: { $0.timeline.find(objectID) != nil }) else { return nil }
        var snapshot = evaluatedProjectSnapshot
        snapshot.rootSpaceID = owner.id
        do {
        snapshot = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: snapshot, spaceID: owner.id,
            frame: frame, mediaPixelSize: { self.pixelSize(for: $0) },
            boundaryMeasurements: boundaryMeasurements(in: owner.id))
        let resolver = AppObjectPlacementResolver(project: snapshot, frame: frame, mediaPixelSize: { self.pixelSize(for: $0) },
            boundaryMeasurements: boundaryMeasurements(in: owner.id))
        let evaluated = resolver.evaluated(source)
        guard let scope = evaluated.effectScope(containing: effectID) else { return nil }
        let effects = evaluated[effects: scope].prefix(while: { $0.id != effectID }).compactMap(\.video)
        if let error = resolver.graph.evaluationError { throw error }
        let references = try resolver.placementBoundaries(for: effects)
        let enclosures = try resolver.enclosureBoundaries(for: effects)
        guard let bounds = resolver.effectBaseBounds(of: evaluated, scope: scope) else { return nil }
        var geometry = VideoEffectGeometry(bounds: bounds, yAxisPointsDown: true)
        geometry.setBoundaryCornerRadius(evaluated.boundaryCornerRadius ?? 0)
        let measurements = try boundaryMeasurements(for: objectID, effects: effects, frame: frame, spaceID: owner.id)
        geometry.applyEnabled(effects, projectSize: snapshot.rootSpace.pixelSize,
            placementBoundaries: references, contourMeasurements: measurements, enclosureBoundaries: enclosures)
        if let error = resolver.graph.evaluationError { throw error }
        return geometry
        } catch is BoundaryRenderRequest {
            return nil
        } catch {
            if let onFailure { onFailure(error) } else { presentError(error) }
            return nil
        }
    }

    private func effectBoundarySize(objectID: UUID, effectID: UUID, atFrame frame: Int,
                                    onFailure: ((Error) -> Void)? = nil) -> CGSize? {
        guard let geometry = effectBoundaryGeometry(objectID: objectID, effectID: effectID, atFrame: frame,
                                                    onFailure: onFailure) else { return nil }
        let points = geometry.objectBoundary.points
        let size = CGSize(width: hypot(points[1].x - points[0].x, points[1].y - points[0].y),
                          height: hypot(points[3].x - points[0].x, points[3].y - points[0].y))
        return size
    }

    func convertChromaticCenterUnit(objectID: UUID, effectID: UUID, to unit: ChromaticCenterUnit, atFrame frame: Int) {
        guard let size = effectBoundarySize(objectID: objectID, effectID: effectID, atFrame: frame) else { return }
        edit(mutations: [WalavideoAPI.convertEffectUnit(.chromaticCenter(unit), effectID: effectID, in: objectID, boundarySize: size)])
    }

    func convertBlurOriginUnit(objectID: UUID, effectID: UUID, to unit: RadialBlurCenterUnit, atFrame frame: Int) {
        guard let size = effectBoundarySize(objectID: objectID, effectID: effectID, atFrame: frame) else { return }
        edit(mutations: [WalavideoAPI.convertEffectUnit(.blurOrigin(unit), effectID: effectID, in: objectID, boundarySize: size)])
    }

    func convertRadialBlurCenterUnit(objectID: UUID, effectID: UUID, to unit: RadialBlurCenterUnit, atFrame frame: Int) {
        guard let size = effectBoundarySize(objectID: objectID, effectID: effectID, atFrame: frame) else { return }
        edit(mutations: [WalavideoAPI.convertEffectUnit(.radialBlurCenter(unit), effectID: effectID, in: objectID, boundarySize: size)])
    }

    @discardableResult
    func convertMosaicSizeUnit(objectID: UUID, effectID: UUID, to unit: MosaicUnit, atFrame frame: Int,
                               onFailure: ((Error) -> Void)? = nil) -> Bool {
        guard let size = effectBoundarySize(objectID: objectID, effectID: effectID, atFrame: frame,
                                            onFailure: onFailure) else { return false }
        return edit(mutations: [WalavideoAPI.convertEffectUnit(.mosaicSize(unit), effectID: effectID, in: objectID, boundarySize: size)],
                    onFailure: onFailure)
    }

    @discardableResult
    func convertMosaicCenterUnit(objectID: UUID, effectID: UUID, to unit: MosaicUnit, atFrame frame: Int,
                                 onFailure: ((Error) -> Void)? = nil) -> Bool {
        guard let size = effectBoundarySize(objectID: objectID, effectID: effectID, atFrame: frame,
                                            onFailure: onFailure) else { return false }
        return edit(mutations: [WalavideoAPI.convertEffectUnit(.mosaicCenter(unit), effectID: effectID, in: objectID, boundarySize: size)],
                    onFailure: onFailure)
    }

    func convertNoiseCenterUnit(objectID: UUID, effectID: UUID, to unit: NoiseCenterUnit, atFrame frame: Int) {
        guard let size = effectBoundarySize(objectID: objectID, effectID: effectID, atFrame: frame) else { return }
        edit(mutations: [WalavideoAPI.convertEffectUnit(.noiseCenter(unit), effectID: effectID, in: objectID, boundarySize: size)])
    }

    func selectedEffectIDs(in object: Object, scope: EffectScope? = nil) -> [UUID] {
        guard let selection = effectSelectionByObjectID[object.id] else { return [] }
        let effects = scope.map { object[effects: $0] } ?? object.allEffects
        let valid = Set(effects.map(\.id))
        return selection.filter { valid.contains($0) }
    }

    func selectEffects(_ ids: Set<UUID>, in object: Object) {
        var order = selectedEffectIDs(in: object).filter { ids.contains($0) }
        let added = ids.subtracting(order)
        order.append(contentsOf: object.allEffects.map(\.id).filter { added.contains($0) })
        effectSelectionByObjectID[object.id] = order.isEmpty ? nil : order
    }

    func rememberedEffectInsertionAfter() -> UUID? {
        guard selectedObjectIDs.count == 1,
              let objectID = selectedObjectID,
              let object = project.findObject(objectID) else { return nil }
        return selectedEffectIDs(in: object).last
    }

    private func selectedEffectContext() -> (object: Object, ids: Set<UUID>)? {
        guard selectedObjectIDs.count == 1,
              let objectID = selectedObjectID,
              let object = project.findObject(objectID) else { return nil }
        let ids = Set(selectedEffectIDs(in: object))
        return ids.isEmpty ? nil : (object, ids)
    }

    func hasSelectedEffects() -> Bool {
        selectedEffectContext() != nil
    }

    @discardableResult
    func copySelectedEffects(to pasteboard: NSPasteboard = .general) -> Bool {
        guard let context = selectedEffectContext() else { return false }
        return EffectPasteboard.write(context.object.effectTransfer(effectIDs: context.ids), to: pasteboard)
    }

    @discardableResult
    func cutSelectedEffects(to pasteboard: NSPasteboard = .general) -> Bool {
        guard copySelectedEffects(to: pasteboard) else { return false }
        return removeSelectedEffects(actionName: WStrings.cutEffects)
    }

    @discardableResult
    func deleteSelectedEffects() -> Bool {
        removeSelectedEffects(actionName: WStrings.deleteEffects)
    }

    private func removeSelectedEffects(actionName: String) -> Bool {
        guard let context = selectedEffectContext() else { return false }
        guard removeEffects(context.ids, from: context.object.id, actionName: actionName) else { return false }
        effectSelectionByObjectID[context.object.id] = nil
        return true
    }

    /// The list operations take the objects shown together with the primary. Each reaches the
    /// effects at the same positions of all of them, so their lists stay alike.
    @discardableResult
    func removeEffects(_ ids: Set<UUID>, from objectID: UUID, alongside targetIDs: [UUID] = [],
                       actionName: String = WStrings.deleteEffects, onFailure: ((Error) -> Void)? = nil) -> Bool {
        edit(mutations: [WalavideoAPI.removeEffects(ids, from: objectID, alongside: targetIDs)],
             actionName: actionName, onFailure: onFailure)
    }

    @discardableResult
    func moveEffects(_ ids: Set<UUID>, in objectID: UUID, alongside targetIDs: [UUID] = [], to index: Int,
                     scope: EffectScope, onFailure: ((Error) -> Void)? = nil) -> Bool {
        edit(mutations: [WalavideoAPI.moveEffects(ids, in: objectID, alongside: targetIDs, to: index, scope: scope)],
             actionName: WStrings.reorderEffects, onFailure: onFailure)
    }

    @discardableResult
    func setEffectEnabled(_ isEnabled: Bool, effectID: UUID, in objectID: UUID) -> Bool {
        let target = WalavideoAPI.effectEnabled(effectID, in: objectID)
        return edit([target], actionName: isEnabled ? WStrings.enableEffect : WStrings.disableEffect) { $0 = isEnabled }
    }

    @discardableResult
    func pasteEffects(from pasteboard: NSPasteboard = .general) -> Bool {
        guard let transfer = EffectPasteboard.read(from: pasteboard) else { return false }
        return !pasteEffectTransfer(transfer,
            primaryObjectID: selectedObjectID,
            insertionAfterEffectID: rememberedEffectInsertionAfter()).isEmpty
    }

    @discardableResult
    func addEffect(_ effect: ObjectEffect, request: EffectCatalogRequest) -> [UUID: [UUID]] {
        let inserted = addEffect(effect,
            targetObjectIDs: effectTargetObjectIDs(primaryObjectID: request.primaryObjectID, scope: request.scope),
            primaryObjectID: request.primaryObjectID, insertionAfterEffectID: request.insertionAfterEffectID,
            scope: request.scope, initializationFrame: currentFrame)
        if let id = request.primaryObjectID, let effects = inserted[id] { effectSelectionByObjectID[id] = effects }
        return inserted
    }

    /// The caller specifies the actual targets. With `initializationFrame`, an effect whose declaration sizes
    /// its shape to the boundary it is inserted into takes the boundary at that frame; without it, the
    /// inserted settings are kept as given.
    @discardableResult
    func addEffect(_ effect: ObjectEffect, targetObjectIDs: [UUID], primaryObjectID: UUID?,
                   insertionAfterEffectID: UUID?, scope: EffectScope,
                   initializationFrame: Int? = nil) -> [UUID: [UUID]] {
        insertEffects(EffectTransfer(effects: [effect], animationTimeline: nil),
            targetObjectIDs: targetObjectIDs, primaryObjectID: primaryObjectID,
            insertionAfterEffectID: insertionAfterEffectID, scope: scope, actionName: WStrings.addEffect,
            initializationFrame: initializationFrame)
    }

    @discardableResult
    func pasteEffectTransfer(_ transfer: EffectTransfer, primaryObjectID: UUID?,
                            insertionAfterEffectID: UUID?, scope: EffectScope? = nil) -> [UUID: [UUID]] {
        let resolvedScope = scope ?? effectScope(primaryObjectID: primaryObjectID, effectID: insertionAfterEffectID)
        let inserted = pasteEffectTransfer(transfer,
            targetObjectIDs: effectTargetObjectIDs(primaryObjectID: primaryObjectID, scope: resolvedScope),
            primaryObjectID: primaryObjectID, insertionAfterEffectID: insertionAfterEffectID, scope: resolvedScope)
        if let id = primaryObjectID, let effects = inserted[id] { effectSelectionByObjectID[id] = effects }
        return inserted
    }

    @discardableResult
    func pasteEffectTransfer(_ transfer: EffectTransfer, targetObjectIDs: [UUID], primaryObjectID: UUID?,
                             insertionAfterEffectID: UUID?, scope: EffectScope) -> [UUID: [UUID]] {
        insertEffects(transfer, targetObjectIDs: targetObjectIDs, primaryObjectID: primaryObjectID,
                      insertionAfterEffectID: insertionAfterEffectID, scope: scope, actionName: WStrings.pasteEffects)
    }

    private func insertEffects(_ transfer: EffectTransfer, targetObjectIDs: [UUID], primaryObjectID: UUID?,
                               insertionAfterEffectID: UUID?, scope: EffectScope, actionName: String,
                               initializationFrame: Int? = nil) -> [UUID: [UUID]] {
        let source = project
        let prepare: (Object, Int, EffectTransfer) throws -> EffectTransfer? = { object, index, transfer in
            guard let initializationFrame, var video = transfer.effects.first?.video else { return transfer }
            let declaration = video.settings.declaration
            guard declaration.shapeFitsBoundaryWhenInserted, var shape = declaration.ownedShape,
                  let replacing = declaration.replacingOwnedShape else { return transfer }
            guard let bounds = try self.effectInsertionBounds(of: object, index: index, scope: scope,
                                                              frame: initializationFrame, source: source) else { return nil }
            shape.width = bounds.width
            shape.height = bounds.height
            video.settings = replacing(shape)
            var prepared = transfer
            prepared.effects[0] = .video(video)
            return prepared
        }
        var insertedByObject: [UUID: [UUID]] = [:]
        let applied = commitEdit(actionName: actionName) {
            guard let result = try WalavideoAPI.insertEffects(transfer, targetObjectIDs: targetObjectIDs,
                primaryObjectID: primaryObjectID, insertionAfterEffectID: insertionAfterEffectID,
                scope: scope, in: source, prepare: prepare) else { return nil }
            insertedByObject = result.insertedIDs
            return result.edit
        }
        return applied ? insertedByObject : [:]
    }

    private func effectInsertionBounds(of object: Object, index: Int,
                                       scope: EffectScope, frame: Int, source: Project) throws -> CGRect? {
        guard let owner = source.spaces.first(where: { $0.timeline.find(object.id) != nil }) else { return nil }
        let snapshot = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: source,
            spaceID: owner.id, frame: frame, mediaPixelSize: { self.pixelSize(for: $0) })
        let resolver = AppObjectPlacementResolver(project: snapshot,
            frame: frame, mediaPixelSize: { self.pixelSize(for: $0) })
        let evaluated = resolver.evaluated(object)
        let projectSize = snapshot.rootSpace.pixelSize
        let effects = evaluated[effects: scope].prefix(index).compactMap(\.video)
        let references = try resolver.placementBoundaries(for: effects)
        let enclosures = try resolver.enclosureBoundaries(for: effects)
        guard let baseBounds = resolver.effectBaseBounds(of: evaluated, scope: scope) else { return nil }
        var geometry = VideoEffectGeometry(bounds: baseBounds, yAxisPointsDown: true)
        geometry.applyEnabled(effects,
                              projectSize: projectSize, placementBoundaries: references, enclosureBoundaries: enclosures)
        if let error = resolver.graph.evaluationError { throw error }
        return geometry.boundaryRect
    }

    // MARK: 空オブジェクト追加

    /// 前面タイムラインの再生ヘッド位置に空オブジェクトを挿入し、選択する。
    func insertEmptyObject(kind: ObjectKind, tachie: TachiePlayback? = nil) {
        insertEmptyObject(
            kind: kind,
            tachie: tachie,
            preferredStartFrame: currentFrame,
            preferredLayerID: selectedLayerID()
        )
    }

    /// コンテキストメニューから、指定時刻を優先して空オブジェクトを挿入する。
    /// レイヤー上の重なり回避は、通常の追加と同じ配置規則へ委ねる。
    func insertEmptyObject(
        kind: ObjectKind,
        tachie: TachiePlayback? = nil,
        preferredStartFrame: Int,
        durationFrame: Int? = nil,
        preferredLayerID: UUID?,
        preferredLayerNumber: Int? = nil
    ) {
        if let id = insertEmptyObject(kind: kind, tachie: tachie, spaceID: editingSpaceID,
                                      startFrame: preferredStartFrame, durationFrame: durationFrame,
                                      layerID: preferredLayerID, layerNumber: preferredLayerNumber) {
            select(id)
        }
    }

    @discardableResult
    func insertEmptyObject(kind: ObjectKind, tachie: TachiePlayback? = nil,
                           spaceID: UUID, startFrame: Int, durationFrame: Int? = nil,
                           layerID: UUID? = nil, layerNumber: Int? = nil,
                           groupControl: GroupControlSettings? = nil) -> UUID? {
        let duration = max(1, durationFrame ?? project.settings.defaultObjectDurationFrames)
        guard let space = WalavideoAPI.space(spaceID).value(in: project) else { return nil }
        let text: TextSpec? = kind == .text
            ? .defaultValue(projectSize: space.pixelSize, font: TextFontCatalog.defaultFont(showing: WStrings.text))
            : nil
        let groupControl = groupControl ?? (kind == .groupControl
            ? GroupControlSettings(layerCount: 0, compositesTargets: false)
            : nil)
        guard let object = WalavideoAPI.makeObject(kind: kind, startFrame: startFrame, durationFrame: duration,
            projectSize: space.pixelSize, text: text, tachie: tachie, groupControl: groupControl) else { return nil }
        let inserted = edit(mutations: [WalavideoAPI.insertObject(object, in: spaceID, layerID: layerID, layerNumber: layerNumber)],
                            actionName: WStrings.addObject)
        return inserted ? object.id : nil
    }

    // MARK: 共通の編集操作

    /// Apply the API's validated result as one undo step or as part of the open gesture.
    @discardableResult
    func edit<Value>(_ fields: [WalavideoAPI.Field<Value>], actionName: String = WStrings.edit,
                     onFailure: ((Error) -> Void)? = nil,
                     _ body: (inout Value) -> Void) -> Bool {
        commitEdit(actionName: actionName, onFailure: onFailure) {
            try WalavideoAPI.prepareEdit(project, fields: fields, body)
        }
    }

    @discardableResult
    func edit(_ assignments: [WalavideoAPI.Assignment], actionName: String = WStrings.edit,
              onFailure: ((Error) -> Void)? = nil) -> Bool {
        commitEdit(actionName: actionName, onFailure: onFailure) {
            try WalavideoAPI.prepareEdit(project, assignments: assignments)
        }
    }

    @discardableResult
    func edit(mutations: [WalavideoAPI.Mutation], actionName: String = WStrings.edit,
              onFailure: ((Error) -> Void)? = nil) -> Bool {
        commitEdit(actionName: actionName, onFailure: onFailure) {
            try WalavideoAPI.prepareEdit(project, mutations: mutations)
        }
    }

    @discardableResult
    func selectAnimationCurve(_ preset: ObjectAnimationCurvePreset, at fields: [WalavideoAPI.Field<ObjectAnimationInterval>],
                              onFailure: ((Error) -> Void)? = nil) -> Bool {
        edit(fields, actionName: WStrings.changeSegmentCurve, onFailure: onFailure) { $0.select(preset) }
    }

    func edit(_ edit: WalavideoAPI.Edit, actionName: String) -> Bool {
        commitEdit(actionName: actionName) { edit }
    }

    private func commitEdit(actionName: String, onFailure: ((Error) -> Void)? = nil,
                            _ edit: () throws -> WalavideoAPI.Edit?) -> Bool {
        do {
            let before = project
            guard applyProjectEdit(try edit()) else { return false }
            registerEditIfDiscrete(previousProject: before, actionName: actionName)
            return true
        } catch {
            if let onFailure { onFailure(error) } else { presentError(error) }
            return false
        }
    }

    /// Applies an edit only to the same project state that Core used to prepare it.
    @discardableResult
    func applyProjectEdit(_ edit: WalavideoAPI.Edit?) -> Bool {
        guard let updated = edit?.result(for: project) else { return false }
        project = updated
        return true
    }

    /// Applies the API's validated result without registering Undo or presenting a failure.
    @discardableResult
    func applyUnrecorded(mutations: [WalavideoAPI.Mutation]) throws -> Bool {
        guard let edit = try WalavideoAPI.prepareEdit(project, mutations: mutations), edit.hasChanges else { return false }
        return applyProjectEdit(edit)
    }

    func applyAudioSeparationResults(_ results: [WalavideoAPI.CompletedAudioSeparation]) throws -> Bool {
        try applyUnrecorded(mutations: [WalavideoAPI.storeAudioSeparations(results)])
    }

    /// The space whose graph holds the fields of the object.
    func spaceIndex(containingObjectID id: UUID) -> Int? {
        project.spaces.firstIndex { $0.timeline.find(id) != nil }
    }

    func graphSpaceIndex(containing owner: UUID) -> Int? {
        project.spaces.firstIndex { $0.id == owner || $0.timeline.find(owner) != nil }
    }

    /// The object as previewed now, with every field from the graph evaluation of its space.
    /// SwiftUI may still ask for an object it is removing; that object is returned as it was.
    func evaluatedObject(_ object: Object) -> Object {
        guard let index = spaceIndex(containingObjectID: object.id) else { return object }
        let space = project.spaces[index].id
        guard prepareLiveMeasurements() else { return object }
        var snapshot = evaluatedProjectSnapshot
        snapshot.rootSpaceID = space
        do {
            snapshot = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: snapshot, spaceID: space,
                frame: previewFrame(inSpaceID: space), mediaPixelSize: { self.pixelSize(for: $0) },
                boundaryMeasurements: boundaryMeasurements(in: space))
            let resolver = AppObjectPlacementResolver(project: snapshot, frame: previewFrame(inSpaceID: space),
                mediaPixelSize: { self.pixelSize(for: $0) }, boundaryMeasurements: boundaryMeasurements(in: space))
            let value = resolver.evaluated(object)
            if let error = resolver.graph.evaluationError { throw error }
            return value
        } catch is BoundaryRenderRequest { return object }
        catch { presentError(error); return object }
    }

    func evaluatedSpace(_ spaceID: UUID, at frame: Int) -> Space? {
        guard project.spaces.contains(where: { $0.id == spaceID }) else { return nil }
        do {
            return try AppObjectPlacementResolver.resolvingSpaceDimensions(in: project, spaceID: spaceID,
                frame: frame, mediaPixelSize: { self.pixelSize(for: $0) },
                boundaryMeasurements: boundaryMeasurements(in: spaceID)).rootSpace
        } catch is BoundaryRenderRequest { return nil }
        catch { Task { self.presentError(error) }; return nil }
    }

    func objectBoundary(for object: Object) -> SpatialObjectBoundary? {
        guard object.supportsDrawing, let index = spaceIndex(containingObjectID: object.id) else { return nil }
        guard prepareLiveMeasurements() else { return nil }
        var snapshot = evaluatedProjectSnapshot
        let spaceID = project.spaces[index].id
        snapshot.rootSpaceID = spaceID
        let frame = min(object.endFrame, max(object.startFrame, previewFrame(inSpaceID: spaceID)))
        do {
        snapshot = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: snapshot, spaceID: spaceID,
            frame: frame, mediaPixelSize: { self.pixelSize(for: $0) },
            boundaryMeasurements: boundaryMeasurements(in: spaceID))
        let resolver = AppObjectPlacementResolver(project: snapshot, frame: frame,
            mediaPixelSize: { self.pixelSize(for: $0) }, boundaryMeasurements: boundaryMeasurements(in: spaceID),
            renderedBoundary: renderedBoundary(in: spaceID))
        return try resolver.boundary(of: object)
        }
        catch is BoundaryRenderRequest { return nil }
        catch { Task { self.presentError(error) }; return nil }
    }

    /// The value a connection being offered would take. A value that cannot be read leaves the connection
    /// unoffered; only connecting itself reports the failure, so a list of offers raises no alerts.
    func offeredGraphValue(_ port: GraphPort, in spaceID: UUID, at time: Double) -> GraphValue? {
        var failed = false
        let value = graphValue(port, in: spaceID, at: time, onFailure: { _ in failed = true })
        return failed ? nil : value
    }

    func graphValue(_ port: GraphPort, in spaceID: UUID, at time: Double,
                    onFailure: ((Error) -> Void)? = nil) -> GraphValue? {
        guard prepareLiveMeasurements() else { return nil }
        let graph = AppObjectPlacementResolver.graphEvaluator(project: evaluatedProjectSnapshot, spaceID: spaceID,
            time: time, mediaPixelSize: { self.pixelSize(for: $0) },
            boundaryMeasurements: boundaryMeasurements(in: spaceID), renderedBoundary: renderedBoundary(in: spaceID))
        let value = graph.value(of: port)
        if let error = graph.evaluationError, !(error is BoundaryRenderRequest) {
            if let onFailure { onFailure(error) } else { presentError(error) }
        }
        return value
    }

    func evaluatedGraphValue(_ port: GraphPort, in spaceID: UUID) -> GraphValue? {
        graphValue(port, in: spaceID, at: Double(previewFrame(inSpaceID: spaceID)) / project.settings.frameRate)
    }

    /// Shared graph edits for Insight and manual controls. Names are the displayed object names;
    /// targets are explicit and never derived from selection or playhead.
    @discardableResult
    func setGraphSource(_ source: GraphPort?, of destination: GraphPort, in spaceID: UUID,
                        sourceName: String, destinationName: String, initialSourceValue: GraphValue? = nil,
                        onFailure: ((Error) -> Void)? = nil) -> Bool {
        let actionName = source == nil
            ? WStrings.disconnectGraphLink(sourceName, destinationName)
            : WStrings.connectGraphLink(sourceName, destinationName)
        // Connecting an empty variable gives it the other end's type and value in the same step.
        return commitEdit(actionName: actionName, onFailure: onFailure) {
            try WalavideoAPI.prepareGraphSource(source, of: destination, in: spaceID, project: project) { port, time in
                if let initialSourceValue { return initialSourceValue }
                var failure: Error?
                let value = self.graphValue(port, in: spaceID, at: time, onFailure: { failure = $0 })
                if let failure { throw failure }
                return value
            }
        }
    }

    @discardableResult
    func updateGraphCalculation(_ computation: GraphCalculation, in spaceID: UUID, onFailure: ((Error) -> Void)? = nil) -> Bool {
        guard let owner = WalavideoAPI.object(computation.id, in: spaceID, project: project),
              let existing = owner.graphCalculation, existing.kind.objectKind == computation.kind.objectKind else { return false }
        // The undo name uses the object's shown name, as the timeline does.
        return edit([WalavideoAPI.graphCalculationSettings(computation.id)],
                    actionName: WStrings.editGraphCalculation(WalavideoObjectDisplayName.displayName(for: owner)),
                    onFailure: onFailure) { $0 = computation.settings }
    }

    /// Whether the field's link can be chosen: it receives links.
    func receivesLink(_ field: GraphPort) -> Bool {
        WalavideoAPI.space(containingGraphOwner: field.owner, in: project).map { WalavideoAPI.receivesLink(field, in: $0) } ?? false
    }

    func isGraphField(_ field: GraphPort) -> Bool {
        if project.spaces.contains(where: { $0.id == field.owner }) { return SpaceDimension(rawValue: field.key) != nil }
        guard let object = project.findObject(field.owner) else { return false }
        if let calculation = object.graphCalculation { return calculation.kind.inputTypes[field.key] != nil || field.key == GraphCalculation.resultKey }
        return object.graphTypes[field.key] != nil
    }

    /// Whether a link leaves the field, in the object's space.
    func feedsGraph(_ field: GraphPort) -> Bool {
        graphSpaceIndex(containing: field.owner).map { index in
            project.spaces[index].graph.links.contains { $0.source == field }
        } ?? false
    }

    /// The link arriving at an object's field, in the object's space.
    func graphSource(of field: GraphPort) -> GraphPort? {
        WalavideoAPI.graphSource(of: field, in: project)
    }

    /// Makes a variable from an object's field: the variable has the field's value and keyframes over
    /// the object's time, and the field reads it by a link. The field keeps its own value. One undo step,
    /// named like adding any object. `name` is the field's name, which the variable keeps.
    @discardableResult
    func makeVariable(from field: GraphPort, in spaceID: UUID, name: String) -> UUID? {
        var made: WalavideoAPI.VariableResult?
        let applied = commitEdit(actionName: WStrings.addObject) {
            made = try WalavideoAPI.makeVariable(from: field, in: spaceID, name: name, project: project)
            return made?.edit
        }
        return applied ? made?.variableID : nil
    }

    /// The speed curve of an object, from the graph evaluation of its space. An object about to be
    /// placed is evaluated in the space being edited, where it will be placed.
    func speedCurve(of object: Object) -> SpeedCurve {
        let space = spaceIndex(containingObjectID: object.id).map { project.spaces[$0].id } ?? editingSpaceID
        return SpaceGraphEvaluator.speedCurve(project: project, spaceID: space, object: object, makeEvaluator: { project, id, time in
            AppObjectPlacementResolver.graphEvaluator(project: project, spaceID: id, time: time,
                mediaPixelSize: { self.pixelSize(for: $0) })
        })
    }

    /// Dragging and Insight share an explicit target and the existing inspector undo transaction.
    func editManipulation(
        target: WalavideoManipulationTarget,
        keyframeID: UUID?,
        values: [WalavideoManipulationComponent: Double]
    ) {
        edit(mutations: [WalavideoAPI.editManipulation(objectID: target.objectID, effectID: target.effectID,
                                                       keyframeID: keyframeID, values: values)])
    }

    /// The path view's edits of one line's points share the inspector's gesture and undo.
    private func pixelSize(ofSpaceContaining id: UUID) -> CGSize {
        spaceIndex(containingObjectID: id).map { project.spaces[$0].pixelSize } ?? .zero
    }

    /// パスビューの線に、位置を指さずに点を足す。選んだ点(なければ最初の点)の次に足し、
    /// 点がなければ動画の枠の中央に置く。
    func addPathPoint() {
        guard let target=pathViewTarget,let shape=target.target.value(in:project),shape.kind == .path else {return}
        let id=target.objectID
        let size = pixelSize(ofSpaceContaining: id)
        let selected = selectedPathHandle.map(\.address).flatMap { shape.subpaths.anchor(at: $0) != nil ? $0 : nil }
            ?? shape.subpaths.addresses.first
        var added = PathAddress(subpath: 0, index: 0)
        editPathSubpaths(target: target) {
            added = $0.addAnchor(after: selected, center: PathPoint(x: size.width / 2, y: size.height / 2))
        }
        selectedPathHandle = PathHandle(address: added, role: .anchor)
    }

    @discardableResult
    func editPathSubpaths(target: ShapeEditAddress, onFailure: ((Error) -> Void)? = nil,
                          _ change: (inout [PathSubpath]) -> Void) -> Bool {
        guard target.target.value(in: project)?.kind == .path else { return false }
        return edit([target.target.member(\.subpaths)], onFailure: onFailure, change)
    }

    func editPathStroke(target:ShapeEditAddress,_ change:(inout WalavideoCore.StrokeStyle)->Void) {
        edit([target.target.member(\.stroke)]) {change(&$0)}
    }

    /// 同じ本文を持つ対象の各書式範囲へ、同じ置換操作を適用する。
    @discardableResult
    func replaceTextCharacters(
        primaryID: UUID,
        targetIDs: [UUID],
        range: TextUTF16Range,
        replacement: String,
        sourceFile: (bookmark: Data, isTimed: Bool)? = nil
    ) -> Bool {
        guard let sourceText = WalavideoAPI.text(in: primaryID).value(in: project) else { return false }
        return edit(mutations: [WalavideoAPI.replaceTextCharacters(
            targetIDs, primaryID: primaryID, range: range, replacement: replacement,
            matchingContent: sourceText.content, sourceFile: sourceFile,
            updatingBreaks: { profile, oldContent, newContent, range, replacement in
                TextContextualBreakAnalyzer.updating(profile, oldContent: oldContent, newContent: newContent,
                                                    replacing: range, with: replacement)
            })])
    }

    /// タイポグラフィウィンドウが使う文字範囲の両端を、安定ID付きspanの
    /// 境界として先に確定する。これを行わないと、最初の軸操作が分割前の
    /// 全文を覆うspan IDのアニメーショントラックへ書き込まれる。
    @discardableResult
    func prepareTypographyRange(
        primaryID: UUID,
        objectIDs: [UUID],
        range: TextUTF16Range
    ) -> TextUTF16Range? {
        guard let primaryText = WalavideoAPI.text(in: primaryID).value(in: project) else { return nil }
        let normalized = range.length == 0
            ? primaryText.fullRange
            : primaryText.normalizedSelection(range)

        do {
            try applyUnrecorded(mutations: [WalavideoAPI.splitTextStyleSpans(
                Array(Set(objectIDs).union([primaryID])), range: normalized, matchingContent: primaryText.content)])
        } catch {
            presentError(error)
            return nil
        }
        return normalized
    }

    func beginEditGesture() {
        if editGestureDepth == 0 { editGestureStartProject = project }
        editGestureDepth += 1
    }

    var hasActiveEditGesture: Bool { editGestureDepth > 0 }

    func endEditGesture(actionName: String) {
        guard editGestureDepth > 0 else { return }
        editGestureDepth -= 1
        guard editGestureDepth == 0,
              let before = editGestureStartProject else { return }
        editGestureStartProject = nil
        registerUndo(
            previousProject: before,
            previousSelection: selectedObjectIDs,
            actionName: actionName
        )
    }

    // MARK: 権利・AI 記録

    func rightsText(for objectID: UUID, key: String) -> String {
        project.rightsText(for: objectID, key: key)
    }

    /// 由来・権利・利用条件は、現在値を書き換えず新しい改訂主張として確定する。
    func recordRightsText(_ text: String, for objectID: UUID, key: String, actionName: String) {
        edit(mutations: [WalavideoAPI.recordRightsText(text, key: key, for: objectID)], actionName: actionName)
    }

    func hasPossibleAIOutput(for objectID: UUID) -> Bool {
        project.hasPossibleAIOutput(for: objectID)
    }

    /// 書き出しから除外する設定がオンのとき、AI 出力と導出対象を書き出しへ含めない。
    /// タイムラインの `isHidden` には触れないため、利用者の編集状態は失わない。
    static func excludedAIOutputObjectIDs(in project: Project, excluding: Bool) -> Set<UUID> {
        guard excluding else { return [] }
        return Set(project.allObjects.map(\.id).filter(project.hasPossibleAIOutput))
    }

    /// AI 出力の陽性記録は追記だけを許す。UI には弱める更新経路を置かない。
    func recordPossibleAIOutput(for objectID: UUID) {
        do { try applyUnrecorded(mutations: [WalavideoAPI.recordPossibleAIOutput(for: objectID)]) }
        catch { presentError(error) }
    }

    func setAIWatermarkPlacement(_ placement: WatermarkPlacement, for spaceID: UUID) {
        let target = WalavideoAPI.spaceAIWatermark(spaceID)
        edit([target], actionName: WStrings.changeAiWatermark) { $0 = placement }
    }

    private func registerEditIfDiscrete(previousProject: Project, actionName: String = WStrings.edit) {
        guard editGestureDepth == 0 else { return }
        registerUndo(
            previousProject: previousProject,
            previousSelection: selectedObjectIDs,
            actionName: actionName
        )
    }

    func updateLayer(_ id: UUID, _ change: WalavideoAPI.LayerChange) {
        guard let space = project.spaces.first(where: { $0.timeline.findLayer(id) != nil }) else { return }
        updateLayer(id, in: space.id, changes: [change])
    }

    @discardableResult
    func updateLayer(_ id: UUID, in spaceID: UUID, changes: [WalavideoAPI.LayerChange],
                     onFailure: ((Error) -> Void)? = nil) -> Bool {
        edit(mutations: [WalavideoAPI.editLayer(id, in: spaceID, changes: changes)], onFailure: onFailure)
    }

    /// Moves a layer to another number; the rows in between close up, as in a list.
    func moveLayer(_ id: UUID, toNumber number: Int) { moveLayer(id, in: editingSpaceID, toNumber: number) }

    @discardableResult
    func moveLayer(_ id: UUID, in spaceID: UUID, toNumber number: Int, onFailure: ((Error) -> Void)? = nil) -> Bool {
        edit(mutations: [WalavideoAPI.moveLayer(id, in: spaceID, toNumber: number)],
             actionName: WStrings.moveObjects, onFailure: onFailure)
    }

    /// Deletes a layer with its objects. A magic layer takes its voice layers with it; the files stay
    /// in the folder. A voice layer can be removed when no folder files or objects depend on it alone.
    @discardableResult
    func deleteLayer(_ id: UUID) -> Bool { deleteLayer(id, in: editingSpaceID) }

    @discardableResult
    func deleteLayer(_ id: UUID, in spaceID: UUID, onFailure: ((Error) -> Void)? = nil) -> Bool {
        guard let layer = WalavideoAPI.layer(id, in: spaceID).value(in: project) else { return false }
        if layer.voice != nil {
            return removeVoiceLayers([id], in: spaceID, onFailure: onFailure)
        }
        let before = project
        let selection = selectedObjectIDs
        do {
            guard applyProjectEdit(try WalavideoAPI.prepareEdit(project,
                mutations: [WalavideoAPI.removeLayer(id, in: spaceID)])) else { return false }
        } catch { onFailure?(error); return false }
        selectedObjectIDs.removeAll { project.findObject($0) == nil }
        registerUndo(previousProject: before, previousSelection: selection, actionName: WStrings.deleteLayer)
        return true
    }

    /// A real edit to an empty display row materializes only the required layers.
    func updateLayer(number: Int, _ changes: WalavideoAPI.LayerChange...) {
        edit(mutations: [WalavideoAPI.editLayer(number: number, in: editingSpaceID, changes: changes)])
    }

    // MARK: 再生位置

    /// タイムライン長さ(フレーム数)。空でもシーク UI 用に最低 1。
    var durationFrame: Int { max(1, editingTimelineEnd) }

    /// 最終フレーム(含む)。可視範囲は半開区間 `[0, durationFrame)`。
    var lastFrame: Int { max(0, durationFrame - 1) }

    /// The operation of the player view's own play and pause control, for keys pressed elsewhere.
    func togglePlayback() {
        if timelinePlayer.currentItem == nil {
            clockResumeRate = (clockResumeRate ?? 0) == 0 ? 1 : 0
            ensureTimelineClock()
            return
        }
        if timelinePlayer.timeControlStatus == .paused { timelinePlayer.play() } else { timelinePlayer.pause() }
    }

    func stepFrame(_ delta: Int) {
        setPlayhead(frame: currentFrame + delta)
    }

    func invalidatePreview() {
        previewRevision = UUID()
    }

    func setPlayhead(frame: Int, maximumFrame: Int? = nil) {
        let upperBound = max(0, maximumFrame ?? lastFrame)
        let clamped = TimelineMath.clampFrame(TimelineMath.snapFrame(frame), max: upperBound)
        currentFrame = clamped
        seekTimelinePlayer(to: clamped)
    }

    /// Rebuild when the clock geometry or actual audio inputs change.
    func ensureTimelineClock(separationPresentation: AudioSourcePreparation.Presentation? = nil) {
        guard prepareLiveMeasurements() else { return }
        let fps = max(1.0, project.settings.frameRate)
        var projectSnapshot = evaluatedProjectSnapshot
        projectSnapshot.rootSpaceID = editingSpaceID
        let audio = ExportCompositionBuilder.audioClips(in: projectSnapshot, mediaPixelSize: { self.pixelSize(for: $0) }) { _ in true }
        var urlMap: [UUID: URL] = [:]
        // Sources, and the responses that objects or the references around them use.
        for object in projectSnapshot.allObjects + audio.map(\.object) {
            for media in object.mediaReferences where media.kind == .audio || media.kind == .video {
                urlMap[media.token] = resolvedURL(for: media)
            }
        }
        let signature = TimelineClockConfiguration(durationFrame: durationFrame, fps: fps,
            width: editingSpace.width, height: editingSpace.height, audio: audio,
            audioOutput: project.audioOutput, urls: urlMap)
        guard signature != clockSignature else {
            if clockResumeRate == nil, timelinePlayer.currentItem?.status == .readyToPlay {
                preparedClockProject = projectSnapshot
            }
            return
        }
        let preparingSeparation = signature.usesSourceSeparation
        if preparingSeparation || clockSignature?.usesSourceSeparation == true {
            clockResumeRate = clockResumeRate ?? timelineAudio.playbackRate
            discardTimelineClockItem()
        }
        let presentation = separationPresentation ?? sourceSeparationPreparation?.presentation ?? .sheet
        let preparation = preparingSeparation
            ? AudioSourcePreparation(project: projectSnapshot, presentation: presentation) : nil
        activeSourceSeparation = preparation.map { progress in
            (progress, progress.effectAddresses.map { address in
                let previous = preparedClockProject.flatMap { WalavideoAPI.object(address.objectID).value(in: $0) }
                guard let effect = previous?.audioEffects.first(where: { $0.id == address.effectID }),
                      case let .sourceSeparation(settings) = effect.settings else {
                    return WalavideoAPI.replaceAudioSourceSeparation(objectID: address.objectID, effectID: address.effectID,
                                                                    with: nil)
                }
                let animation = previous?.animationTimeline
                let gains = settings.sources.reduce(into: [UUID: ObjectPropertyAnimation]()) { gains, source in
                    let key = EffectAnimationKey.audioSourceGain(address.effectID, sourceID: source.id)
                    gains[source.id] = animation?.properties[key]
                }
                return WalavideoAPI.replaceAudioSourceSeparation(objectID: address.objectID, effectID: address.effectID,
                                                                with: effect, gainTracks: gains,
                                                                keyframes: animation?.keyframes ?? [])
            })
        }
        clockSignature = signature
        clockTask?.cancel()
        let audioMediaSizes = mediaPixelSizes
        clockTask = Task { [self] in
            do {
                // An Ambisonic work is auditioned binaurally (the design owner's choice of 2026-10-25).
                let audio = try await ExportCompositionBuilder.projectAudio(
                    project: projectSnapshot,
                    output: signature.audioOutput == .ambisonics ? .binaural : signature.audioOutput,
                    mediaURL: { signature.urls[$0.token] }, reuse: audioReuse,
                    mediaPixelSize: { audioMediaSizes[$0.token] }, separationPreparation: preparation
                )
                let source = try audio.map { try AudioPlaybackSource(audio: $0, channels: 2) }
                let configuration = TimelineClockItem.Configuration(
                    durationSeconds: Double(signature.durationFrame) / fps,
                    width: signature.width,
                    height: signature.height,
                    hasAudio: source != nil
                )
                let clock: TimelineClockItem.Prepared
                if let preparedClock, preparedClock.configuration == configuration {
                    clock = preparedClock
                } else {
                    clock = try await TimelineClockItem.prepare(configuration)
                }
                try Task.checkCancellation()
                self.preparedClock = clock
                let object = clock.playerItem(audioTap: source?.tap)
                var preparedProject = projectSnapshot
                if let separations = audio?.separations, !separations.isEmpty {
                    preparedProject.storeAudioSeparations(separations)
                    var preparedSignature = signature
                    preparedSignature.audio = ExportCompositionBuilder.audioClips(in: preparedProject,
                        mediaPixelSize: { self.pixelSize(for: $0) }) { _ in true }
                    self.clockSignature = preparedSignature
                    self.storeAudioSeparations(separations)
                }
                self.clockResumeRate = self.clockResumeRate ?? self.timelineAudio.playbackRate
                // Replacing the object interrupts the old seek. Its completion must
                // not keep the new clock waiting for an unrelated operation.
                self.timelineSeekID = nil
                self.clockItemStatusObservation = object.observe(\.status, options: [.initial, .new]) { [weak self] object, _ in
                    Task { @MainActor in self?.timelineClockItemStatusChanged(object) }
                }
                self.clockPlaybackInterruption = NotificationCenter.default
                    .publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: object)
                    .merge(with: NotificationCenter.default.publisher(for: AVPlayerItem.playbackStalledNotification,
                                                                     object: object))
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] note in
                        guard let self, let item = note.object as? AVPlayerItem,
                              item === self.timelinePlayer.currentItem else { return }
                        // The clock plays local files. AVFoundation does not continue
                        // file-based playback after a stall.
                        let stalled = note.name == AVPlayerItem.playbackStalledNotification
                        let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError ?? item.error
                        self.timelinePlaybackFailed(error, replacingItem: stalled || item.status == .failed)
                    }
                self.timelinePlayer.replaceCurrentItem(with: object)
                self.timelineAudio.attach(source)
                self.clockAudioErrors = audio?.processingErrors ?? []
                self.seekTimelinePlayer(to: self.currentFrame) {
                    let rate = self.clockResumeRate ?? 0
                    self.clockResumeRate = nil
                    self.preparedClockProject = preparedProject
                    if let progress = preparation?.overall { progress.completedUnitCount = progress.totalUnitCount }
                    self.activeSourceSeparation = nil
                    if rate != 0 { self.timelinePlayer.rate = rate }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.clockSignature = nil
                self.clockResumeRate = nil
                self.activeSourceSeparation = nil
                self.presentError(error)
            }
        }
    }

    func cancelSourceSeparationPreparation() {
        guard let cancellation = activeSourceSeparation?.cancellation else { return }
        clockTask?.cancel()
        discardTimelineClockItem()
        activeSourceSeparation = nil
        do {
            // Cancel rolls back pending preparation. The initiating edit owns the Undo step.
            try applyUnrecorded(mutations: cancellation)
        } catch {
            presentError(error)
        }
        clockSignature = nil
        ensureTimelineClock(separationPresentation: .hidden)
    }

    private func discardTimelineClockItem() {
        timelineSeekID = nil
        timelineSeekTarget = nil
        clockItemStatusObservation = nil
        clockPlaybackInterruption = nil
        timelinePlayer.pause()
        timelinePlayer.replaceCurrentItem(with: nil)
        timelineAudio.attach(nil)
        clockAudioErrors = []
    }

    /// QA1820: wait for readiness before seeking. A failed item cannot complete that seek.
    func timelineClockItemStatusChanged(_ object: AVPlayerItem) {
        guard timelinePlayer.currentItem === object else { return }
        guard object.status == .failed else {
            performTimelineSeek()
            return
        }
        timelinePlaybackFailed(object.error, replacingItem: true)
    }

    private func timelinePlaybackFailed(_ error: Error?, replacingItem: Bool) {
        // Rebuild once after a usable clock fails. A replacement that fails during
        // its own initial seek waits for another playback request or edit.
        let rebuild = replacingItem && clockSignature != nil && clockResumeRate == nil
        if replacingItem || isPreparingSourceSeparation {
            discardTimelineClockItem()
        } else {
            timelinePlayer.pause()
            timelineSeekID = nil
            timelineSeekTarget = nil
        }
        activeSourceSeparation = nil
        clockSignature = nil
        preparedClock = nil
        clockResumeRate = nil
        if let error { presentError(error) }
        if rebuild { ensureTimelineClock() }
    }

    /// The realtime tap records only a status; present its native error on the main actor.
    func checkTimelineAudioProcessing() {
        do {
            for status in clockAudioErrors { try status.check() }
            try timelineAudio.checkStatus()
        } catch {
            clockAudioErrors = []
            timelinePlayer.pause()
            presentError(error)
        }
    }

    private func seekTimelinePlayer(to frame: Int, completion: (@MainActor () -> Void)? = nil) {
        invalidatePreview()
        let fps = max(1.0, project.settings.frameRate)
        // 編集位置は実尺外へ置けるが、AVPlayer の黒味時計は実尺内だけをシークする。
        let playableFrame = min(max(0, frame), lastFrame)
        let time = CMTime(seconds: Double(playableFrame) / fps, preferredTimescale: 600)
        timelineAudio.prepare(at: time)
        timelineSeekTarget = (time, completion ?? timelineSeekTarget?.completion)
        performTimelineSeek()
    }

    private func performTimelineSeek() {
        // QA1820: an unknown object waits for its status observation before seeking.
        guard timelineSeekID == nil, let target = timelineSeekTarget,
              let object = timelinePlayer.currentItem, object.status == .readyToPlay else { return }
        let seekID = UUID()
        timelineSeekID = seekID
        timelinePlayer.seek(to: target.time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.timelineSeekID == seekID else { return }
                self.timelineSeekID = nil
                // An interrupted seek has not reached its target; seek again.
                guard finished, self.timelineSeekTarget?.time == target.time,
                      self.timelinePlayer.currentItem === object else {
                    self.performTimelineSeek()
                    return
                }
                let completion = self.timelineSeekTarget?.completion
                self.timelineSeekTarget = nil
                completion?()
            }
        }
    }

    // MARK: タイムライン操作(フレームスナップ・重なり禁止)

    func moveObject(id: UUID, startFrame: Int, targetLayerNumber: Int? = nil) {
        guard let sourceIndex = editingTimeline.layers.firstIndex(where: { layer in
            layer.objects.contains(where: { $0.id == id })
        }) else { return }
        let requested = targetLayerNumber.map { $0 - 1 } ?? sourceIndex
        let targetIndex = min(max(0, requested), max(0, editingTimeline.layers.count - 1))
        if editingTimeline.layers[sourceIndex].magicParentID != nil || editingTimeline.layers[targetIndex].magicParentID != nil {
            if var object = editingTimeline.find(id) {
                object.startFrame = max(0, startFrame)
                _ = commitMagicDrag(TimelineObjectDragResolution(anchorID: id,
                    placements: [TimelineResolvedObjectPlacement(layerIndex: targetIndex, object: object)]),
                    spaceID: editingSpaceID, actionName: WStrings.moveObjects)
            }
            return
        }
        if edit(mutations: [WalavideoAPI.moveDirectObject(id, in: editingSpaceID, startFrame: startFrame,
                                                          targetLayerIndex: targetIndex)],
                actionName: WStrings.moveObjects) {
            ensureTimelineClock()
        }
    }

    /// 選択中の直接オブジェクトを相対位置のまま移動する。
    /// 衝突時は時刻を変えず、全対象のレイヤー番号を同じ最小量だけ大きくする。
    func moveSelectedObjects(
        anchorID: UUID,
        startFrame: Int,
        targetLayerNumber: Int
    ) {
        guard let resolution = resolvedMoveSelectedObjects(
            anchorID: anchorID,
            startFrame: startFrame,
            targetLayerNumber: targetLayerNumber
        ) else { return }
        commitTimelineObjectDragResolution(resolution, actionName: WStrings.moveObjects)
    }

    /// 元データを書き換えず、時間位置と衝突時の下方向レイヤー移動を同時に解決する。
    func resolvedMoveSelectedObjects(
        anchorID: UUID,
        startFrame: Int,
        targetLayerNumber: Int
    ) -> TimelineObjectDragResolution? {
        timelineDragResolver(anchorID: anchorID)
            .move(startFrame: startFrame, targetLayerNumber: targetLayerNumber)
    }

    func layerNumber(containingObjectID id: UUID) -> Int? {
        project.spaces.first { $0.timeline.find(id) != nil }?.timeline.layers.firstIndex {
            $0.objects.contains { $0.id == id }
        }.map { $0 + 1 }
    }

    func setLayerNumbers(primaryID: UUID, targetIDs: [UUID], requestedNumber: Int) {
        guard let space = project.spaces.first(where: { $0.timeline.find(primaryID) != nil }),
              let primary = space.timeline.find(primaryID) else { return }
        let resolver = TimelineDragResolver(anchorID: primaryID, ids: Set(targetIDs),
            mode: Self.currentMultipleResizeMode, project: project, spaceID: space.id)
        guard let resolution = resolver.move(startFrame: primary.startFrame,
                  targetLayerNumber: max(1, requestedNumber)) else { return }
        commitTimelineObjectDragResolution(resolution, in: space.id, actionName: WStrings.changeLayerNumber)
    }

    /// 編集中のスペースの選択オブジェクトを再生位置で二分する。
    func splitSelectedObjectAtPlayhead() {
        splitSelectedObjectsAtPlayhead(deleteConfiguredSide: false)
    }

    func splitSelectedObjectsAtPlayhead(
        deleteConfiguredSide: Bool
    ) {
        let before = project
        let beforeSelection = selectedObjectIDs
        let side = SplitSelectionSide(
            rawValue: UserDefaults.standard.string(forKey: WalavideoPreferenceKey.splitSelectionSide)
                ?? SplitSelectionSide.right.rawValue
        ) ?? .right
        guard let (leftIDs, rightIDs) = splitObjects(
            selectedObjectIDs, in: editingSpaceID, at: currentFrame
        ) else { return }
        let configured = side == .left ? leftIDs : rightIDs
        let opposite = side == .left ? rightIDs : leftIDs
        if deleteConfiguredSide {
            selectedObjectIDs = configured
            suppressUndoRegistration = true
            deleteSelectedObject()
            suppressUndoRegistration = false
            selectedObjectIDs = opposite.filter { editingTimeline.find($0) != nil }
        } else {
            selectedObjectIDs = configured
        }
        ensureTimelineClock()
        registerUndo(
            previousProject: before,
            previousSelection: beforeSelection,
            actionName: deleteConfiguredSide
                ? ApprovedUIStrings.splitAndDelete
                : ApprovedUIStrings.split
        )
    }

    /// Splits explicit objects in one space. The caller owns selection and undo.
    private func splitObjects(_ ids: [UUID], in spaceID: UUID, at frame: Int, onFailure: ((Error) -> Void)? = nil)
        -> (left: [UUID], right: [UUID])? {
        do {
            guard let result = try WalavideoAPI.splitObjects(ids, in: spaceID, at: frame, project: project,
                                                             speed: { speedCurve(of: $0) }) else { return nil }
            if result.edit.hasChanges, !applyProjectEdit(result.edit) { return nil }
            return (result.leftIDs, result.rightIDs)
        } catch {
            if let onFailure { onFailure(error) } else { presentError(error) }
            return nil
        }
    }

    func splitTimelineObject(_ id: UUID, in spaceID: UUID, at frame: Int, onFailure: ((Error) -> Void)? = nil) -> UUID? {
        guard let object = WalavideoAPI.object(id, in: spaceID, project: project),
              object.startFrame < frame, frame < object.endFrame else { return nil }
        let before = project
        guard let result = splitObjects([id], in: spaceID, at: frame, onFailure: onFailure), result.left.contains(id),
              let right = result.right.first else { return nil }
        registerUndo(previousProject: before, previousSelection: selectedObjectIDs, actionName: ApprovedUIStrings.split)
        return right
    }

    func canSplitSelectedObjectAtPlayhead() -> Bool {
        let selected = selectedObjectIDSet
        guard !selected.isEmpty else { return false }
        let frame = currentFrame
        return editingTimeline.layers.contains { layer in
            layer.objects.contains { object in
                selected.contains(object.id) && object.startFrame < frame && frame < object.endFrame
            }
        }
    }

    func absoluteStartFrame(of id: UUID) -> Int? {
        project.findObject(id)?.startFrame
    }

    /// Explicit object targets also work for Insight and other spaces.
    func addIntermediatePoint(objectID: UUID, localFrame: Int, onFailure: ((Error) -> Void)? = nil) {
        edit(mutations: [WalavideoAPI.addIntermediatePoint(objectID: objectID, localFrame: localFrame)],
             actionName: WStrings.addIntermediatePoint, onFailure: onFailure)
    }

    /// The track bar moves this object's point; its references, values and curves retain their IDs.
    func moveIntermediatePoint(objectID: UUID, pointID: UUID, localFrame: Int, onFailure: ((Error) -> Void)? = nil) {
        edit(mutations: [WalavideoAPI.moveIntermediatePoint(objectID: objectID, pointID: pointID, localFrame: localFrame)],
             actionName: WStrings.moveKeyframes, onFailure: onFailure)
    }

    func deleteNearestIntermediatePoint(objectID: UUID, localFrame: Int, onFailure: ((Error) -> Void)? = nil) {
        edit(mutations: [WalavideoAPI.deleteNearestIntermediatePoint(objectID: objectID, localFrame: localFrame)],
             actionName: WStrings.deleteIntermediatePoint, onFailure: onFailure)
    }

    func presentKeyframeSpacing(objectID: UUID, localFrame: Double) {
        guard let timeline = project.findObject(objectID)?.animationTimeline,
              timeline.keyframes.count > 2 else { return }
        let pair = timeline.intervalPoints(at: localFrame)
        guard let left = pair.first, let right = pair.last else { return }
        let clicked = min(max(localFrame, Double(left.frame)), Double(right.frame))
        animationSpacingRequest = WalavideoAnimationSpacingRequest(objectID: objectID,
            fromPointID: left.id, clickedFrame: clicked,
            clickedFraction: (clicked - Double(left.frame)) / Double(right.frame - left.frame),
            initialFrames: right.frame - left.frame)
    }

    /// Option+クリック（および中ボタン経路）から、選択対象の同一絶対フレームを切り替える。
    func toggleKeyframe(clickedObjectID: UUID, absoluteFrame: Int) {
        let before = project
        let beforeSelection = selectedObjectIDs
        guard let clicked = editingTimeline.find(clickedObjectID),
              let clickedStart = absoluteStartFrame(of: clickedObjectID) else { return }
        let clickedLocal = absoluteFrame - clickedStart
        guard clickedLocal > 0, clickedLocal < clicked.durationFrame else { return }
        if !selectedObjectIDs.contains(clickedObjectID) {
            select(clickedObjectID)
        }
        let clickedHas = clicked.animationTimeline?.keyframes.contains(where: {
            $0.frame == clickedLocal
        }) ?? false

        let targets = selectedObjectIDs.compactMap { id -> (UUID, Int)? in
            guard let object = project.findObject(id),
                  let start = absoluteStartFrame(of: id),
                  absoluteFrame > start, absoluteFrame < start + object.durationFrame else { return nil }
            return (id, absoluteFrame - start)
        }
        do {
            guard try applyUnrecorded(mutations: targets.map { id, localFrame in
                WalavideoAPI.toggleIntermediatePoint(objectID: id, localFrame: localFrame, isPresent: clickedHas)
            }) else { return }
        } catch {
            presentError(error)
            return
        }
        registerUndo(
            previousProject: before,
            previousSelection: beforeSelection,
            actionName: clickedHas ? WStrings.deleteKeyframes : WStrings.addKeyframes
        )
    }

    /// 同じ絶対フレームに並ぶ選択オブジェクトの標準キーフレーム記号を同量移動する。
    func moveAlignedKeyframes(
        clickedObjectID: UUID,
        keyframeID: UUID,
        frameDelta: Int
    ) {
        guard frameDelta != 0,
              let clicked = editingTimeline.find(clickedObjectID),
              let clickedStart = absoluteStartFrame(of: clickedObjectID),
              let clickedKey = clicked.animationTimeline?.keyframes.first(where: { $0.id == keyframeID })
        else { return }
        let absoluteFrame = clickedStart + clickedKey.frame
        var entries: [(objectID: UUID, keyframeID: UUID, localFrame: Int, lower: Int, upper: Int)] = []
        for id in selectedObjectIDs {
            guard let object = project.findObject(id),
                  let start = absoluteStartFrame(of: id),
                  let timeline = object.animationTimeline,
                  let index = timeline.keyframes.firstIndex(where: { start + $0.frame == absoluteFrame }),
                  index > 0, index < timeline.keyframes.count - 1 else { continue }
            entries.append((
                id,
                timeline.keyframes[index].id,
                timeline.keyframes[index].frame,
                timeline.keyframes[index - 1].frame + 1,
                timeline.keyframes[index + 1].frame - 1
            ))
        }
        guard !entries.isEmpty else { return }
        let minimumDelta = entries.map { $0.lower - $0.localFrame }.max() ?? frameDelta
        let maximumDelta = entries.map { $0.upper - $0.localFrame }.min() ?? frameDelta
        let resolved = min(max(frameDelta, minimumDelta), maximumDelta)
        edit(mutations: entries.map {
            WalavideoAPI.moveIntermediatePoint(objectID: $0.objectID, pointID: $0.keyframeID,
                                               localFrame: $0.localFrame + resolved)
        }, actionName: WStrings.moveKeyframes)
    }

    func resizeObjectEnd(id: UUID, endFrame: Int) {
        guard let layer = editingTimeline.directLayer(containingObjectID: id),
              let object = project.findObject(id)
        else { return }
        var end = max(object.startFrame + 1, TimelineMath.snapFrame(endFrame))
        if let limit = layer.maxEndFrame(for: id, startFrame: object.startFrame) {
            end = min(end, limit)
        }
        edit(mutations: [WalavideoAPI.trimObject(id, duration: end - object.startFrame)])
    }

    /// タイムライン表示用に、現在のプロジェクトを変更せず同じ制約で境界を解決する。
    func resolvedResizeBoundary(
        anchorID: UUID,
        resizeStart: Bool,
        requestedBoundary: Int
    ) -> Int? {
        guard let anchor = resolvedResizeSelectedObjects(
            anchorID: anchorID,
            resizeStart: resizeStart,
            requestedBoundary: requestedBoundary
        )?.anchor else { return nil }
        return resizeStart ? anchor.object.startFrame : anchor.object.endFrame
    }

    func resizeSelectedObjects(
        anchorID: UUID,
        resizeStart: Bool,
        requestedBoundary: Int
    ) {
        guard let resolution = resolvedResizeSelectedObjects(
            anchorID: anchorID,
            resizeStart: resizeStart,
            requestedBoundary: requestedBoundary
        ) else { return }
        commitTimelineObjectDragResolution(resolution, actionName: WStrings.resizeObjects)
    }

    /// 元データを書き換えず、伸縮結果と衝突時の共通レイヤー移動を返す。
    func resolvedResizeSelectedObjects(
        anchorID: UUID,
        resizeStart: Bool,
        requestedBoundary: Int
    ) -> TimelineObjectDragResolution? {
        timelineDragResolver(anchorID: anchorID)
            .resize(resizeStart: resizeStart, requestedBoundary: requestedBoundary)
    }

    private func timelineDragSnapshot(for anchorID: UUID) -> TimelineDragSnapshot {
        let selected = selectedObjectIDs
        let spaceID = editingSpaceID
        let mode = Self.currentMultipleResizeMode
        if let snapshot = cachedTimelineDragSnapshot, snapshot.spaceID == spaceID,
           snapshot.selection == selected, snapshot.resolver.anchorID == anchorID,
           snapshot.resolver.mode == mode {
            return snapshot
        }
        let ids = Set(selected.contains(anchorID) ? selected : [anchorID])
        let layers = editingTimeline.layers
        var points: [TimelineMagnetEditPoint] = []
        for layer in layers {
            for object in layer.objects where !ids.contains(object.id) {
                let target = TimelineMagnetTarget.object(object.id)
                points.append(TimelineMagnetEditPoint(target: target, frame: object.startFrame))
                points.append(TimelineMagnetEditPoint(target: target, frame: object.endFrame))
            }
        }
        let snapshot = TimelineDragSnapshot(
            spaceID: spaceID, selection: selected,
            resolver: TimelineDragResolver(anchorID: anchorID, ids: ids, mode: mode, project: project, spaceID: spaceID,
                mediaPixelSize: { [weak self] in self?.pixelSize(for: $0) }),
            objectPoints: points
        )
        cachedTimelineDragSnapshot = snapshot
        return snapshot
    }

    func timelineDragResolver(anchorID: UUID) -> TimelineDragResolver {
        timelineDragSnapshot(for: anchorID).resolver
    }

    private static var currentMultipleResizeMode: MultipleResizeMode {
        MultipleResizeMode(
            rawValue: UserDefaults.standard.string(forKey: WalavideoPreferenceKey.multipleResizeMode)
                ?? MultipleResizeMode.frame.rawValue
        ) ?? .frame
    }

    /// 同じ編集階層の未選択オブジェクト端と、表示中の再生位置。候補の優先順は呼び出し側で決める。
    func timelineMagnetEditPoints(anchorID: UUID) -> [TimelineMagnetEditPoint] {
        var points = timelineDragSnapshot(for: anchorID).objectPoints
        points.append(TimelineMagnetEditPoint(target: .playhead, frame: currentFrame))
        return points
    }

    /// `.changed`で得た解決結果を、`.ended`で一度だけ同じ内容のまま確定する。
    func commitTimelineObjectDragResolution(
        _ resolution: TimelineObjectDragResolution,
        actionName: String
    ) {
        commitTimelineObjectDragResolution(resolution, in: editingSpaceID, actionName: actionName)
    }

    func removeTimelineGap(_ gap: Range<Int>) {
        edit(mutations: [WalavideoAPI.removeTimelineGap(gap, in: editingSpaceID)], actionName: WStrings.removeTimelineGap)
    }

    @discardableResult
    func commitTimelineObjectDragResolution(
        _ resolution: TimelineObjectDragResolution, in spaceID: UUID, actionName: String,
        onConfirmation: ((MagicDragConfirmation) -> Void)? = nil, onFailure: ((Error) -> Void)? = nil
    ) -> Bool {
        guard resolution.anchor != nil, resolution.placements.allSatisfy({ $0.layerIndex >= 0 }) else { return false }
        let before = project
        if commitMagicDrag(resolution, spaceID: spaceID, actionName: actionName,
                           onConfirmation: onConfirmation, onFailure: onFailure) { return project != before }
        // Only the timing the drag resolved goes to the project; the object itself is resolved there.
        let timings = resolution.placements.compactMap { placement -> TimelineObjectTiming? in
            guard let current = WalavideoAPI.object(placement.object.id, in: spaceID, project: project) else { return nil }
            return placement.timing(comparedTo: current)
        }
        guard timings.count == resolution.placements.count else { return false }
        return edit(mutations: [WalavideoAPI.placeObjects(timings, in: spaceID)],
                    actionName: actionName, onFailure: onFailure)
    }

    /// Explicit coordinates use the timeline's own collision, trim, and magic-layer rules.
    func placeTimelineObject(_ id: UUID, in spaceID: UUID, frame: Int, layerID: UUID?,
                             resizeStart: Bool?, onConfirmation: ((MagicDragConfirmation) -> Void)? = nil,
                             onFailure: ((Error) -> Void)? = nil) -> Object? {
        guard frame >= 0, let space = WalavideoAPI.space(spaceID).value(in: project),
              let index = space.timeline.layers.firstIndex(where: { $0.objects.contains { $0.id == id } }),
              let original = space.timeline.find(id), frame <= Int.max - original.durationFrame else { return nil }
        let resolver = TimelineDragResolver(anchorID: id, ids: [id], mode: .frame, project: project, spaceID: spaceID,
            mediaPixelSize: { [weak self] in self?.pixelSize(for: $0) })
        let resolution: TimelineObjectDragResolution?
        if let resizeStart {
            resolution = resolver.resize(resizeStart: resizeStart, requestedBoundary: frame)
        } else {
            let target = layerID.flatMap { id in space.timeline.layers.firstIndex { $0.id == id } }
            if layerID != nil, target == nil { return nil }
            resolution = resolver.move(startFrame: frame, targetLayerNumber: (target ?? index) + 1)
        }
        guard let resolution else { return nil }
        guard commitTimelineObjectDragResolution(resolution, in: spaceID,
            actionName: resizeStart == nil ? WStrings.moveObjects : WStrings.resizeObjects,
            onConfirmation: onConfirmation, onFailure: onFailure) else { return nil }
        return WalavideoAPI.object(id).value(in: project)
    }

    // MARK: 素材ドロップ

    struct PendingMediaImport: Sendable {
        var url: URL
        var kind: MediaKind
        var media: MediaRef
    }

    /// `url` in the result is the file as the project reads it from now on.
    func prepareMediaImport(url: URL) throws -> PendingMediaImport? {
        guard let kind = Self.mediaKind(for: url) else { return nil }
        let registered = try registeredMedia(url: url, kind: kind)
        return PendingMediaImport(url: registered.url, kind: kind, media: registered.media)
    }

    /// Registers a file the app can read now, such as a dropped file, a chosen file or a file in a
    /// voice layer's folder. The project keeps only a read-only security-scoped bookmark, and this
    /// session reads the file through that bookmark, so the access no longer depends on how the
    /// file was reached.
    private func registeredMedia(url: URL, kind: MediaKind) throws -> (media: MediaRef, url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                            includingResourceValuesForKeys: nil, relativeTo: nil)
        let media = MediaRef(bookmark: bookmark, displayName: url.lastPathComponent, kind: kind)
        return (media, try resolvedMediaURL(media))
    }

    func preparedMediaObject(
        _ entry: PendingMediaImport,
        sourceDurationSeconds: Double?
    ) -> Object {
        let fallback = project.settings.defaultObjectDurationFrames
        var inserted: Object
        switch entry.kind {
        case .video, .image, .vectorImage:
            inserted = Object(
                kind: ObjectKind(rawValue: entry.kind.rawValue)!,
                name: entry.media.displayName,
                durationFrame: fallback,
                media: entry.media,
                mediaParams: entry.kind == .video ? MediaParams() : nil
            )
        case .audio:
            inserted = Object(
                kind: .audio,
                name: entry.media.displayName,
                durationFrame: fallback,
                media: entry.media,
                mediaParams: MediaParams()
            )
        }
        if ["psd", "psb"].contains(entry.url.pathExtension.lowercased()) {
            inserted.tachie = TachiePlayback()
        }
        if let sourceDurationSeconds {
            mediaDurations[entry.media.token] = sourceDurationSeconds
            if let natural = naturalDurationFrame(
                for: inserted,
                sourceDurationSeconds: sourceDurationSeconds
            ) {
                inserted.setDurationFrame(natural)
            }
        }
        return inserted
    }

    func insertMedia(urls: [URL]) {
        let spaceID = editingSpaceID
        let frame = currentFrame
        let layerID = selectedObjectID.flatMap { editingTimeline.directLayer(containingObjectID: $0)?.id }
        Task { [weak self] in
            guard let self else { return }
            let inserted = await insertMedia(urls: urls, in: spaceID, at: frame, layerID: layerID,
                showsProgress: true, reportFailures: { self.presentUnreadableFiles($0) },
                isCurrent: { self.isDocumentWindowOpen })
            if spaceID == editingSpaceID, let id = inserted.last { selectedObjectID = id }
        }
    }

    func insertMedia(urls: [URL], in spaceID: UUID, at frame: Int, layerID: UUID?,
                     showsProgress: Bool = false, reportFailures: ([URL]) -> Void = { _ in },
                     onConfirmation: ((MagicDragConfirmation, [UUID]) -> Void)? = nil,
                     onFailure: ((Error) -> Void)? = nil,
                     isCurrent: @MainActor () -> Bool = { true }) async -> [UUID] {
        let urls = urls.filter { Self.mediaKind(for: $0) != nil || ["txt", "srt", "itt"].contains($0.pathExtension.lowercased()) }
        guard !urls.isEmpty, frame >= 0 else { return [] }
        var objects: [Object] = []
        var failures: [URL] = []
        for url in urls {
            do { objects.append(try await fileObject(at: url, showsProgress: showsProgress)) }
            catch is CancellationError { return [] }
            catch { failures.append(url) }
        }
        if !failures.isEmpty { reportFailures(failures) }
        guard !objects.isEmpty, !Task.isCancelled, !hasActiveEditGesture, isCurrent(),
              let layers = WalavideoAPI.space(spaceID).value(in: project)?.timeline.layers,
              WalavideoAPI.sequentialDuration(of: objects, from: frame) != nil else { return [] }
        if let layerID, !layers.contains(where: { $0.id == layerID }) { return [] }
        if let row = layers.firstIndex(where: { $0.id == layerID }), layers[row].magicParentID != nil {
            importIntoMagicLayer(objects, in: spaceID, layerIndex: row, from: frame,
                onConfirmation: onConfirmation.map { callback in { callback($0, objects.map(\.id)) } },
                onFailure: onFailure)
            return objects.map(\.id).filter { project.findObject($0) != nil }
        }
        return edit(mutations: [WalavideoAPI.insertObjects(objects, in: spaceID, from: frame, layerID: layerID)],
                    onFailure: onFailure) ? objects.map(\.id) : []
    }

    func insertMedia(url: URL) {
        insertMedia(urls: [url])
    }

    func registerDisplacementImage(url: URL) throws -> MediaRef { try registerMedia(url: url) }

    /// Registers a file that an effect reads, such as a displacement map or a colour part's image
    /// or video, with the kind of its contents.
    func registerMedia(url: URL) throws -> MediaRef {
        guard let kind = Self.mediaKind(for: url) else { throw CocoaError(.fileReadUnsupportedScheme) }
        return try registeredMedia(url: url, kind: kind).media
    }

    /// Reuse preserves generation evidence as provenance. IR generation does
    /// not classify the response or its user as AI output (owner's instruction).
    func registerImpulseResponseAsset(_ asset: ImpulseResponseAsset, store: ImpulseResponseAssetStore) throws -> ImpulseResponseRef {
        let media = try registerMedia(url: store.responseURL(for: asset))
        if let generation = asset.generation {
            try applyUnrecorded(mutations: [WalavideoAPI.recordImpulseResponseProvenance(
                mediaID: media.token, createdAt: asset.createdAt, evidence: generation)])
        }
        return ImpulseResponseRef(media: media, routing: asset.routing)
    }

    /// The meanings a chosen response file's channel count can have. None is chosen here.
    func impulseResponseFileLayouts(url: URL) throws -> [ImpulseResponseFileLayout] {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let layouts = ImpulseResponseFileLayout.layouts(
            channelCount: Int(try AVAudioFile(forReading: url).fileFormat.channelCount))
        guard !layouts.isEmpty else { throw CocoaError(.fileReadUnsupportedScheme) }
        return layouts
    }

    /// A chosen response file with the meaning the person declared for it.
    func registerImpulseResponseFile(url: URL, layout: ImpulseResponseFileLayout) throws -> ImpulseResponseRef {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        try layout.routing.validate(fileChannelCount: Int(AVAudioFile(forReading: url).fileFormat.channelCount))
        return ImpulseResponseRef(media: try registerMedia(url: url), routing: layout.routing)
    }

    /// 既存オブジェクトのメディアを差し替える。
    @discardableResult
    func setMedia(objectID: UUID, url: URL,
                  showsProgress: Bool = true,
                  onFailure: ((Error) -> Void)? = nil,
                  isCurrent: @escaping @MainActor () -> Bool = { true }) throws -> Task<Bool, Never>? {
        guard let kind = Self.mediaKind(for: url),
              let original = project.findObject(objectID)
        else { return nil }
        let (media, url) = try registeredMedia(url: url, kind: kind)
        let operationID = UUID()
        mediaAssignmentOperations[objectID] = operationID
        let previousToken = original.media?.token
        let originalDuration = original.durationFrame
        let wasEmpty = original.media == nil
        scheduleWaveformLoad(for: media, url: url, showsProgress: showsProgress)
        let loading = fileLoading
        return Task { [weak self] in
            defer {
                if let self, mediaAssignmentOperations[objectID] == operationID {
                    mediaAssignmentOperations[objectID] = nil
                }
            }
            var sourceDuration: Double?
            if kind == .video || kind == .audio || Self.isTachieFile(url) {
                do {
                    if showsProgress {
                        sourceDuration = try await loading.read(url: url, kind: .media(kind, url: url)) {
                            try await Self.readForInsertion(url)
                        }
                    } else {
                        sourceDuration = try await Self.readForInsertion(url)
                    }
                } catch is CancellationError {
                    // Cancelled in the loading sheet: the object keeps its media.
                    return false
                } catch {
                    // The preview reports a file it cannot read, as for any other object.
                }
            }
            guard let self, !Task.isCancelled, isCurrent(),
                  mediaAssignmentOperations[objectID] == operationID,
                  let current = project.findObject(objectID),
                  current.media?.token == previousToken
            else { return false }
            if let sourceDuration { mediaDurations[media.token] = sourceDuration }
            let isTachie = ["psd", "psb"].contains(url.pathExtension.lowercased())
            var prepared = current
            prepared.media = media
            prepared.tachie = isTachie ? TachiePlayback() : nil
            if (kind == .video || kind == .audio) && prepared.mediaParams == nil {
                prepared.mediaParams = MediaParams()
            }
            var shortenedDuration: Int?
            if wasEmpty,
               prepared.durationFrame == originalDuration,
               let sourceDuration,
               let natural = naturalDurationFrame(
                   for: prepared,
                   sourceDurationSeconds: sourceDuration
               ), natural < prepared.durationFrame {
                shortenedDuration = natural
            }
            return edit(mutations: [WalavideoAPI.assignMedia(media, to: objectID, isTachie: isTachie,
                                                             shortenedDuration: shortenedDuration)],
                        onFailure: onFailure)
        }
    }

    // MARK: 書き出し

    var isExporting: Bool { exportPhase != nil }
    private(set) var presentsManualExportProgress = false

    /// URLを直接渡す経路は既存ファイルを置き換える権限を持たない。
    func exportMovie(to destinationURL: URL) async {
        guard !isExporting else { return }
        presentsManualExportProgress = true
        defer { presentsManualExportProgress = false }
        _ = await startExport(to: destinationURL, warningResponse: { await self.waitForExportWarnings($0) },
                              isCurrent: { self.isDocumentWindowOpen })
    }

    enum ExportSheetKind: Hashable {
        case partial, still
    }

    enum ExportJob {
        case movie(Range<Int>?)
        case still(frame: Int, format: StillImageFormat)
    }

    struct ExportWarningResponseRequired: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    static func resolveExportWarning(_ text: String,
                                     using response: (@MainActor (String) async -> Bool)?) async throws -> Bool {
        guard let response else { throw ExportWarningResponseRequired(text: text) }
        return await response(text)
    }

    func export(_ job: ExportJob, in folder: WalavideoAPI.ProjectFolder,
                warningResponse: (@MainActor (String) async -> Bool)? = nil,
                isCurrent: @escaping @MainActor () -> Bool) async throws -> URL? {
        guard !isExporting, isCurrent() else { return nil }
        let directory = folder.url
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        try folder.checkDirectory()
        let fileExtension: String
        switch job {
        case .movie: fileExtension = project.exportSettings.fileFormat.pathExtension
        case let .still(_, format): fileExtension = format.pathExtension
        }
        let name = project.name.replacingOccurrences(of: "/", with: "-")
        let fileManager = FileManager.default
        var index = 1
        var url = directory.appendingPathComponent(name).appendingPathExtension(fileExtension)
        while fileManager.fileExists(atPath: url.path) {
            index += 1
            url = directory.appendingPathComponent("\(name) \(index)").appendingPathExtension(fileExtension)
        }
        var exportError: Error?
        let completed = await startExport(to: url, job: job, requestNotifications: false,
            showsMediaProgress: false, onError: { exportError = $0 }, warningResponse: warningResponse, isCurrent: isCurrent)
        if let exportError { throw exportError }
        return completed ? url : nil
    }

    private func startExport(to requestedURL: URL?, job: ExportJob = .movie(nil),
                             requestNotifications: Bool = true,
                             showsMediaProgress: Bool = true,
                             onError: (@MainActor (Error) -> Void)? = nil,
                             warningResponse: (@MainActor (String) async -> Bool)? = nil,
                             isCurrent: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard !isExporting else { return false }
        exportPhase = requestedURL == nil ? .choosingDestination : .writing
        let task = Task { @MainActor () -> Bool in
            defer {
                exportStatus = nil
                exportPhase = nil
                activeExporter = nil
                exportTask = nil
            }
            do {
                let destinationURL: URL
                let replacesExisting: Bool
                if let requestedURL {
                    destinationURL = requestedURL
                    replacesExisting = false
                } else {
                    let panel = NSSavePanel()
                    let contentType: UTType
                    let pathExtension: String
                    switch job {
                    case .movie:
                        let format = project.exportSettings.fileFormat
                        contentType = format == .mov ? .quickTimeMovie : .mpeg4Movie
                        pathExtension = format.pathExtension
                    case let .still(_, format):
                        contentType = format.contentType
                        pathExtension = format.pathExtension
                    }
                    panel.allowedContentTypes = [contentType]
                    panel.canCreateDirectories = true
                    panel.directoryURL = try configuredExportDirectory()
                    panel.nameFieldStringValue = project.name + "." + pathExtension
                    guard await WalavideoAlert.run(panel, for: documentWindow) == .OK, let url = panel.url else { return false }
                    destinationURL = url
                    // NSSavePanelが同名ファイルの置き換えを確認した後だけ許可する。
                    replacesExisting = FileManager.default.fileExists(atPath: url.path)
                }
                guard isCurrent() else { return false }
                if requestNotifications { Task { await ExportCompletionNotifications.requestAuthorizationIfNeeded() } }
                exportPhase = .writing
                await Task.yield()
                try Task.checkCancellation()
                switch job {
                case let .movie(frames):
                    try await performExport(to: destinationURL, replacesExisting: replacesExisting, frames: frames,
                                            showsMediaProgress: showsMediaProgress, warningResponse: warningResponse)
                case let .still(frame, format):
                    try await performStillExport(to: destinationURL, frame: frame, format: format,
                                                 replacesExisting: replacesExisting, showsMediaProgress: showsMediaProgress,
                                                 warningResponse: warningResponse)
                }
                return true
            } catch is CancellationError {
                // 取消は完了通知を出さない。
            } catch {
                if let onError { onError(error) } else { presentError(error) }
            }
            return false
        }
        exportTask = task
        let completed = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if completed && requestedURL == nil {
            await ExportCompletionNotifications.post()
        }
        return completed
    }

    private struct ExportSnapshot {
        let project: Project
        let media: ProjectFrameRenderer.MediaResolver
        let urlMap: [UUID: URL]
        let waveformMap: [UUID: AudioWaveform]
        let durationMap: [UUID: Double]
        let extractedMedia: ProjectFileStore.ExtractedMedia?
    }

    private func exportSnapshot(showsMediaProgress: Bool = true) async throws -> ExportSnapshot {
        try await preloadMediaPixelSizesForExport(showsProgress: showsMediaProgress)
        try Task.checkCancellation()

        var projectSnapshot = project
        TextContextualBreakAnalyzer.refresh(&projectSnapshot)
        projectSnapshot.reconcileAssertionGraph()
        let urlMap = sessionURLs
        let sizeMap = mediaPixelSizes
        let waveformMap = audioWaveforms
        let durationMap = mediaDurations
        let media = ProjectFrameRenderer.MediaResolver(
            urlForMedia: { urlMap[$0.token] },
            pixelSizeForMedia: { sizeMap[$0.token] },
            waveformForMedia: { waveformMap[$0.token] },
            durationForMedia: { durationMap[$0.token] }
        )
        projectSnapshot = try await WalavideoAPI.preparingSpaceOutputs(in: projectSnapshot,
            spaceID: projectSnapshot.rootSpaceID, media: media)
        return ExportSnapshot(project: projectSnapshot, media: media, urlMap: urlMap,
                              waveformMap: waveformMap, durationMap: durationMap, extractedMedia: extractedMedia)
    }

    private func performStillExport(to destinationURL: URL, frame: Int, format: StillImageFormat,
                                    replacesExisting: Bool, showsMediaProgress: Bool,
                                    warningResponse: (@MainActor (String) async -> Bool)?) async throws {
        let snapshot = try await exportSnapshot(showsMediaProgress: showsMediaProgress)
        defer { withExtendedLifetime(snapshot.extractedMedia) {} }
        let excludedAIVideoIDs = Self.excludedAIOutputObjectIDs(
            in: snapshot.project, excluding: UserDefaults.standard.bool(forKey: GenAIExportExclusion.video.preferenceKey))
        try await preflightMoribeReviewIfNeeded(snapshot: snapshot, warningResponse: warningResponse)
        try Task.checkCancellation()
        exportPhase = .writing
        try await StillImageExporter.write(
            project: snapshot.project, frame: frame, media: snapshot.media,
            format: format, to: destinationURL, replacesExisting: replacesExisting,
            includesVideo: { !excludedAIVideoIDs.contains($0.id) }
        )
    }

    private func preflightMoribeReviewIfNeeded(snapshot: ExportSnapshot,
                                               warningResponse: (@MainActor (String) async -> Bool)?) async throws {
        let terms = WalavideoMoribe.termsEvidence(in: snapshot.project)
        guard GenAIAvailability.isEnabled, !terms.isEmpty else { return }
        exportPhase = .reviewing
        await Task.yield()
        let report = try await WalavideoMoribe().reviewBeforeExport(
            project: snapshot.project,
            terms: terms,
            media: snapshot.media,
            mediaURLForAudio: { snapshot.urlMap[$0.token] },
            waveforms: snapshot.waveformMap,
            mediaDurations: snapshot.durationMap
        )
        try Task.checkCancellation()
        if !report.warnings.isEmpty {
            let text = report.warnings.map(\.displayText).joined(separator: "\n\n")
            let proceed = try await Self.resolveExportWarning(text, using: warningResponse)
            guard proceed else { throw CancellationError() }
        }
    }

    private func performExport(to destinationURL: URL, replacesExisting: Bool, frames: Range<Int>?, showsMediaProgress: Bool,
                               warningResponse: (@MainActor (String) async -> Bool)?) async throws {
        let startedAt = Date.now
        exportStatus = .init(project: project, stage: .preparingMedia, startedAt: startedAt,
                             frameCount: frames?.count)
        if isPreparingSourceSeparation { await clockTask?.value }
        let snapshot = try await exportSnapshot(showsMediaProgress: showsMediaProgress)
        defer { withExtendedLifetime(snapshot.extractedMedia) {} }
        let projectSnapshot = snapshot.project
        let media = snapshot.media
        let urlMap = snapshot.urlMap
        let excludedAIVideoIDs = Self.excludedAIOutputObjectIDs(
            in: projectSnapshot, excluding: UserDefaults.standard.bool(forKey: GenAIExportExclusion.video.preferenceKey))
        let excludedAIAudioIDs = Self.excludedAIOutputObjectIDs(
            in: projectSnapshot, excluding: UserDefaults.standard.bool(forKey: GenAIExportExclusion.audio.preferenceKey))
        try await preflightMoribeReviewIfNeeded(snapshot: snapshot, warningResponse: warningResponse)
        try Task.checkCancellation()
        exportPhase = .writing
        let exporter = ProjectMovieExporter()
        activeExporter = exporter
        // 利用者が始めた書き出しをApp Napの対象から外す（ProcessInfo の Manage Activities）。
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated, reason: "walavideo movie export"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }
        try await exporter.export(
            project: projectSnapshot,
            media: media,
            mediaURLForAudio: { reference in
                if let url = urlMap[reference.token] { return url }
                return try await self.resolvedMediaURL(reference)
            },
            destinationURL: destinationURL,
            replacesExisting: replacesExisting,
            frames: frames,
            startedAt: startedAt,
            includesVideo: { !excludedAIVideoIDs.contains($0.id) },
            includesAudio: { !excludedAIAudioIDs.contains($0.id) },
            storeSeparations: { [weak self] in self?.storeAudioSeparations($0) }
        ) { [weak self] progress in
            self?.exportStatus = progress
        }
    }

    func waitForExportWarnings(_ text: String) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                exportWarningResponse = (id, continuation)
                exportPhase = .warnings(text)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.exportWarningResponse?.id == id { self?.respondToExportWarnings(false) }
            }
        }
    }

    func respondToExportWarnings(_ proceed: Bool) {
        exportWarningResponse?.continuation.resume(returning: proceed)
        exportWarningResponse = nil
        exportPhase = .writing
    }

    func cancelExport() {
        exportTask?.cancel()
        activeExporter?.cancel()
        if exportWarningResponse != nil { respondToExportWarnings(false) }
    }

    @discardableResult
    func exportConfiguredMovie(isCurrent: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard !isExporting else { return false }
        presentsManualExportProgress = true
        defer { presentsManualExportProgress = false }
        return await startExport(to: nil, warningResponse: { await self.waitForExportWarnings($0) },
                          isCurrent: { self.isDocumentWindowOpen && isCurrent() })
    }

    /// Both bounds are included: 100...200 writes 101 frames.
    @discardableResult
    func exportPartialMovie(frames: ClosedRange<Int>, isCurrent: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard frames.lowerBound >= 0, frames.upperBound < max(1, project.rootSpace.timeline.durationFrame) else {
            return false
        }
        guard !isExporting else { return false }
        presentsManualExportProgress = true
        defer { presentsManualExportProgress = false }
        return await startExport(to: nil, job: .movie(frames.lowerBound..<frames.upperBound + 1),
            warningResponse: { await self.waitForExportWarnings($0) },
            isCurrent: { self.isDocumentWindowOpen && isCurrent() })
    }

    /// A small composed video of the whole project for choosing export positions.
    func writeExportPreview() async throws -> URL {
        let snapshot = try await exportSnapshot()
        let url = FileManager.default.temporaryDirectory.appending(path: "walavideo-export-preview-\(UUID()).mp4")
        try await ProjectMovieExporter.writeSelectionPreview(project: snapshot.project, media: snapshot.media, to: url)
        return url
    }

    @discardableResult
    func exportStillImage(frame: Int, format: StillImageFormat,
                          isCurrent: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard (0..<max(1, project.rootSpace.timeline.durationFrame)).contains(frame) else { return false }
        guard !isExporting else { return false }
        presentsManualExportProgress = true
        defer { presentsManualExportProgress = false }
        return await startExport(to: nil, job: .still(frame: frame, format: format),
            isCurrent: { self.isDocumentWindowOpen && isCurrent() })
    }

    private func configuredExportDirectory() throws -> URL? {
        guard let bookmark = project.exportSettings.outputDirectoryBookmark else { return nil }
        var stale = false
        let url = try URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        guard beginFileAccessIfNeeded(for: url) else {
            throw CocoaError(
                .fileReadNoPermission,
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }
        if stale {
            let refreshed = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            try applyUnrecorded(mutations: [WalavideoAPI.exportOutputDirectory(bookmark: refreshed, displayPath: url.path)])
        }
        return url
    }

    private func preloadMediaPixelSizesForExport(showsProgress: Bool) async throws {
        let snapshot = project
        var pending: [RenderSourceReference] = [.space(snapshot.rootSpaceID)]
        var visited: Set<RenderSourceReference> = []
        while let reference = pending.popLast() {
            guard visited.insert(reference).inserted, reference.containsObjects,
                  let space = snapshot.spaces.first(where: { $0.id == reference.spaceID }) else { continue }
            let layers: [Layer]
            let layerID: UUID?
            switch reference {
            case .space:
                layers = space.timeline.layers
                layerID = nil
            case let .layer(_, id):
                layers = space.timeline.layers.filter { $0.id == id }
                layerID = id
            case .background: continue
            }
            pending.append(contentsOf: space.timeline.stageRenderSourceReferences(in: space.id, layerID: layerID))
            for object in layers.lazy.flatMap(\.objects).filter(\.supportsDrawing) {
                pending.append(contentsOf: object.drawingRenderSourceReferences)
                guard let media = object.media, object.kind == .image || object.kind == .vectorImage || object.kind == .video else { continue }
                var failure: Error?
                await loadPixelSizeIfNeeded(for: media, kind: object.kind, showsProgress: showsProgress,
                                            onFailure: { failure = $0 })
                if let failure { throw failure }
                try Task.checkCancellation()
            }
        }
    }

    // MARK: AI効果音

    /// The folder chosen in the project settings, if any.
    func soundEffectDirectoryURL() throws -> URL? {
        guard let bookmark = project.soundEffectDirectoryBookmark else { return nil }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        // The default folder is in the app's container and does not need a security scope.
        beginFileAccessIfNeeded(for: url)
        if stale { try setSoundEffectDirectory(url) }
        return url
    }

    /// Without a chosen folder, the project gets its own folder inside the app's container.
    func soundEffectOutputDirectory() throws -> URL {
        if let url = try soundEffectDirectoryURL() { return url }
        let url = URL.applicationSupportDirectory.appending(path: "walavideo/sound-effects/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try setSoundEffectDirectory(url)
        return url
    }

    private func setSoundEffectDirectory(_ url: URL) throws {
        let bookmark = try url.bookmarkData(
            options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
        )
        try applyUnrecorded(mutations: [WalavideoAPI.soundEffectDirectory(bookmark: bookmark)])
    }

    /// The output list: the audio files in the project's folder, as they are there.
    func soundEffectTakes() async throws -> [SoundEffectTake] {
        guard let directory = try soundEffectDirectoryURL() else { return [] }
        return try await Task.detached { try SoundEffectTake.list(in: directory) }.value
    }

    /// The output length: the object's length cut down to whole seconds, the step common to both models,
    /// and at least one second. The object keeps its own length.
    func soundEffectSampleCount(for object: Object, sampleRate: Int) -> Int {
        max(1, Int((Double(object.durationFrame) / max(1, project.settings.frameRate)).rounded(.down))) * sampleRate
    }

    /// Whether the object's current sound already has exactly the output length.
    func soundEffectLengthMatches(_ object: Object, in takes: [SoundEffectTake]) -> Bool {
        guard let url = object.media.flatMap(resolvedURL(for:)),
              let take = takes.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) else { return false }
        return take.sampleCount == soundEffectSampleCount(for: object, sampleRate: take.sampleRate)
    }

    private(set) var runningSoundEffectObjectIDs: Set<UUID> = []

    /// Outputs a sound from the object's prompt at the output length into the folder.
    /// The object's sound does not change. Not undoable.
    @discardableResult
    func outputSoundEffect(objectID: UUID, model: SoundEffectModel, prompt: String,
                           englishPrompt: String, isCurrent: @MainActor () -> Bool) async throws -> URL? {
        guard runningSoundEffectObjectIDs.insert(objectID).inserted else { return nil }
        defer { runningSoundEffectObjectIDs.remove(objectID) }
        guard let object = project.findObject(objectID), object.soundEffect != nil else { return nil }
        let directory = try soundEffectOutputDirectory()
        let pipeline = try await soundEffectPipeline(model)
        let sampleCount = soundEffectSampleCount(for: object, sampleRate: pipeline.sampleRate)
        let seconds = Double(sampleCount) / Double(pipeline.sampleRate)
        let name = SoundEffectLanguage.outputName(prompt: prompt, seconds: seconds)
        var noise = SeededNoise(seed: UInt64.random(in: .min ... .max))
        let audio = try await pipeline.generate(prompt: englishPrompt, sampleCount: sampleCount, noise: &noise)
        try Task.checkCancellation()
        guard isCurrent() else { return nil }
        let destination = SoundEffectLanguage.availableURL(named: name, extension: "wav", in: directory)
        try Self.writeSoundEffectAudio(audio, sampleRate: pipeline.sampleRate, to: destination)
        return destination
    }

    /// Reworks the object's current sound to the output length (official audio-to-audio) into the folder.
    /// The object's sound does not change. Not undoable.
    func fitSoundEffectLength(objectID: UUID, model: SoundEffectModel, initialNoiseLevel: Double,
                              englishPrompt: String) async throws {
        guard runningSoundEffectObjectIDs.insert(objectID).inserted else { return }
        defer { runningSoundEffectObjectIDs.remove(objectID) }
        guard let object = project.findObject(objectID), object.soundEffect != nil,
              let media = object.media, let url = resolvedURL(for: media) else { return }
        let directory = try soundEffectOutputDirectory()
        let pipeline = try await soundEffectPipeline(model)
        try Task.checkCancellation()
        guard isDocumentWindowOpen, let latest = project.findObject(objectID), latest.soundEffect != nil else { return }
        let source = try Self.readSoundEffectAudio(url, sampleRate: pipeline.sampleRate)
        let sampleCount = soundEffectSampleCount(for: latest, sampleRate: pipeline.sampleRate)
        var noise = SeededNoise(seed: UInt64.random(in: .min ... .max))
        let audio = try await pipeline.generate(
            prompt: englishPrompt, sampleCount: sampleCount,
            initial: AudioToAudio(audio: source, noiseLevel: Float(initialNoiseLevel)), noise: &noise)
        try Task.checkCancellation()
        guard isDocumentWindowOpen else { return }
        let name = SoundEffectLanguage.fittedName(source: url, seconds: Double(sampleCount) / Double(pipeline.sampleRate))
        try Self.writeSoundEffectAudio(audio, sampleRate: pipeline.sampleRate,
                                       to: SoundEffectLanguage.availableURL(named: name, extension: "wav", in: directory))
    }

    /// Uses a file from the list as the object's sound and records it as AI output. The length does not change.
    func selectSoundEffectTake(objectID: UUID, take: SoundEffectTake) {
        do {
            let (media, url) = try registeredMedia(url: take.url, kind: .audio)
            guard edit(mutations: [WalavideoAPI.selectSoundEffectTake(media, for: objectID)],
                       actionName: WStrings.changeSoundEffectTake) else { return }
            mediaDurations[media.token] = Double(take.sampleCount) / Double(take.sampleRate)
            scheduleWaveformLoad(for: media, url: url, showsProgress: false)
        } catch {
            presentError(error)
        }
    }

    /// Whether an object in the project uses the file. A used file cannot be deleted from the list.
    func isSoundEffectTakeInUse(_ take: SoundEffectTake) -> Bool {
        project.allObjects.contains { object in
            object.media.flatMap(resolvedURL(for:))?.standardizedFileURL == take.url.standardizedFileURL
        }
    }

    /// Removes the file from the folder by moving it to the Trash, so undo can put it back.
    func deleteSoundEffectTake(at url: URL) {
        do {
            let inverse = try MagicFileEdit.perform([.trash(url)])
            registerSoundEffectDeleteUndo(fileEdits: inverse)
        } catch {
            presentError(error)
        }
    }

    private func registerSoundEffectDeleteUndo(fileEdits: [MagicFileEdit] = []) {
        registerUndo(actionName: WStrings.deleteSoundEffectTake, fileEdits: fileEdits) { target in
            target.registerSoundEffectDeleteUndo()
        }
    }

    private func soundEffectPipeline(_ model: SoundEffectModel) async throws -> StableAudioPipeline {
        if let pipeline = soundEffectPipelines[model] { return pipeline }
        let pipeline = try await StableAudioPipeline(modelDirectory: model.directory,
                                                     textDirectory: SoundEffectModel.textDirectory,
                                                     ditDirectory: model.directory,
                                                     tokenizer: SoundEffectModel.textDirectory.appending(path: "tokenizer.json"))
        soundEffectPipelines[model] = pipeline
        return pipeline
    }

    nonisolated private static func writeSoundEffectAudio(_ audio: Tensor, sampleRate: Int, to url: URL) throws {
        let frames = audio.shape[2]
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 2,
                                   interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        audio.values.withUnsafeBufferPointer { values in
            for channel in 0..<2 {
                buffer.floatChannelData![channel].update(from: values.baseAddress! + channel * frames, count: frames)
            }
        }
        let file = try AVAudioFile(forWriting: url,
                                   settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    nonisolated private static func readSoundEffectAudio(_ url: URL, sampleRate: Int) throws -> Tensor {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == Double(sampleRate), file.processingFormat.channelCount == 2,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(file.length))
        else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path]) }
        try file.read(into: buffer)
        let frames = Int(buffer.frameLength)
        var values = [Float](repeating: 0, count: 2 * frames)
        for channel in 0..<2 {
            for s in 0..<frames { values[channel * frames + s] = buffer.floatChannelData![channel][s] }
        }
        return Tensor(values, [2, frames])
    }

    // MARK: メディア URL 解決

    func resolvedURL(for media: MediaRef) -> URL? {
        try? resolvedMediaURL(media)
    }

    private func resolvedMediaURL(_ media: MediaRef) throws -> URL {
        if let url = sessionURLs[media.token] { return url }
        guard let bookmark = media.bookmark else { throw CocoaError(.fileReadNoSuchFile) }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        if url.startAccessingSecurityScopedResource() { accessedURLs.append(url) }
        sessionURLs[media.token] = url
        return url
    }

    func resolvedPreviewURL(for media: MediaRef) -> URL? {
        proxyURLs[media.token] ?? resolvedURL(for: media)
    }

    func mediaDurationSeconds(for media: MediaRef) -> Double? {
        mediaDurations[media.token]
    }

    /// 元素材料を使い切るオブジェクト長。上限ではなく、伸縮時のマグネット位置に使う。
    func naturalDurationFrame(
        for object: Object,
        sourceDurationSeconds override: Double? = nil
    ) -> Int? {
        let fps = max(1, project.settings.frameRate)
        let duration: Double?
        if let space = object.spaceID {
            duration = Double(project.spaces[project.spaceIndex(space)].timeline.durationFrame) / fps
        } else if object.kind == .video || object.kind == .audio || object.kind == .soundEffect {
            duration = override ?? object.media.flatMap({ mediaDurations[$0.token] })
        } else { return nil }
        guard let sourceDuration = duration,
              sourceDuration.isFinite,
              sourceDuration > 0
        else { return nil }
        let safeLimit = Int.max / 4
        let rate = project.settings.frameRate
        let owner = spaceIndex(containingObjectID: object.id).map { project.spaces[$0] } ?? editingSpace
        let hasSpeedTracks = object.speedEffects.contains {
            $0.isEnabled && object.animationTimeline?.properties[EffectAnimationKey.speed($0.id)] != nil
        }
        let fixedSpeed = hasSpeedTracks ? nil : SpaceGraphEvaluator.speedCurveWithoutIncomingLinks(
            of: object, in: owner, frameRate: rate)
        let spaceID = owner.id
        let candidateSpeed = SpaceGraphEvaluator.speedCurveEvaluator(project: project, spaceID: spaceID) { project in
            AppObjectPlacementResolver.graphEvaluator(project: project, spaceID: spaceID, time: 0,
                mediaPixelSize: { self.pixelSize(for: $0) }).boundaryResolver
        }

        func sourceTime(at frames: Int) -> Double {
            let seconds = Double(frames) / fps
            if let fixedSpeed {
                return object.unwrappedMediaSourceTime(localTime: seconds, durationSeconds: seconds, speed: fixedSpeed)
            }
            var candidate = object
            candidate.setDurationFrame(frames)
            return candidate.unwrappedMediaSourceTime(
                localTime: seconds,
                durationSeconds: seconds,
                speed: candidateSpeed(candidate)
            )
        }

        if sourceTime(at: 1) >= sourceDuration { return 1 }
        let estimate = ceil(sourceDuration * fps)
        var upper = estimate >= Double(safeLimit)
            ? safeLimit
            : max(2, Int(estimate))
        while upper < safeLimit, sourceTime(at: upper) < sourceDuration {
            upper = min(safeLimit, upper.multipliedReportingOverflow(by: 2).partialValue)
        }
        guard sourceTime(at: upper) >= sourceDuration else { return nil }

        var lower = 1
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if sourceTime(at: middle) >= sourceDuration {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return lower
    }

    func waveform(for object: Object) -> AudioWaveform? {
        object.media.flatMap { audioWaveforms[$0.token] }
    }

    func createProxy(for object: Object) {
        guard let media = object.media, media.kind == .video,
              !proxyGeneratingTokens.contains(media.token),
              let source = resolvedURL(for: media)
        else { return }
        proxyGeneratingTokens.insert(media.token)
        Task { [weak self] in
            defer { self?.proxyGeneratingTokens.remove(media.token) }
            do {
                let url = try await ProxyGenerator.shared.generate(
                    sourceURL: source,
                    token: media.token
                )
                self?.proxyURLs[media.token] = url
            } catch {
                self?.presentError(error)
            }
        }
    }

    func hasProxy(for object: Object) -> Bool {
        guard let media = object.media else { return false }
        return proxyURLs[media.token] != nil
    }

    func scheduleWaveformLoad(for media: MediaRef, url: URL, showsProgress: Bool = true) {
        guard media.kind == .audio || media.kind == .video else { return }
        Task { [weak self] in
            guard let self else { return }
            let waveform: AudioWaveform?
            if showsProgress {
                waveform = try? await fileLoading.read(url: url, kind: .media(media.kind, url: url)) {
                    try await AudioWaveformLoader.shared.waveform(for: url)
                }
            } else { waveform = try? await AudioWaveformLoader.shared.waveform(for: url) }
            guard let waveform, !waveform.isEmpty else { return }
            audioWaveforms[media.token] = waveform
        }
    }

    private func scheduleDurationLoad(for media: MediaRef, url: URL, showsProgress: Bool = true) {
        guard media.kind == .audio || media.kind == .video else { return }
        Task { [weak self] in
            guard let self else { return }
            let seconds: Double?
            if showsProgress {
                seconds = try? await fileLoading.read(url: url, kind: .media(media.kind, url: url)) {
                    await Self.resolvedMediaDurationSeconds(url: url)
                }
            } else { seconds = await Self.resolvedMediaDurationSeconds(url: url) }
            guard let seconds else { return }
            mediaDurations[media.token] = seconds
        }
    }

    /// コンテナ差を同じ経路で扱う精密素材尺。asset尺が不定ならtrack終端を使う。
    nonisolated static func isTachieFile(_ url: URL) -> Bool {
        ["psd", "psb"].contains(url.pathExtension.lowercased())
    }

    /// What adding or replacing media waits for: the length of a video or sound, or the layers
    /// of a tachie file, which the preview needs before it can show the object.
    nonisolated static func readForInsertion(_ url: URL) async throws -> Double? {
        if isTachieFile(url) {
            _ = try await TachieAssets.shared.asset(at: url)
            return nil
        }
        return await resolvedMediaDurationSeconds(url: url)
    }

    nonisolated static func resolvedMediaDurationSeconds(url: URL) async -> Double? {
        await MediaDurationResolver.seconds(for: url)
    }

    func hydrateMediaCaches(for objects: [Object], showsProgress: Bool = true) {
        var tokens: Set<UUID> = []
        func visit(_ object: Object) {
            if let media = object.media, let url = resolvedURL(for: media),
               tokens.insert(media.token).inserted {
                scheduleWaveformLoad(for: media, url: url, showsProgress: showsProgress)
                scheduleDurationLoad(for: media, url: url, showsProgress: showsProgress)
                Task { [weak self] in
                    await self?.loadPixelSizeIfNeeded(for: media, kind: object.kind, showsProgress: showsProgress)
                }
            }

        }
        objects.forEach(visit)
    }

    private func hydrateMediaCaches() {
        hydrateMediaCaches(for: project.allObjects)
    }

    // MARK: メディア実寸(ピクセルサイズ)の非同期解決

    /// 生メディアの元ピクセルサイズ（向き適用済み）。未取得なら nil。
    /// 描画から参照する（同期I/Oを避ける）。値は `loadPixelSizeIfNeeded` が埋める。
    func pixelSize(for media: MediaRef) -> CGSize? {
        mediaPixelSizes[media.token]
    }

    private func cancelPixelSizeWait(_ waiter: UUID, token: UUID, load: PixelSizeLoad) {
        guard let continuation = load.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(throwing: CancellationError())
        if load.waiters.isEmpty {
            if pixelSizeLoads[token] === load { pixelSizeLoads[token] = nil }
            load.task?.cancel()
        }
    }

    /// 未取得なら実寸を非同期取得し、同じ読込を待つ呼び出しへ結果を返す。
    func loadPixelSizeIfNeeded(for media: MediaRef, kind: ObjectKind, showsProgress: Bool = true,
                               onFailure: ((Error) -> Void)? = nil) async {
        if mediaPixelSizes[media.token] != nil { return }
        guard let url = resolvedURL(for: media) else { return }
        let load: PixelSizeLoad
        if let existing = pixelSizeLoads[media.token], existing.url == url {
            load = existing
        } else {
            let read: @MainActor () async throws -> CGSize? = {
                switch kind {
                case .image:
                    if ["psd", "psb"].contains(url.pathExtension.lowercased()) {
                        let asset = try await TachieAssets.shared.asset(at: url)
                        return CGSize(width: asset.document.width, height: asset.document.height)
                    }
                    return await Self.sourcePixelSize(at: url, kind: .image)
                case .video: return await Self.sourcePixelSize(at: url, kind: .video)
                case .vectorImage: return await Self.sourcePixelSize(at: url, kind: .vectorImage)
                default: return nil
                }
            }
            load = PixelSizeLoad(url: url)
            pixelSizeLoads[media.token] = load
            load.task = Task { @MainActor in
                let result: Result<CGSize?, Error>
                do {
                    let size = if showsProgress {
                        try await self.fileLoading.read(url: url, kind: .media(media.kind, url: url), operation: read)
                    } else {
                        try await read()
                    }
                    result = .success(size)
                } catch {
                    result = .failure(error)
                }
                if self.pixelSizeLoads[media.token] === load {
                    if case let .success(size?) = result, size.width > 0, size.height > 0,
                       self.resolvedURL(for: media) == url {
                        self.mediaPixelSizes[media.token] = size
                    }
                    self.pixelSizeLoads[media.token] = nil
                }
                let waiters = load.waiters.values
                load.waiters.removeAll()
                for waiter in waiters { waiter.resume(with: result) }
            }
        }
        let waiter = UUID()
        do {
            _ = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    load.waiters[waiter] = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelPixelSizeWait(waiter, token: media.token, load: load)
                }
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            if !Task.isCancelled { onFailure?(CancellationError()) }
        } catch {
            if !Task.isCancelled {
                if let onFailure { onFailure(error) } else { presentError(error) }
            }
        }
    }

    static func sourcePixelSize(at url: URL, kind: MediaKind) async -> CGSize? {
        switch kind {
        case .image:
            return await Task.detached(priority: .userInitiated) {
                ProjectFrameRenderer.sourceImagePixelSize(at: url)
            }.value
        case .video: return await videoPixelSize(url: url)
        case .vectorImage:
            return await Task.detached(priority: .userInitiated) {
                VectorImageLoader.cgImage(url: url).map { CGSize(width: $0.width, height: $0.height) }
            }.value
        case .audio: return nil
        }
    }

    /// 動画の表示サイズ（純正の非同期 API。同期 `tracks(_:)` は使わない）。
    private static func videoPixelSize(url: URL) async -> CGSize? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first,
              let loaded = try? await track.load(.naturalSize, .preferredTransform)
        else { return nil }
        let size = loaded.0.applying(loaded.1)
        let w = abs(size.width)
        let h = abs(size.height)
        guard w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    // MARK: ユーティリティ

    private func selectedLayerID() -> UUID? {
        guard let selectedObjectID else { return nil }
        let layers = editingTimeline.layers
        return layers.first(where: { layer in
            layer.objects.contains { $0.id == selectedObjectID }
        })?.id
    }

    nonisolated static func mediaKind(for url: URL) -> MediaKind? {
        switch url.pathExtension.lowercased() {
        case "psd", "psb": return .image
        default: break
        }
        if let kind = mediaKind(forType: UTType(filenameExtension: url.pathExtension.lowercased())) {
            return kind
        }
        if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return mediaKind(forType: type)
        }
        return nil
    }

    nonisolated private static func mediaKind(forType type: UTType?) -> MediaKind? {
        guard let type else { return nil }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .svg) { return .vectorImage }
        if type.conforms(to: .image) { return .image }
        return nil
    }

    /// fps変更時もタイムライン上の秒数を維持する。
    @discardableResult
    func applyProjectSettings(_ settings: VideoSettings, audioOutput: ProjectAudioOutput,
                              exportSettings: ExportSettings, rootSpaceID: UUID,
                              soundEffectDirectoryBookmark: Data? = nil,
                              onFailure: ((Error) -> Void)? = nil) -> Bool {
        let oldRate = max(1, project.settings.frameRate)
        let newRate = max(1, settings.frameRate)
        guard edit(mutations: [WalavideoAPI.projectSettings(settings, audioOutput: audioOutput,
                                   exportSettings: exportSettings, rootSpaceID: rootSpaceID,
                                   soundEffectDirectoryBookmark: soundEffectDirectoryBookmark)],
                   actionName: WStrings.edit, onFailure: onFailure) else { return false }
        if oldRate != newRate {
            spaceFrames = spaceFrames.mapValues { Int((Double($0) / oldRate * newRate).rounded()) }
            currentFrame = Int((Double(currentFrame) / oldRate * newRate).rounded())
        }
        ensureTimelineClock()
        return true
    }

    deinit {
        for url in accessedURLs { url.stopAccessingSecurityScopedResource() }
    }

    private var effectSelectionSnapshot: EffectSelectionSnapshot { effectSelectionByObjectID }

    private func restoreEffectSelection(_ snapshot: EffectSelectionSnapshot) {
        effectSelectionByObjectID = snapshot
    }

    private func pruneEffectSelections() {
        effectSelectionByObjectID = effectSelectionByObjectID.filter { objectID, _ in
            project.findObject(objectID) != nil
        }
    }

    private func registerUndo(
        previousProject: Project,
        previousSelection: [UUID],
        previousEffectSelection: EffectSelectionSnapshot? = nil,
        previousSpaceID: UUID? = nil, previousFrame: Int? = nil,
        actionName: String,
        fileEdits: [MagicFileEdit] = []
    ) {
        guard !suppressUndoRegistration,
              previousProject != project || previousSelection != selectedObjectIDs
                || !fileEdits.isEmpty || !inverseFileUndos.isEmpty else { return }
        registerUndo(actionName: actionName, fileEdits: fileEdits) { target in
            let redoProject = target.project
            let redoSelection = target.selectedObjectIDs
            let redoSpaceID = previousSpaceID.map { _ in target.editingSpaceID }
            let redoFrame = previousFrame.map { _ in target.currentFrame }
            let redoEffectSelection = previousEffectSelection.map { _ in
                target.effectSelectionSnapshot
            }
            target.clearMagicURLCache()
            var restored = previousProject
            restored.retainAudioSeparations(from: redoProject)
            let assertionIDs = Set(restored.assertionGraph.assertions.map(\.id))
            restored.assertionGraph.assertions.append(contentsOf: redoProject.assertionGraph.assertions.filter {
                $0.key == ProjectAssertionGraph.aiOutputKey && $0.value.boolValue == true
                    && !assertionIDs.contains($0.id)
            })
            let frameScale = max(1, restored.settings.frameRate) / max(1, redoProject.settings.frameRate)
            target.spaceFrames = target.spaceFrames.mapValues { Int((Double($0) * frameScale).rounded()) }
            target.currentFrame = Int((Double(target.currentFrame) * frameScale).rounded())
            // Restore the snapshot captured when this action was registered.
            target.project = restored
            if let previousSpaceID { target.selectSpace(previousSpaceID) }
            if let previousFrame { target.setPlayhead(frame: previousFrame) }
            target.invalidatePreview()
            target.selectedObjectIDs = previousSelection.filter {
                target.editingTimeline.find($0) != nil
            }
            if let previousEffectSelection {
                target.restoreEffectSelection(previousEffectSelection)
            }
            TextLayoutEngine.invalidateCaches()
            target.inspectMissingFonts(presentIfNeeded: false)
            target.registerUndo(
                previousProject: redoProject,
                previousSelection: redoSelection,
                previousEffectSelection: redoEffectSelection,
                previousSpaceID: redoSpaceID, previousFrame: redoFrame,
                actionName: actionName
            )
        }
    }

    private func registerUndo(actionName: String, fileEdits: [MagicFileEdit],
                              handler: @escaping @MainActor (EditorModel) -> Void) {
        guard let undoManager, undoManager.isUndoRegistrationEnabled else { return }
        undoManager.registerUndo(withTarget: self, handler: handler)
        undoManager.setActionName(actionName)
        if !inverseFileUndos.isEmpty {
            undoManager.setActionUserInfoValue(inverseFileUndos, forKey: Self.fileUndoKey)
        } else if !fileEdits.isEmpty {
            pendingFileUndos.append(contentsOf: fileEdits.reversed())
            fileUndoHistoryRevision &+= 1
        }
    }

    private func closeFileUndoGroup() {
        guard let undoManager, undoManager.groupingLevel == 1, !pendingFileUndos.isEmpty else { return }
        undoManager.setActionUserInfoValue(Array(pendingFileUndos.reversed()), forKey: Self.fileUndoKey)
        pendingFileUndos.removeAll()
    }

    func performUndo(_ isRedo: Bool, onFailure: ((Error) -> Void)? = nil) {
        guard let undoManager else { return }
        do {
            guard isRedo || undoManager.groupingLevel <= 1 else { throw CocoaError(.coderInvalidValue) }
            // UndoManager closes an open event group itself. Its file edits have to
            // succeed before it can close and consume that group.
            let fileEdits: [MagicFileEdit]
            if isRedo {
                fileEdits = undoManager.redoActionUserInfoValue(forKey: Self.fileUndoKey) as? [MagicFileEdit] ?? []
            } else if undoManager.groupingLevel == 1, !pendingFileUndos.isEmpty {
                fileEdits = Array(pendingFileUndos.reversed())
            } else {
                fileEdits = undoManager.undoActionUserInfoValue(forKey: Self.fileUndoKey) as? [MagicFileEdit] ?? []
            }
            inverseFileUndos = try MagicFileEdit.perform(fileEdits)
            defer { inverseFileUndos.removeAll() }
            if isRedo { undoManager.redo() } else { undoManager.undo() }
            if !fileEdits.isEmpty { fileUndoHistoryRevision &+= 1 }
        } catch {
            if let onFailure { onFailure(error) } else { presentError(error) }
        }
    }

    func clearMagicURLCache() {
        let managed = Set(project.spaces.flatMap { $0.timeline.layers }.flatMap { $0.magic?.files.map(\.objectID) ?? [] })
        for object in project.allObjects where managed.contains(object.id) {
            if let token = object.media?.token { sessionURLs.removeValue(forKey: token) }
        }
    }

    struct MagicUndoSnapshot {
        let project: Project
        fileprivate let selection: [UUID]
    }

    func magicUndoSnapshot() -> MagicUndoSnapshot {
        MagicUndoSnapshot(project: project, selection: selectedObjectIDs)
    }

    func registerMagicUndo(before: MagicUndoSnapshot, actionName: String, fileEdits: [MagicFileEdit]) {
        registerUndo(previousProject: before.project, previousSelection: before.selection,
                     actionName: actionName, fileEdits: fileEdits)
    }
}
