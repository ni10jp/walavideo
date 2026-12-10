import AppKit
import SwiftUI
import WalavideoCore

struct ProjectSettingsView: View {
    @Bindable var model: EditorModel
    let close: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var audioOutput: ProjectAudioOutput
    @State private var draft: VideoSettings
    @State private var rootSpaceID: UUID
    @State private var export: ExportSettings
    @State private var soundEffectDirectory: URL?
    @State private var soundEffectDirectoryBookmark: Data?

    init(model: EditorModel, close: (() -> Void)? = nil) {
        self.model = model
        self.close = close
        _draft = State(initialValue: model.project.settings)
        _audioOutput = State(initialValue: model.project.audioOutput)
        _rootSpaceID = State(initialValue: model.project.rootSpaceID)
        _export = State(initialValue: model.project.exportSettings)
    }

    var body: some View {
        Group {
            if close == nil { form.frame(width: 460, height: 500) }
            else { form }
        }
        .task {
            do { soundEffectDirectory = try model.soundEffectDirectoryURL() }
            catch { model.presentError(error) }
        }
        .background(WalavideoInspectorFocusMonitor().frame(width: 0, height: 0))
    }

    private var form: some View {
        VStack(spacing: 0) {
            Form {
                Section(WStrings.video2) {
                    WalavideoNumericGroup {
                        WalavideoInspectorRow(WStrings.frameRate) {
                            Picker(WStrings.frameRate, selection: $draft.frameRate) {
                                Text(WStrings.label24Fps).tag(24.0)
                                Text(WStrings.label30Fps).tag(30.0)
                                Text(WStrings.label60Fps).tag(60.0)
                                Text(WStrings.label120Fps).tag(120.0)
                            }
                            .labelsHidden()
                        }
                        WalavideoInspectorRow(WStrings.dynamicRange) {
                            Picker(WStrings.dynamicRange, selection: $draft.dynamicRange) {
                                ForEach(ProjectDynamicRange.allCases, id: \.self) {
                                    Text($0.displayName).tag($0)
                                }
                            }
                            .labelsHidden()
                        }
                        WNumericRow(title: WStrings.defaultObjectDuration,
                                    value: $draft.defaultObjectDurationSeconds, suffix: WStrings.sec)
                        WalavideoInspectorRow(WStrings.compressionMethod) {
                            Picker(WStrings.compressionMethod, selection: $export.videoCodec) {
                                ForEach(export.supportedVideoCodecs(dynamicRange: draft.dynamicRange), id: \.self) {
                                    Text($0.displayName).tag($0)
                                }
                            }
                            .labelsHidden()
                        }
                        WalavideoInspectorRow(WStrings.compressionQuality) {
                            Picker(WStrings.compressionQuality, selection: $export.videoBitRateMbps) {
                                Text(WStrings.automatic).tag(Double?.none)
                                ForEach([5.0, 10, 20, 40, 80], id: \.self) {
                                    Text("\($0.formatted()) Mbps").tag(Double?.some($0))
                                }
                            }
                            .labelsHidden()
                            .disabled(!export.videoCodec.hasBitRate)
                        }
                        WalavideoInspectorRow(WStrings.colorGamut) {
                            Picker(WStrings.colorGamut, selection: $export.colorGamut) {
                                ForEach(ExportColorGamut.allCases, id: \.self) { Text($0.displayName).tag($0) }
                            }
                            .labelsHidden()
                            .disabled(draft.dynamicRange == .hdrHLG)
                        }
                        WalavideoInspectorRow(WStrings.preserveTransparency) {
                            Toggle(WStrings.preserveTransparency, isOn: $export.preservesAlpha)
                                .labelsHidden()
                                .disabled(!export.canPreserveAlpha(dynamicRange: draft.dynamicRange))
                        }
                    }
                }

                Section(WStrings.audioOutput) {
                    WalavideoInspectorRow(WStrings.audioOutputMode) {
                        Picker(WStrings.audioOutputMode, selection: $audioOutput) {
                            ForEach(ProjectAudioOutput.allCases, id: \.self) {
                                Text($0.displayName).tag($0)
                            }
                        }
                        .labelsHidden()
                    }
                    WalavideoInspectorRow(WStrings.compressionMethod) {
                        Picker(WStrings.compressionMethod, selection: $export.audioCodec) {
                            ForEach(export.supportedAudioCodecs, id: \.self) { Text($0.displayName).tag($0) }
                        }
                        .labelsHidden()
                    }
                    WalavideoInspectorRow(WStrings.compressionQuality) {
                        Picker(WStrings.compressionQuality, selection: $export.audioBitRateKbps) {
                            ForEach(ExportSettings.audioBitRatesKbps, id: \.self) { Text("\($0) kbps").tag($0) }
                        }
                        .labelsHidden()
                        .disabled(!export.audioCodec.hasBitRate)
                    }
                    WalavideoInspectorRow(WStrings.samplingFrequency) {
                        Picker(WStrings.samplingFrequency, selection: $export.audioSampleRate) {
                            ForEach(ExportSettings.audioSampleRates, id: \.self) {
                                Text("\(($0.formatted(.number.precision(.fractionLength(0...1)).scale(0.001)))) kHz").tag($0)
                            }
                        }
                        .labelsHidden()
                    }
                }

                Section(WStrings.aiSoundEffect) {
                    // Looks like the objects' file field; the button opens the standard folder panel.
                    WalavideoInspectorRow(WStrings.destination) {
                        HStack(spacing: 8) {
                            Text(soundEffectDirectory?.lastPathComponent ?? WStrings.notSelected)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                Task {
                                    do {
                                        guard let selected = try await WalavideoFolderActions.chooseProjectFolder(initialURL: soundEffectDirectory, model: model) else { return }
                                        soundEffectDirectoryBookmark = selected.bookmark
                                        soundEffectDirectory = selected.url
                                    } catch { model.presentError(error) }
                                }
                            } label: {
                                Image(systemName: "folder")
                            }
                            .accessibilityLabel(WStrings.chooseFolder)
                            .help(WStrings.chooseFolder)
                        }
                    }
                }

                Section(WStrings.export2) {
                    WalavideoInspectorRow(WStrings.fileFormat) {
                        Picker(WStrings.fileFormat, selection: $export.fileFormat) {
                            ForEach(ExportFileFormat.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }
                        .labelsHidden()
                    }
                    WalavideoInspectorRow(WStrings.rootSpace) {
                        Picker(WStrings.rootSpace, selection: $rootSpaceID) {
                            ForEach(model.project.spaces) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden()
                    }
                    WalavideoInspectorRow(WStrings.destination) {
                        // The same folder field as the sound effects' destination.
                        HStack(spacing: 8) {
                            Text(export.outputDirectoryDisplayPath ?? WStrings.desktop)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                Task {
                                    let initialURL = export.outputDirectoryDisplayPath.map { URL(filePath: $0) }
                                    do {
                                        guard let selected = try await WalavideoFolderActions.chooseProjectFolder(initialURL: initialURL, model: model) else { return }
                                        export.outputDirectoryBookmark = selected.bookmark
                                        export.outputDirectoryDisplayPath = selected.url.path
                                    } catch { model.presentError(error) }
                                }
                            } label: {
                                Image(systemName: "folder")
                            }
                            .accessibilityLabel(WStrings.chooseFolder)
                            .help(WStrings.chooseFolder)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .onChange(of: export) { renormalizeExport() }
            .onChange(of: draft.dynamicRange) { renormalizeExport() }

            Divider()
            HStack {
                Spacer()
                Button(WStrings.cancel, role: .cancel, action: closeSettings)
                    .keyboardShortcut(.cancelAction)
                Button(WStrings.apply) {
                    InspectorFocus.resign()
                    draft.frameRate = max(1, draft.frameRate)
                    draft.defaultObjectDurationSeconds = max(0.01, draft.defaultObjectDurationSeconds)
                    if model.applyProjectSettings(draft, audioOutput: audioOutput, exportSettings: export,
                        rootSpaceID: rootSpaceID, soundEffectDirectoryBookmark: soundEffectDirectoryBookmark) {
                        closeSettings()
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
    }

    private func closeSettings() {
        if let close { close() } else { dismiss() }
    }

    private func renormalizeExport() {
        let normalized = export.normalized(dynamicRange: draft.dynamicRange)
        if normalized != export { export = normalized }
    }
}
