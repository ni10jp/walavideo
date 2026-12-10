import AVFoundation
import AppKit
import AppleArchive
import Foundation
import System
import WalavideoCore
import UniformTypeIdentifiers

/// The Stable Audio 3 models the app runs. Chosen at each output; not saved in the project.
enum SoundEffectModel: String, CaseIterable, Sendable {
    case small, medium

    /// Downloaded model assets, shared by all projects.
    static var root: URL {
        URL.applicationSupportDirectory.appending(path: "walavideo/sound-effect-models")
    }

    /// The text encoder and tokenizer both models use.
    static var textDirectory: URL { root.appending(path: "t5gemma") }

    var directory: URL { Self.root.appending(path: rawValue) }

    var displayName: String {
        switch self {
        case .small: WStrings.soundEffectModelSmall
        case .medium: WStrings.soundEffectModelMedium
        }
    }

    var isDownloaded: Bool {
        FileManager.default.fileExists(atPath: directory.path)
            && FileManager.default.fileExists(atPath: Self.textDirectory.path)
    }
}

/// Downloads and removes the model assets from the app settings. Each archive is one model folder.
@MainActor @Observable
final class SoundEffectModelStore {
    static let shared = SoundEffectModelStore()

    struct Consent: Identifiable {
        let model: SoundEffectModel
        let distribution: SoundEffectDistribution
        var id: SoundEffectModel { model }
    }

    var pendingConsent: Consent?
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private(set) var progress: [SoundEffectModel: Double] = [:]
    /// Bumped when a model is installed or removed, so views reread `isDownloaded`.
    private(set) var revision = 0
    @ObservationIgnored private var tasks: [SoundEffectModel: Task<Void, Never>] = [:]

    func download(_ model: SoundEffectModel) {
        guard tasks[model] == nil else { return }
        do {
            let distribution = try SoundEffectDistribution.load()
            if defaults.string(forKey: SoundEffectDistribution.consentKey) != distribution.termsRevision {
                pendingConsent = Consent(model: model, distribution: distribution)
                return
            }
            startDownload(model, distribution: distribution)
        } catch { NSApp.presentError(error) }
    }

    func acceptTerms(_ consent: Consent) {
        defaults.set(consent.distribution.termsRevision, forKey: SoundEffectDistribution.consentKey)
        pendingConsent = nil
        startDownload(consent.model, distribution: consent.distribution)
    }

    private func startDownload(_ model: SoundEffectModel, distribution: SoundEffectDistribution) {
        guard tasks[model] == nil else { return }
        progress[model] = 0
        tasks[model] = Task {
            do {
                guard let source = Bundle.main.object(forInfoDictionaryKey: "WalavideoModelDistributionURL") as? String,
                      let endpoint = URL(string: source) else { throw URLError(.badURL) }
                let client = try SoundEffectDownloadClient(endpoint: endpoint, distribution: distribution)
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpShouldSetCookies = false
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }
                var folders = [(name: model.rawValue, directory: model.directory)]
                if !FileManager.default.fileExists(atPath: SoundEffectModel.textDirectory.path) {
                    folders.insert(("t5gemma", SoundEffectModel.textDirectory), at: 0)
                }
                for (index, folder) in folders.enumerated() {
                    let manifest = try distribution.archive(named: "\(folder.name).aar")
                    let url = try await client.downloadURL(for: manifest,
                        consentedRevision: defaults.string(forKey: SoundEffectDistribution.consentKey), session: session)
                    let archive = try await fetch(url, using: session) { fraction in
                        guard self.tasks[model] != nil else { return }
                        self.progress[model] = (Double(index) + fraction) / Double(folders.count)
                    }
                    let installation = Task.detached {
                        defer { try? FileManager.default.removeItem(at: archive) }
                        try manifest.verify(archive)
                        try Task.checkCancellation()
                        try Self.install(archive, at: folder.directory)
                    }
                    try await withTaskCancellationHandler {
                        try await installation.value
                    } onCancel: { installation.cancel() }
                }
            } catch is CancellationError {
            } catch let error as URLError where error.code == .cancelled {
            } catch {
                NSApp.presentError(error)
            }
            progress[model] = nil
            tasks[model] = nil
            revision += 1
        }
    }

    func cancel(_ model: SoundEffectModel) {
        tasks[model]?.cancel()
    }

    /// The shared text encoder goes with the last model.
    func delete(_ model: SoundEffectModel) {
        do {
            try FileManager.default.removeItem(at: model.directory)
            if !SoundEffectModel.allCases.contains(where: { FileManager.default.fileExists(atPath: $0.directory.path) }) {
                try FileManager.default.removeItem(at: SoundEffectModel.textDirectory)
            }
        } catch {
            NSApp.presentError(error)
        }
        revision += 1
    }

    private func fetch(_ url: URL, using session: URLSession, progress report: @escaping @MainActor (Double) -> Void) async throws -> URL {
        let observer = DownloadProgressObserver { fraction in Task { @MainActor in report(fraction) } }
        let (download, response) = try await session.download(from: url, delegate: observer)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let file = FileManager.default.temporaryDirectory.appending(path: "walavideo-sfx-\(UUID().uuidString).aar")
        try FileManager.default.moveItem(at: download, to: file)
        return file
    }

    /// Extracts next to the destination, then moves it into place so a partial folder never counts as installed.
    nonisolated private static func install(_ archive: URL, at destination: URL) throws {
        let staging = destination.deletingLastPathComponent().appending(path: ".walavideo-sfx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        guard let file = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .readOnly, options: [],
                                                      permissions: FilePermissions(rawValue: 0o644)),
              let decompress = ArchiveByteStream.decompressionStream(readingFrom: file),
              let decode = ArchiveStream.decodeStream(readingFrom: decompress),
              let extract = ArchiveStream.extractStream(extractingTo: FilePath(staging.path))
        else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: archive.path]) }
        defer {
            try? extract.close()
            try? decode.close()
            try? decompress.close()
            try? file.close()
        }
        _ = try ArchiveStream.process(readingFrom: decode, writingTo: extract)
        try extract.close()
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        } else {
            try FileManager.default.moveItem(at: staging, to: destination)
        }
    }
}

/// One file in the project's AI sound effect folder. The folder's files are the output list.
struct SoundEffectTake: Identifiable, Sendable {
    let url: URL
    let createdAt: Date
    let sampleCount: Int
    let sampleRate: Int
    var id: URL { url }

    static func list(in directory: URL) throws -> [SoundEffectTake] {
        try FileManager.default.contentsOfDirectory(at: directory,
                                                    includingPropertiesForKeys: [.creationDateKey, .contentTypeKey],
                                                    options: .skipsHiddenFiles)
            .compactMap { url in
                guard let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentTypeKey]),
                      let type = values.contentType, type.conforms(to: .audio),
                      let createdAt = values.creationDate,
                      let file = try? AVAudioFile(forReading: url) else { return nil }
                return SoundEffectTake(url: url, createdAt: createdAt, sampleCount: Int(file.length),
                                       sampleRate: Int(file.fileFormat.sampleRate))
            }
            .sorted { $0.createdAt < $1.createdAt }
    }
}

/// Reports the download task's own Foundation progress.
private final class DownloadProgressObserver: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(report: @escaping @Sendable (Double) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [report] progress, _ in
            report(progress.fractionCompleted)
        }
    }
}

/// File names for AI sound effect output.
enum SoundEffectLanguage {
    static func outputName(prompt: String, seconds: Double) -> String {
        "\(fileNameSafe(prompt))_\(secondsText(seconds))s"
    }

    /// `{source name}_to{seconds}s`.
    static func fittedName(source: URL, seconds: Double) -> String {
        "\(source.deletingPathExtension().lastPathComponent)_to\(secondsText(seconds))s"
    }

    /// Up to two decimals without trailing zeros: 5, 2.5, 1.03.
    static func secondsText(_ seconds: Double) -> String {
        seconds.formatted(.number.precision(.fractionLength(0...2)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
    }

    private static func fileNameSafe(_ text: String) -> String {
        text.components(separatedBy: CharacterSet(charactersIn: "/:\n\r")).joined(separator: "-")
    }

    /// Finder's rule for a name already in the folder: "name 2", "name 3", ...
    static func availableURL(named name: String, extension pathExtension: String, in directory: URL) -> URL {
        var url = directory.appending(path: name).appendingPathExtension(pathExtension)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appending(path: "\(name) \(number)").appendingPathExtension(pathExtension)
            number += 1
        }
        return url
    }
}
