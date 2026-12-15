<img src="docs/bookmend-icon.png" width="128" alt="">

# BookMend

You are halfway through an audiobook and it freezes, at the same spot, in every player you try. Usually a few packets of sound are damaged, or the file's own index or chapters are wrong. BookMend finds the fault and mends the file in place: damaged sound is replaced with silence of exactly the same length, so nothing moves and your place and chapters stay where they were. You can always get the original back.

BookMend is a command line tool and a Swift library for M4B, M4A and MP3 files. It comes from [VoxCarrel](https://voxcarrel.com).

## Install

With Homebrew:

```
brew install --cask gemglobalventures/tap/bookmend
```

Or download the signed and notarised build from [GitHub Releases](https://github.com/gvdb-dev/bookmend/releases).

Or build it from source:

```
swift build -c release
cp .build/release/bookmend /usr/local/bin/
```

BookMend needs macOS 15 or later, runs on Apple silicon and Intel, and has no dependencies.

## What it finds and mends

- **Damaged sound**, where players freeze, skip or stop. It is replaced with silence of the same length.
- **Mixed formats**: parts of a book, in one file or in several, that are not all one format. These are re-encoded, but only when you ask.
- **An index stored at the end** of the file, which makes players slow to open it. It is moved to the front.
- **A wrong length**: the length stored in the file does not match the sound. It is corrected.
- **Chapters that disagree or are broken**. They are cleaned up and written back.
- **Missing, repeated or misordered parts** of a book kept as several files. The order is mended by renaming, a repeated part goes to the Trash, and a missing part is reported.

MP3 files are checked for damaged sound and for parts. The index and the length are M4B and M4A only.

## Usage

```
bookmend check  <files or folders>...
bookmend listen <files or folders>...
bookmend mend   <files or folders>... [--only silence,index,length,chapters,parts,reencode]
                [--order tracks|names] [--allow-reencode] [--dry-run]
bookmend unmend <files or folders>...
```

Common options: `--json`, `-h` or `--help`, `--version`.

- `check` reads the structure of each file, which is fast: an index stored at the end, a wrong length, chapters that disagree or are broken. For a folder holding more than one audio file (a book in parts) it also looks for missing, repeated and misordered parts, and mixed formats.
- `listen` also decodes every packet of sound and reports where it is damaged, with the times, how much is lost, and whether the copy is worth replacing.
- `mend` fixes what it can. Without `--only` it does silence, index, length, chapters and parts. Damaged sound is replaced with silence of the same length, so nothing moves. In an MP3 only the frames found damaged are changed, and bytes between frames that are not sound, such as a Lyrics3 block, are left as they are. On an MP3 the index and length mends are skipped; if you name them in `--only`, BookMend says so on standard error. `--dry-run` says what would change and writes nothing.
- `unmend` puts a file back exactly as it was.

Folders are searched, subfolders included, for `.m4b`, `.m4a` and `.mp3` files. Hidden files are left out.

### Undo

Every mend writes `<file name>.bookmend-undo.json` beside the file, and `bookmend unmend <file>` reads it. The undo file is written, and checked to give the original back from the mended copy, before the mended file takes the original's place; if that check fails, nothing is changed. `unmend` refuses if the file has changed since.

While an undo file is there, BookMend will not mend that file again until it is undone. The one exception is an undo file from a mend that never finished (the process stopped after the undo file was written and before the swap): the file is still exactly as it was, so `mend` and `unmend` remove that undo file and say so.

Mending the parts of a folder keeps `.bookmend-parts-undo.json` in the folder; `bookmend unmend <folder>` reads that.

### Parts

Putting the parts of a book in order, or sending a repeated part to the Trash, needs `--order tracks` (by track number) or `--order names` (by file name). Without it the faults are reported and nothing is renamed.

### Re-encoding

Re-encoding loses quality, so it runs only with `--allow-reencode` (alone, or named in `--only reencode`). Without it, mixed formats are reported and nothing is changed.

- A single file whose parts are not all one format is re-encoded whole.
- A book in parts (a folder) whose parts are not all one format has only the parts that differ re-encoded, to the format most of the book is in (AAC-LC at the sample rate, channels and bit rate of a part in that format). The other parts are not touched. MP3 parts are not re-encoded, and are reported.

Each original is kept beside its file as `<name>.before-bookmend.<ext>`, and there is no undo file. `unmend` tells you where the original is and changes nothing.

### Output and exit codes

Plain output is one line per finding, `<path>: <sentence>`, and one line per mend or refusal. `--json` prints an array of `{ "file", "findings", "mended", "refused" }` and nothing else on standard output; each finding has `fault`, `detail`, `spans` and `severity`.

| Exit | Meaning |
| --- | --- |
| 0 | nothing found, or everything asked for was mended |
| 1 | faults found, or something was not mended |
| 2 | a usage error, or a file that cannot be read |
| 130 | stopped with Ctrl-C before the end of the run |

A file that cannot be read is reported on standard error as `<path>: <reason>`, and the run goes on to the next.

## Using the library

Add the package to your `Package.swift` and depend on the `BookMend` product. The command line tool is built on the same three steps:

```swift
import BookMend
import Foundation

let book = URL(fileURLWithPath: "Book.m4b")

// Reading the structure is quick.
for finding in try QuickCheck.findings(for: book) {
    print(finding.sentence)
}

// Listening decodes every packet of sound, so it takes a while on a long book.
let heard = try ListenThrough.findings(for: book)
for finding in heard.findings {
    print(finding.sentence)
}

// Mend what can be mended. The undo record is written beside the file first.
let outcome = try Mender.mend(book, listen: heard)
print("mended:", outcome.mended)
for (fault, reason) in outcome.refused {
    print("not mended:", fault, reason)
}
```

## Limits

- Damage in the first two or three packets of a file cannot be told from the decoder's start-up, so it is not seen.
- A damaged MP3 frame header is not reported yet.

## Background

Why audiobooks freeze, and how BookMend mends them: [Mending audiobook files](https://gvdb.dev/writing/bookmend-mending-audiobook-files/).

## Licence

Apache 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
