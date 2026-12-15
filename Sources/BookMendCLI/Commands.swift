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

func undoFileURL(for url: URL) -> URL {
    url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".bookmend-undo.json")
}

private let partsJournalName = ".bookmend-parts-undo.json"

final class Runner {
    let options: Options
    let console: Console
    var exitCode: Int32 = 0
    var reports: [FileReport] = []
    var unmendReports: [UnmendReport] = []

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

    /// A file that cannot be read: said on standard error, and the run goes on.
    func problem(_ path: String, _ why: String) {
        console.err("\(path): \(why)\n")
        raise(2)
    }

    func run() -> Int32 {
        if options.command == .unmend { unmend() } else {
            let found = walk(options.paths)
            for p in found.problems { problem(p.path, p.reason) }
            switch options.command {
            case .check: for item in found.files { check(item) }; for book in found.books { checkBook(book) }
            case .listen: for item in found.files { listen(item) }; for book in found.books { checkBook(book) }
            case .mend: for item in found.files { mend(item) }; for book in found.books { mendBook(book) }
            case .unmend: break
            }
        }
        if options.json {
            console.out(options.command == .unmend ? jsonText(unmendReports) : jsonText(reports))
        }
        return exitCode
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
            heard = try listenThrough(item)
        } catch { return problem(item.display, reason(error)) }
        report(item.display, quick + heard.findings.filter { f in !quick.contains { $0.fault == f.fault } })
    }

    func checkBook(_ book: Item) {
        do { report(book.display, try Parts.findings(in: book.url)) } catch { problem(book.display, reason(error)) }
    }

    func report(_ path: String, _ findings: [Finding]) {
        reports.append(FileReport(file: path, findings: findings))
        for f in findings { say(line(path, f)) }
        if !findings.isEmpty { raise(1) }
    }

    /// The listen-through at full pace, with a progress line on standard error when it is a terminal.
    func listenThrough(_ item: Item) throws -> ListenResult {
        guard console.errIsTTY else { return try ListenThrough.findings(for: item.url) }
        var last = -1
        let result = try ListenThrough.findings(for: item.url, progress: { fraction in
            let percent = Int(min(1, max(0, fraction)) * 100)
            if percent != last {
                last = percent
                console.err("\r\(item.display): listening \(percent)%")
            }
        })
        if last >= 0 { console.err("\r\u{1B}[K") }
        return result
    }

    // MARK: mend

    /// The mends for a single file: parts belong to the folder.
    var fileMends: Set<Mend> { options.mends.subtracting([.parts]) }

    func mend(_ item: Item) {
        let name = item.display
        let findings: [Finding]
        do { findings = try QuickCheck.findings(for: item.url) } catch { return problem(name, reason(error)) }
        var result = FileReport(file: name, findings: findings)
        defer { reports.append(result); if !result.refused.isEmpty { raise(1) } }

        if let notHandled = findings.first(where: { $0.fault == .notHandled }) {
            let why = notHandled.detail ?? "this file is not handled"
            result.refused.append(Refusal(fault: .notHandled, reason: why))
            say("\(name): not mended: \(label(.notHandled)): \(why)")
            return
        }
        guard !fileMends.isEmpty else { return }

        do {
            let heard = fileMends.contains(.silence) ? try listenThrough(item) : nil
            let undoFile = undoFileURL(for: item.url)
            if FileManager.default.fileExists(atPath: undoFile.path) {
                // An earlier mend is still undoable: only refuse when this one would change the file.
                let probe = try Mender.mend(item.url, only: fileMends, dryRun: true, listen: heard)
                guard let fault = probe.mended.first ?? probe.refused.first?.0 else { return }
                let why = "an earlier mend can be undone first: bookmend unmend \(name)"
                result.refused.append(Refusal(fault: fault, reason: why))
                say("\(name): not mended: \(why)")
                return
            }
            let outcome = try Mender.mend(item.url, only: fileMends, dryRun: options.dryRun, listen: heard)
            result.mended = outcome.mended
            result.refused = outcome.refused.map { Refusal(fault: $0.0, reason: $0.1) }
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
            if let record = outcome.undo {
                do {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    try encoder.encode(record).write(to: undoFile, options: .atomic)
                } catch {
                    let why = "mended, but the undo file could not be written (\(reason(error)))"
                    result.refused.append(Refusal(fault: outcome.mended.first ?? .notHandled, reason: why))
                    say("\(name): \(why)")
                }
            }
        } catch let error as SafeUpdateError {
            refuse(&result, name, reason(error))
        } catch let error as Reencode.Refused {
            refuse(&result, name, reason(error))
        } catch {
            problem(name, reason(error))
        }
    }

    private func refuse(_ result: inout FileReport, _ name: String, _ why: String) {
        result.refused.append(Refusal(fault: result.findings.first?.fault ?? .notHandled, reason: why))
        say("\(name): not mended: \(why)")
    }

    // MARK: mend, parts of a book

    func mendBook(_ book: Item) {
        guard options.mends.contains(.parts) else { return }
        let name = book.display
        let findings: [Finding]
        do { findings = try Parts.findings(in: book.url) } catch { return problem(name, reason(error)) }
        var result = FileReport(file: name, findings: findings)
        defer { reports.append(result); if !result.refused.isEmpty { raise(1) } }
        guard !findings.isEmpty else { return }

        guard let order = options.order else {
            let why = "add --order tracks or --order names to mend"
            for f in findings {
                say(line(name, f))
                result.refused.append(Refusal(fault: f.fault, reason: why))
            }
            say("\(name): \(why)")
            return
        }

        // Only a wrong order and repeated parts are mended here; the rest is reported.
        let mendable = findings.filter { $0.fault == .partsOrder || $0.fault == .partDuplicated }
        for f in findings where !mendable.contains(f) {
            let why = f.fault == .partMissing ? "a missing part has to be found and added" : (f.detail ?? "this cannot be mended by renaming")
            result.refused.append(Refusal(fault: f.fault, reason: why))
            say(line(name, f))
            say("\(name): not mended: \(label(f.fault)): \(why)")
        }
        guard !mendable.isEmpty else { return }
        do {
            let outcome = try Mender.mendParts(in: book.url, order: order, dryRun: options.dryRun)
            let verb = options.dryRun ? "would rename" : "renamed"
            for r in outcome.renames { say("\(name): \(verb) \(r.from) to \(r.to)") }
            for t in outcome.trashed { say("\(name): \(options.dryRun ? "would move" : "moved") \(t) to the Trash") }
            result.mended = mendable.map(\.fault)
            if options.dryRun { raise(1) }
        } catch {
            let why = reason(error)
            for f in mendable { result.refused.append(Refusal(fault: f.fault, reason: why)) }
            say("\(name): not mended: \(why)")
        }
    }

    // MARK: unmend

    func unmend() {
        // Folders first: putting parts back restores the names the files' own undo files go by.
        let first = walk(options.paths)
        for p in first.problems { problem(p.path, p.reason) }
        for folder in first.folders where FileManager.default.fileExists(atPath: folder.url.appendingPathComponent(partsJournalName).path) {
            unmendFolder(folder)
        }
        let second = walk(options.paths)
        let given = Set(options.paths)
        for item in second.files { unmendFile(item, explicit: given.contains(item.display)) }
    }

    private func unmendFolder(_ folder: Item) {
        let name = folder.display
        do {
            let stuck = try Mender.unmendParts(in: folder.url)
            if stuck.isEmpty {
                say("\(name): the parts are back under their old names")
                unmendReports.append(UnmendReport(file: name, unmended: true, note: nil))
            } else {
                for s in stuck { say("\(name): \(s)") }
                unmendReports.append(UnmendReport(file: name, unmended: true, note: stuck.joined(separator: "; ")))
                raise(1)
            }
        } catch {
            say("\(name): not unmended: \(reason(error))")
            unmendReports.append(UnmendReport(file: name, unmended: false, note: reason(error)))
            raise(1)
        }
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
        guard fm.fileExists(atPath: undoFile.path) else {
            let kept = Reencode.keptURL(for: item.url)
            if fm.fileExists(atPath: kept.path) {
                refuse("it was re-encoded, so there is no undo file; the original is at \(kept.path) and nothing was changed")
            } else if explicit {
                say("\(name): nothing to undo")
                unmendReports.append(UnmendReport(file: name, unmended: false, note: "nothing to undo"))
            }
            return
        }
        let record: UndoRecord
        do {
            record = try JSONDecoder().decode(UndoRecord.self, from: try Data(contentsOf: undoFile))
        } catch {
            return problem(undoFile.path.replacingOccurrences(of: item.url.path, with: name), reason(error))
        }
        do {
            try Undo.revert(item.url, with: record)
            try fm.removeItem(at: undoFile)
            say("\(name): put back as it was before the mend")
            unmendReports.append(UnmendReport(file: name, unmended: true, note: nil))
        } catch UndoError.fileChangedSince {
            refuse("the file has changed since it was mended, so it was left as it is")
        } catch UndoError.didNotRestore {
            refuse("the file could not be restored exactly, so it was left as it is")
        } catch {
            refuse(reason(error))
        }
    }
}
