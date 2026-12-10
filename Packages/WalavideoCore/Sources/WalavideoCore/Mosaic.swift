import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

public enum MosaicUnit: String, Codable, Sendable, CaseIterable, Hashable {
    case percentage, pixels
}

public enum MosaicShape: String, Codable, Sendable, CaseIterable, Hashable {
    case square, hexagon
}

public enum MosaicSizeBasis: String, Codable, Sendable, CaseIterable, Hashable {
    case width, height, shortSide, longSide, bothSides
}

public struct MosaicSettings: Codable, Sendable, Equatable, Hashable {
    static var editableChoiceDefinitions: [EffectChoiceDefinition<MosaicSettings>] {
        [
            .init("mosaic.sizeUnit", \.sizeUnit),
            .init("mosaic.sizeBasis", \.sizeBasis),
            .init("mosaic.shape", \.shape),
            .init("mosaic.centerUnit", \.centerUnit),
        ]
    }

    public var size: Double = 72
    public var sizeUnit: MosaicUnit = .pixels
    public var sizeBasis: MosaicSizeBasis = .shortSide
    public var ratio: Double = 100
    public var shape: MosaicShape = .square
    public var centerX: Double = 50
    public var centerY: Double = 50
    public var centerUnit: MosaicUnit = .percentage
    public var fixesDrawingBounds: Bool = false

    public init() {}

    public init(size: Double, sizeUnit: MosaicUnit, sizeBasis: MosaicSizeBasis, ratio: Double,
                shape: MosaicShape, centerX: Double, centerY: Double, centerUnit: MosaicUnit,
                fixesDrawingBounds: Bool) {
        self.size = size
        self.sizeUnit = sizeUnit
        self.sizeBasis = sizeBasis
        self.ratio = ratio
        self.shape = shape
        self.centerX = centerX
        self.centerY = centerY
        self.centerUnit = centerUnit
        self.fixesDrawingBounds = fixesDrawingBounds
    }

    /// ブロック1つの寸法。`CIPixellate` / `CIHexagonalPixellate` は幅1以上でのみ画素化するため、それ未満は nil。
    func tileSize(boundarySize: CGSize) -> CGSize? {
        let width: Double
        let height: Double
        switch (sizeUnit, sizeBasis) {
        case (.pixels, _):
            width = size
            height = width * ratio / 100
        case (.percentage, .bothSides):
            width = size / 100 * boundarySize.width
            height = size / 100 * boundarySize.height * ratio / 100
        case (.percentage, _):
            width = size / 100 * sizeBasisLength(boundarySize)
            height = width * ratio / 100
        }
        guard width.isFinite, height.isFinite, width >= 1, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// 単位換算で px と対応づける、基準にした辺の長さ。両辺は横の寸法の基準である幅。
    func sizeBasisLength(_ boundarySize: CGSize) -> Double {
        switch sizeBasis {
        case .width, .bothSides: boundarySize.width
        case .height: boundarySize.height
        case .shortSide: min(boundarySize.width, boundarySize.height)
        case .longSide: max(boundarySize.width, boundarySize.height)
        }
    }

    public func apply(to image: CIImage, boundaryRect: CGRect, boundaryTransform: CGAffineTransform,
                      yAxisPointsDown: Bool) -> CIImage {
        withFilter(boundaryRect: boundaryRect, boundaryTransform: boundaryTransform,
                   yAxisPointsDown: yAxisPointsDown) { $0(image) }
    }

    /// The local filter is reused for the colour, mask and other inputs of one stage.
    public func withFilter<Result>(boundaryRect: CGRect, boundaryTransform: CGAffineTransform,
                                   yAxisPointsDown: Bool, _ use: ((CIImage) -> CIImage) -> Result) -> Result {
        guard let tile = tileSize(boundarySize: boundaryRect.size) else { return use { $0 } }
        let x = centerUnit == .percentage ? (centerX / 100 - 0.5) * boundaryRect.width : centerX
        let y = centerUnit == .percentage ? (centerY / 100 - 0.5) * boundaryRect.height : centerY
        let center = CGPoint(x: boundaryRect.midX + x, y: boundaryRect.midY + (yAxisPointsDown ? y : -y))
            .applying(boundaryTransform)
        // 画素化フィルタは正方形のブロックしか作れないため、縦横比の分だけ縦に拡縮してから画素化し、元へ戻す。
        let squash = CGAffineTransform(translationX: 0, y: center.y)
            .scaledBy(x: 1, y: tile.width / tile.height)
            .translatedBy(x: 0, y: -center.y)
        let restore = squash.inverted()
        let filter: CIFilter = switch shape {
        case .square: CIFilter.pixellate()
        case .hexagon: CIFilter.hexagonalPixellate()
        }
        filter.setValue(tile.width, forKey: kCIInputScaleKey)
        filter.setValue(CIVector(cgPoint: center), forKey: kCIInputCenterKey)
        return use { image in
            filter.setValue(image.samplingNearest().transformed(by: squash), forKey: kCIInputImageKey)
            guard let output = filter.outputImage else {
                preconditionFailure("Configured pixelation filter must produce an image.")
            }
            return output.samplingNearest().transformed(by: restore)
        }
    }
}

public enum MosaicParameter: String, CaseIterable, Sendable {
    case size, ratio, centerX, centerY

    public var keyPath: WritableKeyPath<MosaicSettings, Double> {
        switch self {
        case .size: \.size
        case .ratio: \.ratio
        case .centerX: \.centerX
        case .centerY: \.centerY
        }
    }

    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "mosaic." + rawValue
    }
}

public extension Object {
    /// サイズの単位を切り替える。基準にした辺の長さで px と % を換算し、静的値とキーフレームを揃える。
    @discardableResult
    mutating func convertMosaicSizeUnit(_ destination: MosaicUnit, effectID: UUID, boundarySize: CGSize) -> Bool {
        guard let scope = effectScope(containing: effectID),
              let index = self[effects: scope].firstIndex(where: { $0.id == effectID }),
              var effect = self[effects: scope][index].video,
              case var .mosaic(settings) = effect.settings,
              settings.sizeUnit != destination,
              boundarySize.width.isFinite, boundarySize.height.isFinite,
              boundarySize.width > 0, boundarySize.height > 0 else { return false }
        let length = settings.sizeBasisLength(boundarySize)
        func convert(_ value: Double) -> Double {
            destination == .pixels ? value * length / 100 : value * 100 / length
        }
        settings.size = convert(settings.size)
        settings.sizeUnit = destination
        effect.settings = .mosaic(settings)
        self[effects: scope][index] = .video(effect)
        convertMosaicTracks([(.size, convert)], effectID: effectID)
        return true
    }

    /// 中心の単位を切り替える。前段までの境界で換算する。
    @discardableResult
    mutating func convertMosaicCenterUnit(_ destination: MosaicUnit, effectID: UUID, boundarySize: CGSize) -> Bool {
        guard let scope = effectScope(containing: effectID),
              let index = self[effects: scope].firstIndex(where: { $0.id == effectID }),
              var effect = self[effects: scope][index].video,
              case var .mosaic(settings) = effect.settings,
              settings.centerUnit != destination,
              boundarySize.width.isFinite, boundarySize.height.isFinite,
              boundarySize.width > 0, boundarySize.height > 0 else { return false }
        func convert(_ value: Double, length: Double) -> Double {
            destination == .pixels ? (value - 50) * length / 100 : value * 100 / length + 50
        }
        settings.centerX = convert(settings.centerX, length: boundarySize.width)
        settings.centerY = convert(settings.centerY, length: boundarySize.height)
        settings.centerUnit = destination
        effect.settings = .mosaic(settings)
        self[effects: scope][index] = .video(effect)
        convertMosaicTracks([(.centerX, { convert($0, length: boundarySize.width) }),
                             (.centerY, { convert($0, length: boundarySize.height) })], effectID: effectID)
        return true
    }

    private mutating func convertMosaicTracks(_ conversions: [(MosaicParameter, (Double) -> Double)], effectID: UUID) {
        guard var timeline = animationTimeline else { return }
        for (parameter, convert) in conversions {
            let key = parameter.animationKey(effectID)
            guard var track = timeline.properties[key] else { continue }
            for index in track.values.indices {
                track.values[index].value = convert(track.values[index].value)
            }
            timeline.properties[key] = track
        }
        animationTimeline = timeline
    }
}
