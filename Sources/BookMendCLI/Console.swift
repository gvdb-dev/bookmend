import Foundation

/// Set by the first Ctrl-C; read between files and while listening.
nonisolated(unsafe) private var interrupted = false

/// The first Ctrl-C asks the run to stop cleanly. A second one ends it at once.
func installInterruptHandler() {
    signal(SIGINT) { _ in
        if interrupted {
            signal(SIGINT, SIG_DFL)
            raise(SIGINT)
        }
        interrupted = true
    }
}

/// Where the command writes. Both closures take text as it is, newlines included.
struct Console {
    var out: (String) -> Void
    var err: (String) -> Void
    /// True when standard error is a terminal, so a progress line may be drawn on it.
    var errIsTTY: Bool
    /// True once the user has asked the run to stop.
    var isCancelled: () -> Bool = { false }

    static var standard: Console {
        Console(
            out: { fputs($0, stdout) },
            err: { fputs($0, stderr) },
            errIsTTY: isatty(fileno(stderr)) != 0,
            isCancelled: { interrupted })
    }
}
