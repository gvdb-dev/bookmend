import CryptoKit
import Foundation

public enum SafeUpdateError: Error, Equatable {
    /// A symbolic link, folder or package: never followed, never changed.
    case notARegularFile(String)
    /// The file or its folder is locked or cannot be written.
    case locked(String)
    /// The write was abandoned but the working copy could not be deleted: its path, and what
    /// went wrong first.
    case cleanupFailed(String, after: String)
    /// The checked copy could not be put in the file's place. The original is still at its
    /// name, unchanged, and the copy is gone.
    case swapFailed(String, reason: String)
    /// The swap failed part way and the original is not at its name: the new file, complete
    /// and checked, is at this path. Nothing was deleted.
    case swapUncertain(String, reason: String)
}

/// The one way BookMend changes the inside of a user's file:
/// copy it, change the copy, check the copy, then swap the copy in.
public enum SafeUpdate {
    /// - Parameters:
    ///   - url: The file to update. Left untouched if anything throws, except
    ///     `SafeUpdateError.swapUncertain`, which says where the new file is.
    ///   - change: Modifies the copy at the URL it is given.
    ///   - verify: Throws if the changed copy is not acceptable. The last step before the swap:
    ///     what must be on disk before the file changes (an undo record) is written here.
    public static func update(
        _ url: URL,
        change: (_ copy: URL) throws -> Void,
        verify: (_ copy: URL) throws -> Void
    ) throws {
        try update(url, change: change, verify: verify, clone: cloneFile, swap: renameOver)
    }

    static func cloneFile(_ from: URL, _ to: URL) -> Int32 { clonefile(from.path, to.path, 0) == 0 ? 0 : errno }
    static func renameOver(_ from: URL, _ to: URL) -> Int32 { Darwin.rename(from.path, to.path) == 0 ? 0 : errno }

    /// As `update`, with the clone and the swap given, for tests of the fallbacks and of a failed
    /// swap only. Each returns 0, or an `errno`.
    static func update(
        _ url: URL,
        change: (_ copy: URL) throws -> Void,
        verify: (_ copy: URL) throws -> Void,
        clone: (URL, URL) -> Int32,
        swap: (URL, URL) -> Int32
    ) throws {
        let folder = url.deletingLastPathComponent()
        try checkReplaceable(url)

        // Hidden, in the same folder (same volume, so the rename is atomic), same extension.
        let copy = folder.appendingPathComponent(".bookmend-\(UUID().uuidString).\(url.pathExtension)")
        do {
            try makeCopy(of: url, at: copy, clone: clone)
            try change(copy)
            try verify(copy)
            try flush(copy)
        } catch {
            if !discard(copy) { throw SafeUpdateError.cleanupFailed(copy.path, after: "\(error)") }
            throw error
        }
        try put(copy, at: url, swap: swap)
        flushFolder(folder)
    }

    /// A clone where the volume can make one (APFS: instant, and no extra space), otherwise a
    /// plain copy of the data, permissions, extended attributes and dates.
    static func makeCopy(of url: URL, at copy: URL, clone: (URL, URL) -> Int32) throws {
        let cloned = clone(url, copy)
        if cloned == 0 { return }
        if cloned == EEXIST { throw posix(cloned) }
        _ = unlink(copy.path) // a clone that failed part way
        guard copyfile(url.path, copy.path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL)) == 0 else {
            throw posix(errno)
        }
    }

    /// Forces the file's data to the disk itself, not only to the drive's cache. Where the
    /// volume does not offer that (some network and FAT volumes), a plain `fsync`.
    static func flush(_ file: URL) throws {
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { throw posix(errno) }
        defer { close(fd) }
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard fsync(fd) == 0 else { throw posix(errno) }
    }

    /// Makes a rename in the folder durable. Best effort: by then the swap is made either way.
    static func flushFolder(_ folder: URL) {
        let fd = open(folder.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        if fcntl(fd, F_FULLFSYNC) != 0 { _ = fsync(fd) }
    }

    /// Renames the flushed copy over the original. `rename(2)` replaces atomically, so the name
    /// holds the original or the new file at every instant. If it reports a failure, what is on
    /// disk decides: the new file at the name is a swap made; the original at the name is a swap
    /// not made (the copy is removed); no file at the name is a replace that failed part way, so
    /// the new file is renamed in once more, and if that fails too it is left where it is.
    private static func put(_ copy: URL, at url: URL, swap: (URL, URL) -> Int32) throws {
        var info = stat()
        guard lstat(copy.path, &info) == 0 else { throw posix(errno) }
        let copyID = (info.st_dev, info.st_ino)
        let code = swap(copy, url)
        if code == 0 { return }
        let why = posix(code).localizedDescription
        var now = stat()
        if lstat(url.path, &now) == 0 {
            if (now.st_dev, now.st_ino) == copyID { return }
            if !discard(copy) { throw SafeUpdateError.cleanupFailed(copy.path, after: why) }
            throw SafeUpdateError.swapFailed(url.lastPathComponent, reason: why)
        }
        guard lstat(copy.path, &now) == 0 else { throw SafeUpdateError.swapUncertain(copy.path, reason: why) }
        if swap(copy, url) == 0 { return }
        throw SafeUpdateError.swapUncertain(copy.path, reason: why)
    }

    private static func posix(_ code: Int32) -> POSIXError { POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }

    /// Throws unless `url` is a regular file (not a link, folder or package) that is not
    /// locked, in a folder that can be written: what replacing it needs.
    static func checkReplaceable(_ url: URL) throws {
        let fm = FileManager.default
        let name = url.lastPathComponent
        // Resource values describe the item itself: a symbolic link is not resolved.
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isUserImmutableKey, .isSystemImmutableKey,
        ])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw SafeUpdateError.notARegularFile(name)
        }
        guard values.isUserImmutable != true, values.isSystemImmutable != true,
              fm.isWritableFile(atPath: url.path), fm.isWritableFile(atPath: url.deletingLastPathComponent().path)
        else { throw SafeUpdateError.locked(name) }
    }

    /// SHA-256 of the file as lowercase hex, read in 4 MB pieces. Each piece is read and
    /// hashed inside its own autorelease pool: the reads hand back autoreleased buffers, and a
    /// thread with no run loop (the command line's) would otherwise keep every one of them.
    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var more = true
        while more {
            more = try autoreleasepool {
                guard let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty else { return false }
                hasher.update(data: chunk)
                return true
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Deletes the working copy, unlocking it first if it has become immutable or read-only.
    /// Returns false if it is still there.
    static func discard(_ copy: URL) -> Bool {
        let fm = FileManager.default
        var info = stat()
        guard lstat(copy.path, &info) == 0 else { return true } // never created, or already swapped in
        if (try? fm.removeItem(at: copy)) != nil { return true }
        _ = chflags(copy.path, 0)
        _ = chmod(copy.path, 0o600)
        return (try? fm.removeItem(at: copy)) != nil
    }

    /// Copies POSIX permissions and extended attributes from one file to another. A system
    /// attribute (`com.apple.*`) that the system will not let us read or set, such as the
    /// `com.apple.macl` sandboxed apps leave, is skipped: it is the system's to keep, not ours.
    static func copyAttributes(from source: URL, to dest: URL) throws {
        try copyAttributes(from: source, to: dest) { path, name, value in setxattr(path, name, value, value.count, 0, 0) }
    }

    /// As `copyAttributes`, with the setting of one attribute given, for tests only.
    static func copyAttributes(from source: URL, to dest: URL, set: (String, String, [UInt8]) -> Int32) throws {
        let fm = FileManager.default
        if let perms = try fm.attributesOfItem(atPath: source.path)[.posixPermissions] {
            try fm.setAttributes([.posixPermissions: perms], ofItemAtPath: dest.path)
        }
        let size = listxattr(source.path, nil, 0, 0)
        guard size > 0 else { return }
        var names = [CChar](repeating: 0, count: size)
        guard listxattr(source.path, &names, size, 0) == size else { throw CocoaError(.fileReadUnknown) }
        func isProtected(_ name: String, _ code: Int32) -> Bool {
            name.hasPrefix("com.apple.") && (code == EPERM || code == EACCES)
        }
        var start = 0
        while start < size {
            let name = String(cString: Array(names[start...]))
            start += name.utf8.count + 1
            let n = getxattr(source.path, name, nil, 0, 0, 0)
            if n < 0 && isProtected(name, errno) { continue }
            guard n >= 0 else { throw CocoaError(.fileReadUnknown) }
            var value = [UInt8](repeating: 0, count: n)
            let read = getxattr(source.path, name, &value, n, 0, 0)
            if read < 0 && isProtected(name, errno) { continue }
            guard read == n else { throw CocoaError(.fileReadUnknown) }
            if set(dest.path, name, value) != 0 {
                if isProtected(name, errno) { continue }
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }
}
