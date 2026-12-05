# 0016: Document information, page labels and attachments: reading, writing and carrying

Status: **built** (2026-12-05): steps A, B and C. Stage 6, from stage 2's leftovers ("carrying document
information, page labels and attachments over"). The three reading items (information, page
labels, attachments) were on the "around the page" list after stage 6; they are brought
forward because carrying needs them.

## Problem

`compose.Builder` makes new documents and imports pages (`importPages`). It can set the document
information (`setInfo`) but has no way to **carry** anything from a source document: a split of a
book loses its title, its page numbering ("iv", "A-3") and its file attachments. And the
library cannot read these three things at all, so a program cannot even show them.

## Proposal

Three small modules, each with a reader, a writer on the `Builder`, and carrying. **Carrying is
opt-in** (new fields of `ImportOptions` that default to off, and explicit methods), because an
import from several documents has no single right answer, and the output of existing programs
does not change.

### 1. Document information (`src/docinfo.zig`)

- `docinfo.read(a, doc) Info`: the entries of the trailer's `/Info` (14.3.3) as UTF-8 (PDFDocEncoding
  or UTF-16BE, by `write.textToUtf8`); dates as stored (`D:...`), not parsed; empty if absent or
  unreadable. Only the eight standard keys (custom keys are not read or carried).
- `Info` is `Builder.Info` moved: the same fields, `Builder.Info` stays as an alias.
- `Builder.setInfoFrom(doc)` sets the builder's information to the source's (replacing any).
  Nothing is carried by `importPages` unless asked: `ImportOptions.info` copies it when the
  builder has none yet (so the first source wins).
- XMP metadata is not read or carried (it may disagree with the information once either is
  changed; a viewer that wants XMP is a later item).

### 2. Page labels (`src/labels.zig`)

- `labels.read(a, doc) Labels`: the `/PageLabels` number tree (12.4.2) as ranges
  `{ first_page, style, prefix, start }` (style: none, decimal, roman upper or lower, letters
  upper or lower). Bounded: at most 8 levels and 100,000 nodes; keys out of order, duplicated or
  negative are skipped; with no tree, one range `{0, decimal, "", 1}` (the default).
- `Labels.label(a, page) []const u8`: the text of page `page`'s label (roman up to 3999,
  letters `a..z, aa..zz`, as 12.4.2 says: 27 is `aa`, 53 is `aaa`; a number past what the style can
  write, or a start under 1, is written as decimal).
- `Builder.setPageLabels(ranges)` writes `/PageLabels` (a flat `/Nums` array). A first range that
  does not start at page 0 gets the default range in front.
- **Carrying:** `ImportOptions.page_labels`: each imported page keeps the label it had in the
  source. Consecutive pages that were consecutive in one source range extend one range; any other
  step starts a new one (`start` set to the source label's number). A source with no labels counts
  as the default range, so its pages keep their numbers `1, 2, 3...` too.

### 3. Attachments (`src/attachments.zig`)

- `attachments.list(a, doc, options) []Attachment`: the files in `/Names /EmbeddedFiles` (7.11.4)
  and, if `options.annotations`, file attachment annotations. Each has the name-tree key, the file
  name (`/UF`, else `/F`), description, MIME type (`/Subtype` of the stream), size and dates from
  `/Params`, and where it came from. At most 10,000, and a name tree of at most 8 levels.
- `attachments.extract(a, doc, attachment, max_bytes) []u8`: the decoded data, bounded
  (`error.TooLarge` past the limit). A file that is itself encrypted by a crypt filter is refused.
- `Builder.attach(name, data, options)`: adds an attachment (a file specification with an
  `/EmbeddedFile` stream, Flate-compressed unless it is small or incompressible) under `/Names
  /EmbeddedFiles`, a flat sorted name tree; a name that is already there gets ` (2)`, ` (3)`.
- **Carrying:** `ImportOptions.attachments` copies the document-level attachments (the file
  specifications and their streams, through `Copy`, so that nothing is decoded). File
  attachment annotations on imported pages already come with the page.

### Limits and safety

Everything read is bounded as above; names and strings are copied; decoded sizes are bounded by the
caller; nothing is executed. Attachments are data: pdf-zig never opens or runs them (the doc
comment says that a program that saves one must not trust its name as a path).

## Steps

A. information (read, `setInfoFrom`, carry); B. page labels; C. attachments. One commit each;
tests from the standard (the examples of 12.4.2 and 7.11), hostile inputs, and a round trip
through `Document.open`; compared with Poppler's `pdfinfo` and `pdfdetach` and with `qpdf` where it opens the file.

## Not here

XMP, custom information keys, associated files (`/AF`), the portfolio `/Collection`, and
attachments that are URLs.

## As built: step A, document information

`src/docinfo.zig` (`Info`, `read`, `isDate`), `Builder.setInfoFrom`, `ImportOptions.info`,
`examples/pdfmeta.zig`, `test/tools/metacheck.py`. As proposed, with these points:

- **`read` returns dates as stored.** Many files write dates in other forms than 7.9.4's (`Wed Feb 22
  05:39:43 2006`) and viewers show them. `setInfoFrom` and `importPages` carry only dates that
  `isDate` accepts; the others are dropped, since `setInfo` writes dates as the standard does.
- **UTF-16LE text with a byte order mark** (`FF FE`, not allowed but written) is read as such by
  `write.textToUtf8`, which every text reader of the library uses; trailing NULs are dropped from the
  information.
- **Known limit:** a file whose damaged trailer cannot be parsed loses its `/Info` (Poppler finds
  it). One in 1,500 of the sample.

**Checked:**

- Against Poppler's `pdfinfo` on two samples of 1,500 files of the maintainer's collection
  (`metacheck.py`, counts only): the six text entries are the same text in 99.7% or more of the files,
  the two dates agree on whether they exist. The differences: the file with an unparseable trailer, and
  a few titles that Poppler seems to take from elsewhere.
- Tests: both text encodings, missing and mistyped values, dates, a round trip through the builder,
  carrying with the first source winning, `setInfoFrom` replacing, UTF-16LE, odd dates.
- Each safeguard removed in turn (`test/tools/mutants-info.py`, 23 changes): 21 caught after tests for
  the date checks; two cannot differ in effect (the length guard in `isDate`, and a defensive UTF-8 check).

## As built: step B, page labels

`src/labels.zig` (`Style`, `Range`, `Labels`, `read`, `format`), `Builder.setPageLabels`,
`ImportOptions.page_labels`, `pdfmeta --labels`, `test/tools/labelcheck.py`. As proposed, with:

- **A range with no `/S` and no `/P` has an empty label** (12.4.2: the number is absent), for every
  page of the range. Some readers (pypdf) write the page number instead.
- A `/P` that is not a string (a name) reads as no prefix.
- Letters stop at 8 repeats (`ZZZZZZZZ`, number 208) and Roman numerals at 3999; past that the number
  is written in decimal. A number past 4,294,967,295 stays at that value.
- Only the `/Nums` form is written (a flat number tree). If the first range does not start at page 0,
  the default range is written in front.

**Checked:**

- Against qpdf's labels, through pikepdf's `Page.label`, on a sample of 3,000 files of the maintainer's
  collection (`labelcheck.py`, counts only): of the files that have labels of their own, all but one
  have the same labels for every page (730 of 731); the one writes `/P` as a name. (pypdf was
  tried first and is not used: it continues numbering from the page index after the first page of a range.)
- Tests: every style and format, the number tree (`/Kids`, `/Limits` ignored, keys out of order, twice
  or past 32 bits, odd `/Nums`, a deep tree, a cycle, more nodes than the limit), `/St` bounds, a round
  trip through the builder, refusal of bad ranges, and carrying: within one range, across two,
  reordered, one page, several imports, earlier labels kept, a failed import, a snapshot restore.
- Each safeguard removed in turn (`test/tools/mutants-labels.py`, 48 changes): all that compile are
  caught, after tests for twelve.

## As built: step C, attachments

`src/attachments.zig` (`Attachment`, `list`, `entries`, `extract`, `isEmbedded`), `Builder.attach`,
`ImportOptions.attachments`, `pdfmeta --attachments`, `test/tools/attachcheck.py`. As proposed, with:

- **Names:** the key of the name tree is `name`; `file_name` is `/UF`, else `/F` (an empty `/UF` is
  skipped). The builder writes both, `/F` as ASCII (anything else becomes `_`), and both keys of `/EF`.
- **Annotations** with `annotations = true` have an empty `name` and the page they are on; the
  annotation's `/Contents` stands for a description the file lacks.
- **`attach`** compresses only when that is smaller, writes `/Size`, an MD5 `/CheckSum`, and `/ModDate`
  and `/Subtype` if given; a refused call (empty or non-UTF-8 text, a name over 4,096 bytes, a description
  over 64 KiB, a media type that is not `type/subtype`, a date that is not 7.9.4's, past 10,000 files, or past
  `Options.max_bytes`) leaves the builder as it was.
- **Carrying** keeps the name (an empty key becomes `file`), numbers a taken name, copies a
  specification written in the tree as an object of its own, and copies shared streams once. A
  carry that fails (past 10,000 files) adds nothing.
- Limits: 10,000 files, 8 levels and 100,000 nodes of the name tree.

**Checked:**

- Tests: files the builder writes and read back (old and new keys), name trees as files write them
  (kids, direct specifications, precedence, what is not a file), annotations, hostile trees (a cycle,
  depth, node and entry limits), bounded and failing `extract`, refusals, and carrying (taken names,
  direct and shared specifications, entries that are not files, the limit, rollback).
- Against pikepdf (qpdf's reader), `attachcheck.py`, on a random sample of 1,500 of 4,000 PDFs on the
  development machine (technical and other documents; counts only): 22 have attachments and **all 22 have
  the same names and sizes of data**; 1,476 have none; 2 could not be compared.
- Each safeguard removed in turn (`test/tools/mutants-attachments.py`, 61 changes): all are caught, after
  tests for seventeen. Two safeguards that could not differ in effect (a limit that `entries`
  already enforces) were removed from the code.
