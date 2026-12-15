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
}

/// The one way BookMend changes the inside of a user's file:
/// copy it, change the copy, check the copy, then swap the copy in.
public enum SafeUpdate {
    /// - Parameters:
    ///   - url: The file to update. Left untouched if anything throws.
    ///   - change: Modifies the copy at the URL it is given.
    ///   - verify: Throws if the changed copy is not acceptable.
    public static func update(
        _ url: URL,
        change: (_ copy: URL) throws -> Void,
        verify: (_ copy: URL) throws -> Void
    ) throws {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        try checkReplaceable(url)

        // Hidden, in the same folder (same volume, so the swap is atomic), same extension.
        let copy = folder.appendingPathComponent(".bookmend-\(UUID().uuidString).\(url.pathExtension)")
        do {
            // On APFS this is an instant copy-on-write clone.
            try fm.copyItem(at: url, to: copy)
            try change(copy)
            try verify(copy)
            _ = try fm.replaceItemAt(url, withItemAt: copy)
        } catch {
            if !discard(copy) { throw SafeUpdateError.cleanupFailed(copy.path, after: "\(error)") }
            throw error
        }
    }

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

    /// Copies POSIX permissions and extended attributes from one file to another.
    static func copyAttributes(from source: URL, to dest: URL) throws {
        let fm = FileManager.default
        if let perms = try fm.attributesOfItem(atPath: source.path)[.posixPermissions] {
            try fm.setAttributes([.posixPermissions: perms], ofItemAtPath: dest.path)
        }
        let size = listxattr(source.path, nil, 0, 0)
        guard size > 0 else { return }
        var names = [CChar](repeating: 0, count: size)
        guard listxattr(source.path, &names, size, 0) == size else { throw CocoaError(.fileReadUnknown) }
        var start = 0
        while start < size {
            let name = String(cString: Array(names[start...]))
            start += name.utf8.count + 1
            let n = getxattr(source.path, name, nil, 0, 0, 0)
            guard n >= 0 else { throw CocoaError(.fileReadUnknown) }
            var value = [UInt8](repeating: 0, count: n)
            guard getxattr(source.path, name, &value, n, 0, 0) == n,
                  setxattr(dest.path, name, value, n, 0, 0) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}
