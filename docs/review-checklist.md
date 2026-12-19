# Review checklist

Read before merging a change. Each line is a mistake found in this code before, judged
at a real library: 5,000 books and 50,000 files on an external drive or a NAS, a 2 GB
M4B with 300 chapters, a book in 300 MP3 parts.

## Speed

1. Work repeated per item: no file opened, parsed, listed or stat'ed again inside a loop
   over books, files or packets when one read would do.
2. Searching a list inside a loop: no `contains`, `first(where:)` or `filter` over a long
   list inside a loop over a long list.
3. Redoing everything: a change to one book redoes that book, not the library.
4. Loading everything: audio is streamed, never read whole into memory, and never mapped (a
   drive that goes ends the program); sizes from a file never decide an allocation without a cap.
5. Many small writes: no whole file rewritten per item.
6. Long work can report progress and be stopped.

## Files and errors

7. Errors that disappear: no `try?` on a read whose empty result is later written back.
8. A perfect setup is not assumed: a drive unplugged, a full disk, an SMB share with no
   Trash, iCloud Drive's own Trash, a drive back under a new name, NFC and NFD names.
9. One rule, one place: what counts as a book, an audio file, a part or an undo file is
   decided once; the CLI does not copy it.
10. Things that only grow: anything kept beside the books (undo files, kept originals,
    working copies) has a way to be found and cleared.

## Input from outside

11. Audio files are hostile: every number from a file (sizes, counts, durations,
    timescales) is checked before it is used; float to integer conversions go through
    the safe helper; a bad file fails that book, never the program.
12. Undo files are input too: a path or Trash place in one is checked before anything
    moves, one entry at a time.
13. Stored formats carry a version and old records still read and undo.
14. Never destroy the file at a name: put a file aside (Trash) before another takes its
    name, and say where it went.
15. Messages are true: "nothing was changed" or "everything was put back" only when it is
    so.

## Tests

16. A change to a main operation keeps or adds its scale test with a time limit.
17. A speed change is compared against the old behaviour on the same input.
