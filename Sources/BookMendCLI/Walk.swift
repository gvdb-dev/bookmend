import BookMend
import Foundation

/// A file or folder named by the user, or found inside a folder they named.
struct Item {
    let url: URL
    /// The path as the user would write it: what they typed, then the way down from it.
    let display: String
}

struct Walk {
    var files: [Item] = []
    /// Every folder visited, the ones given and the ones inside them.
    var folders: [Item] = []
    /// Each folder's display path, by its real path.
    var folderNames: [String: String] = [:]
    /// The books in parts found under the folders given, as `Library` sorts them, each once.
    var books: [Book] = []
    /// A path that could not be read, and why.
    var problems: [(path: String, reason: String)] = []
    /// Files and folders already taken, by their real path, so none is done twice.
    var seen: Set<String> = []

    mutating func isNew(_ url: URL) -> Bool {
        seen.insert(realPath(url)).inserted
    }

    /// A book's name: the path of its folder as the user would write it.
    func display(_ book: Book) -> String {
        folderNames[realPath(book.root)] ?? book.root.path
    }

    /// A path `Library` could not read, as the user would write it: `named` is what they called
    /// the folder at the real path `root`.
    func display(problem path: String, root: String, named: String) -> String {
        let real = realPath(URL(fileURLWithPath: path))
        if real == root { return named }
        let (folder, name) = ((real as NSString).deletingLastPathComponent, (path as NSString).lastPathComponent)
        guard let shown = folderNames[folder] else { return path }
        return shown == "/" ? "/" + name : shown + "/" + name
    }
}

private func realPath(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }

private let audioExtensions: Set<String> = ["m4b", "m4a", "mp3"]

/// An audio file by its name. The original kept beside a re-encoded file is not a book's file.
func isAudioName(_ name: String) -> Bool {
    audioExtensions.contains((name as NSString).pathExtension.lowercased()) && !name.contains(".before-bookmend.")
}

/// Files named are taken as they are (a wrong kind is a problem); folders are walked, hidden
/// files left out, subfolders included, and `Library` sorts each folder's files into books
/// unless `books` is false.
func walk(_ paths: [String], books: Bool = true) -> Walk {
    var result = Walk()
    let fm = FileManager.default
    // A folder named inside another named folder is sorted with that one, so its files fall
    // into the books the outer folder makes (a disc folder into its disc book).
    let named = Set(paths.filter { p in
        var d: ObjCBool = false
        return fm.fileExists(atPath: p, isDirectory: &d) && d.boolValue
    }.map { realPath(URL(fileURLWithPath: $0)) })
    func inside(_ folder: String) -> Bool {
        named.contains { $0 != folder && folder.hasPrefix($0 == "/" ? "/" : $0 + "/") }
    }
    var sorted: Set<String> = []
    // Every file of a book kept so far: no file is in two books.
    var taken: Set<String> = []
    for path in paths {
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else {
            var why = "no such file or folder"
            do { _ = try FileCheck.exists(URL(fileURLWithPath: path)) } catch { why = reason(error) }
            result.problems.append((path, why))
            continue
        }
        let url = URL(fileURLWithPath: path)
        if isDirectory.boolValue {
            walkFolder(url, display: path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path, into: &result)
            let real = realPath(url)
            guard books, !inside(real), sorted.insert(real).inserted else { continue }
            let library = Library.books(at: url)
            // The walk above has said which folders could not be read, but has read no file.
            var said = Set(result.problems.map(\.path))
            for p in library.problems {
                let shown = result.display(problem: p.path, root: real, named: path)
                if said.insert(shown).inserted { result.problems.append((shown, p.reason)) }
            }
            for book in library.books where book.isParts {
                let files = book.files.map(realPath)
                guard taken.isDisjoint(with: files) else { continue }
                taken.formUnion(files)
                result.books.append(book)
            }
        } else if isAudioName((path as NSString).lastPathComponent) {
            if result.isNew(url) { result.files.append(Item(url: url, display: path)) }
        } else {
            result.problems.append((path, "not an .m4b, .m4a or .mp3 file"))
        }
    }
    return result
}

private func walkFolder(_ folder: URL, display: String, into result: inout Walk) {
    guard result.isNew(folder) else { return }
    let fm = FileManager.default
    let entries: [URL]
    do {
        entries = try fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles])
    } catch {
        result.problems.append((display, reason(error)))
        return
    }
    result.folders.append(Item(url: folder, display: display))
    result.folderNames[realPath(folder)] = display
    for url in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
        let name = url.lastPathComponent
        let shown = display == "/" ? "/" + name : display + "/" + name
        let values: URLResourceValues
        do { values = try FileCheck.values(of: url, [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]) } catch {
            // It may be a folder of books. One that has gone since the listing is not there.
            if !FileCheck.saysMissing(error) { result.problems.append((shown, reason(error))) }
            continue
        }
        if values.isSymbolicLink == true { continue }
        if values.isDirectory == true {
            walkFolder(url, display: shown, into: &result)
        } else if values.isRegularFile == true, isAudioName(name), result.isNew(url) {
            result.files.append(Item(url: url, display: shown))
        }
    }
}
