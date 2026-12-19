import BookMend
import Foundation

let versionText = "bookmend 0.2.3\n"

let unfinishedMendText = "removed an undo file from a mend that never finished"

let helpText = """
usage:
  bookmend check  <files or folders>...    quick check (and the parts of each book in parts)
  bookmend listen <files or folders>...    listen through every packet to find damaged sound
  bookmend mend   <files or folders>... [--only silence,index,length,chapters,parts,reencode]
                  [--order tracks|names] [--allow-reencode] [--dry-run]
  bookmend unmend <files or folders>...    put files back as they were before a mend

common options:
  --json           print the result as JSON and nothing else
  -h, --help       print this help
  --version        print the version

Folders are searched, subfolders included, for .m4b, .m4a and .mp3 files, which are sorted
into books. Files in one folder are one book when they share an album tag, have the same
name apart from numbers, or have track numbers; disc folders (CD1, CD2) are one book. A
file with chapters is always a book of its own.

Exit codes: 0 nothing found (or everything asked for was mended), 1 faults found or
something not mended, 2 a usage error or a file that cannot be read.

"""

/// What `--json` prints for each file or book in parts.
struct FileReport: Codable, Equatable {
    var file: String
    var findings: [Finding]
    var mended: [Fault]
    var refused: [Refusal]
    /// For a book in parts, its files in name order, relative to its folder. Nil for a single file.
    var files: [String]?

    init(file: String, findings: [Finding] = [], mended: [Fault] = [], refused: [Refusal] = [], files: [String]? = nil) {
        self.file = file
        self.findings = findings
        self.mended = mended
        self.refused = refused
        self.files = files
    }
}

struct Refusal: Codable, Equatable {
    var fault: Fault
    var reason: String
}

/// What `--json` prints for each file or folder given to `unmend`.
struct UnmendReport: Codable, Equatable {
    var file: String
    var unmended: Bool
    var note: String?
}

func jsonText<T: Encodable>(_ value: T) -> String? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value) else { return nil }
    return String(decoding: data, as: UTF8.self) + "\n"
}

/// Hours, minutes and seconds; "?:??:??" for a time that cannot be counted.
func clock(_ seconds: Double) -> String {
    guard seconds.isFinite, let t = Int(exactly: max(0, seconds).rounded(.towardZero)) else { return "?:??:??" }
    return String(format: "%d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60)
}

/// `<path>: <sentence>`. Damaged sound also names every span's times, up to ten.
func line(_ path: String, _ finding: Finding) -> String {
    var text = finding.sentence
    if finding.fault == .soundDamaged, !finding.spans.isEmpty {
        let shown = finding.spans.prefix(10).map { "\(clock($0.start)) to \(clock($0.end))" }
        var spans = shown.joined(separator: ", ")
        if finding.spans.count > shown.count { spans += ", and \(finding.spans.count - shown.count) more" }
        text += " Damaged: \(spans)."
    }
    return "\(path): \(text)"
}

func label(_ fault: Fault) -> String {
    switch fault {
    case .soundDamaged: return "damaged sound"
    case .mixedFormats: return "mixed formats"
    case .indexAtEnd: return "index at the end"
    case .wrongLength: return "wrong length"
    case .chaptersDisagree: return "chapters disagree"
    case .chaptersBroken: return "broken chapters"
    case .partMissing: return "missing part"
    case .partDuplicated: return "duplicated part"
    case .partsOrder: return "parts in the wrong order"
    case .notHandled: return "file not handled"
    }
}

/// What a mend did (`past`) or would do (`dry`), for one fault.
func mendedText(_ fault: Fault, dryRun: Bool) -> String {
    let (did, would): (String, String)
    switch fault {
    case .soundDamaged: (did, would) = ("replaced the damaged sound with silence", "replace the damaged sound with silence")
    case .indexAtEnd: (did, would) = ("moved the index to the front of the file", "move the index to the front of the file")
    case .wrongLength: (did, would) = ("corrected the stored length", "correct the stored length")
    case .chaptersDisagree: (did, would) = ("made the chapter lists agree", "make the chapter lists agree")
    case .chaptersBroken: (did, would) = ("repaired the chapters", "repair the chapters")
    case .mixedFormats: (did, would) = ("re-encoded the file as one format", "re-encode the file as one format")
    case .partsOrder: (did, would) = ("put the parts in order", "put the parts in order")
    case .partDuplicated: (did, would) = ("moved the repeated part to the Trash", "move the repeated part to the Trash")
    case .partMissing, .notHandled: (did, would) = ("mended", "mend")
    }
    return dryRun ? "would " + would : did
}

func chapterLines(_ chapters: [Chapter]) -> [String] {
    chapters.map { "  \(clock($0.start))  \($0.title)" }
}

/// A short reason for an error a file raised, without Swift's type names where we know better.
func reason(_ error: Error) -> String {
    switch error {
    case let e as LocalizedError where e.errorDescription != nil:
        return e.errorDescription!
    case let e as MP4Error:
        switch e {
        case .notMP4: return "not a readable M4A, M4B or MP3 file"
        case .fragmented: return "fragmented MP4 files are not handled"
        case .noAudioTrack: return "no audio track"
        case .malformed(let why): return "damaged structure (\(why))"
        }
    case let e as Reencode.Refused:
        return e.reason
    case let e as SafeUpdateError:
        switch e {
        case .notARegularFile(let why): return "not changed: \(why)"
        case .locked(let why): return "not changed: \(why)"
        case .cleanupFailed(let path, let after): return "a working copy could not be removed: \(path) (\(after))"
        case .swapFailed(_, let why): return "not changed: the mended copy could not take the file's place (\(why))"
        case .swapUncertain(let path, let why):
            return "the swap failed part way (\(why)): the mended file, complete and checked, is at \(path)"
        }
    case let e as UndoError:
        switch e {
        case .fileChangedSince: return "the file has changed since it was mended, so it was left as it is"
        case .didNotRestore: return "the file could not be restored exactly, so it was left as it is"
        case .notProven: return "not changed: the undo record could not be shown to give the original back"
        case .undoFileExists(let path): return "not changed: an undo file is already at \(path)"
        case .mendNeverFinished: return "the mend never finished, so the file is as it was and there is nothing to undo"
        }
    case let e as CocoaError:
        return e.localizedDescription
    default:
        let text = (error as NSError).localizedDescription
        return text.isEmpty ? "\(error)" : text
    }
}
