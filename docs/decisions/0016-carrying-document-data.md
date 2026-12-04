# 0016: Document information, page labels and attachments: reading, writing and carrying

Status: **proposed** (2026-12-04). Stage 6, from stage 2's leftovers ("carrying document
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
