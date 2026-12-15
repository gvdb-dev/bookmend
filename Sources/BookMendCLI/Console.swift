import Foundation

/// Where the command writes. Both closures take text as it is, newlines included.
struct Console {
    var out: (String) -> Void
    var err: (String) -> Void
    /// True when standard error is a terminal, so a progress line may be drawn on it.
    var errIsTTY: Bool

    static var standard: Console {
        Console(
            out: { fputs($0, stdout) },
            err: { fputs($0, stderr) },
            errIsTTY: isatty(fileno(stderr)) != 0)
    }
}
