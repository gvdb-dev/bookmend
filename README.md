# BookMend

BookMend finds and mends damaged or malformed audiobook files (M4B, M4A and MP3). It looks for damaged sound, mixed formats, an index stored at the end of the file, a wrong length, chapters that disagree or are broken, and missing, duplicated or misordered parts.

BookMend comes from [VoxCarrel](https://voxcarrel.com).

## Install

```
swift build -c release
cp .build/release/bookmend /usr/local/bin/
```

BookMend needs macOS 15 and has no dependencies.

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
- `mend` fixes what it can. Without `--only` it does silence (damaged sound is replaced with silence of the same length, so nothing moves; in an MP3 only the frames found damaged are changed, and bytes between frames that are not sound, such as a Lyrics3 block, are left as they are), index, length, chapters and parts. `--dry-run` says what would change and writes nothing.
- `unmend` puts a file back exactly as it was.

Folders are searched, subfolders included, for `.m4b`, `.m4a` and `.mp3` files. Hidden files are left out.

### Undo

Every mend writes `<file name>.bookmend-undo.json` beside the file, and `bookmend unmend <file>` reads it. The undo file is written, and checked to give the original back from the mended copy, before the mended file takes the original's place; if that check fails, nothing is changed. `unmend` refuses if the file has changed since. While an undo file is there, BookMend will not mend that file again until it is undone. Mending the parts of a folder keeps `.bookmend-parts-undo.json` in the folder; `bookmend unmend <folder>` reads that.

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

A file that cannot be read is reported on standard error as `<path>: <reason>`, and the run goes on to the next.
