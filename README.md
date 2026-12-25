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

MP3 files are checked for damaged sound, for parts and for a wrong length. Several MP3 files joined end to end often keep the length of the first, so players show a few minutes of a long book and may stop there; the length and the seek table are written again, and the sound is not touched. The index and the chapters are M4B and M4A only.

### How books are found

BookMend sorts the files in a folder into books, so a folder of whole books, one file each, is not taken for one book in parts. Files in the same folder are one book when:

- they have the same album tag;
- their names are the same apart from the numbers in them (`Part 1.mp3`, `Part 2.mp3`);
- or they have track numbers, none repeated.

Disc folders side by side (`CD1`, `CD2`, or `Disc 1`, `Part 2`) are one book, named after the folder that holds them. A file with chapters is always a book of its own. A file that joins no other is a book of its own.

## Usage

```
bookmend check  <files or folders>...
bookmend listen <files or folders>...
bookmend mend   <files or folders>... [--only silence,index,length,chapters,parts,reencode]
                [--order tracks|names] [--allow-reencode] [--dry-run]
bookmend unmend <files or folders>...
```

Common options: `--json`, `-h` or `--help`, `--version`.

- `check` reads the structure of each file, which is fast (an MP3 is read through only when its length looks wrong): an index stored at the end, a wrong length, chapters that disagree or are broken. For each book in parts it also looks for missing, repeated and misordered parts, and mixed formats.
- `listen` also decodes every packet of sound and reports where it is damaged, with the times, how much is lost, and whether the copy is worth replacing.
- `mend` fixes what it can. Without `--only` it does silence, index, length, chapters and parts. Damaged sound is replaced with silence of the same length, so nothing moves. In an MP3 only the frames found damaged are changed, and bytes between frames that are not sound, such as a Lyrics3 block, are left as they are. An MP3 has no index, so that mend is skipped; if you name it in `--only`, BookMend says so on standard error. `--dry-run` says what would change and writes nothing.
- `unmend` puts a file back exactly as it was, puts back the parts of a book under their old names, and puts back the original of a re-encoded file.

Folders are searched, subfolders included, for `.m4b`, `.m4a` and `.mp3` files. Hidden files are left out.

### Undo

Every mend writes `<file name>.bookmend-undo.json` beside the file, and `bookmend unmend <file>` reads it. The undo file is written, and checked to give the original back from the mended copy, before the mended file takes the original's place; if that check fails, nothing is changed. `unmend` refuses if the file has changed since.

While an undo file is there, BookMend will not mend that file again until it is undone. The one exception is an undo file from a mend that never finished (the process stopped after the undo file was written and before the swap): the file is still exactly as it was, so `mend` and `unmend` remove that undo file and say so.

Mending the parts of a book keeps an undo file, `.bookmend-parts-undo.<key>.json`, in the book's folder; `bookmend unmend <folder>` reads every one in that folder and the folders below it, and the `.bookmend-parts-undo.json` that BookMend 0.1.0 wrote too.

### Parts

A book in parts is found as described in [How books are found](#how-books-are-found), and its parts are checked and mended together. Its name in the output is its folder's path; for disc folders, the folder that holds them.

Putting the parts of a book in order, or sending a repeated part to the Trash, needs `--order tracks` (by track number) or `--order names` (by file name). Without it the faults are reported and nothing is renamed. `bookmend unmend <folder>` puts the old names back.

### Re-encoding

Re-encoding loses quality, so it runs only with `--allow-reencode` (alone, or named in `--only reencode`). Without it, mixed formats are reported and nothing is changed.

- A single file whose parts are not all one format is re-encoded whole.
- A book in parts whose parts are not all one format has only the parts that differ re-encoded, to the format most of the book is in (AAC-LC at the sample rate, channels and bit rate of a part in that format). The other parts are not touched. MP3 parts are not re-encoded, and are reported.

Each original is kept beside its file as `<name>.before-bookmend.<ext>`, and there is no undo file. `unmend` puts the original back in place of the re-encoded file; the parts of a book renamed in the same mend get their old names back too. When `unmend` finds the original in a folder, the file at the book's name goes to the Trash first, since a fresh copy may have been put there; if it cannot go to the Trash (a network share may have none), nothing is changed. A file named on its own is replaced without going to the Trash, so `bookmend unmend <file>` puts the original back there.

### Output and exit codes

Plain output is one line per finding, `<path>: <sentence>`, and one line per mend or refusal. `--json` prints an array of `{ "file", "findings", "mended", "refused" }` and nothing else on standard output; each finding has `fault`, `detail`, `spans` and `severity`. The entry for a book in parts also has `files`, its parts in name order, each a path from the book's folder.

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
- The length of an MP3 is checked where the file states one (a Xing, Info or VBRI header) and the header does not fit the file's size. A Xing header with a wrong frame count and a right byte count, or none, is caught only when it is far out. When there is less sound than the header says, the file was probably cut short: that is reported and the header is left alone. A wrong VBRI header, and one in a file whose sample rate changes on the way, is reported and not mended. A missing header is not added.

## Background

Why audiobooks freeze, and how BookMend mends them: [Mending audiobook files](https://gvdb.dev/writing/bookmend-mending-audiobook-files/).

## Related

- [epubmend](https://github.com/gvdb-dev/epubmend): the same idea for EPUB books that will not open or that Kindle refuses
- [Awesome Book Tools](https://awesomebooktools.com/): software and shops for keeping your own ebooks and audiobooks, a list we maintain
- [VoxCarrel](https://voxcarrel.com): a Mac app that keeps ebooks and audiobooks in one library
- [Gleeman](https://gleemanapp.com): a free iPhone player for audiobooks you own

## Licence

Apache 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). The BookMend name and icon are not covered by the licence.
