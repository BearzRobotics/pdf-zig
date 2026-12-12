# 0030: Tagged structure and reading order

Status: **taken** under the maintainer's instruction of 2026-12-10 for the items after 0.14.0:
write the design, take the recommended option, record it and go on. The maintainer has not read
this text.

## Problem

A tagged PDF (ISO 32000-1, 14.7 and 14.8) says what its content is and in which order to read it:
headings, paragraphs, lists, tables, figures with alternate text, the language of a passage. pdf-zig
reads none of it. `text.extract` guesses a reading order from positions; a viewer's text-to-speech,
selection across columns and accessibility tree, and the checks of PDF/UA (the next item), all need
the structure itself.

## Proposal

**`structure.zig`**, read-only:

- `structure.read(a, doc, list)` gives a `Tree` from the catalog's `/StructTreeRoot`: elements with
  their type as written (`S`) and as the standard types know it (through `/RoleMap`, to a depth of
  8), `/ID`, `/T`, `/Lang`, `/Alt`, `/ActualText`, `/E`, the page (`/Pg`, inherited from the
  parent), the raw attribute dictionaries (`/A`, with class names resolved through `/ClassMap`), and
  the children in order: elements, **marked-content references** (page, MCID, and the form
  XObject when the content is in one) and object references (annotations and XObjects, with the
  page).
- `Tree.marked` (the catalog's `/MarkInfo`): whether the file says it is tagged, and whether it
  says its tags are suspect.
- Hostile input: elements are visited once, by object number, so loops end; depth at most 64,
  elements at most 200,000, children of one element at most 100,000, the text of attributes is not
  copied. Anything beyond is left out and `Tree.truncated` says so.

**Marked content in the display list.** `display.Text` gets `mcid` and `owner`: the MCID of the
innermost marked-content sequence that has one, and the form XObject (object number, 0 for the
page) whose content stream opened it. The interpreter keeps them with the `hide` flag it already
has for each sequence. Images and paths are not tagged in the list: a figure is read through its
element's `/Alt`.

**Reading order.** `structure.order(a, tree, page, list)` walks the tree depth first and gives, for
one page, the pieces in reading order: each a text run of the display list (its command index) or
an element with alternate text (a figure with no text of its own), under the element they belong
to. `structure.text` joins them as text: a line break between blocks (paragraphs, headings, list
items, table rows, captions), a tab between table cells, a space between runs of one block that
are not already separated; `/ActualText` of an element replaces what is under it; a figure gives
its `/Alt`. Runs without an MCID (artifacts, or content the tags forgot) are **not** in the
tagged text: that is what a tagged file says about them. `Tree.covers(page, list)` reports whether
every text run of the page is reached, so a caller can fall back to `text.extract` when the tags
are partial, or when `/MarkInfo` does not say `/Marked true`.

**Examples.** `pdftext -tagged` prints the tagged text of each page, falling back to the guess
for a page whose tags do not reach all of its text, and `pdfinfo` says whether the file is tagged
and its language.

## Not in this item

Writing tags (a new document, or adding tags to an old one) belongs with PDF/UA. Role-specific
checks (heading levels, table headers) are for PDF/UA too. Structure destinations, `/IDTree` and
`/ParentTree` lookups (from content to structure) are not built: forward reading needs neither.
Tagged content in a form XObject drawn several times is read once per drawing.

## Choices taken

1. **Read-only first,** as for the other parts of the standard: reading is what viewers need now.
2. **Text runs, not glyphs,** are the unit of the order: a run has one MCID, and the glyph
   positions stay where the display list has them.
3. **Untagged content is left out of tagged text,** with `covers` to decide what to do, rather
   than guessing where it goes.
4. **Standard types** after `/RoleMap` are given as strings, not an enum: PDF 2.0 and applications
   add types, and a caller compares what it knows.

## Steps

One commit each, with tests and a safeguard check.

- **A.** `display.Text.mcid` and `owner`, set by the interpreter.
- **B.** `structure.zig`: the tree, role mapping, limits, `/MarkInfo`.
- **C.** Reading order, `text`, `covers`; the example programs; documents.

## Testing

Hand-built files (the structure is small enough to write out): nesting and order, an MCID reused
on two pages, content in a form XObject, `/RoleMap` chains and loops, `/K` as integer, dictionary
and array, loops through `/P` and `/K`, a tree at the depth and size limits, and out-of-range
MCIDs. A comparison over the maintainer's collection needs their agreement and reports counts only.
