import Foundation

// The names effect parameters show with, in the inspector, the field links and Insight alike.
// Their numbers' units and ranges are declared with them in `VideoEffect.visitAnimatedNumbers`.

extension GlowParameter {
    public var displayName: String {
        switch self {
        case .intensityPercent: WStrings.glowIntensity
        case .radius: WStrings.glowRadius
        case .threshold: WStrings.glowThreshold
        }
    }
}

extension RadialBlurParameter {
    public var displayName: String {
        switch self {
        case .intensity: WStrings.blurIntensity
        case .centerX: WStrings.radialBlurCenterX
        case .centerY: WStrings.radialBlurCenterY
        }
    }
}

extension MosaicParameter {
    public var displayName: String {
        switch self {
        case .size: WStrings.mosaicSize
        case .ratio: WStrings.mosaicRatio
        case .centerX: WStrings.mosaicCenterX
        case .centerY: WStrings.mosaicCenterY
        }
    }
}

extension ChromaticAberrationParameter {
    public var displayName: String {
        switch self {
        case .redX, .greenX, .blueX: WStrings.chromaticOffsetX
        case .redY, .greenY, .blueY: WStrings.chromaticOffsetY
        case .redScale, .greenScale, .blueScale: WStrings.chromaticScaleOffset
        case .centerX: WStrings.chromaticCenterX
        case .centerY: WStrings.chromaticCenterY
        }
    }
}

extension ClippingParameter {
    public var displayName: String {
        switch self {
        case .top: WStrings.top
        case .bottom: WStrings.bottom
        case .left: WStrings.left
        case .right: WStrings.right
        }
    }
}

extension ShapeCutoutParameter {
    public var displayName: String {
        switch self {
        case .width: WStrings.width
        case .height: WStrings.height
        case .aspectRatio: WStrings.aspectRatio
        case .cornerRadius: WStrings.cornerRadius
        case .cornerRadiusTopLeft: WStrings.cornerRadiusTopLeft
        case .cornerRadiusTopRight: WStrings.cornerRadiusTopRight
        case .cornerRadiusBottomLeft: WStrings.cornerRadiusBottomLeft
        case .cornerRadiusBottomRight: WStrings.cornerRadiusBottomRight
        case .polygonSides: WStrings.polygonSides
        case .x: WStrings.axisX
        case .y: WStrings.axisY
        }
    }
}

extension DisplacementParameter {
    public var displayName: String {
        switch self {
        case .displacementX: WStrings.displacementX
        case .displacementY: WStrings.displacementY
        case .displacementZ: WStrings.displacementZ
        case .scaleAmount: WStrings.displacementScale
        case .scaleAspect: WStrings.aspectRatio
        case .rotationAmount: WStrings.displacementRotation
        case .sourceOffsetSeconds: WStrings.startPosition
        case .speedPercent: WStrings.playbackSpeed
        case .x: WStrings.axisX
        case .y: WStrings.axisY
        case .size: WStrings.size
        case .aspect: WStrings.aspectRatio
        case .rotationDegrees: WStrings.angle
        case .blurRadius: WStrings.blur
        }
    }
}

extension BlurOriginParameter {
    public var displayName: String {
        switch self {
        case .centerX: WStrings.radialBlurCenterX
        case .centerY: WStrings.radialBlurCenterY
        case .width: WStrings.width
        case .height: WStrings.height
        case .aspectRatio: WStrings.aspectRatio
        case .cornerRadius: WStrings.cornerRadius
        case .cornerRadiusTopLeft: WStrings.cornerRadiusTopLeft
        case .cornerRadiusTopRight: WStrings.cornerRadiusTopRight
        case .cornerRadiusBottomLeft: WStrings.cornerRadiusBottomLeft
        case .cornerRadiusBottomRight: WStrings.cornerRadiusBottomRight
        case .polygonSides: WStrings.polygonSides
        }
    }
}

extension ContourMorphParameter {
    public var displayName: String {
        switch self {
        case .amountMapStrength: WStrings.contourMapStrength
        case .timeShiftSeconds: WStrings.contourTimeShift
        case .startOffset: WStrings.contourStartOffset
        case .pointPairStrength: WStrings.contourPointPairStrength
        case .convergenceX: WStrings.contourX
        case .convergenceY: WStrings.contourY
        case .mergeTarget: WStrings.contourMergeTarget
        case .cornerRetention: WStrings.contourCornerRetention
        case .smoothness: WStrings.contourSmoothness
        case .areaPreservation: WStrings.contourAreaPreservation
        case .patternUniformity: WStrings.contourPatternUniformity
        case .fixedStrength: WStrings.contourFixedStrength
        case .minimumRegion: WStrings.contourMinimumRegion
        case .tolerance: WStrings.contourTolerance
        case .pointSpacing: WStrings.contourPointSpacing
        case .gridSpacing: WStrings.contourGridSpacing
        case .extractionResolution: WStrings.contourExtractionResolution
        case .amount: WStrings.contourAmount
        case .x: WStrings.contourX
        case .y: WStrings.contourY
        case .scalePercent: WStrings.contourScale
        case .aspect: WStrings.aspectRatio
        case .rotationDegrees: WStrings.rotation
        case .referenceSeconds: WStrings.contourReferenceTime
        case .timeOffsetSeconds: WStrings.contourTimeOffset
        case .speedPercent: WStrings.playbackSpeed
        case .threshold: WStrings.contourThreshold
        case .outlineBlur: WStrings.contourOutlineBlur
        case .width: WStrings.width
        case .height: WStrings.height
        case .aspectRatio: WStrings.aspectRatio
        case .cornerRadius: WStrings.cornerRadius
        case .cornerRadiusTopLeft: WStrings.cornerRadiusTopLeft
        case .cornerRadiusTopRight: WStrings.cornerRadiusTopRight
        case .cornerRadiusBottomLeft: WStrings.cornerRadiusBottomLeft
        case .cornerRadiusBottomRight: WStrings.cornerRadiusBottomRight
        case .polygonSides: WStrings.polygonSides
        }
    }
}

extension PixelScaleParameter {
    public var displayName: String { self == .width ? WStrings.pixelScaleWidth : WStrings.pixelScaleHeight }
}

extension LuminanceKeyParameter {
    public var displayName: String { self == .reference ? WStrings.luminanceKeyReference : WStrings.luminanceKeyRange }
}

extension DirectionalBlurParameter {
    public var displayName: String { self == .intensity ? WStrings.blurIntensity : WStrings.blurDirection }
}
