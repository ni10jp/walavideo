import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// A timeline layer dragged to another place. It stays inside the app, so dropping it elsewhere
/// does not hand the layer's identifier to another app as text.
struct TimelineLayerDrag: Transferable {
    let id: UUID

    static let contentType = UTType(exportedAs: "dev.walavideo.timeline-layer", conformingTo: .data)
    static let pasteboardType = NSPasteboard.PasteboardType(contentType.identifier)

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: contentType) { Data($0.id.uuidString.utf8) }
            .visibility(.ownProcess)
    }

    static func id(in pasteboard: NSPasteboard) -> UUID? {
        pasteboard.data(forType: pasteboardType)
            .flatMap { String(data: $0, encoding: .utf8) }
            .flatMap(UUID.init(uuidString:))
    }
}
