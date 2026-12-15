import CryptoKit
import Foundation

public enum SafeUpdateError: Error, Equatable {
    /// A symbolic link, folder or package: never followed, never changed.
    case notARegularFile(String)
    /// The file or its folder is locked or cannot be written.
    case locked(String)
    /// The write was abandoned but the working copy could not be deleted (its path).
    case cleanupFailed(String)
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
        let name = url.lastPathComponent
        let folder = url.deletingLastPathComponent()

        // Resource values describe the item itself: a symbolic link is not resolved.
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isUserImmutableKey, .isSystemImmutableKey,
        ])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw SafeUpdateError.notARegularFile(name)
        }
        guard values.isUserImmutable != true, values.isSystemImmutable != true,
              fm.isWritableFile(atPath: url.path), fm.isWritableFile(atPath: folder.path)
        else { throw SafeUpdateError.locked(name) }

        // Hidden, in the same folder (same volume, so the swap is atomic), same extension.
        let copy = folder.appendingPathComponent(".bookmend-\(UUID().uuidString).\(url.pathExtension)")
        do {
            // On APFS this is an instant copy-on-write clone.
            try fm.copyItem(at: url, to: copy)
            try change(copy)
            try verify(copy)
            _ = try fm.replaceItemAt(url, withItemAt: copy)
        } catch {
            try discard(copy)
            throw error
        }
    }

    /// SHA-256 of the file as lowercase hex, read in 4 MB pieces.
    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Deletes the working copy. A copy that has become immutable or read-only is unlocked
    /// first. If it still cannot be deleted the caller is told where it is.
    static func discard(_ copy: URL) throws {
        let fm = FileManager.default
        var info = stat()
        guard lstat(copy.path, &info) == 0 else { return } // never created, or already swapped in
        if (try? fm.removeItem(at: copy)) != nil { return }
        _ = chflags(copy.path, 0)
        _ = chmod(copy.path, 0o600)
        do {
            try fm.removeItem(at: copy)
        } catch {
            throw SafeUpdateError.cleanupFailed(copy.path)
        }
    }
}
