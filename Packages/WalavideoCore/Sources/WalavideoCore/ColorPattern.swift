import Foundation

/// A pattern is part of a colour value and does not own an object or an effect.
public enum ColorPatternKind: String, Codable, Sendable, CaseIterable, Hashable {
    case checkerboard, dots, stripes, grid, noise
    case hempLeaf, arrowFeathers, sevenTreasures, basketLattice, oceanWaves
    case triangles, diamonds, hexagons, gingham, houndstooth, herringbone
    case scales, risingSteam, sayagata, arabesqueVines
    case zigzag, wavyLines, concentricCircles, spiral, rays, brickwork
    case net, cross, plusMinus, stars, quatrefoil, octagonsAndSquares
    case tartan, argyle, glenCheck, windowpane, basketWeave, paisley
    case damask, arabesque, flowers, smallFlowers, lace, stitching
    case linkedWeights, linkedI, threeBars, cypressFence, thunder
    case steppedDiamonds, linkedRings, haze, clouds, flowingWater, fans, flowerDiamonds
    case camouflage, tortoiseshell, marble, woodGrain, stone, waterSurface
    case bubbles, snow, leaves, feathers, leopard, zebra

    public var colorCount: Int {
        switch self {
        case .tartan: 4
        case .argyle, .camouflage, .tortoiseshell, .stone, .leopard: 3
        default: 2
        }
    }

    public var displayName: String {
        switch self {
        case .checkerboard: WStrings.colorPatternCheckerboard
        case .dots: WStrings.colorPatternDots
        case .stripes: WStrings.colorPatternStripes
        case .grid: WStrings.colorPatternGrid
        case .noise: WStrings.noise
        case .hempLeaf: WStrings.colorPatternHempLeaf
        case .arrowFeathers: WStrings.colorPatternArrowFeathers
        case .sevenTreasures: WStrings.colorPatternSevenTreasures
        case .basketLattice: WStrings.colorPatternBasketLattice
        case .oceanWaves: WStrings.colorPatternOceanWaves
        case .triangles: WStrings.colorPatternTriangles
        case .diamonds: WStrings.colorPatternDiamonds
        case .hexagons: WStrings.mosaicShapeHexagon
        case .gingham: WStrings.colorPatternGingham
        case .houndstooth: WStrings.colorPatternHoundstooth
        case .herringbone: WStrings.colorPatternHerringbone
        case .scales: WStrings.colorPatternScales
        case .risingSteam: WStrings.colorPatternRisingSteam
        case .sayagata: WStrings.colorPatternSayagata
        case .arabesqueVines: WStrings.colorPatternArabesqueVines
        case .zigzag: WStrings.colorPatternZigzag
        case .wavyLines: WStrings.colorPatternWavyLines
        case .concentricCircles: WStrings.colorPatternConcentricCircles
        case .spiral: WStrings.colorPatternSpiral
        case .rays: WStrings.colorPatternRays
        case .brickwork: WStrings.colorPatternBrickwork
        case .net: WStrings.colorPatternNet
        case .cross: WStrings.colorPatternCross
        case .plusMinus: WStrings.colorPatternPlusMinus
        case .stars: WStrings.colorPatternStars
        case .quatrefoil: WStrings.colorPatternQuatrefoil
        case .octagonsAndSquares: WStrings.colorPatternOctagonsAndSquares
        case .tartan: WStrings.colorPatternTartan
        case .argyle: WStrings.colorPatternArgyle
        case .glenCheck: WStrings.colorPatternGlenCheck
        case .windowpane: WStrings.colorPatternWindowpane
        case .basketWeave: WStrings.colorPatternBasketWeave
        case .paisley: WStrings.colorPatternPaisley
        case .damask: WStrings.colorPatternDamask
        case .arabesque: WStrings.colorPatternArabesque
        case .flowers: WStrings.colorPatternFlowers
        case .smallFlowers: WStrings.colorPatternSmallFlowers
        case .lace: WStrings.colorPatternLace
        case .stitching: WStrings.colorPatternStitching
        case .linkedWeights: WStrings.colorPatternLinkedWeights
        case .linkedI: WStrings.colorPatternLinkedI
        case .threeBars: WStrings.colorPatternThreeBars
        case .cypressFence: WStrings.colorPatternCypressFence
        case .thunder: WStrings.colorPatternThunder
        case .steppedDiamonds: WStrings.colorPatternSteppedDiamonds
        case .linkedRings: WStrings.colorPatternLinkedRings
        case .haze: WStrings.colorPatternHaze
        case .clouds: WStrings.colorPatternClouds
        case .flowingWater: WStrings.colorPatternFlowingWater
        case .fans: WStrings.colorPatternFans
        case .flowerDiamonds: WStrings.colorPatternFlowerDiamonds
        case .camouflage: WStrings.colorPatternCamouflage
        case .tortoiseshell: WStrings.colorPatternTortoiseshell
        case .marble: WStrings.colorPatternMarble
        case .woodGrain: WStrings.colorPatternWoodGrain
        case .stone: WStrings.colorPatternStone
        case .waterSurface: WStrings.colorPatternWaterSurface
        case .bubbles: WStrings.colorPatternBubbles
        case .snow: WStrings.colorPatternSnow
        case .leaves: WStrings.colorPatternLeaves
        case .feathers: WStrings.colorPatternFeathers
        case .leopard: WStrings.colorPatternLeopard
        case .zebra: WStrings.colorPatternZebra
        }
    }
}

/// The colour part does not own an object or an effect.
public struct ColorPattern: Codable, Sendable, Equatable, Hashable {
    /// The renderer uses single-precision dimensions and scales them by up to three.
    public static let minimumSize = Double(Float.leastNormalMagnitude) * 100
    public static let maximumSize = Double(Float.greatestFiniteMagnitude) / 3

    public static func acceptsSize(_ value: Double) -> Bool {
        value.isFinite && (minimumSize...maximumSize).contains(value)
    }

    public var kind: ColorPatternKind
    public var colors: [OKLCHColor]
    public var size: Double
    public var positionX: Double
    public var positionY: Double
    public var angleDegrees: Double

    public init(kind: ColorPatternKind, colors: [OKLCHColor], size: Double,
                positionX: Double, positionY: Double, angleDegrees: Double) {
        self.kind = kind
        self.colors = colors
        self.size = size
        self.positionX = positionX
        self.positionY = positionY
        self.angleDegrees = angleDegrees
    }

}
