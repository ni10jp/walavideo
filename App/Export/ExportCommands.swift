import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore

/// 標準保存パネルで出力先を選んで書き出す。
struct ExportCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .importExport) {
            ExportMenuItems()
        }
    }
}

private struct ExportMenuItems: View {
    @FocusedValue(\.editorModel) private var model

    var body: some View {
        Button(WStrings.export) {
            guard let model else { return }
            Task { await model.exportConfiguredMovie() }
        }
        .keyboardShortcut("e", modifiers: [.command, .shift])
        .disabled(model?.isExporting != false)
        Button(WStrings.partialExport) { model?.exportSheet = .partial }
            .disabled(model?.isExporting != false)
        Button(WStrings.stillImageExport) { model?.exportSheet = .still }
            .disabled(model?.isExporting != false)
    }
}

/// 書き出し中の標準進捗シート。
struct ExportProgressSheet: View {
    @Bindable var model: EditorModel

    var body: some View {
        VStack(spacing: 16) {
            Text(stageTitle).font(.headline)
            if model.exportPhase == .writing, let status = model.exportStatus,
               status.stage == .compositing {
                if status.isVideoActive {
                    ProgressView(value: status.fractionCompleted, total: 1) {
                        Text(WStrings.outputtingExportVideo)
                    } currentValueLabel: {
                        HStack {
                            Text(WStrings.exportProgressRatio(status.completedFrames.formatted(),
                                                              status.totalFrames.formatted()))
                            if let fraction = status.fractionCompleted {
                                Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
                            }
                        }
                    }
                }
                if status.isAudioActive, let audio = status.audio {
                    ProgressView(value: audio.totalSeconds > 0 ? audio.completedSeconds / audio.totalSeconds : nil,
                                 total: 1) {
                        Text(WStrings.outputtingExportAudio)
                    } currentValueLabel: {
                        Text(WStrings.exportProgressRatio(
                            Duration.seconds(audio.completedSeconds).formatted(.time(pattern: .hourMinuteSecond)),
                            Duration.seconds(audio.totalSeconds).formatted(.time(pattern: .hourMinuteSecond))))
                    }
                }
            } else {
                ProgressView().frame(width: 280)
            }
            if let status = model.exportStatus {
                VStack {
                    LabeledContent(WStrings.resolution,
                                   value: WStrings.exportResolutionValue(
                                    status.width.formatted(.number.grouping(.never)),
                                    status.height.formatted(.number.grouping(.never))))
                    LabeledContent(WStrings.frameRate) {
                        Text(status.settings.frameRate, format: .number)
                    }
                    Text(status.settings.dynamicRange == .hdrHLG ? WStrings.exportCodecHEVC : WStrings.exportCodecH264)
                }
            }
            Button(WStrings.cancel) {
                model.cancelExport()
            }
            .keyboardShortcut(.cancelAction)
        }
        .interactiveDismissDisabled()
        .alert(WStrings.walavideoMoribeNeedsYourAttention, isPresented: Binding(
            get: {
                if case .warnings = model.exportPhase { return true }
                return false
            },
            set: { _ in }
        )) {
            Button(WStrings.export) { model.respondToExportWarnings(true) }
            Button(WStrings.cancel, role: .cancel) { model.respondToExportWarnings(false) }
        } message: {
            if case .warnings(let text) = model.exportPhase { Text(text) }
        }
        .padding(24)
        .frame(minWidth: 320)
        .progressViewStyle(.linear)
    }

    private var stageTitle: String {
        if model.exportPhase == .reviewing { return WStrings.checkingRights }
        switch model.exportStatus?.stage {
        case .preparingMedia: return WStrings.checkingExportMedia
        case .preparingAudio: return WStrings.preparingExportAudio
        case .saving: return WStrings.savingExportFile
        default: return WStrings.exporting
        }
    }
}
