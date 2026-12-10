import Foundation

/// 点のアニメーションできる値。キーは点の識別子と値の名前から作る。
/// 制御点は点からの相対の値で、点を動かすとついてくる。
public enum PathPointProperty: String, CaseIterable, Sendable {
    case x, y, cornerRadius, leftWidth, rightWidth, opacity
    case handleInX, handleInY, handleOutX, handleOutY

    public func key(_ pointID: UUID) -> String { PathAnimationKey.prefix(pointID) + rawValue }
}

public enum PathAnimationKey {
    public static let root = "path.point."

    public static func prefix(_ pointID: UUID) -> String { root + pointID.uuidString + "." }
}

extension PathAnchor {
    /// その点が持つ値。持たない値(なしの制御点)は nil。
    public func value(_ property: PathPointProperty) -> Double? {
        switch property {
        case .x: x
        case .y: y
        case .cornerRadius: cornerRadius
        case .leftWidth: leftWidth
        case .rightWidth: rightWidth
        case .opacity: opacity
        case .handleInX: handleIn?.x
        case .handleInY: handleIn?.y
        case .handleOutX: handleOut?.x
        case .handleOutY: handleOut?.y
        }
    }

    /// 持たない制御点の値は書かない。
    public mutating func setValue(_ value: Double, _ property: PathPointProperty) {
        switch property {
        case .x: x = value
        case .y: y = value
        case .cornerRadius: cornerRadius = value
        case .leftWidth: leftWidth = value
        case .rightWidth: rightWidth = value
        case .opacity: opacity = value
        case .handleInX: handleIn?.x = value
        case .handleInY: handleIn?.y = value
        case .handleOutX: handleOut?.x = value
        case .handleOutY: handleOut?.y = value
        }
    }
}

public extension Array where Element == PathSubpath {
    /// 点ごとの静的な値。新しいアニメーショントラックの初期値になる。
    var animationFallbackValues: [String: Double] {
        var result: [String: Double] = [:]
        for anchor in flatMap(\.anchors) {
            for property in PathPointProperty.allCases {
                if let value = anchor.value(property) { result[property.key(anchor.id)] = value }
            }
        }
        return result
    }

    /// 1つの値を書く。該当する点や値がなければ false。
    @discardableResult
    mutating func setAnimationValue(_ value: Double, for key: String) -> Bool {
        guard key.hasPrefix(PathAnimationKey.root) else { return false }
        for address in addresses {
            guard let anchor = anchor(at: address) else { continue }
            for property in PathPointProperty.allCases where property.key(anchor.id) == key {
                guard anchor.value(property) != nil else { return false }
                return editAnchor(at: address) { $0.setValue(value, property) }
            }
        }
        return false
    }

    /// `evaluate` が返す値で、値を置き換えた描画用のコピー。`evaluate` は、アニメーションのない値には `nil` を返す。
    /// イージングの行き過ぎで、太さと不透明度が範囲を出ないようにする。
    /// 左右の制御点が関係を持つ点は、片側だけにアニメーションがあれば、そちらを基準に反対側をそろえる。
    func animated(_ evaluate: (String, Double) -> Double?) -> [PathSubpath] {
        var result = self
        for address in result.addresses {
            guard let anchor = result.anchor(at: address) else { continue }
            var animatedRoles: Set<PathHandle.Role> = []
            for property in PathPointProperty.allCases {
                guard let current = anchor.value(property),
                      var value = evaluate(property.key(anchor.id), current) else { continue }
                switch property {
                case .cornerRadius, .leftWidth, .rightWidth: value = Swift.max(value, 0)
                case .opacity: value = Swift.min(Swift.max(value, 0), 1)
                case .handleInX, .handleInY: animatedRoles.insert(.handleIn)
                case .handleOutX, .handleOutY: animatedRoles.insert(.handleOut)
                default: break
                }
                result.editAnchor(at: address) { $0.setValue(value, property) }
            }
            if animatedRoles.count == 1, let master = animatedRoles.first {
                result.editAnchor(at: address) { $0.constrainHandles(keeping: master) }
            }
        }
        return result
    }
}

public extension Object {
    /// 値にアニメーションがある印。パスビューでは、その印を動かせない。
    var animatedPathHandles: Set<PathHandle> {
        guard let shape, let timeline = animationTimeline else { return [] }
        var result: Set<PathHandle> = []
        for address in shape.subpaths.addresses {
            guard let anchor = shape.subpaths.anchor(at: address) else { continue }
            func animated(_ properties: PathPointProperty...) -> Bool {
                properties.contains { timeline.properties[$0.key(anchor.id)] != nil }
            }
            if animated(.x, .y) { result.insert(PathHandle(address: address, role: .anchor)) }
            if animated(.handleInX, .handleInY) { result.insert(PathHandle(address: address, role: .handleIn)) }
            if animated(.handleOutX, .handleOutY) { result.insert(PathHandle(address: address, role: .handleOut)) }
        }
        return result
    }

    /// 存在しない点・値のトラックを消す。点の削除と点の種類の変更のあとに呼ぶ。
    mutating func pruneUnusedPathAnimationTracks(target:ShapeEditAddress) {
        guard let shape=target.shape(in:self), var timeline = animationTimeline else { return }
        let valid = Set(shape.subpaths.animationFallbackValues.keys.map {target.animationKey($0)})
        let isStale: (String) -> Bool = { $0.hasPrefix(target.animationKey(PathAnimationKey.root)) && !valid.contains($0) }
        timeline.properties = timeline.properties.filter { !isStale($0.key) }
        animationTimeline = timeline
    }
}
