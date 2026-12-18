import Foundation

/// A file as it was when last seen: its path, size and modification date. A change to either
/// means the file is not the one that was checked. The date is in whole seconds, so it reads
/// back the same from JSON with ISO 8601 dates.
public struct FileIdentity: Codable, Hashable, Sendable {
    public var path: String
    public var size: Int
    public var modified: Date

    public init(_ url: URL) throws {
        // Read afresh each time: a URL's resource values are cached.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        path = url.path
        size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        let date = attributes[.modificationDate] as? Date ?? .distantPast
        modified = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}

/// One book: a single file, or the parts that play as one. Two books are equal when they have
/// the same root and files: the title is not compared, so a retag leaves the book the same.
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

    /// As `init(root:files:)`, with the album tag of the first file already read.
    init(root: URL, files: [URL], album: String?) {
        self.root = root
        self.files = files
        let single = files.count == 1 && files[0] == root
        title = album ?? (single ? root.deletingPathExtension().lastPathComponent : root.lastPathComponent)
    }

    /// The identity of each file, in play order.
    public func identity() throws -> [FileIdentity] {
        try files.map(FileIdentity.init)
    }

    /// `files` as paths relative to `root` (just the name for a single file).
    public var relativePaths: [String] {
        let base = root.standardizedFileURL.pathComponents
        return files.map { file in
            let parts = file.standardizedFileURL.pathComponents
            guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { return file.lastPathComponent }
            return parts.dropFirst(base.count).joined(separator: "/")
        }
    }

    public static func == (a: Book, b: Book) -> Bool { a.root == b.root && a.files == b.files }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(root)
        hasher.combine(files)
    }
}
