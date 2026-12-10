#if canImport(CoreGraphics)
import CoreGraphics

public extension KidoResult {
    /// commands をそのまま CGPath へ変換する(WAlAVI の描画で使う正準経路)。
    var cgPath: CGPath {
        let path = CGMutablePath()
        for c in commands {
            switch c {
            case .move(let x, let y): path.move(to: CGPoint(x: x, y: y))
            case .line(let x, let y): path.addLine(to: CGPoint(x: x, y: y))
            case .cubic(let x1, let y1, let x2, let y2, let x, let y):
                path.addCurve(to: CGPoint(x: x, y: y),
                              control1: CGPoint(x: x1, y: y1),
                              control2: CGPoint(x: x2, y: y2))
            case .close: path.closeSubpath()
            }
        }
        return path
    }
}

/// 頂点列から直接 CGPath を得る便利関数。
public func kidoCGPath(points: [CGPoint], closed: Bool = true,
                       radius: KidoParam = 0, smoothing: KidoParam = 0.6,
                       tension: Double = 0.25, resolution: Int = 10,
                       mode: KidoMode = .contain) -> CGPath {
    let pts = points.map { [Double($0.x), Double($0.y)] }
    return kidoCurve(points: pts, closed: closed, radius: radius, smoothing: smoothing,
                     tension: tension, resolution: resolution, mode: mode).cgPath
}
#endif
