# pdf-zig

A PDF library for Zig, built on `std.Io`, for the DKDE PDF viewer. It reads the
file structure and turns pages into a **display list** (paths, text, images, shadings)
that a renderer draws; it draws nothing itself. It also finds text on the page, reads
bookmarks, links and form fields, and writes annotations, bookmarks and form values as an
incremental update, and signs files. It can also make new documents from blank pages and from pages of
others, with new pages you draw yourself. Zig 0.17.1, no dependencies.

> **Security notice:** pdf-zig's security has **not been vetted or reviewed** by anyone
> independent of its author, an AI model (Claude). This includes the parsing of hostile
> files, decryption, signature verification and signing. Its tests and fuzzing are no substitute.
> Do not rely on it where a wrong answer or a crash matters.

Written from ISO 32000-1:2008 (see `docs/decisions/0001-architecture.md`).

```zig
const pdf = @import("pdf");

var doc = try pdf.Document.openReader(gpa, &reader.interface, .{});
defer doc.deinit();

const list = try pdf.pages.PageList.build(&doc);          // every page, in order
const page = pdf.pages.page(&doc, list, 0).?;             // sizes, rotation, resources

var rend = pdf.Renderer.init(&doc, .{});                  // reusable across pages
defer rend.deinit();
var dl = try rend.render(gpa, page);                      // the display list
defer dl.deinit();
for (dl.commands) |cmd| switch (cmd) { ... };             // draw it

const text = try pdf.text.extract(gpa, &dl, .reading);    // or just the text
```

`Renderer.Options.graphics = false` returns only the text runs: several times faster and
a fraction of the memory, for search and extraction.

## Text positions, bookmarks, annotations and forms

```zig
// Where every glyph is: select, copy and search on the displayed page.
var lay = try pdf.text.layout(gpa, &dl);                  // text + a box per glyph
defer lay.deinit(gpa);
const at = lay.offsetAt(x, y);                            // byte offset nearest a point
var found: std.ArrayList([2]u32) = .empty;
try lay.find(gpa, "needle", &found);                      // byte ranges of matches
try lay.rectsFor(gpa, from, to, &rects);                  // one rectangle per line

// The document outline ("bookmarks"), as a tree.
const items = try pdf.outline.read(arena, &doc, list);

// The links of a page: a rectangle and a target (a page, a URI, a named action).
const links = try pdf.link.list(arena, &doc, list, page);

// Edits are an incremental update appended to the file; the original bytes stay.
var upd = try pdf.write.Update.init(gpa, &doc);
defer upd.deinit();
_ = try pdf.annot.addMarkup(&upd, page, .highlight, rects.items, .{ .contents = "why" });
_ = try pdf.annot.addNote(&upd, page, x, y, .{ .contents = "a note" });
_ = try pdf.outline.add(&upd, page.num, "A bookmark", null);
const fields = try pdf.form.fields(arena, &doc, list);
try pdf.form.setText(&upd, fields[0], "Dakota");
try upd.write(gpa, &writer.interface);                    // original file + the update
```

| Module | What it does |
|---|---|
| `text.layout` | reading-order text with a box for every glyph; hit testing, search ranges and per-line rectangles |
| `outline` | reads the bookmark tree (named destinations too); adds and removes bookmarks |
| `action` | reads the actions and scripts of a file, running none |
| `link` | reads a page's links. It follows none: a URI is untrusted text, so check its scheme before opening it |
| `write` | serializes objects; appends an incremental update with a classic table or a cross-reference stream. Encrypts what it adds to an encrypted file. Refuses files that had to be repaired on open |
| `annot` | reads annotations; adds highlights, underlines (straight or squiggly), strike-outs, notes, ink and text boxes with appearance streams; edits and removes them |
| `form` | finds AcroForm fields (groups, check boxes, radio groups, choices); fills text, check box, radio, combo and list fields |

Form limits: a filled text field or list box gets a new appearance with the widget's
background, border and rotation. It uses the font `/DA` names if that font can write the
text, else Helvetica; characters outside WinAnsi draw as `?` (`/V` keeps the full text).
**For other characters, fill with an embedded font** (`form.setTextWith` and
`annot.addFreeTextWith`, with a `form.Typeface` and `draw.Embedder.finish` before saving);
a missing character is then an error instead of `?`.
A comb field gets one character per cell, with dividing lines if it has a border colour.
A filled widget keeps only its normal appearance: an old pressed one would show the old
value. The value of a password field is not stored in the file. A choice field stores the
option's export value, and only an editable combo box takes other text. `setChoices`
selects several entries where the list allows it, and `reset` gives a field its default
value. `flatten.widgets` turns a page's fields into page content; it keeps hidden fields
and signatures, and the old values stay inside the file. It also keeps, and counts in
`unencodable`, widgets whose text WinAnsi Helvetica would turn into `?`;
`flatten.widgetsWith` flattens those with an embedded font. Signature fields are listed, not
filled; XFA forms are not read; no scripts run.

## Signatures

```zig
// Allocate from an arena. `password` is the one the document was opened with.
for (try pdf.signature.list(arena, &doc, list, .{})) |s| {
    // s.claims: name, date, reason, location, contact. Anyone can write anything there.
    switch (s.coverage) {
        .sound => {},                      // all of a revision but the signature's own value
        .unsound => |defect| _ = defect,   // why the byte range cannot be relied on
    }
    switch (s.after) {                     // .unknown, .nothing or .changed
        .changed => |c| _ = c.objects,     // added, replaced and removed objects
        else => {},
    }
    const signed = pdf.signature.signedRevision(&doc, s); // open it to show that revision
}
```

**Listing verifies nothing.** `signature.list` checks no digest, certificate or chain, so
a listed signature may be forged, and sound coverage alone says nothing about who signed or
whether the signed bytes were altered. pdf-zig never judges whether later changes are
allowed. Do not show any of this as "valid". Checking takes the two further steps below.

`verify.check` (**experimental**) hands a signature to a verifier and reports whether the
signed bytes are intact, altered or not checked. **Even `intact` says nothing about who
signed:** no certificate is checked, so the name on it is unproven.

The optional module `pdf_openssl` is such a verifier, on OpenSSL 3.5 or later. Ask for it
with the build option, and import it beside `pdf`:

```zig
const dep = b.dependency("pdf", .{ .target = target, .optimize = optimize, .openssl = true });
exe.root_module.addImport("pdf_openssl", dep.module("pdf_openssl"));
```

```zig
const report = try pdf.verify.check(arena, &doc, s, @import("pdf_openssl").verifier());
```

The optional module `pdf_cjk` (`-Dcjk=true`, fetches Adobe's CMap resources, BSD-3-Clause)
holds the predefined CMaps of Chinese, Japanese and Korean fonts. Pass
`.cmaps = @import("pdf_cjk").provider()` to `Document.open`, and carry `pdf_cjk.notice()`
with your licences.

A second, separate step asks whether the signer's certificate leads to someone **you**
trust. pdf-zig has no list of its own and does not read the system's:

```zig
const backend = @import("pdf_openssl");
const trusted = try pdf.trust.check(arena, &doc, signatures, s, report, backend.verifier(), backend.judge(), .{
    .anchors = &.{my_authority_der},
    .time_stamp_anchors = &.{my_time_stamp_authority_der},
    .now = now_in_seconds_since_1970,
});
```

`trusted.chain` and `trusted.revocation` are separate answers. Revocation is judged from
what is at hand (what you pass, what the file and the signature carry); **pdf-zig fetches
nothing, and `not_checked` does not mean "not revoked".** `not_revoked.as_of` says how old
the data is. The rules err towards `not_checked`: for example, CRLs that cover only part
of an authority's certificates cannot show that one is not revoked.

`trusted.time` is the time the answers are for: the present, or an earlier one proved by a
time stamp, which is how a signature can still be trusted after its certificate expires.
`signatures` is the list from `signature.list`, since a later signature over the document
may be such a time stamp. A time stamp is used only if its authority reaches one of
`time_stamp_anchors` and **data at hand shows it was not revoked in a way that voids it**;
`accept_unchecked_time_stamps` relaxes that last part. `trusted.stamps` says what became
of each. The time a signer claims is never used. **Experimental.**

It needs the OpenSSL development files to build (`libssl-dev` on Debian and Ubuntu). It
checks `adbe.pkcs7.detached`, `adbe.pkcs7.sha1`, `ETSI.CAdES.detached`, `ETSI.RFC3161`
time stamps and `adbe.x509.rsa_sha1`. A time stamp's `stamped_time` is only as good as the
certificate that signed it, which is not checked. For CAdES, integrity and the named
certificate are checked, not what its profiles further require. A program
that includes OpenSSL should be distributed under LGPL version 3 or later (see
`docs/decisions/0006-signatures.md`).

### Signing

`sign.sign` writes the file with a signature added; every earlier byte stays as it was.
The signer is an interface, so **pdf-zig never sees a private key**. With `pdf_openssl`:

```zig
const backend = @import("pdf_openssl");
var key = try backend.SigningKey.fromPkcs12(p12_bytes, password);   // or fromPem
defer key.deinit();
try pdf.sign.sign(gpa, &doc, .{
    .time = now_in_seconds_since_1970,                     // claimed; pdf-zig has no clock
    .claims = .{ .reason = "agreed" },                     // all optional
}, key.signer(), &out.writer);                             // `key` must stay in place
```

- By default the signature is invisible, in a new field, as `adbe.pkcs7.detached`. For a
  visible one, give `appearance`, a canvas of the widget's size, and a rectangle in
  `field`; `field = .{ .existing = num }` signs an empty field instead. `certify` makes
  the first signature a certification.
- `format = .cades_detached` writes `ETSI.CAdES.detached`, following what ETSI EN 319
  142-1 asks of PAdES baseline B-B, and B-T with a time stamp. **No conformance is
  claimed:** no independent validator has checked it.
- A `time_stamper` is your function from an RFC 3161 request to the response.
  **pdf-zig makes no network requests.** The signer checks that the answer is a time
  stamp of this signature, not that its authority is to be trusted.
- It refuses encrypted and repaired files, and wherever it cannot tell that a
  certification, a field lock or a field's seed values allow the signature.
- Keys are RSA of 2048 bits or more, or ECDSA on P-256, P-384 or P-521. A certificate
  that does not match the key, has expired, or says it is for something else is refused.
- Sign last: to change a file and sign it, write the change, open the result and sign
  that. **Experimental.**

## Drawing new pages

```zig
var canvas = try pdf.draw.Canvas.init(gpa, 595, 842);     // points, from the top left
defer canvas.deinit();
try canvas.setFill(.{ .rgb = .{ 0.9, 0.9, 0.95 } });
try canvas.rect(36, 36, 523, 48);
try canvas.fill(.nonzero);
try canvas.setFill(.black);
try canvas.text(.helvetica_bold, 22, 48, 68, "Quarterly report");  // x, baseline
var photo = try pdf.draw.Image.fromJpeg(gpa, jpeg_bytes);
defer photo.deinit();
try canvas.image(&photo, 48, 100, 300, 200);

var out = pdf.compose.Builder.init(gpa, .{});
defer out.deinit();
try out.addPage(&canvas);
try out.setInfo(.{ .title = "Report" });
try out.write(&writer.interface);
```

Text is one line at a time (`Font.textWidth` measures it). The twelve built-in text fonts
cover WinAnsi (Western European) and are not embedded, so a reader's substitute font
decides how they look. For other characters, and for text that looks the same everywhere,
embed a TrueType font; only the glyphs used are stored:

```zig
var font = try pdf.truetype.Font.init(gpa, ttf_bytes, .{});   // refuses fonts that forbid it
defer font.deinit();
const face: pdf.draw.Font = .{ .embedded = &font };            // face.covers(text) checks first
try canvas.text(face, 14, 48, 120, "Zażółć gęślą jaźń");
```

There is no wrapping, layout or text shaping, so Arabic and Indic scripts and
right-to-left text need glyphs positioned by a shaping library (`canvas.glyphs`).

A canvas also goes onto pages of an existing file, over or under what they show, for
watermarks, page numbers or an invisible text layer over a scan (`textWith` with
`.mode = .invisible` and `.fit_width`):

```zig
var upd = try pdf.write.Update.init(gpa, &doc);
var stamp: pdf.draw.Stamp = .init(&upd);
try stamp.place(page, &canvas, .over);   // upright on the page as seen
try stamp.finish();
try upd.write(gpa, &writer.interface);
```

## New documents: extract, reorder, merge

```zig
var out = pdf.compose.Builder.init(gpa, .{});
defer out.deinit();
try out.importPages(&first, &.{ 2, 0, 1 }, .{});          // any pages, in any order
try out.addBlankPage(612, 792);                           // points
try out.importPages(&second, &.{0}, .{});
try out.setRotation(0, 90);
try out.write(&writer.interface);                         // a complete new file
```

Import all the pages you want from a document in one call: shared fonts and images are
then copied once, and links between those pages keep working. Pages keep their content,
annotations, links, hidden layers, fillable form fields and the bookmarks that lead to them.
Fields or form fonts that would share a name with an earlier import are renamed (`name_2`).
Document information, page labels, accessibility tags, scripts and signatures are not carried. An encrypted source is refused unless `allow_decrypted_output` is set or the new
document is encrypted (`Options.encryption`: AES-256, passwords and permissions). Leaving a page out is **not redaction**: pages often share
resources, which are copied whole. Details in `docs/architecture.md`, "New documents".
Drawing content on new pages is not supported yet.

## What it reads

| Area | State |
|---|---|
| Encryption | the standard security handler: RC4 40-128 bit, AES-128, AES-256 (R5, R6), user or owner password (`Options.password`, empty by default); new documents can be written with AES-256 (R6); certificate (public-key) encryption is read with `pdf_openssl`; other handlers give `error.UnsupportedEncryption`, a wrong password `error.PasswordRequired` |
| File structure | header, cross-reference tables and streams, `/Prev` chains, hybrid files, object streams, incremental updates; **repair** by scanning when the table is damaged |
| Filters | Flate, LZW, ASCII85, ASCIIHex, RunLength, PNG and TIFF predictors. DCT, JPX, JBIG2 and CCITT are passed on by `Document.decodeStream`, which reports the first one in `rest` (`image.decode` decodes CCITT, JPEG, JPX and most JBIG2) |
| Page tree | inherited `Resources`, `MediaBox`, `CropBox`, `Rotate`; `UserUnit`; wrong `/Count` and cycles tolerated |
| Graphics | paths, strokes (width, caps, joins, dashes), fills (both rules), clipping (by paths and by text), forms, inline images, image XObjects (referenced, not decoded), axial and radial shadings (sampled to colour stops), function-based and mesh shadings (as triangles with a colour at each corner), shading and tiling patterns, optional content (layers), annotation appearance streams (made when a field or mark has none), transparency values (`ca`, `CA`) and blend-mode names, transparency groups and soft masks (as group commands for the renderer to composite) |
| Colour | DeviceGray/RGB/CMYK, CalGray, CalRGB, Lab and ICC profiles (converted to sRGB), Indexed, Separation, DeviceN, Pattern; default colour spaces, and the CMYK profile of an output intent; PDF functions of types 0, 2, 3 and 4 |
| Text | simple fonts (Type 1, TrueType, Type 3), composite fonts (Type 0 with Identity or embedded CMaps), encodings (Standard, WinAnsi, MacRoman, Differences), `/ToUnicode`, `/Widths`, `/W`, the standard 14 metrics, text state and all text operators |
| Presentation, threads, portfolios | page transitions and display time, thumbnails, article threads, and a portfolio's columns and sort order are read |
| Multimedia | sound, movies, screen renditions, 3D and rich media listed with their embedded data (`media`); nothing is played or drawn |
| Text extraction | reading order or content-stream order, rotated text along its own baseline; ligatures expanded |
| Images | `image.decode` gives straight-alpha RGBA for Flate/LZW/ASCII/RunLength/CCITT/JBIG2/JPEG/JPX/raw images: 1, 2, 4, 8, 16 bit, every colour space above, `/Decode`, stencil masks, colour-key masks, soft masks. JPX of more than 16 bits or with part 2 extensions, arithmetic-coded, lossless and 12-bit JPEG, and JBIG2 that uses Huffman or MMR coding, halftones or colour, is returned undecoded with the codec name; `image.fromSamples` then applies the colour space and masks to the codec's samples, and `image.withMaskSamples` a mask that needed the codec |

Not done (see `docs/architecture.md`, "Not supported"): the parts of JBIG2 named above, writing public-key encryption, vertical writing, predefined CJK CMaps other than Identity.

Damaged and hostile files are expected: limits on memory and work are described in
`docs/decisions/0002-work-limits.md`. No claim of being proof against every input is made.

## Checked against poppler

On an even sample of 831 of the PDFs under `/usr/share` on the development machine
(mostly TeX documentation), version 0.3.0 reports the same page count, draws the same
number of commands and reports the same page errors as 0.2.2 did, with no crash or
timeout. The text of some files differs. Measured by words against `pdftotext`, in
reading order 125 of those files moved closer to it, 60 further away and 15 stayed as
far (the total difference over them fell by about 4%). In stream order 135 moved closer,
9 further and 4 stayed as far, but the total rose by about 2%, mostly from two files with
heavily overlapping text. 0.3.1 extracts the same text as 0.3.0 from all of them, and
0.4.0 the same as 0.3.1. 0.5.0 differs from 0.4.0 on one of them, by the 59 more words it
extracts from annotations it now draws; five draw more, for the same reason. 0.6.0 extracts
the same text as 0.5.0 from all of them, with the same page counts, page errors and numbers
of drawing commands. In a separate sample, 273 copies with annotations added by the
library showed no new errors when Poppler and MuPDF drew their first page. These are
comparisons on one set of files, not a conformance claim. The scripts in `test/tools/`
compare with `pdftotext` and `pdfinfo`.

## Example programs

`zig build` installs `pdfinfo` (structure, `-r` renders every page and decodes its images),
`pdftext` (`-raw` for stream order, `-tagged` for the order of the tags, `-p` for a password), `pdfdump` (the display list of a page),
`pdfsvg` (a page as SVG, to look at), `pdfimg` (decode the images of a page), `pdfmark`
(highlight a word and add a note), `pdffill` (list or fill form fields) and `pdfpages` (a new
PDF from chosen pages of others, as in `pdfpages out.pdf a.pdf:3,1,5-9 b.pdf`). `pdfdraw`
makes a sample document with the drawing functions, and `pdfstamp` puts a watermark and
page numbers on an existing one. `pdfsigs` lists signatures and can save what one covers;
built with `-Dopenssl=true` it also checks integrity and, given certificates to trust, who
signed. `pdfsign` (the same build) signs a file, with a time stamp from a program you name.
`pdfvalidate` (also with OpenSSL) says what revocation data a signature needs, adds it to the file,
adds a document time stamp, and says what level a signature appears to have; it fetches nothing.
`pdfsurvey` names the features a file uses.

## Tests

`zig build test` runs the unit tests and compiles the example programs: syntax, filters
(with LZW data from libtiff and fax data from Ghostscript), documents (xref forms, repair,
hostile input, token-level mutation), encrypted files made with qpdf, content streams,
fonts, CMaps, functions, colour, the interpreter, text extraction, images, writing,
links, new documents, and signature listing, checking and writing.
`zig build test -Dopenssl=true` adds the tests of `pdf_openssl` on the signed files in
`test/backend/`; **a change is tested only when both commands pass.**

`scripts/test-musl.sh` runs both, in all four build modes, on musl: in an Alpine container
against Alpine's OpenSSL 3.5 (needs docker and the network). 32-bit targets are not
tested. Changes between releases are in
`docs/CHANGELOG.md`.

## License

Copyright (c) 2026 Dakota James Owen Keeler.

pdf-zig is free software under the GNU Lesser General Public License, version
2.1 or (at your option) any later version, with the Simple Library Usage
Exception (`LGPL-2.1-or-later WITH Simple-Library-Usage-exception`). The
exception lets you link it, also statically, into a program under terms of your
choice, if you give prominent notice that the program uses pdf-zig, and show its
copyright notice if the program shows copyright notices. It comes with no
warranty. See `LICENSE`. Earlier releases keep the terms they were published
under: 0.3.0 to 0.11.0 `LGPL-2.0-or-later`, up to 0.2.2 the MIT License.

Material from others keeps its own terms: the Adobe Glyph List in `src/agl.zig`
(its notice is in the file) and the fax code tables in `src/ccitt_tables.zig`
(from zigimg, MIT License). The font widths in `src/std14.zig` were measured
from Ghostscript's fonts (`scripts/gen-std14.py`).

The optional module `pdf_js` (`-Djs=true`) runs a document's form scripts. It
contains pdf.js's scripting files (`src/js/pdfjs/`, Mozilla and others, Apache
License 2.0) and builds QuickJS-ng (MIT), fetched when the option is set. A
program that includes it distributes the whole under version 3 of the LGPL, as
with `pdf_openssl`.

**Scripts are untrusted, and the engine can hang or crash on them,** so a session
takes where to run them: in a **worker process** (`.worker`, which costs only the
session when it goes wrong) or in the caller's (`.in_process`). The worker
contains crashes and hangs; it is not a sandbox
(`docs/decisions/0026-actions-and-javascript.md`).

`zig-out/bin/pdffill IN.pdf OUT.pdf --js name=value` fills a form as a viewer
that runs its scripts would, as its own worker.
