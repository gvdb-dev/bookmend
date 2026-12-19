import BookMend
import Foundation

/// Parses, runs and prints; returns the exit code. `main` only calls this.
func bookmend(arguments: [String], console: Console) -> Int32 {
    switch parseArguments(arguments) {
    case .help:
        console.out(helpText)
        return 0
    case .version:
        console.out(versionText)
        return 0
    case .usage(let message):
        console.err("bookmend: \(message)\nTry: bookmend --help\n")
        return 2
    case .run(let options):
        return Runner(options, console).run()
    }
}

func undoFileURL(for url: URL) -> URL { Undo.fileURL(for: url) }

/// A book in parts and its name in the output: its folder's path as the user would write it.
typealias NamedBook = (book: Book, name: String)

final class Runner {
    let options: Options
    let console: Console
    var exitCode: Int32 = 0
    var reports: [FileReport] = []
    var unmendReports: [UnmendReport] = []
    /// Sends a file to the Trash and says where it went. Tests stand in for the Trash here.
    var moveToTrash: (URL) throws -> URL? = Runner.trash

    init(_ options: Options, _ console: Console) {
        self.options = options
        self.console = console
    }

    // MARK: Plumbing

    func raise(_ code: Int32) { exitCode = max(exitCode, code) }

    /// A line of the plain output; nothing when `--json` owns standard output.
    func say(_ text: String) {
        if !options.json { console.out(text + "\n") }
    }

    /// What `problem` has said. The walk and a check can meet the same file that cannot be read.
    private var told: Set<String> = []

    /// A file that cannot be read: said once on standard error, and the run goes on.
    func problem(_ path: String, _ why: String) {
        let line = "\(path): \(why)\n"
        if told.insert(line).inserted { console.err(line) }
        raise(2)
    }

    /// Set when the user has asked to stop: the file in hand was left alone and the rest is skipped.
    var stopped = false

    /// Runs `body` on each item, unless the user has asked to stop.
    func each<T>(_ items: [T], _ body: (T) -> Void) {
        for item in items {
            if stopped || console.isCancelled() { stopped = true; return }
            body(item)
        }
    }

    func run() -> Int32 {
        if options.command == .unmend { unmend() } else {
            let found = walk(options.paths)
            for p in found.problems { problem(p.path, p.reason) }
            let books: [NamedBook] = found.books.map { ($0, found.display($0)) }
            switch options.command {
            case .check: each(found.files, check); each(books, checkBook)
            case .listen: each(found.files, listen); each(books, checkBook)
            case .mend: each(found.files, mend); each(books, mendBook)
            case .unmend: break
            }
        }
        if stopped || console.isCancelled() { stopped = true }
        if options.json {
            let text = options.command == .unmend ? jsonText(unmendReports) : jsonText(reports)
            if let text { console.out(text) } else {
                console.err("bookmend: the result could not be written as JSON\n")
                raise(2)
            }
        }
        return stopped ? 130 : exitCode
    }

    // MARK: check and listen

    func check(_ item: Item) {
        let findings: [Finding]
        do { findings = try QuickCheck.findings(for: item.url) } catch { return problem(item.display, reason(error)) }
        report(item.display, findings)
    }

    func listen(_ item: Item) {
        let quick: [Finding]
        let heard: ListenResult
        do {
            quick = try QuickCheck.findings(for: item.url)
            // A file that is not handled is reported as the quick check found it, and not listened to.
            if quick.contains(where: { $0.fault == .notHandled }) { return report(item.display, quick) }
            heard = try listenThrough(item)
        } catch { return problem(item.display, reason(error)) }
        if !heard.completed { stopped = true; return }
        report(item.display, merged(quick, heard))
    }

    /// The quick findings, then what the listen-through found that they did not already say.
    func merged(_ quick: [Finding], _ heard: ListenResult) -> [Finding] {
        quick + heard.findings.filter { f in !quick.contains { $0.fault == f.fault } }
    }

    func checkBook(_ named: NamedBook) {
        do {
            report(named.name, try Parts.findings(for: named.book), files: named.book.relativePaths)
        } catch { problem(named.name, bookReason(error, in: named.book)) }
    }

    func report(_ path: String, _ findings: [Finding], files: [String]? = nil) {
        reports.append(FileReport(file: path, findings: findings, files: files))
        for f in findings { say(line(path, f)) }
        if !findings.isEmpty { raise(1) }
    }

    /// The listen-through at full pace, with a progress line on standard error when it is a terminal.
    func listenThrough(_ item: Item) throws -> ListenResult {
        let cancelled = { self.console.isCancelled() }
        guard console.errIsTTY else { return try ListenThrough.findings(for: item.url, isCancelled: cancelled) }
        var last = -1
        let result = try ListenThrough.findings(for: item.url, progress: { fraction in
            let percent = Int(min(1, max(0, fraction)) * 100)
            if percent != last {
                last = percent
                console.err("\r\(item.display): listening \(percent)%")
            }
        }, isCancelled: cancelled)
        if last >= 0 { console.err(result.completed ? "\r\u{1B}[K" : "\n") }
        return result
    }

    // MARK: mend

    /// The mends for a single file: parts belong to the book.
    var fileMends: Set<Mend> { options.mends.subtracting([.parts]) }

    /// The faults the selected mends can mend.
    private func faultsBeingMended(in findings: [Finding]) -> [Fault] {
        var wanted = Set<Fault>()
        for m in fileMends {
            switch m {
            case .silence: wanted.insert(.soundDamaged)
            case .index: wanted.insert(.indexAtEnd)
            case .length: wanted.insert(.wrongLength)
            case .chapters: wanted.formUnion([.chaptersDisagree, .chaptersBroken])
            case .reencode: wanted.insert(.mixedFormats)
            case .parts: break
            }
        }
        var out: [Fault] = []
        for f in findings where wanted.contains(f.fault) && !out.contains(f.fault) { out.append(f.fault) }
        return out.isEmpty ? [findings.first?.fault ?? .notHandled] : out
    }

    func mend(_ item: Item) {
        let name = item.display
        let quick: [Finding]
        do { quick = try QuickCheck.findings(for: item.url) } catch { return problem(name, reason(error)) }
        if options.onlyGiven, !fileMends.isDisjoint(with: [.index, .length]), item.url.pathExtension.lowercased() == "mp3" {
            console.err("\(name): index and length are not checked in MP3 files\n")
        }

        if let notHandled = quick.first(where: { $0.fault == .notHandled }) {
            let why = notHandled.detail ?? "this file is not handled"
            reports.append(FileReport(file: name, findings: quick, refused: [Refusal(fault: .notHandled, reason: why)]))
            say("\(name): not mended: \(label(.notHandled)): \(why)")
            return raise(1)
        }
        guard !fileMends.isEmpty else { return reports.append(FileReport(file: name, findings: quick)) }

        let heard: ListenResult?
        do { heard = fileMends.contains(.silence) ? try listenThrough(item) : nil } catch { return problem(name, reason(error)) }
        if let heard, !heard.completed { stopped = true; return }
        let findings = heard.map { merged(quick, $0) } ?? quick
        var result = FileReport(file: name, findings: findings)
        defer { reports.append(result); if !result.refused.isEmpty { raise(1) } }
        for f in findings { say(line(name, f)) }

        do {
            let undoFile = undoFileURL(for: item.url)
            if try FileCheck.exists(undoFile), try !Undo.isUnfinished(undoFile, for: item.url) {
                // An earlier mend is still undoable: only refuse when this one would change the file.
                let probe = try Mender.mend(item.url, only: fileMends, dryRun: true, listen: heard)
                guard probe.mended.first != nil || probe.refused.first != nil else { return }
                let why = "an earlier mend can be undone first: bookmend unmend \(name)"
                for fault in probe.mended + probe.refused.map(\.0) { result.refused.append(Refusal(fault: fault, reason: why)) }
                say("\(name): not mended: \(why)")
                return
            }
            // The undo file is written by the mend, before the mended file takes the original's place.
            let outcome = try Mender.mend(item.url, only: fileMends, dryRun: options.dryRun, listen: heard, undoFile: undoFile)
            result.mended = outcome.mended
            result.refused = outcome.refused.map { Refusal(fault: $0.0, reason: $0.1) }
            if outcome.removedUnfinishedUndo {
                say("\(name): \(options.dryRun ? "would remove an undo file from a mend that never finished" : unfinishedMendText)")
            }
            for fault in outcome.mended { say("\(name): \(mendedText(fault, dryRun: options.dryRun))") }
            for (fault, why) in outcome.refused { say("\(name): not mended: \(label(fault)): \(why)") }
            if options.dryRun {
                if outcome.mended.contains(where: { $0 == .chaptersDisagree || $0 == .chaptersBroken }),
                   let planned = try Mender.plannedChapters(for: item.url) {
                    say("\(name): the chapters would be:")
                    for l in chapterLines(planned) { say(l) }
                }
                if !outcome.mended.isEmpty { raise(1) }
            }
            if let kept = outcome.kept { say("\(name): the original is kept at \(kept.path)") }
        } catch let error as SafeUpdateError {
            refuse(&result, name, reason(error), faultsBeingMended(in: findings))
        } catch let error as UndoError {
            refuse(&result, name, reason(error), faultsBeingMended(in: findings))
        } catch let error as Reencode.Refused {
            refuse(&result, name, reason(error), faultsBeingMended(in: findings))
        } catch {
            problem(name, reason(error))
        }
    }

    private func refuse(_ result: inout FileReport, _ name: String, _ why: String, _ faults: [Fault]) {
        for fault in faults { result.refused.append(Refusal(fault: fault, reason: why)) }
        say("\(name): not mended: \(why)")
    }

    // MARK: mend, parts of a book

    static let reencodeNeedsFlag = "re-encoding loses quality; run with --allow-reencode"

    func mendBook(_ named: NamedBook) {
        let reencode = options.mends.contains(.reencode)
        guard options.mends.contains(.parts) || reencode else { return }
        var (book, name) = named
        let findings: [Finding]
        do { findings = try Parts.findings(for: book) } catch { return problem(name, bookReason(error, in: book)) }
        var result = FileReport(file: name, findings: findings, files: book.relativePaths)
        defer { reports.append(result); if !result.refused.isEmpty { raise(1) } }
        guard !findings.isEmpty else { return }

        // The parts in another format than the rest: re-encoded only with --allow-reencode.
        // Renaming comes first, so a kept original is named after its part's final name.
        let mixed = findings.first { $0.fault == .mixedFormats }
        if options.mends.contains(.parts),
           let renamed = mendPartsOrder(findings.filter { $0.fault != .mixedFormats }, name: name, book: book, into: &result) {
            book = renamed
            result.files = book.relativePaths
        }
        guard let mixed else { return }
        say(line(name, mixed))
        guard reencode else {
            result.refused.append(Refusal(fault: .mixedFormats, reason: Self.reencodeNeedsFlag))
            say("\(name): not mended: \(label(.mixedFormats)): \(Self.reencodeNeedsFlag)")
            return
        }
        do {
            let outcome = try Mender.reencodeParts(of: book, dryRun: options.dryRun)
            for part in outcome.reencoded {
                say("\(name): \(options.dryRun ? "would re-encode" : "re-encoded") \(part.name) to the format of the rest of the book")
                if let kept = part.kept { say("\(name): the original of \(part.name) is kept at \(kept.path)") }
            }
            for (part, why) in outcome.refused {
                result.refused.append(Refusal(fault: .mixedFormats, reason: "\(part): \(why)"))
                say("\(name): not mended: \(label(.mixedFormats)): \(part): \(why)")
            }
            if outcome.refused.isEmpty && !outcome.reencoded.isEmpty { result.mended.append(.mixedFormats) }
            if options.dryRun && !outcome.reencoded.isEmpty { raise(1) }
        } catch {
            let why = bookReason(error, in: book)
            result.refused.append(Refusal(fault: .mixedFormats, reason: why))
            say("\(name): not mended: \(why)")
        }
    }

    /// Order and repeated parts, mended by renaming with `--order`; a missing part is reported.
    /// Returns the book as it is after the renames, when there were any.
    private func mendPartsOrder(_ findings: [Finding], name: String, book: Book, into result: inout FileReport) -> Book? {
        guard !findings.isEmpty else { return nil }
        guard let order = options.order else {
            let why = "add --order tracks or --order names to mend"
            for f in findings {
                say(line(name, f))
                result.refused.append(Refusal(fault: f.fault, reason: why))
            }
            say("\(name): \(why)")
            return nil
        }

        // Only a wrong order and repeated parts are mended here; the rest is reported.
        let mendable = findings.filter { $0.fault == .partsOrder || $0.fault == .partDuplicated }
        for f in findings where !mendable.contains(f) {
            let why = f.fault == .partMissing ? "a missing part has to be found and added" : (f.detail ?? "this cannot be mended by renaming")
            result.refused.append(Refusal(fault: f.fault, reason: why))
            say(line(name, f))
            say("\(name): not mended: \(label(f.fault)): \(why)")
        }
        guard !mendable.isEmpty else { return nil }
        do {
            let outcome = try Mender.mendParts(of: book, order: order, dryRun: options.dryRun)
            let verb = options.dryRun ? "would rename" : "renamed"
            for r in outcome.renames { say("\(name): \(verb) \(r.from) to \(r.to)") }
            for t in outcome.trashed { say("\(name): \(options.dryRun ? "would move" : "moved") \(t) to the Trash") }
            result.mended += mendable.map(\.fault)
            if options.dryRun { raise(1); return nil }
            return renamed(book, outcome)
        } catch {
            let why = bookReason(error, in: book)
            for f in mendable { result.refused.append(Refusal(fault: f.fault, reason: why)) }
            say("\(name): not mended: \(why)")
            return nil
        }
    }

    /// The book after a parts mend: its files under their new names, in the new order, without
    /// the ones sent to the Trash.
    private func renamed(_ book: Book, _ outcome: PartsOutcome) -> Book {
        let to = Dictionary(outcome.renames.map { ($0.from, $0.to) }, uniquingKeysWith: { first, _ in first })
        let trashed = Set(outcome.trashed)
        let paths = book.relativePaths.filter { !trashed.contains($0) }.map { to[$0] ?? $0 }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return Book(root: book.root, files: paths.map { book.root.appendingPathComponent($0) })
    }

    // MARK: unmend

    static func trash(_ url: URL) throws -> URL? {
        var trashed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        return trashed as URL?
    }

    func unmend() {
        // Undone in the reverse of the order a mend works in. A part is re-encoded after it is
        // renamed, so its kept original goes by its new name: re-encodes are put back first.
        // Then the parts of books: that restores the names the files' own undo files go by.
        // Then the mends of single files, and after each a re-encode made before that mend.
        let first = walk(options.paths, books: false)
        for p in first.problems { problem(p.path, p.reason) }
        let given = Set(options.paths)
        var reverted: Set<String> = []
        each(first.files) { item in
            // A file whose mend is still to be undone is not done yet.
            switch revertReencode(item, explicit: given.contains(item.display)) {
            case .failed: reverted.insert(item.url.standardizedFileURL.path)
            case .done where (try? FileCheck.exists(undoFileURL(for: item.url))) == false:
                reverted.insert(item.url.standardizedFileURL.path)
            default: break
            }
        }
        each(first.folders) { folder in
            do {
                for journal in try Mender.journals(in: folder.url) { unmendJournal(journal, name: folder.display) }
            } catch { problem(folder.display, reason(error)) }
        }
        let second = walk(options.paths, books: false)
        each(second.files.filter { !reverted.contains($0.url.standardizedFileURL.path) }) {
            let explicit = given.contains($0.display)
            unmendFile($0, explicit: explicit)
            _ = revertReencode($0, explicit: explicit)
        }
    }

    private func unmendJournal(_ journal: URL, name: String) {
        do {
            let stuck = try Mender.unmendParts(journal: journal)
            if stuck.isEmpty {
                say("\(name): the parts are back under their old names")
                unmendReports.append(UnmendReport(file: name, unmended: true, note: nil))
            } else {
                for s in stuck { say("\(name): \(s)") }
                unmendReports.append(UnmendReport(file: name, unmended: false, note: stuck.joined(separator: "; ")))
                raise(1)
            }
        } catch {
            say("\(name): not unmended: \(reason(error))")
            unmendReports.append(UnmendReport(file: name, unmended: false, note: reason(error)))
            raise(1)
        }
    }

    enum Reverted { case none, done, failed }

    /// Puts back the original of a re-encoded file, one with a kept original. When the file has
    /// an undo file too, only when the kept original is the file that mend left (the mend came
    /// first), so the mend can be undone next. `.failed` when trying failed and was reported.
    ///
    /// Nothing says the file at the name is the re-encoded one: a fresh copy may have been put
    /// there since. Named by the user (`explicit`), it is replaced. Found in a folder, it goes to
    /// the Trash first, and when it cannot, nothing is changed.
    private func revertReencode(_ item: Item, explicit: Bool) -> Reverted {
        let fm = FileManager.default
        let kept = Reencode.keptURL(for: item.url)
        let name = item.display
        let undoFile = undoFileURL(for: item.url)
        /// The file being asked about or read, for the problem line.
        var asked = kept
        do {
            guard try FileCheck.exists(kept) else { return .none }
            asked = undoFile
            if try FileCheck.exists(undoFile) {
                let data = try Data(contentsOf: undoFile)
                guard let record = try? JSONDecoder().decode(UndoRecord.self, from: data) else { return .none }
                asked = kept
                guard try SafeUpdate.sha256(of: kept) == record.sha256After else { return .none }
            }
        } catch {
            problem(shown(asked, beside: item), reason(error))
            return .failed
        }
        func refuse(_ why: String) -> Reverted {
            say("\(name): not unmended: \(why)")
            unmendReports.append(UnmendReport(file: name, unmended: false, note: why))
            raise(1)
            return .failed
        }
        // Refused here, before anything goes to the Trash.
        var info = stat()
        guard lstat(kept.path, &info) == 0 else { return refuse(reason(Reencode.RevertError.noOriginal(kept.path))) }
        guard info.st_mode & S_IFMT == S_IFREG else { return refuse(reason(Reencode.RevertError.notAFile(kept.path))) }
        var trashed: URL?
        if !explicit {
            do { trashed = try moveToTrash(item.url) } catch {
                // A share with no Trash, say. Named on its own, the file is replaced without one.
                return refuse("the file at \(item.url.lastPathComponent) could not be moved to the Trash, so nothing was changed. "
                              + "To replace it with the original, name the file on its own: bookmend unmend \(name)")
            }
        }
        do {
            try Reencode.revert(item.url)
            say("\(name): put back the original from before the re-encode")
            // It may be a fresh copy, not the re-encode: it is named by where it was.
            let note = explicit ? nil : "the file that was at \(item.url.lastPathComponent) is in the Trash"
            if let note { say("\(name): \(note)") }
            unmendReports.append(UnmendReport(file: name, unmended: true, note: note))
            return .done
        } catch {
            guard !explicit else { return refuse(reason(error)) }
            // Something did change: the file went to the Trash. When it cannot come back, the
            // line leads with where it is.
            let failed: String
            switch error {
            case Reencode.RevertError.noOriginal(let path): failed = "the original was not found at \(path)"
            case Reencode.RevertError.notAFile(let path): failed = "the original at \(path) is not a plain file"
            default: failed = reason(error)
            }
            let was = "the file that was at \(item.url.lastPathComponent)"
            guard let trashed else {
                return refuse("\(was) is in the Trash. The original could not be put back (\(failed)).")
            }
            do { try fm.moveItem(at: trashed, to: item.url) } catch {
                return refuse("\(was) is in the Trash at \(trashed.path). The original could not be put back (\(failed)), "
                              + "and the file could not be moved back (\(reason(error))).")
            }
            return refuse(reason(error))
        }
    }

    /// The path of a file beside `item`, as the user would write it.
    private func shown(_ url: URL, beside item: Item) -> String {
        item.display.hasSuffix(item.url.lastPathComponent)
            ? item.display.dropLast(item.url.lastPathComponent.count) + url.lastPathComponent : url.path
    }

    private func unmendFile(_ item: Item, explicit: Bool) {
        let name = item.display
        let undoFile = undoFileURL(for: item.url)
        let fm = FileManager.default
        func refuse(_ why: String) {
            say("\(name): not unmended: \(why)")
            unmendReports.append(UnmendReport(file: name, unmended: false, note: why))
            raise(1)
        }
        let isThere: Bool
        do { isThere = try FileCheck.exists(undoFile) } catch { return problem(shown(undoFile, beside: item), reason(error)) }
        guard isThere else {
            if explicit {
                say("\(name): nothing to undo")
                unmendReports.append(UnmendReport(file: name, unmended: false, note: "nothing to undo"))
            }
            return
        }
        let record: UndoRecord
        do {
            record = try JSONDecoder().decode(UndoRecord.self, from: try Data(contentsOf: undoFile))
        } catch {
            return problem(shown(undoFile, beside: item), reason(error))
        }
        do {
            try Undo.revert(item.url, with: record)
            try fm.removeItem(at: undoFile)
            say("\(name): put back as it was before the mend")
            unmendReports.append(UnmendReport(file: name, unmended: true, note: nil))
        } catch UndoError.mendNeverFinished {
            do { try Undo.removeUnfinished(undoFile) } catch { return refuse(reason(error)) }
            say("\(name): \(unfinishedMendText)")
            unmendReports.append(UnmendReport(file: name, unmended: false, note: unfinishedMendText))
        } catch UndoError.fileChangedSince {
            refuse("the file has changed since it was mended, so it was left as it is")
        } catch UndoError.didNotRestore {
            refuse("the file could not be restored exactly, so it was left as it is")
        } catch {
            refuse(reason(error))
        }
    }
}

/// `reason`, for an error from a call on one book: the library's own text says "this folder", and
/// an error in reading a file does not say which.
func bookReason(_ error: Error, in book: Book) -> String {
    if let path = (error as? POSIXError)?.userInfo[NSFilePathErrorKey] as? String {
        let part = zip(book.files, book.relativePaths).first { $0.0.path == path }?.1
        return "\(part ?? (path as NSString).lastPathComponent) cannot be read (\(reason(error)))"
    }
    if case PartsError.undoFirst = error { return "This book has an undo file from an earlier mend. Undo that first." }
    return reason(error)
}
