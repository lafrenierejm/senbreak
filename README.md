# senbreak

`senbreak`, short for "sentence break", is a CLI application to reformat prose in markdown files such that each sentence is given its own line in the markdown source.

This is an implementation of [Semantic Line Breaks](https://sembr.org/).
The intent is to make diffs easier to parse for humans.

- Each sentence is given its own line.
- Independent clauses joined by a semicolon or a colon are also given their own lines, e.g. `Note: see below.` becomes `Note:` and `see below.`
  A colon next to a digit (`3:00`, `Step 1: ...`) is not split.
- A period after a known abbreviation (`Dr.`, `e.g.`, `U.S.`, `No. 5`) does not end a sentence.
  Some abbreviations never do, even before a capitalized word, so `on Main St. Then` stays on one line.
- Applies to paragraphs, lists (numbered and bulleted), and block quotes.
- Does _not_ apply to text in headings, tables, source code, or YAML (`---`) or TOML (`+++`) front matter at the start of the file.
- If the text would become a new block on its own line (e.g. it starts with `#` or `- `), the syntax responsible is backslash-escaped (`\#`, `\-`) so the sentence still renders as text.
  - The `--no-escape` CLI option changes this to leave multiple sentences on a single line if splitting them would require backslash escapes.
- Text is left on its line if adding a newline would change how the document renders even with escaping, e.g. when the clause starts with an HTML tag or a code fence, or sits inside inline `<pre>` HTML.
- The rest of a paragraph is left alone if its text can't be matched back to the source, e.g. after an HTML entity such as `&amp;` or inside a code span that spans lines.
- New line breaks match the line ending of the line being split (`\n` or `\r\n`).

The files to process are provided as CLI arguments.
A path of `-` reads standard input instead, and is reported as `-`.
To process a file named `-`, pass it as `./-`.
A path that leads to the same place as an earlier one (`a.md` and `./a.md`, or a symlink and its target) is skipped, so that file is processed once, under the first path given.
Hard links are separate places, so each one given is checked, and fixed, separately.

- The default output reports the number of errors in each file, exiting 0 only if there are no errors in any file.
  Each missing line break is one error, so a line holding three sentences has two.
- The `--fix` option can be passed to the CLI to apply the changes to the provided files.
  This exits 1 if changes were made and 0 if no changes were needed (i.e. there were no existing errors in any files).
  Nothing is printed for files that were fixed.
  Unless `--in-place` is given, each file is replaced atomically.
  The fixed contents are written to a new file in the same directory, which is then renamed over the original.
  An interrupted run leaves the original intact.
  Because the result is a new file rather than the old one edited in place, only some of the original's properties carry over.
  - It keeps the original's permission bits (its mode, e.g. `0644`).
    Windows has no permission bits.
    There, the new file gets the access control list and attributes that any new file in that directory gets, rather than the original's.
    Use `--in-place` to keep them.
  - A symlink is followed, and the file it points to is replaced.
    The link itself is left as is.
  - Ownership is not kept.
    The new file is owned by the user running `senbreak`, with the group the system gives any new file in that directory.
    Fixing a file owned by someone else, in a directory you can write to, makes it yours.
    The kept permission bits then apply to you instead of the original owner, so a `0600` file that only its owner could read becomes one that only you can read.
    Use `--in-place` to keep the owner.
  - Hard links are not kept.
    The fixed file is only at the path that was given.
    Any other hard link to the original still has the old, unfixed contents.
    To fix every name for such a file, pass each path, replace the extra links with symlinks, or use `--in-place`.
- The `--in-place` option, which requires `--fix`, rewrites each file in place instead of replacing it.
  The file stays the same file, so it keeps its owner, hard links, extended attributes, and ACLs, as well as its permissions.
  This needs write permission on the file itself rather than on its directory.
  It is not crash-safe.
  The new text is written over the old before the file is cut to length, so the file is never left empty, but an interrupted run can leave the new text followed by the end of the old.
  Since rewriting one name for a file rewrites them all, any path to a file already given is skipped, including a hard link, the same file through a bind mount, or a name differing only in case on a case-insensitive file system.
  This uses the device and inode (or volume and file ID) that the OS reports for each file, which `senbreak` asks for on Linux, Windows, macOS, and other platforms where it's linked against libc.
  Elsewhere, files are fixed one at a time with `--in-place` instead, so a file reached by two paths is never rewritten by both at once.
  It has no effect on standard input.
- With `--fix`, standard input can't be rewritten, so its fixed text is written to standard output instead.
  The text is written unchanged if nothing needed fixing, so `senbreak --fix - < in.md > out.md` produces a complete file.
  The exit code is the same as for a file, so it is 1 if the text was changed unless `--exit-zero` is given.
  Nothing is written to standard output if the input can't be read or parsed.
- The `--exit-zero` option instead exits nonzero only if a file cannot be read or parsed, regardless of `--fix` or any errors found.
- The `--max-size-mib` option sets the largest file (or standard input) that will be read, in MiB (default 16).
  A larger file is reported as an error (`StreamTooLong`).
- Invalid arguments exit 2.
- Other than that fixed text, all output, including the per-file error counts, is written to standard error.

## Comparison to Other Tools

| feature                   | senbreak | SemBr           |
| ------------------------- | -------- | --------------- |
| deterministic             | ✓        |                 |
| independent clauses       | ✓        | ✓               |
| dependent clauses         |          | ✓               |
| (non-semantic) list items |          | ✓               |
| filetypes                 | Markdown | Markdown, LaTeX |

[SemBr](https://github.com/admk/sembr) uses transformers to analyze and split text.

## Examples

Given this file:

````markdown
# Release notes. Read carefully.

This release fixes a crash on startup. It also improves error messages.

> The migration is required before upgrading. It only takes a minute.

- Restart the service after upgrading. It will not pick up the new config otherwise.

| Version | Notes                          |
| ------- | ------------------------------ |
| 2.0     | Requires a restart. See below. |

```
# not touched. still one line.
```
````

`senbreak notes.md` reports 3 errors.
The paragraph, the block quote, and the list item each have two sentences sharing one line.
The heading, the table, and the code block are left alone even though they also contain sentence-like text.

Running `senbreak --fix notes.md` rewrites the file to:

````markdown
# Release notes. Read carefully.

This release fixes a crash on startup.
It also improves error messages.

> The migration is required before upgrading.
> It only takes a minute.

- Restart the service after upgrading.
  It will not pick up the new config otherwise.

| Version | Notes                          |
| ------- | ------------------------------ |
| 2.0     | Requires a restart. See below. |

```
# not touched. still one line.
```
````

Only the lines that needed a break were touched.
Block quotes keep their `>` marker on the new line, and list items are continued with spaces matching the marker's width rather than a new `-`.
