import SwiftUI
import WalavideoCore

extension EnvironmentValues {
    @Entry var walavideoCanChooseLinkSource = false
    @Entry var walavideoInsightEditing = false
    /// The presenting editor supplies its targets; a standalone control edits its owner.
    @Entry var walavideoPropertyTargetIDs: [UUID]? = nil
    /// Insight can request the full manual presentation without changing app preferences.
    @Entry var walavideoShowsAllKeyframes: Bool? = nil
}

/// SwiftUI presentation and field bindings for explicitly addressed objects.
@MainActor
struct WalavideoObjectEditing {
    let model: EditorModel
    let object: Object
    let targetIDs: [UUID]

    init(model: EditorModel, object: Object, targetIDs: [UUID]? = nil) {
        self.model = model
        self.object = object
        self.targetIDs = targetIDs ?? [object.id]
    }

    /// The object as the project has it now. SwiftUI may still ask for an object it is removing;
    /// that object is returned as it was.
    var current: Object { WalavideoAPI.object(object.id).value(in: model.project) ?? object }

    /// The primary object for presentation. Controls edit their own API fields.
    var binding: Binding<Object> {
        Binding(get: { current }, set: { _ in })
    }

    /// One field of every target, using the address defined in WalavideoCore.
    func value<Value>(_ field: @escaping (UUID) -> WalavideoAPI.Field<Value>, fallback: KeyPath<Object, Value>) -> Binding<Value> {
        Binding(
            get: { field(object.id).value(in: model.project) ?? object[keyPath: fallback] },
            set: { value in
                model.edit(targetIDs.map(field)) { $0 = value }
            }
        )
    }

    /// The length of every target, which also moves the end of their animation.
    var durationFrame: Binding<Int> {
        Binding(
            get: { current.durationFrame },
            set: { value in
                model.edit(mutations: targetIDs.map { WalavideoAPI.resizeObject($0, duration: value) })
            }
        )
    }
}

/// A text range edited on every target whose text is the primary's text.
@MainActor
struct WalavideoTextStyleEditing {
    let model: EditorModel
    let primaryID: UUID
    let targetIDs: [UUID]
    let range: TextUTF16Range
    /// The last real text is retained while a deleted control is removed.
    let text: TextSpec

    func value<Value>(_ keyPath: WritableKeyPath<TextSpanStyle, Value>) -> Binding<Value> {
        Binding(
            get: {
                let current = WalavideoAPI.object(primaryID).value(in: model.project)?.text ?? text
                let selected = range.length == 0 ? current.fullRange : current.normalizedSelection(range)
                let span = current.spans.first { selected.length == 0 || $0.range.intersects(selected) }
                    ?? current.spans.first
                return (span?.style ?? current.typingStyle)[keyPath: keyPath]
            },
            set: { value in
                let content = (WalavideoAPI.object(primaryID).value(in: model.project)?.text ?? text).content
                model.edit(mutations: targetIDs.map { id in
                    WalavideoAPI.editTextStyle(id, range: range, matchingContent: content,
                                              breakProfile: TextContextualBreakAnalyzer.updatedProfile) {
                        $0[keyPath: keyPath] = value
                    }
                })
            }
        )
    }
}

/// One existing numeric property, usable without constructing its enclosing section.
struct WalavideoObjectNumericProperty: View {
    @Binding var object: Object
    @Environment(EditorModel.self) private var model
    let key: String
    private let title: String?
    private let canEdit: () -> Bool

    init(object: Binding<Object>, property: AnimatedProperty, title: String? = nil) {
        _object = object
        key = property.rawValue
        self.title = property == .shapeWidth ? title : nil
        canEdit = { true }
    }

    init(object: Binding<Object>, key: String, canEdit: @escaping () -> Bool = { true }) {
        _object = object
        self.key = key
        self.canEdit = canEdit
        title = nil
    }

    private func value<Value>(for field: WalavideoAPI.Field<Value>) -> Binding<Value>? {
        guard let current = field.value(in: model.project) else { return nil }
        return Binding(
            get: { field.value(in: model.project) ?? current },
            set: { value in
                guard canEdit() else { return }
                model.edit([field]) { $0 = value }
            }
        )
    }

    var body: some View {
        switch WalavideoAPI.objectNumberPresentation(of: object, key: key)?.value {
        case .unsignedInteger(let name, let field):
            if let value = value(for: field) {
                WalavideoInspectorRow(name) {
                    WalavideoNumberField(name, value: value)
                        .modifier(WalavideoNumberFieldWidth())
                }
            }
        case .animated(let presentation, let field):
            if let value = value(for: field) {
                let owner = WalavideoAPI.compoundEditGroup(of: object, containing: key).map {
                    GraphPort(owner: object.id, key: $0.ownerKey)
                }
                let connectedOwner = owner.flatMap { model.graphSource(of: $0) == nil ? nil : $0 }
                WNumericRow(title: title ?? presentation.name, value: value, suffix: presentation.unit, animatable: true,
                    format: presentation.integer ? .number.precision(.fractionLength(0)) : .number,
                    animation: WObjectAnimationBinding(objectID: object.id, propertyKey: key, fallback: value,
                                                       displayValue: { $0 }, storageValue: { $0 }),
                    sliderRange: presentation.sliderRange, sliderTracksValue: presentation.sliderTracksValue,
                    requiresPositive: presentation.requiresPositive, graphField: connectedOwner)
            }
        case nil:
            EmptyView()
        }
    }
}
