import AppKit
import PhotosUI
import QuickLook
import QuickLookThumbnailing
import SwiftUI
import WalavideoCore

struct WalavideoInsightAppearance {
    var background = AnyShapeStyle(Color.clear)
    var incoming = Color(nsColor: .controlBackgroundColor)
    var outgoing = Color(nsColor: .selectedContentBackgroundColor)
    var outgoingText = Color(nsColor: .alternateSelectedControlTextColor)
    var bubble = AnyShape(RoundedRectangle(cornerRadius: 18))
}

extension EnvironmentValues {
    @Entry var walavideoInsightAppearance = WalavideoInsightAppearance()
}

struct WalavideoInsightPane: View {
    static let minimumColumnWidth: CGFloat = 270
    static let idealColumnWidth: CGFloat = 340
    private static let transcriptInset: CGFloat = 16
    private static let composerInset: CGFloat = 7
    private static let composerHeight: CGFloat = 26
    fileprivate static let composerCornerRadius: CGFloat = composerHeight / 2
    private static let timestampSpace: CGFloat = 48
    private static let replyLinkWidth: CGFloat = 26
    private static let replyLinkInset: CGFloat = 12

    let model: EditorModel
    @Environment(\.walavideoInsightAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Namespace private var messageLinks
    @AccessibilityFocusState(for: .voiceOver) private var focusedMessageID: UUID?
    @State private var replyNavigation = ReplyNavigation()
    @State private var showsTimes = false
    @State private var hoveredMessage: UUID?
    @State private var scrollReveal: CGFloat = 0
    @State private var isImportingFiles = false
    @State private var isPickingPhotos = false
    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var previewAttachment: WalavideoInsightAttachment?
    @State private var reactionTarget: UUID?
    @State private var reactionRequest = UUID()
    @State private var activeTasks: [UUID: Task<Void, Never>] = [:]

    private var conversation: WalavideoInsightConversation { model.insight }

    var body: some View {
        transcript
        .background(appearance.background)
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .quickLookPreview(Binding(get: { previewAttachment?.url }, set: { url in
            if url == nil { previewAttachment = nil }
        }))
        .fileImporter(isPresented: $isImportingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) {
            switch $0 {
            case .success(let urls): attachFiles(urls)
            case .failure(let error): model.presentError(error)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            attachFiles(files)
            return true
        }
        .photosPicker(isPresented: $isPickingPhotos, selection: $photoSelection,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: photoSelection) { _, objects in
            guard !objects.isEmpty else { return }
            photoSelection = []
            perform {
                for object in objects {
                    if let attachment = try await object.loadTransferable(type: WalavideoInsightAttachment.self) {
                        try conversation.append(attachment)
                    }
                }
            }
        }
    }

    private func attachFiles(_ urls: [URL]) {
        perform {
            for url in urls {
                let attachment = try await Task.detached { try WalavideoInsightAttachment.copy(url) }.value
                try conversation.append(attachment)
            }
        }
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(conversation.messages) { message in
                        messageRow(message) { sourceID in
                            if voiceOverEnabled { replyNavigation.sourceID = sourceID }
                            withAnimation(reduceMotion ? nil : .default) {
                                scroll.scrollTo(sourceID, anchor: .center)
                            }
                            focusReplySourceIfVisible()
                        }
                        .id(message.id)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if conversation.isTypingReply {
                        typingIndicator.id("walavideo.insight.typing")
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, Self.transcriptInset)
                .padding(.vertical, 12)
                .animation(reduceMotion ? nil : .default, value: conversation.messages.last?.id)
            }
            .defaultScrollAnchor(.bottom)
            // A zero threshold can include rows outside the viewport.
            .onScrollTargetVisibilityChange(idType: UUID.self, threshold: .ulpOfOne) { ids in
                replyNavigation.visibleIDs = ids
                focusReplySourceIfVisible()
            }
            .onScrollPhaseChange { _, phase in
                replyNavigation.phase = phase
                if phase == .interacting { replyNavigation.sourceID = nil }
                focusReplySourceIfVisible()
            }
            .onChange(of: conversation.messages.last?.id) { _, id in
                if let id {
                    replyNavigation.sourceID = nil
                    withAnimation(reduceMotion ? nil : .default) {
                        scroll.scrollTo(id, anchor: .bottom)
                    }
                }
            }
            .onChange(of: conversation.isTypingReply) { _, isTyping in
                if isTyping { scroll.scrollTo("walavideo.insight.typing", anchor: .bottom) }
            }
            .onKeyPress(.escape) {
                guard showsTimes else { return .ignored }
                showsTimes = false
                return .handled
            }
            .background {
                WalavideoInsightTimeScroll { event in
                    if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                        withAnimation(reduceMotion ? nil : .default) { scrollReveal = 0 }
                    } else if scrollReveal > 0 || -event.scrollingDeltaX > abs(event.scrollingDeltaY) {
                        scrollReveal = max(0, min(Self.timestampSpace, scrollReveal - event.scrollingDeltaX))
                    }
                }
            }
            .clipped()
        }
    }

    private var composer: some View {
        @Bindable var conversation = conversation
        return VStack(alignment: .leading) {
            if conversation.isResponding {
                HStack {
                    ProgressView().controlSize(.small)
                    if let work = conversation.currentWork, !work.isEmpty {
                        Text(verbatim: work).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button {
                        cancelResponse()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(WStrings.cancel)
                    .help(WStrings.cancel)
                }
            }
            if let quoted = conversation.message(conversation.replyTo) {
                quote(quoted)
                    .frame(maxWidth: .infinity, alignment: quoted.isAssistant ? .leading : .trailing)
            }
            HStack(alignment: .bottom, spacing: 7) {
                WalavideoInsightAttachmentMenu(
                    openFiles: { isImportingFiles = true },
                    openPhotos: { isPickingPhotos = true }
                )
                .frame(width: Self.composerHeight, height: Self.composerHeight)
                VStack(alignment: .leading, spacing: 0) {
                    if !conversation.attachments.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: Self.composerInset) {
                                ForEach(conversation.attachments) { attachment in
                                    Button { previewAttachment = attachment } label: {
                                        WalavideoInsightAttachmentThumbnail(attachment: attachment)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(Text(verbatim: attachment.name))
                                    .overlay(alignment: .topTrailing) {
                                        Button(role: .destructive) {
                                            conversation.attachments.removeAll { $0.id == attachment.id }
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.callout)
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, Color.black.opacity(0.65))
                                        }
                                        .buttonStyle(.plain)
                                        .offset(x: 4, y: -4)
                                        .accessibilityLabel(WStrings.delete)
                                        .help(WStrings.delete)
                                    }
                                    .contextMenu {
                                        Button(WStrings.delete, role: .destructive) {
                                            conversation.attachments.removeAll { $0.id == attachment.id }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, Self.composerInset)
                            .padding(.vertical, Self.composerInset + 2)
                        }
                        .scrollIndicators(.never)
                        .frame(height: WalavideoInsightAttachmentThumbnail.size.height + 2 * (Self.composerInset + 2))
                    }
                    WalavideoInsightTokenField(
                        input: $conversation.draft, osozai: conversation.osozai,
                        submit: send, replyTo: conversation.replyTo,
                        cancelReply: { conversation.replyTo = nil }
                    )
                }
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: Self.composerCornerRadius))
                .glassEffect(.clear, in: RoundedRectangle(cornerRadius: Self.composerCornerRadius))
            }
        }
        .padding(.horizontal, Self.composerInset)
        .padding(.bottom, 9)
    }

    private func focusReplySourceIfVisible() {
        guard replyNavigation.phase == .idle,
              let id = replyNavigation.sourceID,
              replyNavigation.visibleIDs.contains(id) else { return }
        replyNavigation.sourceID = nil
        focusedMessageID = id
    }

    private func messageRow(_ message: WalavideoInsightMessage,
                            jump: @escaping (UUID) -> Void) -> some View {
        let reveal = showsTimes ? Self.timestampSpace : scrollReveal
        let showsActions = hoveredMessage == message.id
        return VStack(spacing: 8) {
            if let original = conversation.message(message.replyTo) {
                let linksAcross = original.isAssistant != message.isAssistant
                Button { jump(original.id) } label: { quote(original) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: messagePreviewText(original)))
                    .accessibilityLinkedGroup(id: original.id, in: messageLinks)
                    .accessibilitySortPriority(2)
                    .padding(message.isAssistant ? .leading : .trailing,
                             linksAcross ? Self.replyLinkWidth + 2 * Self.replyLinkInset : 0)
                    .frame(maxWidth: .infinity, alignment: original.isAssistant ? .leading : .trailing)
                    .overlay(alignment: message.isAssistant ? .leading : .trailing) {
                        if linksAcross {
                            WalavideoInsightReplyLink()
                                .stroke(.tertiary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .frame(width: Self.replyLinkWidth)
                                .scaleEffect(x: message.isAssistant ? 1 : -1)
                                .padding(.horizontal, Self.replyLinkInset)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
            }
            HStack(spacing: 6) {
                if !message.isAssistant { messageActions(message, visible: showsActions) }
                VStack(alignment: message.isAssistant ? .leading : .trailing, spacing: 6) {
                    if !message.attachments.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(message.attachments) { attachment in
                                Button { previewAttachment = attachment } label: {
                                    WalavideoInsightAttachmentThumbnail(attachment: attachment)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text(verbatim: attachment.name))
                                .help(attachment.name)
                            }
                        }
                    }
                    if !message.text.isEmpty || message.question != nil {
                        bubble(message)
                            .accessibilitySortPriority(1)
                    }
                }
                .overlay(alignment: message.isAssistant ? .topTrailing : .topLeading) {
                    if let reaction = message.reaction {
                        Text(verbatim: reaction)
                            .font(.caption)
                            .padding(4)
                            .background(.regularMaterial, in: .capsule)
                            .offset(x: message.isAssistant ? 5 : -5, y: -5)
                            .accessibilityLabel(WStrings.insightReaction)
                            .accessibilityValue(reaction)
                    }
                }
                if message.isAssistant { messageActions(message, visible: showsActions) }
            }
            .frame(maxWidth: .infinity, alignment: message.isAssistant ? .leading : .trailing)
        }
        .offset(x: -reveal)
        .onHover { hovering in
            if hovering { hoveredMessage = message.id }
            else if hoveredMessage == message.id { hoveredMessage = nil }
        }
        .overlay(alignment: .trailing) {
            if reveal > 0 {
                Text(message.date, format: .dateTime.hour().minute())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .offset(x: Self.timestampSpace - reveal)
                    .opacity(reveal / Self.timestampSpace)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel { _ in
            if message.isAssistant { Text(WStrings.walavideoInsight) }
            Text(verbatim: messagePreviewText(message))
        }
        .accessibilityValue(message.date.formatted(.dateTime.hour().minute()))
        .accessibilityAction(named: Text(WStrings.insightReply)) { toggleReply(to: message.id) }
        .accessibilityAction(named: Text(WStrings.insightReaction)) { requestReaction(to: message.id) }
        .accessibilityAction(named: Text(WStrings.insightShowTimes)) { showsTimes.toggle() }
        .accessibilityLinkedGroup(id: message.id, in: messageLinks)
        .accessibilityFocused($focusedMessageID, equals: message.id)
        .contextMenu {
            Toggle(WStrings.insightShowTimes, isOn: $showsTimes)
            Button(WStrings.insightReply) { toggleReply(to: message.id) }
            Button(WStrings.insightReaction) { requestReaction(to: message.id) }
        }
        .background {
            if reactionTarget == message.id {
                WalavideoInsightReactionInput { reaction in
                    reactionTarget = nil
                    if let reaction { conversation.setReaction(reaction, to: message.id) }
                }
                .id(reactionRequest)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
        }
    }

    private func toggleReply(to id: UUID) {
        conversation.replyTo = conversation.replyTo == id ? nil : id
    }

    private func requestReaction(to id: UUID) {
        reactionTarget = id
        reactionRequest = UUID()
    }

    private func messageActions(_ message: WalavideoInsightMessage, visible: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                toggleReply(to: message.id)
            } label: {
                Label(WStrings.insightReply, systemImage: "arrowshape.turn.up.left")
            }
            .accessibilityLabel(WStrings.insightReply)
            .accessibilityAddTraits(conversation.replyTo == message.id ? .isSelected : [])
            Button {
                requestReaction(to: message.id)
            } label: {
                Label(WStrings.insightReaction, systemImage: "face.smiling")
            }
            .accessibilityLabel(WStrings.insightReaction)
            .accessibilityValue(message.reaction ?? "")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .buttonSizing(.fitted)
        .fixedSize()
        .opacity(visible ? 1 : 0)
        .disabled(!visible)
        .allowsHitTesting(visible)
        .accessibilityHidden(!visible)
    }

    private var typingIndicator: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            HStack(spacing: 4) {
                ForEach(0..<3) { index in
                    let phase = context.date.timeIntervalSinceReferenceDate * 7 - Double(index) * 0.9
                    let rise = reduceMotion ? 0 : (1 + sin(phase)) / 2
                    Circle()
                        .fill(.secondary)
                        .frame(width: 5, height: 5)
                        .offset(y: -3 * rise)
                        .opacity(0.5 + 0.5 * rise)
                }
            }
        }
        .padding(10)
        .background(appearance.incoming, in: appearance.bubble)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    private func bubble(_ message: WalavideoInsightMessage) -> some View {
        VStack(alignment: .leading) {
            if !message.text.isEmpty { Text(verbatim: message.text).textSelection(.enabled) }
            if let question = message.question {
                let sent = conversation.answers(to: message.id)
                switch question.mode {
                case .exclusive:
                    Picker(message.text, selection: Binding<Int?>(
                        get: { sent.first },
                        set: { index in if let index { answer(index, to: message) } }
                    )) {
                        ForEach(question.answers.indices, id: \.self) { index in
                            Text(verbatim: question.answers[index]).tag(Optional(index))
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .disabled(!sent.isEmpty)
                case .multiple:
                    ForEach(question.answers.indices, id: \.self) { index in
                        Toggle(isOn: Binding(
                            get: { sent.contains(index) },
                            set: { selected in if selected { answer(index, to: message) } }
                        )) {
                            Text(verbatim: question.answers[index])
                        }
                        .toggleStyle(.checkbox)
                        .disabled(sent.contains(index))
                    }
                }
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .foregroundStyle(message.isAssistant ? Color.primary : appearance.outgoingText)
        .background {
            appearance.bubble.fill(message.isAssistant ? appearance.incoming : appearance.outgoing)
        }
    }

    private func quote(_ original: WalavideoInsightMessage) -> some View {
        Text(verbatim: messagePreviewText(original))
            .font(.caption)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(original.isAssistant ? Color.secondary : appearance.outgoing)
            .background {
                Capsule().strokeBorder(original.isAssistant ? Color.secondary : appearance.outgoing)
            }
    }

    private func messagePreviewText(_ message: WalavideoInsightMessage) -> String {
        message.text.isEmpty ? message.attachments.map(\.name).joined(separator: ", ") : message.text
    }

    private func send(_ input: [WalavideoInsightInput]) {
        perform { try await conversation.send(input, in: model) }
    }

    private func answer(_ index: Int, to message: WalavideoInsightMessage) {
        perform { try await conversation.answer(index, to: message, in: model) }
    }

    private func cancelResponse() {
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
        conversation.cancelResponding(in: model)
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        let id = UUID()
        activeTasks[id] = Task {
            defer { activeTasks[id] = nil }
            do { try await operation() }
            catch is CancellationError {}
            catch { model.presentError(error) }
        }
    }

    @MainActor
    private final class ReplyNavigation {
        var sourceID: UUID?
        var visibleIDs: [UUID] = []
        var phase: ScrollPhase = .idle
    }
}

private struct WalavideoInsightAttachmentThumbnail: View {
    static let size = CGSize(width: 56, height: 56)
    private static let cornerRadius: CGFloat = 10
    let attachment: WalavideoInsightAttachment
    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: CGImage?

    var body: some View {
        Group {
            if let thumbnail {
                Image(thumbnail, scale: displayScale, label: Text(verbatim: attachment.name))
                    .resizable()
                    .scaledToFill()
            } else {
                Image(nsImage: NSWorkspace.shared.icon(for: attachment.type))
                    .resizable()
                    .scaledToFit()
                    .padding(8)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: Self.cornerRadius))
        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .strokeBorder(.quaternary)
        )
        .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius))
        .task(id: displayScale) {
            let request = QLThumbnailGenerator.Request(fileAt: attachment.url, size: Self.size,
                scale: displayScale, representationTypes: .all)
            thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
        }
    }
}

private struct WalavideoInsightReplyLink: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY + 3))
            path.addQuadCurve(to: CGPoint(x: rect.minX + 1, y: rect.midY + 3),
                              control: CGPoint(x: rect.minX + 1, y: rect.minY + 3))
            path.addLine(to: CGPoint(x: rect.minX + 1, y: rect.maxY))
        }
    }
}

private struct WalavideoInsightAttachmentMenu: NSViewRepresentable {
    let openFiles: () -> Void
    let openPhotos: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.bezelStyle = .glass
        button.borderShape = .circle
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel(WStrings.insightAddAttachment)
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow

        let menu = NSMenu()
        let display = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        display.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        menu.addItem(display)
        let files = menu.addItem(withTitle: WStrings.file, action: #selector(Coordinator.files), keyEquivalent: "")
        files.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: nil)
        files.preferredImageVisibility = .visible
        files.target = context.coordinator
        let photos = menu.addItem(withTitle: WStrings.insightPhoto, action: #selector(Coordinator.photos), keyEquivalent: "")
        photos.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: nil)
        photos.preferredImageVisibility = .visible
        photos.target = context.coordinator
        button.menu = menu
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: WalavideoInsightAttachmentMenu

        init(_ parent: WalavideoInsightAttachmentMenu) { self.parent = parent }

        @objc func files() { parent.openFiles() }
        @objc func photos() { parent.openPhotos() }
    }
}

/// The system Character Viewer inserts into the current AppKit text input client.
struct WalavideoInsightReactionInput: NSViewRepresentable {
    let receive: (String?) -> Void

    func makeNSView(context: Context) -> Receiver {
        let view = Receiver()
        view.drawsBackground = false
        view.receive = receive
        return view
    }

    func updateNSView(_ view: Receiver, context: Context) {}

    static func dismantleNSView(_ view: Receiver, coordinator: ()) {
        view.restoreFocus()
    }

    final class Receiver: NSTextView {
        var receive: ((String?) -> Void)?
        private weak var previousResponder: NSResponder?
        private var closeObserver: NSObjectProtocol?

        // Character Viewer needs a focused input client. This view has no text editing UI.
        override var shouldDrawInsertionPoint: Bool { false }
        override func resetCursorRects() {}

        isolated deinit {
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
                self.closeObserver = nil
            }
            if newWindow == nil, receive != nil {
                finish(nil)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.finish(nil) }
            }
            Task { @MainActor [weak self] in
                guard let self, self.window === window else { return }
                let current = window.firstResponder
                if let editor = current as? NSTextView, editor.isFieldEditor {
                    previousResponder = editor.delegate as? NSResponder ?? current
                } else {
                    previousResponder = current
                }
                guard window.makeFirstResponder(self) else {
                    finish(nil)
                    return
                }
                NSApp.orderFrontCharacterPalette(nil)
            }
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned, receive != nil {
                Task { @MainActor [weak self] in self?.finish(nil) }
            }
            return resigned
        }

        override func cancelOperation(_ sender: Any?) {
            finish(nil)
        }

        override func insertText(_ insertString: Any, replacementRange: NSRange) {
            let text = (insertString as? NSAttributedString)?.string ?? insertString as? String
            guard let text, text.count == 1, let base = text.unicodeScalars.first,
                  base.properties.isEmoji else { return }
            let presentation = text.unicodeScalars.dropFirst().first
            if presentation == "\u{FE0F}" || (presentation != "\u{FE0E}" && base.properties.isEmojiPresentation) {
                finish(text)
            }
        }

        override func keyDown(with event: NSEvent) {
            // Once the picker is dismissed, the next key belongs to the previous input.
            let window = window
            finish(nil)
            if event.keyCode != 53, window?.firstResponder !== self { window?.sendEvent(event) }
        }

        func restoreFocus() {
            if window?.firstResponder === self { window?.makeFirstResponder(previousResponder) }
        }

        private func finish(_ reaction: String?) {
            let receive = receive
            self.receive = nil
            restoreFocus()
            receive?(reaction)
        }
    }
}

struct WalavideoInsightTokenField: NSViewRepresentable {
    @Binding var input: [WalavideoInsightInput]
    let osozai: [WalavideoInsightOsozai]
    let submit: ([WalavideoInsightInput]) -> Void
    var replyTo: UUID? = nil
    var cancelReply: () -> Void = {}

    func makeNSView(context: Context) -> NSTokenField { context.coordinator.makeField() }

    func updateNSView(_ field: NSTokenField, context: Context) {
        let shouldFocus = replyTo != nil && replyTo != context.coordinator.parent.replyTo
        context.coordinator.parent = self
        context.coordinator.applyInput(to: field)
        if shouldFocus { field.window?.makeFirstResponder(field) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: NSTokenField, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let inset = WalavideoInsightComposerField.horizontalInset
        let textWidth = max(0, width - 2 * inset)
        let size = field.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude))
        let editor = field.currentEditor() as? NSTextView
        let lineHeight = editor?.textContainer.flatMap { editor?.layoutManager?.usedRect(for: $0).height } ?? 0
        return CGSize(width: width, height: max(2 * WalavideoInsightPane.composerCornerRadius,
                                                size.height, lineHeight + 6))
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, NSTokenFieldDelegate {
        private struct Completion {
            let prefix: String
            let osozai: WalavideoInsightOsozai
        }

        var parent: WalavideoInsightTokenField
        private var lastInput: [WalavideoInsightInput]?
        private var endedInput: [WalavideoInsightInput]?

        init(parent: WalavideoInsightTokenField) { self.parent = parent }

        func makeField() -> NSTokenField {
            let field = WalavideoInsightComposerField()
            field.cell = WalavideoInsightComposerCell(textCell: "")
            field.submit = { [weak self, weak field] in
                guard let self, let field else { return }
                let input = readInput(from: field, editor: field.currentEditor() as? NSTextView)
                record(input, field: field)
                parent.submit(input)
            }
            field.isEditable = true
            field.isSelectable = true
            field.delegate = self
            field.tokenizingCharacterSet = []
            field.completionDelay = 0.25
            field.isBezeled = false
            field.drawsBackground = false
            field.font = .preferredFont(forTextStyle: .body, options: [:])
            field.cell?.wraps = true
            field.cell?.isScrollable = false
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setAccessibilityLabel(WStrings.insightInput)
            applyInput(to: field)
            return field
        }

        func applyInput(to field: NSTokenField) {
            guard parent.input != lastInput else { return }
            lastInput = parent.input
            field.objectValue = parent.input.map { part -> Any in
                switch part {
                case .text(let text): text
                case .osozai(let osozai): osozai
                }
            }
        }

        func control(_ control: NSControl, textShouldEndEditing editor: NSText) -> Bool {
            if let field = control as? NSTokenField, let editor = editor as? NSTextView {
                endedInput = readInput(from: field, editor: editor)
            }
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTokenField, let editor = field.currentEditor() as? NSTextView,
                  !editor.hasMarkedText() else { return }
            record(readInput(from: field, editor: editor), field: field)
            field.invalidateIntrinsicContentSize()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTokenField else { return }
            // AppKit shares this editor. Read the value from before the next field takes ownership.
            let input = endedInput ?? readInput(from: field, editor: nil)
            endedInput = nil
            record(input, field: field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)),
               parent.replyTo != nil, !textView.hasMarkedText() {
                parent.cancelReply()
                return true
            }
            guard !textView.hasMarkedText(), let field = control as? NSTokenField,
                  let event = NSApp.currentEvent, event.type == .keyDown,
                  event.charactersIgnoringModifiers == "\r" else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            switch modifiers {
            case .command:
                let input = readInput(from: field, editor: textView)
                record(input, field: field)
                parent.submit(input)
            case .shift where commandSelector == #selector(NSResponder.insertNewline(_:)):
                textView.insertNewlineIgnoringFieldEditor(nil)
            default:
                return false
            }
            return true
        }

        private func readInput(from field: NSTokenField, editor: NSTextView?) -> [WalavideoInsightInput] {
            let objects: [Any]
            if let editor, !editor.string.contains("\u{FFFC}") {
                objects = editor.string.isEmpty ? [] : [editor.string]
            } else {
                objects = field.objectValue as? [Any] ?? []
            }
            return objects.flatMap { object -> [WalavideoInsightInput] in
                if let completion = object as? Completion {
                    return completion.prefix.isEmpty ? [.osozai(completion.osozai)]
                        : [.text(completion.prefix), .osozai(completion.osozai)]
                }
                if let osozai = object as? WalavideoInsightOsozai { return [.osozai(osozai)] }
                if let text = object as? String, !text.isEmpty { return [.text(text)] }
                return []
            }
        }

        private func record(_ input: [WalavideoInsightInput], field: NSTokenField) {
            let objects = field.objectValue as? [Any] ?? []
            lastInput = objects.contains { $0 is Completion } ? nil : input
            parent.input = input
            if field.currentEditor() == nil, !input.isEmpty {
                // A token field can end editing before it has turned the final prose into an object.
                // Keep the committed cell value aligned with the draft before editing resumes.
                lastInput = nil
                applyInput(to: field)
            }
        }

        private func mention(in text: String) -> (prefix: String, query: String)? {
            guard let at = text.lastIndex(of: "@") else { return nil }
            if at != text.startIndex {
                let previous = text[text.index(before: at)]
                // Keep the @ in an ordinary email address as prose.
                if previous.isASCII && (previous.isLetter || previous.isNumber || ".+_-".contains(previous)) {
                    return nil
                }
            }
            return (String(text[..<at]), String(text[text.index(after: at)...]))
        }

        func tokenField(_ tokenField: NSTokenField, completionsForSubstring substring: String,
                        indexOfToken tokenIndex: Int, indexOfSelectedItem selectedIndex: UnsafeMutablePointer<Int>?) -> [Any]? {
            guard let mention = mention(in: substring) else { return nil }
            selectedIndex?.pointee = -1
            return parent.osozai.filter {
                mention.query.isEmpty || $0.name.localizedCaseInsensitiveContains(mention.query)
            }.map { mention.prefix + "@\($0.name)" }
        }

        func tokenField(_ tokenField: NSTokenField, representedObjectForEditing editingString: String) -> Any? {
            guard let mention = mention(in: editingString),
                  let osozai = parent.osozai.first(where: { $0.name == mention.query }) else { return editingString }
            return Completion(prefix: mention.prefix, osozai: osozai)
        }

        func tokenField(_ tokenField: NSTokenField, shouldAdd tokens: [Any], at index: Int) -> [Any] {
            tokens.flatMap { token -> [Any] in
                guard let completion = token as? Completion else { return [token] }
                return completion.prefix.isEmpty ? [completion.osozai] : [completion.prefix, completion.osozai]
            }
        }

        func tokenField(_ tokenField: NSTokenField, displayStringForRepresentedObject object: Any) -> String? {
            (object as? WalavideoInsightOsozai)?.name
        }

        func tokenField(_ tokenField: NSTokenField, editingStringForRepresentedObject object: Any) -> String? {
            (object as? WalavideoInsightOsozai).map { "@\($0.name)" }
        }

        func tokenField(_ tokenField: NSTokenField, styleForRepresentedObject object: Any) -> NSTokenField.TokenStyle {
            object is String ? .none : .rounded
        }
    }
}

private final class WalavideoInsightComposerField: NSTokenField {
    static let horizontalInset: CGFloat = 10
    var submit: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.charactersIgnoringModifiers == "\r",
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           let editor = currentEditor() as? NSTextView, !editor.hasMarkedText() {
            submit?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func drawFocusRingMask() {
        let radius = WalavideoInsightPane.composerCornerRadius
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }
}

private final class WalavideoInsightComposerCell: NSTokenFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        super.drawingRect(forBounds: rect.insetBy(dx: WalavideoInsightComposerField.horizontalInset, dy: 3))
    }
}

private struct WalavideoInsightTimeScroll: NSViewRepresentable {
    let observe: (NSEvent) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak view, weak coordinator] event in
            guard let view, let window = view.window, event.window === window,
                  event.hasPreciseScrollingDeltas, !event.phase.isEmpty else { return event }
            if event.phase.contains(.began) {
                coordinator?.tracksScroll = view.bounds.contains(view.convert(event.locationInWindow, from: nil))
            }
            guard coordinator?.tracksScroll == true else { return event }
            coordinator?.observe?(event)
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                coordinator?.tracksScroll = false
            }
            return event
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { context.coordinator.observe = observe }
    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    @MainActor
    final class Coordinator {
        var monitor: Any?
        var observe: ((NSEvent) -> Void)?
        var tracksScroll = false
    }
}
