import Foundation

/// The one piece of BookMend's writing that test fixtures use: putting a new `moov` into a
/// file the way a mend does. Not for users' files: it changes the file in place, so it is
/// `package` access, seen by the fixtures and never by users of the library.
package enum FixtureSupport {
    /// Writes `moov` (a whole box whose chunk offsets are those of the file as it is) where the
    /// index is, using the following `free` box or rewriting the file with offsets moved.
    package static func write(moov: Data, into url: URL) throws {
        try MovieWriter.write(moov: moov, into: url, placement: .whereItIs)
    }
}
