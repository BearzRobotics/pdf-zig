# Handoff: what the DKDE viewer needs from pdf-zig

For the Claude (or person) updating the viewer in the `dkde` repository. The maintainer
starts that work when they are ready, after other projects of theirs are done. It says
what changed in the library and **which features the viewer needs to add**.

Work on pdf-zig does not change viewer code: it only records here what the viewer needs.

**This file is kept up to date by whoever changes pdf-zig:** anything that needs work in
the viewer is added here in the same commit. Last updated 2026-12-07, for pdf-zig 0.12.0.

Read `dkde`'s own `ai/AGENTS.md` and docs first. Its rules govern that repository. Do not
push or release unless asked. The maintainer is "they" if a pronoun is needed. For this
library read `README.md`, `docs/architecture.md` and `docs/CHANGELOG.md`; where those and
this file differ, they are right about what pdf-zig does.

## 1. Update to the newest release

Take **whatever pdf-zig release is newest when you start**, not a version named here:

    gh release list --repo BearzRobotics/pdf-zig
    zig fetch --save=pdf <URL of that release's .tar.gz asset>

Then read every section of `docs/CHANGELOG.md` newer than the version `dkde` pins now.

**What was checked on 2026-11-27.** `dkde` master (`161b555`) pinned pdf-zig **0.2.2**.
A copy of that commit, pointed at pdf-zig 0.4.0's code by a path dependency, built with
`zig build -Dapp=pdf` without any source change, and `zig build test -Dapp=pdf` gave 178
passed, 2 skipped. **The viewer itself was not run.** Compiling says nothing about the
changes in behaviour below. `dkde` may have moved on: check again.

## 2. Behaviour that changed since 0.2.2

Go through these against the viewer's code. The change log has the full list.

### One place found that is now wrong

`src/pdf/session.zig`, `addBookmark` (line 248 at `161b555`) turns "points from the top
of the page" into user space as `p.crop_box.y1 - t`. Since 0.4.0 a page can have a
`/UserUnit`: user space units are `p.user_unit` points long, so it has to be
`p.crop_box.y1 - t / p.user_unit`. (The comment there also assumes unrotated pages. To
be right for every page, apply the inverse of `pdf.interp.baseMatrix(p)` to the point.)

### Check the rest

- **`/UserUnit` (0.4.0).** `Page.displaySize`, `DisplayList.base` and
  `interp.baseMatrix` include it. Never apply it again. `Page.crop_box` and `media_box`,
  annotation and widget rectangles and link rectangles stay in user space. Sizes passed to
  `annot.addInk` and `addFreeText` are points on the page. A search found no other
  `UserUnit` handling in `src/pdf` or `src/pdfrender`.
- **Forms (0.3.0).** A password field's value is no longer saved, so do not read it back
  after filling. Choice fields store the export value. A list box or a combo box that is
  not editable gives `error.NotAnOption` for other text: offer only its options.
  `form.Field.comb` is new (0.3.1). Widgets written directly inside another object give
  `error.DirectObject`.
- **Annotations (0.3.0).** Non-finite or huge numbers give `error.BadGeometry`.
  `annot.remove` also removes the popup. Squiggly underlines are drawn as a zigzag.
- **Limits (0.3.0).** A page over a work limit gives `error.LimitExceeded`. Show that the
  page could not be drawn; do not treat the file as unreadable.
- **Text (0.3.0).** Reading order and spacing differ in places. Check anything that
  compares extracted text or counts characters, such as the "is this a scan" threshold in
  `src/pdf/ocr.zig` (`scanned_below`).
- **New error cases (0.5.0).** `form.Error` has `NotMultiSelect`; `compose.Error` has
  `BadValue` and `PathOpen`. Extraction now includes the values of fields that had no
  saved appearance.
- **New error cases (0.6.0).** `write.Error` has `UnfinishedFonts`; `form.Error` and
  `annot.Error` have `MissingGlyph`, `FontNotForForms` and `BadFont`.
- **Repeated dictionary keys (0.6.0).** In a file that repeats a key, the last one now
  counts. Nothing to change; before this, edits to such a file could be unseen elsewhere.
- **Passwords (0.3.1).** UTF-8 passwords with non-ASCII characters now work. Pass what the
  user typed.

## 3. Features to add now (in pdf-zig 0.4.0 to 0.6.0)

The viewer needs to add these. None needs new drawing code.

| Feature | pdf-zig | In the viewer |
|---|---|---|
| Say when a page is incomplete | `DisplayList.incomplete` | The viewer did not read it at `161b555`. Show a small notice |
| (0.5.0) Fields and marks without a stored appearance | Drawn by default (`interp.Options.generate_appearances`) | Nothing to add. Text extraction and search now include those fields' values; check anything that counts characters |
| (0.5.0) **Add:** multi-select lists | `form.setChoices`; `Field.multi_select` and `Field.selected` | Let a list with `multi_select` take several choices, and show all of `selected` (`value` is only the first). `form.Error` has the new `NotMultiSelect` |
| (0.5.0) **Add:** reset a form | `form.reset(&upd, field)` for one field | A "reset form" command: loop over the fields in one update; skip push buttons, signatures (`WrongKind`) and read-only fields (`ReadOnly`) |
| (0.5.0) **Add:** flatten a form | `flatten.widgets(&upd, page)` for each page, in one update | A "flatten" command: warn that fields can no longer be edited, and that **it hides nothing**, since the earlier version stays in the file. Show how many widgets were kept (hidden ones and signatures). `error.UnreadableContent` and `error.TooLarge` mean the page cannot be flattened. Handle the new error set |
| (0.5.0) Create documents | `draw.Canvas`, `compose.Builder.addPage` and `setInfo` | Only if the viewer or another program is to make PDFs, such as saving images as a PDF. Nothing needed for display. `compose.Error` has the new `BadValue` and `PathOpen` |
| (0.5.0) **Add:** stamps | `draw.Canvas` sized with `page.displaySize()`, `draw.Stamp.place(page, &canvas, .over or .under)`, then `finish` before `upd.write` | Watermarks and page numbers. For OCR results, one invisible `textWith` per word with `fit_width` (for text beyond WinAnsi, an embedded font that has the characters (0.6.0); right-to-left and shaped scripts still need OCRmyPDF). `.under` is hidden on scans. Handle `draw.StampError` |
| (0.6.0) **Add:** forms and text boxes in any left-to-right script | `form.setTextWith`, `setChoicesWith`, `resetWith`, `annot.addFreeTextWith`, `setContentsWith` with a `form.Typeface` (`truetype.Font` and one `draw.Embedder` per update; call `finish` before `upd.write`) | When what the user types is not all in WinAnsi (`draw.Font.covers` on a built-in font says), fill with a font that has it (`.covers` again); the viewer chooses the font. Handle `MissingGlyph`, `FontNotForForms`, `BadFont`, and `write.Error.UnfinishedFonts`. Editing a text box made this way needs the typeface again |
| (0.6.0) Text in any left-to-right script on drawn pages and stamps | `truetype.Font.init`, then `draw.Font{ .embedded = &font }` | Offer a TrueType font where text goes beyond Western European (`font.covers`). For OCR text layers in those scripts, a font that has the characters is needed. `compose.Error` and `draw.StampError` have the new `BadFont` |
| (0.5.0) Say why a page may look wrong | `DisplayList.omissions`: a flag for each thing left out or approximated | Name the ones that change what is seen (`soft_mask`, `shading`, `no_appearance`; up to 0.11.0 also `group` and `text_clip`) in the notice (`jbig2` is set only up to 0.8.0; see the JBIG2 section). `no_unicode` only affects search and copy |
| Clickable links | `link.list(arena, &doc, list, page)`: rectangle in user space, and a page, a URI, a named action or `unsupported` | Hit-test with the inverse of `baseMatrix`, as annotations are. **A URI is untrusted:** open only schemes you choose (`http`, `https`, `mailto`), show the address, and ask first. Never run `file:` or anything else |
| What the file asks at opening | `viewer.read(arena, &doc, list)`: `page_layout`, `page_mode`, the `ViewerPreferences` flags (`hide_toolbar`, `hide_menubar`, `hide_window_ui`, `fit_window`, `center_window`, `display_doc_title`), `non_full_screen_page_mode`, `direction` (`l2r`/`r2l`), `print_scaling`, `duplex`, `pick_tray_by_pdf_size`, `num_copies`, `print_page_ranges` (0-based, inside the document), and `open`: a place (`page`) or the action's kind, as `link.Target` | These are requests. Honour the ones you can (`direction` for side-by-side pages, `display_doc_title` for the window title, `open` for the first view) and ignore the rest. Nothing is run: `open` of `JavaScript`, `Launch` or `GoToR` is only a name, and a `URI` is untrusted as for links |
| Layers | `layers.list(arena, &doc)`: each group's `num`, `name`, `intent`, default `on`, `locked`, `usage` (view, print, export), the file's `order` (nested, with labels) and `radio_groups`. Toggle with `renderer.setLayer(num, on)` (false when locked or unknown; turning one on turns off the others in its radio group) and read with `renderer.layerOn(num)`. `interp.Options.layer_event` (`view`, `print`, `export_`) picks the automatic usage rules | The toggle lasts for the renderer and the file is not changed. Render the page again after a toggle. Show `order` as the tree if it is there, else the list. Visibility expressions (`/VE`) and `/OCMD` policies are applied when drawing |
| **Add:** edit bookmarks (0025, A) | `outline.rename(&upd, num, title)`, `outline.move(&upd, num, parent, before)` (parent null for the top level; before null for last), `outline.addUnder(&upd, parent, page_num, title, top)`; `outline.remove` as before. Item numbers are `outline.Item.num` | Rename, drag to move and add-as-child commands. Errors: `NoSuchItem` (a number that is not an outline item, or a `before` that is not a child of the new parent) and `WouldLoop` (an item into itself or below itself). The update is not changed by a refused call, so keep going after one. Counts of open and closed items are kept right |
| **Add:** shapes, lines, stamps, links; change annotations (0025, B) | `annot.addShape(.square or .circle)`, `addLine` (arrow ends), `addStamp` (a `StampName`), `addLink` (a URI or a page); `setColor`, `setBorder`, `setRect` for any annotation (rectangles are displayed-page, like the other `add` calls); `remove` now takes replies and their popups too | Drawing tools, a stamp menu, make-link. A moved line, ink or markup keeps its shape in proportion. For kinds this library does not draw, a viewer fits the old appearance to the new rectangle. Errors: `BadGeometry`, `NoSuchAnnotation`, `DirectPage`. A `URI` is limited to printable ASCII |
| Edit password-protected files (0025, D) | `write.Update.init` accepts an encrypted document that was opened with its password; the output stays encrypted | Allow editing where it was refused. **A permissions bit in the file is not enforced**: respect `/P` if you want to. Signing still gives `error.Encrypted`. `compose` import from an encrypted source still needs `allow_decrypted_output` unless the new document is encrypted |
| **Add:** save a copy with a password (0025, E) | `compose.Builder.init(gpa, .{ .encryption = .{ .io = io, .user_password, .owner_password, .permissions } })`, then `importPages` and `write`. AES-256 only. `attachments_only` encrypts just the attached files | A "protect with password" command. The copy carries what `importPages` carries, not the whole original (signatures, tags and metadata are lost), so say so. `attachments_only` is read by few programs (Poppler cannot save such an attachment): do not offer it unless asked for |
| Owner password and `/EFF` are read (0025, E) | `Options.password` may be the owner password; `doc.crypt.?.owner` tells | Nothing to do; with the owner password the permission bits need not be respected |
| **Do:** normalise passwords (0025, F) | The library applies SASLprep's character mapping only, not Unicode NFKC | Normalise a typed password to NFKC (GLib: `g_utf8_normalize(s, -1, G_NORMALIZE_ALL_COMPOSE)`) before giving it to the library, both to open and to set a password; if it fails, try the text as typed |
| **Add:** certificate-encrypted files (0025, G; `-Dopenssl=true`) | `openssl.RecipientKey.fromPkcs12(bytes, password)` or `fromPem`; keep it in place and pass `.certificate = key.certificate()` in `Document.Options`. Without it the file gives `UnsupportedEncryption`; with a key that is no recipient's, `PasswordRequired` | On `UnsupportedEncryption`, offer "open with a certificate" (a file chooser and the file's password). Try it only then: other unsupported files give the same error. `doc.crypt.?.recipient_permissions` has the permission bits |
| Extract, delete, reorder, merge, split, rotate pages | `compose.Builder` | See below |
| (next) **Add:** sound, video and 3D (0027, A) | `media.list(arena, &doc, page)`: each annotation's `kind`, `rect`, `items` (a `stream` for `media.extract`, or an `external` name or address), `sound`, `movie` settings, the 3D `view` | Mark the rectangle and play or save the data with the viewer's own player. Types and names are the file's claims. Do not open or fetch an `external` one without asking |
| (next) **Add:** presentation (0027, B) | `pages.presentation(&doc, page)`: `display_time` and `transition` | In full-screen mode, play the transition and advance after the time |
| (next) **Add:** thumbnails | `image.thumbnail(&doc, page)`, then `image.decode` | Only as a placeholder: a stored thumbnail may not match the page |
| (next) **Add:** article threads | `thread.list(arena, &doc, list)`: each thread's `title` and `beads` (page index, rectangle) | A "follow article" command that steps through the beads |
| (next) **Add:** portfolios | `portfolio.read(arena, &doc)`: `view`, `initial`, `columns`, `sort`, `entries` (by the attachment's name) | For a portfolio, show the attachment list with these columns instead of the cover page |

### Flattening could destroy text (fixed in 0.8.0)

Up to 0.7.0, `flatten.widgets` could turn Greek and other non-WinAnsi field text into `?`
and remove the field. With the fix:

- Such widgets stay. **If `Result.unencodable` is not zero, tell the user** that those
  fields were not flattened.
- To flatten them, use `flatten.widgetsWith(&upd, page, .{ .embedder = &fonts, .font =
  &face })` with a TrueType font that has the characters (read-only fields too), and call
  `fonts.finish()` before writing. Handle `FontNotForForms` and `TooManyObjects`. Push
  button captions and over-long values stay even then.
- `setText` still draws `?` on screen for such text: use `setTextWith`.
- **Files already flattened by an older version** keep the `?`. The earlier text is in the
  file's earlier revision, if the file was saved as an incremental update and not
  rewritten.

### Signatures (0.7.0)

`signature.list` (see `README.md`) tells the viewer who is *claimed* to have signed, which
bytes are covered and what changed afterwards. **Listing verifies nothing.** Without the
checks of 0.8.0 below, the viewer must never show a signature as valid, with a check mark,
or in a colour that reads as approval. Wording such as "Signature present, not verified"
is safe.

- Show `claims` as claims. They and field names are untrusted text: strip control and
  text-reordering characters, as `examples/pdfsigs.zig` does.
- For unsound coverage, say that the signature cannot be relied on, with the defect.
- For `after == .changed`, say that the file changed after signing, even when
  `objects` is empty, and offer to open `signedRevision` as its own document. Do not say
  whether the change was allowed. A signed revision can itself hide content that a later
  change reveals, so do not call it "what the signer saw".
- An empty list does not mean the file was never signed.
- Pass the document's password in `Options`. Listing reopens the file once per signature,
  so do not run it on the UI thread.

### Checking signatures (0.8.0, experimental)

Needs the `openssl` build option and OpenSSL 3.5 (see `README.md`). A program that includes
OpenSSL should be distributed under LGPL version 3 or later. Whether `dkde` takes that on
is the maintainer's decision. **None of this has been reviewed by anyone but its author;
say so where the viewer shows results.**

1. `verify.check(arena, &doc, s, backend.verifier())`: are the signed bytes `intact`,
   `altered` or `not_checked`? `intact` says nothing about who signed.
2. `trust.check(...)` (see `README.md`): `chain` and `revocation`, two separate answers.

Rules for the interface:

- **Never fold the answers into one "valid".** Show integrity, who signed and revocation
  apart, with coverage and what changed afterwards from the listing.
- `not_checked` (either step) is neither good nor bad. `revocation = .not_checked` **does
  not mean "not revoked"**, and is the usual answer, since nothing is fetched.
  `not_revoked.as_of` says how old the data is.
- If `certificate_bound` is false, the name shown may not be the one the signer used.
- Say what time was checked (`Report.time` and `time_from`). The time a signer claims
  proves nothing.
- **What to trust is the user's choice.** pdf-zig reads no system store and trusts no
  certificate it was not given. Never add a certificate to the trusted ones because a
  file carries it. Anchors for signers and for time stamps are separate lists.
- Leave `accept_unchecked_time_stamps` off unless the user is told what it means
  (`trust.Options`).
- Checking hashes the file once per signature and time stamp: not on the UI thread.
- Fetching CRLs and OCSP responses would be the viewer's network request, passed in
  `Options.crls` and `.ocsps`. pdf-zig does not say which addresses to ask. Treat any
  address taken from a certificate as untrusted, and ask the user first.

### Signing (0.8.0, experimental)

`sign.sign` with `backend.SigningKey` (see `README.md`; rules in
`docs/decisions/0007-creating-signatures.md`). `examples/pdfsign.zig` is a whole use.

- **Keys:** the user chooses a PKCS #12 or PEM file. Remember its path; do not copy it
  without asking. If the viewer offers to keep it, use `$XDG_DATA_HOME/dkde/signing/`
  (`~/.local/share/dkde/signing/`), directory 0700, files 0600, still encrypted. **Not
  `~/.ssh`.** Never store the password; wipe the viewer's own copy after loading.
- Sign only on an explicit action, showing which file, key and certificate.
- Write to a new file, or beside the target and rename (`createFileAtomic`). Save
  unsaved edits first and sign the saved result; reopen it afterwards. Later edits must
  stay incremental updates, and will show as changes after signing.
- Give `time` as the present. For a visible signature draw a `draw.Canvas` of the
  widget's size as seen (points; width and height swap on pages turned 90 or 270).
  pdf-zig adds no text or mark. Do not draw one that claims validity.
- Show refusals in words. `error.CertificationForbids`, `CertificationNeedsField`,
  `FieldLocked` and `SeedValueRequires` mean the document does not allow it, or pdf-zig
  cannot tell. `WrongPassword`, `UnsupportedKey`, `KeyMismatch`, `WrongPurpose` and
  `CertificateNotValid` are about the key. Under a certification only an existing empty
  field can be signed (`form.Field.num`).
- **Time stamps** are optional: the viewer supplies `sign.TimeStamper` and makes the HTTP
  request (`Content-Type: application/timestamp-query`, RFC 3161 3.4) to a service the
  user chose. Bound the response size and time. With a stamper set, a failure means no
  signature, never one without the stamp.
- Do not call the PAdES option conformant: that has not been checked.

### Vertical writing (0.10.0)

Fonts with a vertical CMap are now placed vertically (`Text.vertical`):

- **Draw every glyph at `(glyph.x, glyph.y)`** of the run, in text space like `x`, where
  `y` was always 0. Nothing else changes for horizontal text. A glyph drawn from the
  font's own outlines needs only this.
- A glyph's `advance_y` is its vertical displacement in em units (negative downward),
  and `origin_x` and `origin_y` its position vector. **If you draw another font's glyph
  for it** (the font is not embedded), place it by the pen, not by `(x, y)`, which is
  where the original glyph's horizontal origin lies: pen = `(x + origin_x * size, y +
  origin_y * size)`, and centre the substitute glyph on it.
- `omissions.vertical_text` is no longer set: remove any notice that rests on it.
- Selection and search boxes from `text.layout` already follow vertical glyphs. Text
  comes out one column after another, right to left, and **a page that mixes vertical
  and horizontal text gives all of one direction first** (the horizontal first).

### Predefined CMaps (0.10.0)

- Pass `.cmaps = @import("pdf_cjk").provider()` in `Document.Options` (build with the
  `cjk` option) so that fonts with `90ms-RKSJ-H`, `UniJIS-UCS2-H` and the like are read.
  **Carry `pdf_cjk.notice()` (Adobe's BSD-3-Clause text) with your licences.**
- `omissions.cmap` is set when a font's CMap was not found: show it as you do other
  omissions. Glyph `cid`s are now right for these fonts; their Unicode comes with step C.

- With step C, `Glyph.text` is filled for fonts that have no `ToUnicode`. A font that is not
  embedded can be drawn from a system font chosen by `Font.collection` (`Adobe-Japan1` and so
  on), glyph by `Glyph.text`. `pdf_cjk.notice()` now has two of Adobe's licence texts.

### Text of more fonts (after 0.10.0, not yet released)

- No new fields. `Glyph.text` is now right for more fonts: embedded Type 1 and CFF fonts with
  no `/Encoding` (TeX documents), Symbol and ZapfDingbats (`font.symbol_font` is set when their
  built-in encoding is used; `names[code]` are their glyph names, `a20` and `alpha`), codes of
  MacExpertEncoding, and glyph names that join characters (`f_f_i`: `text` has all of them).
- Small capitals and old-style figures give the plain character in `text` (`Asmall` is `A`).
  A viewer that draws a substitute font by `text` still has to choose a small-capital glyph
  itself, from `names[code]`.
- Widths of the two symbol fonts are real now (they were all 0.6 em).

### Page operations

`compose.Builder` writes a **new** document; it never changes the open one. Read
`docs/architecture.md`, "New documents", and `examples/pdfpages.zig`.

- Import all pages wanted from one document in **one** `importPages` call, or links
  between them are lost and fonts are copied twice.
- Write beside the target and rename over it (`createFileAtomic`), as the example does.
- The source file's undo history does not carry into the new file.
- Tell the user what is **not carried**: title and other document information, page
  labels, attachments, accessibility tags, scripts, signatures, links to other files, and
  web-link bookmarks.
- **Never present deleting pages as redaction.** Shared images and fonts, and the values of
  fields that also sit on kept pages, can remain.
- An encrypted source gives `error.Encrypted`. Only set `allow_decrypted_output` after the
  user agrees that the new file will have **no password**.
- Form fields from merged files may be renamed (`name_2`).

### JPEG (not yet released)

**`image.decode` returns pixels for JPEG**, sequential and progressive, images and soft masks, where it
returned `.codec` before (decision 0028).

- It still returns `.codec` (name `DCTDecode` or `DCT`) for arithmetic, lossless and 12-bit
  data, so keep the viewer's JPEG path.
- To keep using the viewer's own library for all JPEG (it is likely faster: ours has no
  vector code and its speed is not yet measured), call
  `image.decodeWith(doc, allocator, img, .{ .jpeg = false })`.
- Decoding takes time: not on the UI thread.

### Tagged structure (not yet released)

`pdf.structure` reads the tags (decision 0030), for text-to-speech, selection in reading order and
an accessibility tree. `structure.read(arena, doc, page_list)` gives the tree or null; `order(arena,
tree, page_index, &display_list)` gives one page's text runs (display list command indices) in tag
order, with `uncovered` (runs no tag reaches). Each `display.Text` has `mcid`, `owner` (the form
XObject that opened the sequence, 0 for the page) and `artifact`. Use the tagged order only when
`isTagged` and `uncovered == 0`; `text(...)` turns it into text. Read-only: dkde needs nothing to
keep working.

### JPX (not yet released)

**`image.decode` returns pixels for JPEG 2000** (`JPXDecode`), images and soft masks, where it
returned `.codec` before (decision 0029). Samples come as 8 bits; the dictionary's `/ColorSpace`
decides how they are read, else the file's own colour specification, else the number of channels.
`/Decode` is ignored for JPX (table 89); `/SMaskInData` takes alpha from the file's opacity channel.

- It still returns `.codec` (name `JPXDecode`) for components of more than 16 bits, part 2
  extensions, a colour space that wants other channels than the file has, and data that reaches a
  limit. Keep the viewer's JPX path. ICC profiles inside the file are not used.
- A cut-short or damaged file gives what could be decoded (missing tiles show mid-grey).
- To keep using the viewer's library, call `image.decodeWith(doc, allocator, img, .{ .jpx = false })`.
- Decoding takes time and memory (the whole image is decoded at once, one thread): not on the UI
  thread. It is about 1.7 times slower than OpenJPEG (decision 0029), so the viewer's library may be the better choice for large scans.

### JBIG2 (0.9.0)

pdf-zig now decodes most JBIG2 itself. **`image.decode` returns pixels for it**, where
it returned `.codec` before. What to check in the viewer:

- It still returns `.codec` (name `JBIG2Decode`) for Huffman or MMR coding, halftones,
  colour, one rare template, **and data that reaches one of pdf-zig's limits** (a book
  that shares one huge set of symbols between its pages can). Keep whatever
  `src/pdfrender/render.zig` does for that (it read `/JBIG2Globals` at `161b555`; whether
  it can decode JBIG2 was not checked).
- **Treat such data as unscreened and hostile:** it may reach a limit because it was
  made to use up time or memory. The viewer's decoder needs limits of its own.
- `error.BadImage` (damaged data) now comes for JBIG2 too, and the viewer gets no data
  to try itself. Show that the image could not be drawn. `error.TooBig` still means that
  the image's own size is over pdf-zig's limit.
- Decoding takes time and memory: not on the UI thread.
- `DisplayList.omissions.jbig2` is no longer set. Remove any notice that rests on it.
- Pending masks (`Pixels.pending_mask`) now come for JBIG2 only in the cases above.

## 4. Display list changes: drawing work

New kinds of drawing show only when the viewer draws them. `drawCommands` in
`src/pdfrender/render.zig` appeared to switch over every `display.Command` without a
catch-all at `161b555`, so a new command should stop the build. Keep it that way: no
`else` branch.

| In release | Change | Viewer work |
|---|---|---|
| 0.4.0 and earlier | The check build of section 1 needed no drawing change | none known |
| 0.5.0 | No new drawing command. Generated appearances use the existing ones | none |
| 0.6.0 | No new drawing command | none |
| 0.7.0 | No new drawing command | none |
| 0.8.0 | No new drawing command | none |
| 0.9.0 | No new drawing command | none |
| 0.10.0 | Vertical writing (decision 0010): `Glyph.y`, `Text.vertical` | Draw every glyph at `(x, y)` |
| 0.11.0 | No new drawing command | none |
| 0.12.0 | **Mesh shadings** (decision 0021): `Shading.kind` can be `.mesh`, with `Shading.triangles`, each three points and RGB colours | Fill each triangle with its corner colours interpolated linearly, **in order**. Draw without anti-aliasing or slightly enlarged, or seams show. `coords` and `stops` are empty. It is used by `sh` commands and by shading paints alike; `background` and `bbox` apply as before. `omissions.shading` now means one could not be built |
| 0.12.0 | **Groups and soft masks:** new commands `begin_group` (`display.Group`) and `end_group` | See below the table. `omissions.group` is no longer set and `omissions.soft_mask` only when a mask could not be read |
| 0.12.0 | `/Matte` is taken out of image pixels; `PendingMask` has a `matte` field | Nothing, if the viewer passes `pending_mask` back to `image.withMaskSamples` as given. Build a `PendingMask` of its own and it must copy `matte` |
| 0.12.0 | **Text clipping:** new command `clip_text` (`runs`, each a `display.Text`), where a text object that used modes 4 to 7 ends. `omissions.text_clip` is no longer set | Intersect the clip with the union (nonzero) of the outlines of every glyph of every run, placed as for `text`, until `restore`. If no glyph has an outline, do not clip. The runs were also given as `text` commands, which paint them for modes 4 to 6: do not paint from `clip_text`. A Type 3 font never clips, and is now painted in mode 7 |
| next | **ICC and calibrated colour** is converted by pdf-zig: `color.Space` has a new case `.icc`, and `omissions.color_profile` is new | Nothing for paths, text, shadings or `image.decode`: their RGB is now right. Code that looks at `Image.space` (to pick how a JPEG is decoded, say) must use `components()` and handle `.icc`; always convert decoded samples with `image.fromSamples` |
| next | **Default colour spaces and output intents** are applied; `interp.Options.output_intent` (on) says whether `DeviceCMYK` is shown with the file's printing profile | Nothing is needed. A setting to turn it off is optional |
| next | **Overprinting and transfer functions**: `overprint: ?display.Overprint` (`nonzero`, `inks`) and `transfer: ?*const display.Transfer` on fill, stroke, text, image and shading commands; text also has `stroke_overprint` | Nothing is needed: both may be ignored, as on screen so far. A print preview would blend with `inks`, and apply `transfer` to the composited colour |
| next | **`ActualText`** is used for text: the first glyph of a replaced stretch has it in `Glyph.actual`, the others none (`Glyph.replacement`); `Glyph.meaning()` gives what to read | Nothing if text comes from `text.layout` or `text.extract`. Code that collects `Glyph.text` itself for search or copying should use `meaning()`. Drawing keeps using `text` and the codes |
| 0.12.0 | **Licence:** `LGPL-2.1-or-later WITH Simple-Library-Usage-exception` | To use the exception when linking statically: give prominent notice with each copy that pdf-zig is used, and show its copyright ("Copyright (c) 2026 Dakota James Owen Keeler") if the viewer shows copyright notices |
| next | **Actions** of every type are read (`pdf.action.Reader`): of the document, pages, annotations, fields and bookmarks, with their triggers, and the document's scripts. `link.list` is unchanged | Nothing is needed. To act on them: the library performs none, so ask before opening a URI or a file, and never launch one. `ResetForm`, `Hide`, `SetOCGState` and `Named` are the ones a viewer can safely do itself. Running scripts comes later (`pdf_js`) |
| next | **Form scripts** can be run: `pdf_js` (`-Djs=true`), `Session.create`, `open`, `dispatch`; changes and requests come back and nothing is performed (0026) | To use it: send keystrokes, commits, clicks and page events; apply each change (value, formatted text, display, read only) and decide on each request; run the timers. Save with `pdf_js.apply`; the core has `form.setTextShown` for a formatted text. **Run the scripts in a worker:** `Options.isolation` has no default. Make the viewer its own worker (a hidden argument that calls `pdf_js.worker.run`) and pass `.{ .worker = &.{ self_path, "--that-argument" } }`. `error.TimeLimit` and `error.WorkerFailed` mean the scripts are gone for this document: say so, keep the document open, and start a new session only if the user asks. Dialog functions are called in the viewer's process |

**Drawing groups (0.12.0).** At `begin_group` start a new layer the size of the clip, draw what
follows into it, and at the matching `end_group` paint the layer once onto what is below, with
`alpha`, `blend` (a PDF blend mode name) and the mask. Groups nest, also with `save` and `restore`.

- `isolated` true: the layer starts transparent. False happens only when something inside blends
  with what is below: start the layer with a copy of it, and remove that backdrop from the result
  before compositing (ISO 32000-1 11.4.4). Treating it as isolated is a visible but modest error.
- `knockout`: each object replaces earlier ones of the same group where they overlap (11.4.6).
  Ignoring it is rarely seen.
- `mask`: draw `mask.commands` into a layer of their own; for `.luminosity` first fill it all over
  with `mask.backdrop`, for `.alpha` start transparent. A point's mask value is the layer's alpha,
  or `0.3 R + 0.59 G + 0.11 B`, then `mask.transfer[value * 255]` if there is a table. Multiply the
  group's layer by it. The same `*SoftMask` can come many times: cache its rendering by pointer and
  zoom. Mask lists can hold groups with masks of their own (at most 12 deep).
- Objects under a soft mask each come in a group of one, so there can be many small groups: size
  each layer to what it holds.

## 5. Features to add as pdf-zig gains them

These are the maintainer's priorities for pdf-zig, in order. pdf-zig will do the file
work; the viewer will need an interface for each. Details follow here as they are built.

1. **Forms:** several list entries, reset, flatten and blank fields are in 0.5.0 (section 3).
2. **Creating documents:** drawing on new and existing pages is in 0.5.0, embedded
   TrueType fonts for pages, forms and text boxes in 0.6.0 (section 3).
3. **Signatures:** listing is in 0.7.0; checking and signing are in 0.8.0 (section 3).
   **Which certificates to trust is the application's decision.** Never show "valid" for
   anything less than a full check.
4. **Scans:** pdf-zig decodes most JBIG2 (0.9.0, section 3) and JPEG (section 3, not
   yet released) and JPX (section 3, not yet released).

Later: Chinese, Japanese and Korean character data will be an **optional module** that
the viewer has to add to its build to get that text.

## 6. Check your work

- `zig build test -Dapp=pdf`, then run the viewer on real files: rotated pages, a form,
  an annotated file that you save and reopen, an encrypted file and a scan.
- Test bookmark and annotation positions on a page with `/UserUnit 2`.
- `zig-out/bin/pdfsvg` (in pdf-zig) shows what its display list holds, to tell a library
  fault from a drawing fault. Report library faults in pdf-zig, with a small file.
