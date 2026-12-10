import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore

/// Playback properties remain in the inspector; layer visibility has its own window.
struct TachieMaterialView: View {
    let object: Object
    @Binding var settings: TachiePlayback
    let model: EditorModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        WalavideoInspectorGroup(WStrings.tachieMaterial) {
            // The same file field and assignment as images and videos.
            WMediaFileField(title: WStrings.file, objectID: object.id, media: object.media,
                            model: model, allowedContentTypes: UTType.tachieDocuments)
            Button(WStrings.tachieLayers) {
                openWindow(id: WalavideoWindowID.tachieLayers,
                           value: TachieLayersTarget(documentID: model.documentID, objectID: object.id))
            }
            .disabled(object.media == nil)
            .frame(maxWidth: .infinity, alignment: .trailing)
            WalavideoNumericGroup {
                WNumericRow(title: WStrings.tachieSensitivity, value: $settings.sensitivity,
                            suffix: "%", sliderRange: 0...100, sliderTracksValue: true)
                HStack {
                    Text(WStrings.tachieMonitorLayer)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    WalavideoNumberField(WStrings.tachieMonitorLayer, value: $settings.monitorLayer,
                                        format: WalavideoIntegerFormatStyle())
                    Stepper {
                        Text(WStrings.tachieMonitorLayer)
                    } onIncrement: {
                        stepMonitorLayer(by: 1)
                    } onDecrement: {
                        stepMonitorLayer(by: -1)
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(settings.monitorLayer == nil)
                }
                WNumericRow(title: WStrings.tachieBlinkInterval, value: $settings.blinkInterval, suffix: WStrings.sec)
                    .disabled(settings.randomBlink)
            }
            WalavideoInspectorToggle(WStrings.tachieRandomBlink, isOn: $settings.randomBlink)
            WalavideoInspectorToggle(WStrings.flipHorizontal, isOn: $settings.flipHorizontal)
            WalavideoInspectorToggle(WStrings.flipVertical, isOn: $settings.flipVertical)
        }
    }

    private func stepMonitorLayer(by amount: Int) {
        guard let current = settings.monitorLayer else { return }
        let (value, overflow) = current.addingReportingOverflow(amount)
        guard !overflow else { return }
        settings.monitorLayer = value
    }
}
