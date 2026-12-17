import Foundation

/// A file as it was when last seen: its path, size and modification date. A change to either
/// means the file is not the one that was checked.
public struct FileIdentity: Codable, Hashable, Sendable {
    public var path: String
    public var size: Int
    public var modified: Date

    public init(_ url: URL) throws {
        // Read afresh each time: a URL's resource values are cached.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        path = url.path
        size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        modified = attributes[.modificationDate] as? Date ?? .distantPast
    }
}

/// One book: a single file, or the parts that play as one.
public struct Book: Sendable, Equatable, Hashable {
    /// The file for a single-file book; the folder that holds the parts (the parent of the
    /// disc folders for a disc book) for a book in parts.
    public var root: URL
    /// Audio files in play order: natural order of names, disc folders in disc order.
    public var files: [URL]
    public var isParts: Bool { files.count > 1 }
    /// Album tag of the first file, else the file's or folder's name.
    public var title: String

    /// Title from the first file's album tag, else the file's or root folder's name.
    public init(root: URL, files: [URL]) {
        self.root = root
        self.files = files
        let single = files.count == 1 && files[0] == root
        title = files.first.flatMap(Album.read)
            ?? (single ? root.deletingPathExtension().lastPathComponent : root.lastPathComponent)
    }

    /// The identity of each file, in play order.
    public func identity() throws -> [FileIdentity] {
        try files.map(FileIdentity.init)
    }

    /// `files` as paths relative to `root` (just the name for a single folder).
    public var relativePaths: [String] {
        let base = root.standardizedFileURL.pathComponents
        return files.map { file in
            let parts = file.standardizedFileURL.pathComponents
            guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { return file.lastPathComponent }
            return parts.dropFirst(base.count).joined(separator: "/")
        }
    }
}
