import AppKit
import UniformTypeIdentifiers

/// タイムラインの実AppKitコンテナが素材ドロップを処理するための読み取り処理。
/// 入力を覆う透明ビューは作らない。
@MainActor
enum MediaFileDropSupport {
    static let pasteboardTypes: [NSPasteboard.PasteboardType] = [.fileURL]

    private static let mediaContentTypes: [String] = [
        UTType.movie.identifier,
        UTType.video.identifier,
        UTType.image.identifier,
        UTType.audio.identifier,
        UTType.audiovisualContent.identifier,
        "dev.walavideo.psb",
    ]

    private static var mediaReadingOptions: [NSPasteboard.ReadingOptionKey: Any] {
        [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: mediaContentTypes,
        ]
    }

    static func operation(for sender: any NSDraggingInfo) -> NSDragOperation {
        let count = mediaFileCount(in: sender)
        guard count > 0 else { return [] }
        sender.numberOfValidItemsForDrop = count
        return .copy
    }

    static func mediaFileCount(in sender: any NSDraggingInfo) -> Int {
        readMediaURLs(from: sender).count
    }

    static func readMediaURLs(from sender: any NSDraggingInfo) -> [URL] {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: Self.mediaReadingOptions
        ) as? [URL] ?? []
        return urls.filter { EditorModel.mediaKind(for: $0) != nil }
    }
}

/// 素材ドロップを受けるビューの状態。ビューは `NSDraggingDestination` の各メッセージをここへ渡す。
@MainActor
final class MediaFileDropTarget {
    private var onTargetedChange: ((Bool) -> Void)?
    private var onDrop: (([URL]) -> Void)?
    private var isTargeted = false

    /// `onDrop` がなければ登録を外す。
    func configure(_ view: NSView, onTargetedChange: ((Bool) -> Void)?, onDrop: (([URL]) -> Void)?) {
        self.onTargetedChange = onTargetedChange
        self.onDrop = onDrop
        if onDrop == nil {
            view.unregisterDraggedTypes()
            clear()
        } else if view.registeredDraggedTypes.isEmpty {
            view.registerForDraggedTypes(MediaFileDropSupport.pasteboardTypes)
        }
    }

    @discardableResult
    func update(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let operation = MediaFileDropSupport.operation(for: sender)
        let targeted = !operation.isEmpty
        if isTargeted != targeted {
            isTargeted = targeted
            onTargetedChange?(targeted)
        }
        return operation
    }

    func prepare(_ sender: any NSDraggingInfo) -> Bool {
        MediaFileDropSupport.mediaFileCount(in: sender) > 0
    }

    func perform(_ sender: any NSDraggingInfo) -> Bool {
        let urls = MediaFileDropSupport.readMediaURLs(from: sender)
        clear()
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }

    func clear() {
        guard isTargeted else { return }
        isTargeted = false
        onTargetedChange?(false)
    }
}
