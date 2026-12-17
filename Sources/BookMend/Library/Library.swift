import Foundation

/// What a walk of a file or folder found.
public struct LibraryWalk: Sendable {
    public var books: [Book]
    public var problems: [(path: String, reason: String)]
    /// Total bytes of the books' files, for estimates.
    public var bytes: Int
}

public enum Library {
    /// A file is one book. A folder is walked with every subfolder.
    public static func books(at url: URL) -> LibraryWalk {
        var walker = Walker()
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            walker.problems.append((url.path, "no such file or folder"))
        } else if isDirectory.boolValue {
            walker.walk(url)
        } else if isAudio(url.lastPathComponent) {
            walker.books.append(Book(root: url, files: [url]))
        } else {
            walker.problems.append((url.path, "not an .m4b, .m4a or .mp3 file"))
        }
        let books = walker.books.sorted { pathLess($0.files[0], $1.files[0]) }
        let bytes = books.reduce(0) { total, book in
            book.files.reduce(total) { $0 + ((try? FileIdentity($1).size) ?? 0) }
        }
        return LibraryWalk(books: books, problems: walker.problems, bytes: bytes)
    }

    /// An audio file by its name. The original kept beside a re-encoded file is not a book's file.
    static func isAudio(_ name: String) -> Bool {
        Parts.extensions.contains((name as NSString).pathExtension.lowercased()) && !name.contains(".before-bookmend.")
    }

    /// Natural order of paths, a folder at a time.
    static func pathLess(_ a: URL, _ b: URL) -> Bool {
        let x = a.standardizedFileURL.pathComponents, y = b.standardizedFileURL.pathComponents
        for (p, q) in zip(x, y) where p != q { return Parts.naturalLess(p, q) }
        return x.count < y.count
    }
}

/// What a folder directly holds: audio files and subfolders, each in natural order of name.
/// Hidden entries and links are left out.
struct FolderEntries {
    var files: [URL] = []
    var folders: [URL] = []

    init(_ folder: URL) throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        // Built from the folder's own URL, so paths keep the form the caller gave.
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }
        for name in names.sorted(by: Parts.naturalLess) {
            let url = folder.appendingPathComponent(name)
            let values = try? url.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                folders.append(url)
            } else if values?.isRegularFile == true, Library.isAudio(url.lastPathComponent) {
                files.append(url)
            }
        }
    }
}

private struct Walker {
    var books: [Book] = []
    var problems: [(path: String, reason: String)] = []
    /// Folders already walked, by their real path, so none is done twice.
    var seen: Set<String> = []

    mutating func walk(_ folder: URL) {
        guard seen.insert(folder.standardizedFileURL.resolvingSymlinksInPath().path).inserted else { return }
        let entries: FolderEntries
        do { entries = try FolderEntries(folder) } catch {
            problems.append((folder.path, Mender.reason(error)))
            return
        }
        var subfolders = entries.folders
        let discs = Grouping.discs(in: entries.folders)
        if discs.count >= 2 {
            books.append(Book(root: folder, files: discs.flatMap(\.files)))
            let taken = Set(discs.map(\.folder))
            subfolders.removeAll { taken.contains($0) }
        }
        for group in Grouping.books(entries.files) {
            books.append(Book(root: group.count == 1 ? group[0] : folder, files: group))
        }
        for sub in subfolders { walk(sub) }
    }
}
