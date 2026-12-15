import BookMend
import Foundation

enum Command: String {
    case check, listen, mend, unmend
}

struct Options: Equatable {
    var command: Command
    var paths: [String] = []
    /// The mends selected: the default set, or what `--only` named. Used by `mend` only.
    var mends: Set<Mend> = Options.defaultMends
    /// True when the mends were named with `--only`.
    var onlyGiven = false
    var order: PartOrder?
    var allowReencode = false
    var dryRun = false
    var json = false

    static let defaultMends: Set<Mend> = [.silence, .index, .length, .chapters, .parts]
}

enum ParseResult {
    case run(Options)
    case help
    case version
    /// The message for the user; the exit code is 2.
    case usage(String)
}

func parseArguments(_ arguments: [String]) -> ParseResult {
    var args = arguments[...]
    var command: Command?
    var paths: [String] = []
    var json = false
    var dryRun = false
    var allowReencode = false
    var order: PartOrder?
    var only: Set<Mend>?
    var mendOnly: [String] = []   // the mend-only options seen, for the other commands to refuse

    func value(for name: String, inline: String?) -> String? {
        if let inline { return inline }
        guard let next = args.first, !next.hasPrefix("-") else { return nil }
        args = args.dropFirst()
        return next
    }

    var optionsEnded = false
    while let arg = args.popFirst() {
        if optionsEnded {
            if command == nil {
                guard let c = Command(rawValue: arg) else { return .usage("unknown command \"\(arg)\"") }
                command = c
            } else { paths.append(arg) }
            continue
        }
        if arg == "--" { optionsEnded = true; continue }
        if arg == "-h" || arg == "--help" { return .help }
        if arg == "--version" { return .version }
        if arg.hasPrefix("-") && arg != "-" {
            var name = arg
            var inline: String?
            if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
                name = String(arg[..<eq])
                inline = String(arg[arg.index(after: eq)...])
            }
            switch name {
            case "--json":
                if inline != nil { return .usage("--json takes no value") }
                json = true
            case "--dry-run", "--allow-reencode":
                if inline != nil { return .usage("\(name) takes no value") }
                mendOnly.append(name)
                if name == "--dry-run" { dryRun = true } else { allowReencode = true }
            case "--only":
                mendOnly.append(name)
                guard let text = value(for: name, inline: inline) else { return .usage("--only needs a list, such as --only silence,index") }
                var set = Set<Mend>()
                for word in text.split(separator: ",", omittingEmptySubsequences: false) {
                    guard let m = Mend(rawValue: String(word)) else {
                        return .usage("unknown mend \"\(word)\" in --only (use silence, index, length, chapters, parts or reencode)")
                    }
                    set.insert(m)
                }
                if set.isEmpty { return .usage("--only needs a list, such as --only silence,index") }
                only = set
            case "--order":
                mendOnly.append(name)
                guard let text = value(for: name, inline: inline) else { return .usage("--order needs tracks or names") }
                guard let o = PartOrder(rawValue: text) else { return .usage("--order must be tracks or names, not \"\(text)\"") }
                order = o
            default:
                return .usage("unknown option \(name)")
            }
            continue
        }
        if command == nil {
            guard let c = Command(rawValue: arg) else { return .usage("unknown command \"\(arg)\"") }
            command = c
        } else {
            paths.append(arg)
        }
    }

    guard let command else { return .usage("no command given") }
    var o = Options(command: command)
    o.paths = paths
    o.json = json
    if command != .mend, let first = mendOnly.first {
        return .usage("\(first) is only for mend")
    }
    guard !paths.isEmpty else { return .usage("\(command.rawValue) needs at least one file or folder") }
    if command == .mend {
        o.dryRun = dryRun
        o.allowReencode = allowReencode
        o.order = order
        var mends = only ?? Options.defaultMends
        if only == nil, allowReencode { mends.insert(.reencode) }
        if mends.contains(.reencode) && !allowReencode {
            return .usage("--only reencode needs --allow-reencode, because the original is replaced by a new file")
        }
        o.mends = mends
        o.onlyGiven = only != nil
    }
    return .run(o)
}
