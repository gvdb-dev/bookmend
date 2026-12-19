import Foundation

/// What a walk of a file or folder found.
public struct LibraryWalk: Sendable {
    public var books: [Book]
    /// What could not be read, and why. A file named here is still in `books`: with the parts its
    /// name fits, else as a book of its own. `Parts.findings` throws for a book with such a part.
    /// The files of a disc folder that cannot be listed are not known, so its book is not in
    /// `books`, and the book's folder is named here as well as the disc folder.
    public var problems: [(path: String, reason: String)]
    /// Total bytes of the books' files, for estimates.
    public var bytes: Int
    /// False when the walk was stopped before the end. `books` then holds the books of the
    /// folders finished before the stop (never a book with only some of its files), `problems`
    /// what was found until then, and `bytes` the bytes of those books.
    public var completed = true
}

/// How far a walk has come.
public struct LibraryProgress: Sendable, Equatable {
    /// Folders listed so far.
    public var folders: Int
    /// Audio files in those folders.
    public var files: Int
    /// Books found so far.
    public var books: Int

    public init(folders: Int, files: Int, books: Int) {
        self.folders = folders
        self.files = files
        self.books = books
    }
}

public enum Library {
    /// A file is one book. A folder is walked with every subfolder.
    public static func books(at url: URL) -> LibraryWalk {
        books(at: url, progress: { _ in })
    }

    /// As `books(at:)`, reporting progress after each folder is listed and after its books
    /// are found, and asking `isCancelled` before each folder and before each file whose tags
    /// are read. Once it returns true, the walk stops and returns what it found, with
    /// `completed` false. The books found and their order are those of `books(at:)`.
    public static func books(
        at url: URL,
        progress: (LibraryProgress) -> Void,
        isCancelled: () -> Bool = { false }
    ) -> LibraryWalk {
        withoutActuallyEscaping(progress) { progress in
            withoutActuallyEscaping(isCancelled) { isCancelled in
                walk(url, progress: progress, isCancelled: isCancelled)
            }
        }
    }

    private static func walk(_ url: URL, progress: @escaping (LibraryProgress) -> Void,
                             isCancelled: @escaping () -> Bool) -> LibraryWalk {
        var walker = Walker(progress: progress, isCancelled: isCancelled)
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            var why = "no such file or folder"
            do { _ = try FileCheck.exists(url) } catch { why = Mender.reason(error) }
            walker.problems.append((url.path, why))
        } else if isDirectory.boolValue {
            walker.walk(url, key: url.standardizedFileURL.resolvingSymlinksInPath().path, isRoot: true)
        } else if isAudio(url.lastPathComponent) {
            if isCancelled() {
                walker.stopped = true
            } else {
                walker.add(root: url, files: [url])
                progress(LibraryProgress(folders: 0, files: 1, books: 1))
            }
        } else {
            walker.problems.append((url.path, "not an .m4b, .m4a or .mp3 file"))
        }
        let books = walker.books.sorted { pathLess($0.files[0], $1.files[0]) }
        return LibraryWalk(books: books, problems: walker.problems, bytes: bytes(of: books, listed: walker.sizes),
                           completed: !walker.stopped)
    }

    /// Total bytes of the books' files: the listed size of each, else the size read from the file.
    static func bytes(of books: [Book], listed: [URL: Int]) -> Int {
        books.reduce(0) { total, book in
            book.files.reduce(total) { $0 + (listed[$1] ?? (try? FileIdentity($1).size) ?? 0) }
        }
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
/// Hidden entries and links are left out. The listing fetches each entry's kind and size with
/// it, so no entry is looked up again (one round trip per batch of entries on a network share).
struct FolderEntries {
    var files: [URL] = []
    var folders: [URL] = []
    /// The size of each of `files` the listing gave.
    var sizes: [URL: Int] = [:]
    /// Entries whose kind could not be read, the audio files by name (which are in `files` too)
    /// and others, which may be folders.
    var unreadable: [(url: URL, error: Error)] = []

    private static let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]

    /// `real` is the folder's real path, when known: the listing does not follow a link, so a
    /// folder given as a link is listed by its real path (the URLs made keep `folder`'s form).
    init(_ folder: URL, real: String? = nil) throws {
        let at = real.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? folder
        let listed = try FileManager.default.contentsOfDirectory(at: at, includingPropertiesForKeys: Self.keys)
        var entries: [(name: String, values: URLResourceValues?)] = []
        for item in listed {
            let name = item.lastPathComponent
            if name.hasPrefix(".") { continue }
            do { entries.append((name, try FileCheck.values(of: item, Set(Self.keys)))) } catch {
                if FileCheck.saysMissing(error) { continue } // gone since the listing
                unreadable.append((folder.appendingPathComponent(name, isDirectory: false), error))
                if Library.isAudio(name) { entries.append((name, nil)) }
            }
        }
        for (name, values) in entries.sorted(by: { Parts.naturalLess($0.name, $1.name) }) {
            guard let values else {
                files.append(folder.appendingPathComponent(name, isDirectory: false))
                continue
            }
            guard values.isSymbolicLink != true else { continue }
            if values.isDirectory == true {
                // Built from the folder's own URL, so paths keep the form the caller gave.
                folders.append(folder.appendingPathComponent(name, isDirectory: true))
            } else if values.isRegularFile == true, Library.isAudio(name) {
                let url = folder.appendingPathComponent(name, isDirectory: false)
                files.append(url)
                record(size: values.fileSize, of: url)
            }
        }
    }

    /// Keeps a listed size. None is kept when the listing gives none, so it is read from the file.
    mutating func record(size: Int?, of url: URL) {
        sizes[url] = size
    }
}

private struct Walker {
    let progress: (LibraryProgress) -> Void
    let isCancelled: () -> Bool
    var books: [Book] = []
    var problems: [(path: String, reason: String)] = []
    /// The listed size of every audio file seen.
    var sizes: [URL: Int] = [:]
    /// Folders already walked, by their real path, so none is done twice.
    var seen: Set<String> = []
    var folders = 0, files = 0
    var stopped = false

    init(progress: @escaping (LibraryProgress) -> Void, isCancelled: @escaping () -> Bool) {
        self.progress = progress
        self.isCancelled = isCancelled
    }

    private func report() { progress(LibraryProgress(folders: folders, files: files, books: books.count)) }

    /// True, and the walk marked stopped, once `isCancelled` says so.
    private mutating func stop() -> Bool {
        if !stopped, isCancelled() { stopped = true }
        return stopped
    }

    private mutating func list(_ folder: URL, real: String? = nil) throws -> FolderEntries {
        let entries = try FolderEntries(folder, real: real)
        folders += 1
        files += entries.files.count
        sizes.merge(entries.sizes) { a, _ in a }
        problems += entries.unreadable.sorted { Parts.naturalLess($0.url.lastPathComponent, $1.url.lastPathComponent) }
            .map { ($0.url.path, Mender.reason($0.error)) }
        report()
        return entries
    }

    /// Adds a book, its title from the first file's album tag: `album` when that is already read.
    mutating func add(root: URL, files: [URL], album: String?? = nil) {
        let title: String?
        if let album {
            title = album
        } else {
            do { title = try Album.tag(of: files[0]) } catch {
                problems.append((files[0].path, Mender.reason(error)))
                title = nil
            }
        }
        books.append(Book(root: root, files: files, album: title))
    }

    /// `key` is the folder's real path. Links are never followed, so a subfolder's real path
    /// is its parent's and its name.
    mutating func walk(_ folder: URL, key: String, listed: FolderEntries? = nil, isRoot: Bool = false) {
        if stop() { return }
        guard seen.insert(key).inserted else { return }
        let entries: FolderEntries
        if let listed {
            entries = listed
        } else {
            do { entries = try list(folder, real: isRoot ? key : nil) } catch {
                problems.append((folder.path, Mender.reason(error)))
                return
            }
        }
        // Disc folders are listed once: what a disc folder not taken holds is walked as listed.
        var discListings: [URL: FolderEntries] = [:]
        // An entry of a kind not known with a disc's name is taken for a disc. Audio files are not:
        // "Part 1.mp3" is named as one too.
        var lostDiscs = Set(entries.unreadable.map(\.url).filter {
            Grouping.discNumber($0.lastPathComponent) != nil && !Library.isAudio($0.lastPathComponent)
        })
        for sub in entries.folders where Grouping.discNumber(sub.lastPathComponent) != nil {
            if stop() { return }
            do { discListings[sub] = try list(sub) } catch {
                problems.append((sub.path, Mender.reason(error)))
                lostDiscs.insert(sub)
            }
        }
        var subfolders = entries.folders
        let discs = Grouping.discs(in: entries.folders) { discListings[$0] }
        var discBook: [URL] = []
        subfolders.removeAll { lostDiscs.contains($0) }
        if discs.count + lostDiscs.count >= 2 {
            let taken = Set(discs.map(\.folder))
            subfolders.removeAll { taken.contains($0) }
            if lostDiscs.isEmpty { discBook = discs.flatMap(\.files) } else {
                // The book would have only some of its files. It is named, so that what is known of
                // it from before can be kept.
                let names = lostDiscs.map(\.lastPathComponent).sorted(by: Parts.naturalLess).joined(separator: ", ")
                problems.append((folder.path, "the book in its disc folders is left out, because \(names) cannot be read"))
            }
        }
        var albums: [URL: String?] = [:]
        var unreadable = entries.unreadable
        let groups = Grouping.books(entries.files, albums: &albums, unreadable: &unreadable, isCancelled: isCancelled)
        problems += unreadable.dropFirst(entries.unreadable.count).map { ($0.url.path, Mender.reason($0.error)) }
        guard let groups else {
            stopped = true
            return
        }
        let before = books.count
        if !discBook.isEmpty { add(root: folder, files: discBook) }
        let lost = Set(unreadable.map(\.url))
        for group in groups {
            // The first file's album: the first that could be read, when some could not.
            let first = group.first { !lost.contains($0) } ?? group[0]
            add(root: group.count == 1 ? group[0] : folder, files: group, album: albums[first])
        }
        if books.count > before { report() }
        let base = key.hasSuffix("/") ? key : key + "/"
        for sub in subfolders {
            walk(sub, key: base + sub.lastPathComponent, listed: discListings[sub])
            if stopped { return }
        }
    }
}
