import Foundation

public extension Object {
    /// オブジェクトをローカルフレーム位置で二分する。
    /// 数値は分割位置の評価値を両側の端点へ入れ、メディアは素材時刻を連続させる。
    /// `speed` は所属スペースのグラフ評価から作った速度で、分割位置の素材時刻もそれで求める。
    func split(atLocalFrame splitFrame: Int, frameRate: Double, speed: SpeedCurve) -> (left: Object, right: Object)? {
        guard splitFrame > 0, splitFrame < durationFrame else { return nil }
        let fps = max(0.001, frameRate)
        let originalDuration = Double(durationFrame) / fps
        let splitTime = Double(splitFrame) / fps

        var left = self
        var right = self
        left.durationFrame = splitFrame
        right.startFrame = startFrame + splitFrame
        right.durationFrame = durationFrame - splitFrame

        for index in effects.indices {
            guard case let .audio(effect) = effects[index],
                  case var .sourceSeparation(leftSettings) = effect.settings,
                  leftSettings.sources.contains(where: { $0.result != nil }) else { continue }
            let audioSplitFrame = Int64((Double(right.startFrame) * 48_000 / fps).rounded(.up))
                - Int64((Double(startFrame) * 48_000 / fps).rounded(.up))
            var rightSettings = leftSettings
            for source in leftSettings.sources.indices {
                guard let parts = leftSettings.sources[source].result?.split(at: audioSplitFrame) else { continue }
                leftSettings.sources[source].result = parts.left
                rightSettings.sources[source].result = parts.right
            }
            var leftEffect = effect, rightEffect = effect
            leftEffect.settings = .sourceSeparation(leftSettings)
            rightEffect.settings = .sourceSeparation(rightSettings)
            left.effects[index] = .audio(leftEffect)
            right.effects[index] = .audio(rightEffect)
        }

        if let animationTimeline,
           let portions = animationTimeline.split(at: splitFrame, durationFrame: durationFrame) {
            left.animationTimeline = portions.left
            right.animationTimeline = portions.right
        }

        if media != nil, var params = right.mediaParams {
            params.sourceOffsetSeconds = mediaSourceTime(
                localTime: splitTime,
                durationSeconds: originalDuration,
                sourceDurationSeconds: nil,
                speed: speed
            )
            right.mediaParams = params
        }

        if var playback = right.spacePlayback {
            playback.sourceOffsetSeconds = spaceSourcePosition(localFrame: Double(splitFrame), frameRate: fps,
                                                               speed: speed) / fps
            right.spacePlayback = playback
        }

        // 左側は元IDを維持し、右側だけを完全に独立したオブジェクトへする。
        right = right.duplicatedWithNewIdentifiers()
        return (left, right)
    }
}

public extension Object {
    func duplicatedWithNewIdentifiers() -> Object {
        Self.duplicatedWithNewIdentifiers([self])[0]
    }

    /// 複数オブジェクトを一つの複製単位として扱う。選択内の配置基準・
    /// エフェクト対象は新しいIDへまとめて付け替え、選択外への参照は維持する。
    /// 複製どうし・複製へ届く線の付け替えは、スペースのグラフ（`GraphIdentifierMap`）が行う。
    static func duplicatedWithNewIdentifiers(_ sources: [Object]) -> [Object] {
        var objectIDs: [UUID: UUID] = [:]
        func collect(_ object: Object) { objectIDs[object.id] = UUID() }
        sources.forEach(collect)

        func duplicateMotionCurve(_ curve: MotionCurve?) -> MotionCurve? {
            guard let curve else { return nil }
            return MotionCurve(points: curve.points.map {
                MotionCurvePoint(
                    anchor: $0.anchor,
                    incomingHandle: $0.incomingHandle,
                    outgoingHandle: $0.outgoingHandle,
                    handleMode: $0.handleMode
                )
            })
        }
        func duplicateAnimationTimeline(
            _ timeline: ObjectAnimationTimeline?,
            effectIDs: [UUID: UUID]
        ) -> ObjectAnimationTimeline? {
            guard let timeline else { return nil }
            let idMap = Dictionary(uniqueKeysWithValues: timeline.keyframes.map { ($0.id, UUID()) })
            let keyframes = timeline.keyframes.map {
                ObjectKeyframe(id: idMap[$0.id] ?? UUID(), frame: $0.frame)
            }
            let properties = Dictionary(uniqueKeysWithValues: timeline.properties.map { key, track in
                let remappedKey = effectIDs.reduce(key) { value, pair in
                    value.replacingOccurrences(
                        of: EffectAnimationKey.prefix(pair.key),
                        with: EffectAnimationKey.prefix(pair.value)
                    )
                }
                if track.method != nil {
                    var copy = track
                    for index in copy.intervals.indices {
                        copy.intervals[index].customCurve = duplicateMotionCurve(copy.intervals[index].customCurve)
                    }
                    return (remappedKey, copy)
                }
                return (remappedKey, ObjectPropertyAnimation(
                    values: track.values.compactMap { value in
                        guard let id = idMap[value.keyframeID] else { return nil }
                        return ObjectKeyframeValue(keyframeID: id, value: value.value, mode: value.mode)
                    },
                    intervals: track.intervals.compactMap { interval in
                        guard let id = idMap[interval.fromKeyframeID] else { return nil }
                        return ObjectAnimationInterval(
                            fromKeyframeID: id,
                            preset: interval.preset,
                            customCurve: duplicateMotionCurve(interval.customCurve)
                        )
                    }
                ))
            })
            let colorModels = Dictionary(uniqueKeysWithValues: timeline.colorModels.map { key, model in
                let remappedKey = effectIDs.reduce(key) { value, pair in
                    value.replacingOccurrences(
                        of: EffectAnimationKey.prefix(pair.key),
                        with: EffectAnimationKey.prefix(pair.value)
                    )
                }
                return (remappedKey, model)
            })
            return ObjectAnimationTimeline(
                keyframes: keyframes,
                properties: properties,
                colorModels: colorModels
            )
        }
        func duplicate(_ source: Object) -> Object {
            var effectIDs: [UUID: UUID] = [:]
            func duplicateEffects(_ effects: [ObjectEffect]) -> [ObjectEffect] {
                effects.map { sourceEffect -> ObjectEffect in
                    var effect = sourceEffect
                    effect.id = UUID()
                    if var video = effect.video, case var .placement(settings) = video.settings {
                        settings.targetObjectID = settings.targetObjectID.map { objectIDs[$0] ?? $0 }
                        video.settings = .placement(settings)
                        effect = .video(video)
                    }
                    effectIDs[sourceEffect.id] = effect.id
                    return effect
                }
            }
            let effects = duplicateEffects(source.effects)
            let regionEffects = duplicateEffects(source.regionEffects)
            let interiorEffects = duplicateEffects(source.interiorEffects)
            var text = source.text
            text?.partCustomizations = source.text?.partCustomizations.map { customization in
                TextPartCustomization(
                    range: customization.range,
                    typography: customization.typography,
                    effects: duplicateEffects(customization.effects.map(ObjectEffect.video)).compactMap(\.video)
                )
            } ?? []
            return Object(
                id: objectIDs[source.id] ?? UUID(),
                kind: source.kind,
                name: source.name,
                color: source.color,
                memo: source.memo,
                startFrame: source.startFrame,
                durationFrame: source.durationFrame,
                blendMode: source.blendMode,
                isHidden: source.isHidden,
                participatesInGroupControl: source.participatesInGroupControl,
                spaceID: source.spaceID,
                spacePlayback: source.spacePlayback,
                shape: source.shape,
                media: source.media,
                mediaParams: source.mediaParams,
                tachie: source.tachie,
                text: text,
                soundEffect: source.soundEffect,
                partialEffect: source.partialEffect,
                groupControl: source.groupControl,
                screenCopy: source.screenCopy,
                variableValue: source.variableValue,
                animationTimeline: duplicateAnimationTimeline(
                    source.animationTimeline,
                    effectIDs: effectIDs
                ),
                effects: effects,
                regionEffects: regionEffects,
                interiorEffects: interiorEffects
            )
        }
        return sources.map(duplicate)
    }
}
