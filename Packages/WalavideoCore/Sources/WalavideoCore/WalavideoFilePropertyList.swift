import Foundation

public enum WalavideoFilePropertyList {
    public static func encode(_ value: some Encodable) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    public static func read<Value: Decodable>(_ type: Value.Type, from url: URL) throws -> Value {
        try decode(type, from: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        var format = PropertyListSerialization.PropertyListFormat.binary
        let value = try PropertyListDecoder().decode(type, from: data, format: &format)
        guard format == .binary else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }
}

public enum WalavideoWAIManifest: Codable, Sendable, Equatable {
    case osozai(name: String, instructions: String)
    case character(name: String)

    public static func read(from url: URL) throws -> Self {
        try WalavideoFilePropertyList.decode(Self.self, from: WalavideoZIP.read("Manifest.plist", from: url))
    }

    public func write(to destination: URL, contentsOf directory: URL? = nil) throws {
        try WalavideoZIP.withTemporaryDirectory { staging in
            let manager = FileManager.default
            if let directory {
                for url in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    try manager.copyItem(at: url, to: staging.appending(path: url.lastPathComponent))
                }
            }
            try WalavideoFilePropertyList.encode(self).write(to: staging.appending(path: "Manifest.plist"), options: .withoutOverwriting)
            try WalavideoZIP.write(contentsOf: staging, to: destination, compresses: true)
        }
    }

    /// The character format contains one PSD alongside its settings and other files.
    public static func withCharacterPSD<Result>(in archive: URL, _ body: (URL) throws -> Result) throws -> Result {
        try WalavideoZIP.withTemporaryDirectory { directory in
            try WalavideoZIP.extract(["*.[pP][sS][dD]"], from: archive, into: directory)
            return try body(characterPSD(in: directory))
        }
    }

    private static func characterPSD(in directory: URL) throws -> URL {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                                                   options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var artwork: URL?
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension.lowercased() == "psd" else { continue }
            let properties = try url.resourceValues(forKeys: keys)
            guard properties.isRegularFile == true, properties.isSymbolicLink != true else { continue }
            guard artwork == nil else { throw CocoaError(.fileReadCorruptFile) }
            artwork = url
        }
        guard let artwork else { throw CocoaError(.fileReadNoSuchFile) }
        return artwork
    }
}
