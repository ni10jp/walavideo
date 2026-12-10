import CoreServices
import Foundation
import WalavideoCore

/// Owns the stream for exactly the lifetime of an assigned folder.
final class MagicFolderObserver: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let changed: @Sendable () -> Void
    let url: URL
    private let scoped: Bool

    init(url: URL, changed: @escaping @Sendable () -> Void) throws {
        self.url = url
        self.changed = changed
        scoped = url.startAccessingSecurityScopedResource()
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        guard let stream = FSEventStreamCreate(nil, { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<MagicFolderObserver>.fromOpaque(info).takeUnretainedValue().changed()
        }, &context, [url.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        0.3, FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer))
        else { throw CocoaError(.fileReadUnknown) }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else { throw CocoaError(.fileReadUnknown) }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        if scoped { url.stopAccessingSecurityScopedResource() }
    }
}

/// Executing a file edit returns the edit that restores it; project undo uses that same inverse.
extension MagicFileEdit {
    func run() throws -> MagicFileEdit {
        let manager = FileManager.default
        switch self {
        case let .move(from, to):
            try manager.moveItem(at: from, to: to)
            return .move(to, from)
        case let .copy(from, to):
            try manager.copyItem(at: from, to: to)
            return .removeCopy(to, source: from)
        case let .removeCopy(url, source):
            try manager.removeItem(at: url)
            return .copy(source, url)
        case let .trash(url):
            var result: NSURL?
            try manager.trashItem(at: url, resultingItemURL: &result)
            guard let result else { throw CocoaError(.fileWriteUnknown) }
            return .restoreTrash(result as URL, url)
        case let .restoreTrash(from, to):
            try manager.moveItem(at: from, to: to)
            return .trash(to)
        }
    }

    static func perform(_ edits: [MagicFileEdit]) throws -> [MagicFileEdit] {
        let manager = FileManager.default
        var inverse: [MagicFileEdit] = []
        var rollback: [MagicFileEdit] = []
        var temporaryDirectories: [URL] = []
        var rollbackFailed = false
        defer {
            if !rollbackFailed {
                for directory in temporaryDirectories { try? manager.removeItem(at: directory) }
            }
        }
        do {
            for edit in edits {
                if case let .removeCopy(url, source) = edit {
                    // Keep the exact bytes until the batch succeeds. The original
                    // file may have changed since the copy was made.
                    let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                     appropriateFor: url, create: true)
                    temporaryDirectories.append(directory)
                    let staged = directory.appendingPathComponent(url.lastPathComponent)
                    try manager.moveItem(at: url, to: staged)
                    inverse.append(.copy(source, url))
                    rollback.append(.move(staged, url))
                } else {
                    let opposite = try edit.run()
                    inverse.append(opposite)
                    rollback.append(opposite)
                }
            }
            return Array(inverse.reversed())
        } catch {
            let operationError = error
            var rollbackErrors: [Error] = []
            for edit in rollback.reversed() {
                do { _ = try edit.run() }
                catch { rollbackErrors.append(error) }
            }
            if !rollbackErrors.isEmpty {
                rollbackFailed = true
                throw CocoaError(.fileWriteUnknown, userInfo: [NSMultipleUnderlyingErrorsKey: [operationError] + rollbackErrors])
            }
            throw operationError
        }
    }
}
