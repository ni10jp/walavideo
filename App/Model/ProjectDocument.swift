import SwiftUI

/// Reads a `.wvi` or `.wvix` in the background. The main actor applies the result to the model.
struct ProjectDocumentReader: DocumentReader {
    let format: ProjectFileStore.Format

    @concurrent
    func read(from source: URL, progress: consuming Subprogress) async throws -> sending ProjectFileStore.LoadedProject {
        let readProgress = progress.start(totalCount: 1)
        try Task.checkCancellation()
        let snapshot = try ProjectFileStore.load(from: source, as: format)
        readProgress.complete(count: 1)
        return snapshot
    }
}

/// Writes the snapshot the model took, in the format the save asked for.
struct ProjectDocumentWriter: DocumentWriter {
    let format: ProjectFileStore.Format
    let singleFileWriter: FileWrapperDocumentWriter<ProjectFileStore.Snapshot>

    init(configuration: sending DocumentWriteConfiguration) {
        format = ProjectFileStore.Format(contentType: configuration.contentType)
        singleFileWriter = FileWrapperDocumentWriter(configuration) { snapshot, _ in
            FileWrapper(regularFileWithContents: try ProjectFileStore.externalData(snapshot))
        }
    }

    @concurrent
    func write(snapshot: sending ProjectFileStore.Snapshot, to destination: URL,
               previous: sending ProjectFileStore.Snapshot?, progress: consuming Subprogress) async throws {
        switch format {
        case .externalProject:
            try await singleFileWriter.write(snapshot: snapshot, to: destination, previous: previous, progress: progress)
        case .bundledProject:
            try ProjectFileStore.write(snapshot, as: format, to: destination)
        }
    }
}
