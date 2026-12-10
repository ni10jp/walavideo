import SwiftUI
import WalavideoCore

/// Shown before anything goes to another company's model (App Store Review Guideline 5.1.2(i)):
/// where it goes and every piece of text that is sent. Insight and every AI operation use it.
struct WalavideoExternalSendingSheet: View {
    let sending: WalavideoExternalSending
    let answer: (Bool, Bool) -> Void
    /// Kept until the person continues; cancelling leaves the setting as it was.
    @State private var skipsConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(WStrings.externalSendingTitle).font(.headline)
            Text(WStrings.externalSendingMessage(sending.provider.companyName))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array([sending.prompt, sending.instructions].enumerated()), id: \.offset) { _, content in
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: "•")
                            Text(verbatim: content).textSelection(.enabled)
                        }
                    }
                    ForEach(Array(sending.images.enumerated()), id: \.offset) { _, image in
                        Image(image, scale: 1, label: Text(WStrings.image))
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 100)
                            .accessibilityLabel(WStrings.image)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
            if !sending.requiresConfirmation {
                Toggle(WStrings.doNotShowAgain, isOn: $skipsConfirmation)
                    .toggleStyle(.checkbox)
            }
            HStack {
                Spacer()
                Button(WStrings.cancel, role: .cancel) { answer(false, false) }
                    .keyboardShortcut(.cancelAction)
                Button(WStrings.continueAction) {
                    answer(true, skipsConfirmation)
                }
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
    }
}

extension View {
    /// Shows the model's pending send in place of this view, which stays in the layout so that the
    /// sheet that asked keeps its size and state: one sheet at a time (HIG Sheets).
    func walavideoExternalSendingConfirmation(_ model: EditorModel) -> some View {
        ZStack {
            self
                .opacity(model.pendingExternalSending == nil ? 1 : 0)
                .disabled(model.pendingExternalSending != nil)
                .accessibilityHidden(model.pendingExternalSending != nil)
            if let sending = model.pendingExternalSending {
                WalavideoExternalSendingSheet(sending: sending) { allowed, skipsConfirmation in
                    model.answerExternalSending(sending.id, allowed: allowed, skipsConfirmation: skipsConfirmation)
                }
                .id(sending.id)
                    .id(sending.id)
            }
        }
    }
}
