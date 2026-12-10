import Foundation

/// The tachie layers window of one object of one document.
struct TachieLayersTarget: Codable, Hashable {
    let documentID: UUID
    let objectID: UUID
}
