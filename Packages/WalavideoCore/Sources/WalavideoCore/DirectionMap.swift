extension VideoEffectSettings {
  /// Shared acquisition owns this dependency; render kernels receive only the resolved image.
  public var directionMap: EffectImageSource? {
    get {
      switch self {
      case .lensBlur(let s): s.directionMap
      case .directionalBlur(let s): s.directionMap
      default: nil
      }
    }
    set {
      guard let newValue else { return }
      switch self {
      case .lensBlur(var s):
        s.directionMap = newValue
        self = .lensBlur(s)
      case .directionalBlur(var s):
        s.directionMap = newValue
        self = .directionalBlur(s)
      default: break
      }
    }
  }
}
