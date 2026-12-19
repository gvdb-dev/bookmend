import Foundation

/// What `Mender.reencodeParts` did, or would do.
public struct PartsReencodeOutcome: Sendable {
    /// Each part re-encoded (or to be), by its path relative to the book's folder, with where its original is kept (nil in a
    /// dry run).
    public var reencoded: [(name: String, kept: URL?)]
    /// Each part that differs and was not re-encoded, by its path relative to the book's folder, and why.
    public var refused: [(name: String, reason: String)]

    public init(reencoded: [(name: String, kept: URL?)] = [], refused: [(name: String, reason: String)] = []) {
        self.reencoded = reencoded
        self.refused = refused
    }
}

extension Mender {
    static let mainNotAAC = "the rest of the book is not AAC-LC, so no part is re-encoded to it"
    static let stillDiffers = "the re-encoded part still differs from the rest of the book"

    /// As `reencodeParts(of:dryRun:)` with the audio files directly in `folder` as the book.
    public static func reencodeParts(in folder: URL, dryRun: Bool = false) throws -> PartsReencodeOutcome {
        try reencodeParts(of: Book(root: folder, files: Parts.files(in: folder), album: nil), dryRun: dryRun)
    }

    /// Re-encodes only the parts of the book that are not in its main format (the
    /// one most of its sound is in), each with `Reencode.reencode` to the rate and channels of a
    /// part in the main format, at that part's bit rate. Each original is kept beside its part as
    /// `<name>.before-bookmend.<ext>`. A part that cannot be re-encoded (an MP3, or one refused
    /// by the re-encode) is reported in `refused` and left as it is; the others go on.
    ///
    /// It blocks for every re-encode: call it from a plain thread, not from an actor or the
    /// cooperative pool.
    public static func reencodeParts(of book: Book, dryRun: Bool = false) throws -> PartsReencodeOutcome {
        var outcome = PartsReencodeOutcome()
        let (_, paths) = try Parts.layout(of: book)
        var parts: [Part] = []
        for (file, path) in zip(book.files, paths) {
            // A part that is not sound this can read is left out. One that cannot be read now
            // stops it: the format most of the book is in would not be known.
            do { parts.append(try Parts.load(file, path: path)) } catch let error as POSIXError {
                throw PartsError.unreadable(path, reason(error))
            } catch {}
        }
        guard let main = Parts.mainFormat(parts) else { return outcome }
        let odd = parts.filter { $0.format != main }
        let whyNot: String? = main.codec == "mp3" ? Reencode.mp3Reason : main.codec != "mp4a.40.2" ? mainNotAAC : nil
        if let whyNot {
            outcome.refused = odd.map { ($0.path, whyNot) }
            return outcome
        }
        guard let model = parts.first(where: { $0.format == main }) else { return outcome }
        let target = try Reencode.target(matching: model.url)
        for part in odd {
            if part.url.pathExtension.lowercased() == "mp3" {
                outcome.refused.append((part.path, Reencode.mp3Reason))
                continue
            }
            if dryRun {
                outcome.reencoded.append((part.path, nil))
                continue
            }
            do {
                let kept = try Reencode.reencode(part.url, to: target)
                outcome.reencoded.append((part.path, kept))
                if try Parts.load(part.url).format != main { outcome.refused.append((part.path, stillDiffers)) }
            } catch {
                outcome.refused.append((part.path, (error as? Reencode.Refused)?.reason ?? reason(error)))
            }
        }
        return outcome
    }
}
