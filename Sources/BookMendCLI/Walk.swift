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
    /// Folders that directly hold more than one audio file.
    var books: [Item] = []
    /// A path that could not be read, and why.
    var problems: [(path: String, reason: String)] = []
    /// Files and folders already taken, by their real path, so none is done twice.
    var seen: Set<String> = []

    mutating func isNew(_ url: URL) -> Bool {
        seen.insert(url.standardizedFileURL.resolvingSymlinksInPath().path).inserted
    }
}

private let audioExtensions: Set<String> = ["m4b", "m4a", "mp3"]

/// An audio file by its name. The original kept beside a re-encoded file is not a book's file.
func isAudioName(_ name: String) -> Bool {
    audioExtensions.contains((name as NSString).pathExtension.lowercased()) && !name.contains(".before-bookmend.")
}

/// Files named are taken as they are (a wrong kind is a problem); folders are walked, hidden
/// files left out, subfolders included.
func walk(_ paths: [String]) -> Walk {
    var result = Walk()
    let fm = FileManager.default
    for path in paths {
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else {
            result.problems.append((path, "no such file or folder"))
            continue
        }
        let url = URL(fileURLWithPath: path)
        if isDirectory.boolValue {
            walkFolder(url, display: path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path, into: &result)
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
    var audio = 0
    for url in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        let name = url.lastPathComponent
        let shown = display == "/" ? "/" + name : display + "/" + name
        if values?.isSymbolicLink == true { continue }
        if values?.isDirectory == true {
            walkFolder(url, display: shown, into: &result)
        } else if values?.isRegularFile == true, isAudioName(name), result.isNew(url) {
            result.files.append(Item(url: url, display: shown))
            audio += 1
        }
    }
    if audio > 1 { result.books.append(Item(url: folder, display: display)) }
}
