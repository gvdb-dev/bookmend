import Foundation

/// Whether a file is there, where "it could not be asked" must not be taken for "no".
enum FileCheck {
    /// False only when there is nothing at the path. Throws when the drive cannot say. A link is
    /// followed, unless `link` is true: then it counts itself.
    static func exists(_ url: URL, link: Bool = false) throws -> Bool {
        var info = stat()
        if (link ? lstat(url.path, &info) : stat(url.path, &info)) == 0 { return true }
        let code = errno
        // The last two: a name too long to exist, and a link that leads nowhere.
        if [ENOENT, ENOTDIR, ENAMETOOLONG, ELOOP].contains(code) { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO, userInfo: [NSFilePathErrorKey: url.path])
    }

    /// True for an error that says the file or folder is not there.
    static func saysMissing(_ error: Error) -> Bool {
        switch error {
        case let e as POSIXError: return e.code == .ENOENT || e.code == .ENOTDIR
        case let e as CocoaError: return e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile
        default: return false
        }
    }
}
