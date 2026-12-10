import SwiftUI
import WalavideoCore

struct AudioSourceSeparationProperties: View {
    let objectID: UUID
    let effectID: UUID
    @Environment(EditorModel.self) private var model
    @AppStorage(WalavideoPreferenceKey.usesGenAI) private var usesGenAI = WalavideoPreferenceKey.usesGenAIDefault
    @AppStorage(GenAIReadingPolicy.key(AIReadingKind.audio)) private var readsAudio = true
    @Environment(\.defaultMinListRowHeight) private var defaultMinListRowHeight
    @State private var selection: Set<UUID> = []
    @State private var proposes = false

    private var target: WalavideoAPI.Field<AudioSourceSeparationSettings> {
        WalavideoAPI.audioSourceSeparation(objectID: objectID, effectID: effectID)
    }

    var body: some View {
        if let settings = target.value(in: model.project) {
            let selected = selection.intersection(settings.sources.map(\.id))
            VStack(alignment: .leading, spacing: 0) {
                Table(settings.sources, selection: $selection) {
                    TableColumn(WStrings.audioSourceClassification) { source in
                        HStack {
                            Text(source.description)
                            Spacer()
                            Button(WStrings.delete, systemImage: "minus") { remove([source.id]) }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.bordered)
                                .help(WStrings.delete)
                                .accessibilityLabel(WStrings.delete)
                        }
                    }
                }
                .tableStyle(.bordered)
                .tableColumnHeaders(.hidden)
                .frame(height: max(1, Double(defaultMinListRowHeight)) * 8)
                .onDeleteCommand { remove(selected) }

                WalavideoEditableListBar {
                    AudioSourceAddButton { source in
                        try model.addAudioSources(objectID: objectID, effectID: effectID, sources: [source])
                    }
                    Button(WStrings.suggestAudioSourceClassifications, systemImage: "wand.and.stars") {
                        proposes = true
                    }
                    .labelStyle(.iconOnly)
                    .help(WStrings.suggestAudioSourceClassifications)
                    .accessibilityLabel(WStrings.suggestAudioSourceClassifications)
                    .disabled(!usesGenAI || !readsAudio || !GenAIAvailability.isAvailable)
                }
            }
            .sheet(isPresented: $proposes) {
                AudioSourceProposalSheet(objectID: objectID, effectID: effectID)
            }

            WalavideoInspectorGroup(WStrings.volume) {
                WalavideoNumericGroup {
                    Picker(WStrings.unit, selection: Binding(
                        get: { target.value(in: model.project)?.unit ?? settings.unit },
                        set: { unit in model.edit([target.member(\.unit)]) { $0 = unit } }
                    )) {
                        ForEach(AudioSourceSeparationSettings.Unit.allCases, id: \.self) { unit in
                            Text(verbatim: unit.rawValue).tag(unit)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)

                    ForEach(settings.sources) { source in
                        AudioSourceVolumeProperty(objectID: objectID, effectID: effectID, source: source, unit: settings.unit)
                    }
                }
            }
        }
    }

    private func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        model.removeAudioSources(objectID: objectID, effectID: effectID, sourceIDs: ids)
        selection.subtract(ids)
    }
}

struct AudioSourceVolumeProperty: View {
    let objectID: UUID
    let effectID: UUID
    let source: AudioSourceSeparationSettings.Source
    let unit: AudioSourceSeparationSettings.Unit
    @Environment(EditorModel.self) private var model

    var body: some View {
        let target = WalavideoAPI.audioSource(
            objectID: objectID, effectID: effectID, sourceID: source.id
        ).member(\.gain)
        let stored = Binding(
            get: { target.value(in: model.project) ?? source.gain },
            set: { gain in model.edit([target]) { $0 = gain } })
        let shown = Binding(
            get: { unit.displayValue(stored.wrappedValue) },
            set: { stored.wrappedValue = unit.gain(from: $0) })
        WNumericRow(
            title: source.description, value: shown, suffix: unit.rawValue, animatable: true,
            animation: WObjectAnimationBinding(
                objectID: objectID,
                propertyKey: EffectAnimationKey.audioSourceGain(effectID, sourceID: source.id), fallback: stored,
                displayValue: { unit.displayValue($0) }, storageValue: { unit.gain(from: $0) },
                targetObjectIDs: [objectID]),
            sliderRange: unit == .percentage ? 0...200 : -60...12,
            maximumExclusive: unit.displayValue(Double(Float.greatestFiniteMagnitude))
        )
    }
}

private struct AudioSourceAddButton: View {
    let add: (AudioSourceSeparationSettings.Source) throws -> Void
    @Environment(EditorModel.self) private var model
    @State private var isPresented = false
    @State private var name = ""
    @FocusState private var focusesName: Bool

    var body: some View {
        Button(WStrings.addAudioSourceClassification, systemImage: "plus") {
            isPresented = true
        }
        .labelStyle(.iconOnly)
        .help(WStrings.addAudioSourceClassification)
        .accessibilityLabel(WStrings.addAudioSourceClassification)
        .popover(isPresented: $isPresented) {
            let description = name.trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(alignment: .trailing) {
                TextField(WStrings.audioSourceClassification, text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusesName)
                    .onSubmit { commit(description) }
                Button(WStrings.confirmAddAudioSourceClassification, role: .confirm) { commit(description) }
                    .disabled(description.isEmpty)
            }
            .padding()
            .frame(width: 250)
            .defaultFocus($focusesName, true)
        }
    }

    private func commit(_ description: String) {
        guard !description.isEmpty else { return }
        do {
            try add(.init(description: description))
            name = ""
            isPresented = false
        } catch { model.presentError(error) }
    }
}

private struct AudioSourceProposalSheet: View {
    let objectID: UUID
    let effectID: UUID
    @Environment(EditorModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var sources: [AudioSourceSeparationSettings.Source] = []
    @State private var checked: Set<UUID> = []
    @State private var isRunning = true
    @State private var submitted: Set<UUID>?

    var body: some View {
        VStack(alignment: .leading) {
            Text(WStrings.suggestAudioSourceClassifications).font(.headline)
            List(sources) { source in
                if submitted?.contains(source.id) == true,
                   let progress = model.sourceSeparationPreparation?.progress(
                    objectID: objectID, effectID: effectID, sourceID: source.id) {
                    HStack {
                        Text(source.description)
                        Spacer()
                        ProgressView(progress)
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                            .labelsHidden()
                        Button(role: .cancel) { cancel(source.id) }
                            .buttonStyle(.bordered)
                    }
                } else {
                    HStack {
                        Toggle(source.description, isOn: Binding(
                            get: { checked.contains(source.id) },
                            set: { isChecked in
                                if isChecked { checked.insert(source.id) }
                                else { checked.remove(source.id) }
                            }
                        ))
                        .toggleStyle(.checkbox)
                        Spacer()
                        Button(WStrings.delete, systemImage: "minus") {
                            sources.removeAll { $0.id == source.id }
                            checked.remove(source.id)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .help(WStrings.delete)
                        .accessibilityLabel(WStrings.delete)
                    }
                    .disabled(submitted != nil)
                }
            }
            .listStyle(.bordered)

            WalavideoEditableListBar {
                AudioSourceAddButton { source in
                    sources.append(source)
                    checked.insert(source.id)
                }
                if isRunning { ProgressView().controlSize(.small) }
            }
            .disabled(submitted != nil)

            HStack {
                Spacer()
                Button(role: .cancel) {
                    if submitted != nil { model.cancelSourceSeparationPreparation() }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                if submitted == nil {
                    Button(WStrings.confirmAddAudioSourceClassification, role: .confirm, action: confirm)
                        .keyboardShortcut(.defaultAction)
                        .disabled(checked.isEmpty)
                }
            }
        }
        .padding()
        .frame(minWidth: 320, idealWidth: 420, maxWidth: .infinity,
               minHeight: 240, idealHeight: 360, maxHeight: .infinity)
        .presentationSizing(.fitted)
        .interactiveDismissDisabled(submitted != nil)
        .onChange(of: model.isPreparingSourceSeparation) { _, isPreparing in
            if !isPreparing { finishApplying() }
        }
        .task {
            defer { isRunning = false }
            do {
                let proposed = try await model.proposeAudioSources(objectID: objectID, effectID: effectID)
                try Task.checkCancellation()
                sources.append(contentsOf: proposed)
            } catch {
                if !Task.isCancelled { model.presentError(error) }
            }
        }
    }

    private func confirm() {
        do {
            submitted = Set(try model.addAudioSources(objectID: objectID, effectID: effectID,
                                                        sources: sources.filter { checked.contains($0.id) }))
            model.ensureTimelineClock(separationPresentation: .proposal)
            if !model.isPreparingSourceSeparation { finishApplying() }
        } catch { model.presentError(error) }
    }

    private func cancel(_ sourceID: UUID) {
        submitted?.remove(sourceID)
        checked.remove(sourceID)
        model.removeAudioSources(objectID: objectID, effectID: effectID, sourceIDs: [sourceID])
        model.ensureTimelineClock(separationPresentation: .proposal)
        if !model.isPreparingSourceSeparation { finishApplying() }
    }

    private func finishApplying() {
        guard let submitted else { return }
        if !submitted.isEmpty, model.presentedError == nil {
            dismiss()
        } else {
            sources.removeAll { submitted.contains($0.id) }
            checked.subtract(submitted)
            self.submitted = nil
        }
    }
}
