import Foundation
import UniformTypeIdentifiers
import WalavideoCore

/// `.wvi`（外部参照）と `.wvix`（素材同梱）を扱うプロジェクト永続化。
enum ProjectFileStore {
    enum Format: String {
        case externalProject
        case bundledProject

        var fileExtension: String {
            switch self {
            case .externalProject: "wvi"
            case .bundledProject: "wvix"
            }
        }

        var contentType: UTType {
            switch self {
            case .externalProject: .walavideoProject
            case .bundledProject: .walavideoBundledProject
            }
        }

        /// The format a save asked for. The document system names it by content type, not by extension.
        init(contentType: UTType) {
            self = contentType.conforms(to: Format.bundledProject.contentType) ? .bundledProject : .externalProject
        }

        static func detect(url: URL) throws -> Self {
            switch url.pathExtension.lowercased() {
            case "wvi": .externalProject
            case "wvix": .bundledProject
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }

    struct LoadedProject: Sendable {
        let project: Project
        // Embedded media remain available while this document uses the extraction.
        let bundledMediaURLs: [UUID: URL]
        let extractedMedia: ExtractedMedia?

        fileprivate init(project: Project, bundledMediaURLs: [UUID: URL], extractedMedia: ExtractedMedia? = nil) {
            self.project = project
            self.bundledMediaURLs = bundledMediaURLs
            self.extractedMedia = extractedMedia
        }
    }

    final class ExtractedMedia: Sendable {
        let directory: URL

        init() throws {
            directory = URL.temporaryDirectory.appending(path: "walavideo-project-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        /// External documents and the clipboard need stable references after this document closes.
        func persistentURL(for url: URL) throws -> URL {
            let owner = url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
            guard owner.path == directory.standardizedFileURL.path else { return url }
            let manager = FileManager.default
            let folder = URL.applicationSupportDirectory
                .appending(path: "walavideo/embedded-media/\(directory.lastPathComponent)", directoryHint: .isDirectory)
            let target = folder.appending(path: url.lastPathComponent)
            if !manager.fileExists(atPath: target.path) {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                try manager.copyItem(at: url, to: target)
            }
            return target
        }
    }

    /// What a save writes: the project as it is stored, and for a bundled project where each
    /// media file is now. The main actor builds it; the writer runs in the background.
    struct Snapshot: Sendable {
        let project: Project
        let mediaURLs: [UUID: URL]
        var extractedMedia: ExtractedMedia? = nil
    }

    private struct Document: Codable {
        var project: Project
        var bundledMedia: [BundledMedia]
    }

    private struct BundledMedia: Codable {
        let token: UUID
        let filename: String
    }

    static let manifestFilename = "Project.plist"
    private static let mediaDirectoryName = "Media"

    static func load(from url: URL) throws -> LoadedProject {
        try load(from: url, as: Format.detect(url: url))
    }

    static func load(from url: URL, as format: Format) throws -> LoadedProject {
        switch format {
        case .externalProject:
            return LoadedProject(
                project: try WalavideoFilePropertyList.read(Project.self, from: url),
                bundledMediaURLs: [:]
            )

        case .bundledProject:
            let document = try WalavideoFilePropertyList.decode(
                Document.self, from: WalavideoZIP.read(manifestFilename, from: url))
            let extracted = try ExtractedMedia()
            var mediaURLs: [UUID: URL] = [:]
            for entry in document.bundledMedia {
                guard !entry.filename.contains("/"), !entry.filename.contains("\\"),
                      entry.filename == URL(fileURLWithPath: entry.filename).lastPathComponent,
                      entry.filename == entry.token.uuidString || entry.filename.hasPrefix(entry.token.uuidString + "."),
                      mediaURLs[entry.token] == nil else { throw CocoaError(.fileReadCorruptFile) }
                let mediaURL = extracted.directory
                    .appendingPathComponent(mediaDirectoryName, isDirectory: true)
                    .appendingPathComponent(entry.filename)
                mediaURLs[entry.token] = mediaURL
            }
            if !mediaURLs.isEmpty {
                try WalavideoZIP.extract(["Media/*"], from: url, into: extracted.directory)
                let folder = extracted.directory.appending(path: mediaDirectoryName)
                let directoryValues = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard directoryValues.isDirectory == true, directoryValues.isSymbolicLink != true
                else { throw CocoaError(.fileReadCorruptFile) }
                for url in mediaURLs.values {
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true
                    else { throw CocoaError(.fileReadCorruptFile) }
                }
            }
            return LoadedProject(
                project: document.project,
                bundledMediaURLs: mediaURLs,
                extractedMedia: extracted
            )
        }
    }

    @concurrent
    static func read(from url: URL) async throws -> LoadedProject {
        try Task.checkCancellation()
        return try load(from: url)
    }

    static func snapshot(
        project: Project,
        as format: Format,
        extractedMedia: ExtractedMedia? = nil,
        resolveMediaURL: (MediaRef) -> URL?
    ) throws -> Snapshot {
        var project = project
        TextContextualBreakAnalyzer.refresh(&project)
        project.reconcileAssertionGraph()
        let mediaURLs = try resolveMediaURLs(in: project, resolveMediaURL: resolveMediaURL)
        switch format {
        case .externalProject:
            try refreshBookmarks(in: &project, mediaURLs: mediaURLs, extractedMedia: extractedMedia)

        case .bundledProject:
            clearBookmarks(in: &project)
        }
        return Snapshot(project: project, mediaURLs: mediaURLs, extractedMedia: extractedMedia)
    }

    /// Commit the complete project file after all of its entries have been written.
    static func write(_ snapshot: Snapshot, as format: Format, to destination: URL) throws {
        switch format {
        case .externalProject:
            try externalData(snapshot).write(to: destination, options: .atomic)

        case .bundledProject:
            try WalavideoZIP.withTemporaryDirectory { staging in
                let manager = FileManager.default
                let mediaDirectory = staging.appending(path: mediaDirectoryName, directoryHint: .isDirectory)
                try manager.createDirectory(at: mediaDirectory, withIntermediateDirectories: false)
                var entries: [BundledMedia] = []
                for (token, sourceURL) in snapshot.mediaURLs {
                    try Task.checkCancellation()
                    let ext = sourceURL.pathExtension
                    let filename = ext.isEmpty ? token.uuidString : "\(token.uuidString).\(ext)"
                    let material = sourceURL.resolvingSymlinksInPath()
                    guard try material.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                    else { throw CocoaError(.fileReadCorruptFile) }
                    try manager.copyItem(at: material, to: mediaDirectory.appending(path: filename))
                    entries.append(BundledMedia(token: token, filename: filename))
                }
                try WalavideoFilePropertyList.encode(Document(
                    project: snapshot.project, bundledMedia: entries.sorted { $0.filename < $1.filename }
                )).write(to: staging.appending(path: manifestFilename))
                try WalavideoZIP.write(contentsOf: staging, to: destination, compresses: false)
            }
        }
    }

    static func externalData(_ snapshot: Snapshot) throws -> Data {
        try WalavideoFilePropertyList.encode(snapshot.project)
    }

    private static func resolveMediaURLs(
        in project: Project, resolveMediaURL: (MediaRef) -> URL?
    ) throws -> [UUID: URL] {
        var urls: [UUID: URL] = [:]
        func resolve(_ references: [MediaRef]) throws {
            for media in references where urls[media.token] == nil {
                guard let url = resolveMediaURL(media) else { throw CocoaError(.fileReadNoSuchFile) }
                urls[media.token] = url
            }
        }
        for space in project.spaces {
            for layer in space.timeline.layers {
                for object in layer.objects {
                    try resolve(object.mediaReferences)
                }
            }
        }
        for space in project.spaces {
            try resolve(space.mediaReferences)
        }
        return urls
    }

    private static func refreshBookmarks(
        in project: inout Project,
        mediaURLs: [UUID: URL],
        extractedMedia: ExtractedMedia?
    ) throws {
        guard !mediaURLs.isEmpty else { return }
        var bookmarks: [UUID: Data] = [:]
        try mutateAllMedia(in: &project) { media in
            if let bookmark = bookmarks[media.token] {
                media.bookmark = bookmark
                return
            }
            guard let url = mediaURLs[media.token] else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            let persistent = try extractedMedia?.persistentURL(for: url) ?? url
            let bookmark = try persistent.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            media.bookmark = bookmark
            bookmarks[media.token] = bookmark
        }
    }

    private static func clearBookmarks(in project: inout Project) {
        mutateAllMedia(in: &project) { $0.bookmark = nil }
    }

    private static func mutateAllMedia(
        in project: inout Project,
        _ body: (inout MediaRef) throws -> Void
    ) rethrows {
        // Reconcile graph connections after the complete snapshot mutation.
        var spaces = project.spaces
        for spaceIndex in spaces.indices {
            try spaces[spaceIndex].mutateMediaReferences(body)
            for layerIndex in spaces[spaceIndex].timeline.layers.indices {
                for objectIndex in spaces[spaceIndex].timeline.layers[layerIndex].objects.indices {
                    try spaces[spaceIndex].timeline.layers[layerIndex].objects[objectIndex].mutateMediaReferences(body)
                }
            }
        }
        project.spaces = spaces
    }

}

extension UTType {
    static let walavideoProject = UTType(exportedAs: "dev.walavideo.wvi", conformingTo: .data)
    static let walavideoBundledProject = UTType(exportedAs: "dev.walavideo.wvix-zip", conformingTo: .zip)
    static let walavideoOsozaiArchive = UTType(exportedAs: "dev.walavideo.wai-zip", conformingTo: .zip)
}
