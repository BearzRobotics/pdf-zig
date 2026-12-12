# Architecture

    bytes --> document.zig --> pages.zig --> interp.zig --> display.zig --> text.zig / a renderer
              object.zig        content.zig   font.zig
              filters.zig                     color.zig, function.zig
                                              cmap.zig, encoding.zig, std14.zig

| File | Role |
|---|---|
| `root.zig` | Public API |
| `object.zig` | Object model (`Object`, `Dict`, `Stream`, `Ref`) and the syntax parser (7.2, 7.3) |
| `filters.zig` | Stream filters and predictors (7.4); bounded output |
| `crypt.zig` | The standard security handler: key derivation, password check, RC4 and AES decryption |
| `document.zig` | `Document`: header, xref tables and streams, trailers, object streams, repair, indirect objects, stream decoding |
| `pages.zig` | `PageList` (the page tree with inheritance), `Page`, page contents |
| `content.zig` | Content-stream scanner, including inline images |
| `encoding.zig` | Base encodings and glyph names to Unicode |
| `cmap.zig` | CMap programs: `/ToUnicode` and code to CID maps |
| `std14.zig` | Generated widths of the standard 14 fonts (`scripts/gen-std14.py`, from Ghostscript) |
| `font.zig` | `Font` from a font dictionary: widths, encoding, composite fonts, Unicode, the embedded program |
| `function.zig` | PDF functions, types 0, 2, 3, 4 |
| `color.zig` | Colour spaces and conversion to RGB |
| `icc.zig` | ICC profiles and calibrated colour to sRGB (decision 0022) |
| `display.zig` | The display list types and `Matrix` |
| `interp.zig` | `Renderer`: graphics state, operators, forms, patterns, shadings, layers, annotations |
| `mesh.zig` | Shadings of type 1 and 4 to 7 as triangles, within a budget for each page |
| `text.zig` | Text from a display list |
| `structure.zig` | The logical structure of a tagged file (decision 0030): the tree, and the text of a page in the order of the tags |
| `appearance.zig` | Appearances made while rendering, for annotations and fields that need one (decision 0004) |
| `draw.zig` | The canvas (paths, text in the built-in fonts, images) and stamps on existing pages (decision 0005) |
| `truetype.zig`, `font_embed.zig` | Reading and subsetting TrueType fonts, and the PDF objects of an embedded font |
| `page_edit.zig` | Adding drawing to a page being edited, shared by flattening and stamps |
| `flatten.zig` | Form widgets made part of their page's content |
| `link.zig` | The links of a page: destinations, URIs and named actions. It follows none of them |
| `action.zig` | The actions of the catalog, pages, annotations, fields and outline items, and document scripts, read and reported (decision 0026). Nothing is run |
| `write.zig`, `annot.zig`, `outline.zig`, `form.zig` | Changes to a file, appended to it |
| `compose.zig`, `compose_form.zig`, `compose_outline.zig`, `compose_pack.zig` | A new document from blank pages and pages of other documents: forms, bookmarks, and the compact output |
| `media.zig` | The sound, video, 3D and rich media of a page and their data (decision 0027). Nothing is played, opened or fetched |
| `thread.zig`, `portfolio.zig` | Article threads, and how a portfolio asks for its files to be shown (decision 0027) |
| `image.zig` | Image samples to RGBA; masks; hand-off to the caller's codec for what ours lack |
| `jpeg.zig` | JPEG decoding (decision 0028) |
| `jpx.zig`, `jpx_packet.zig`, `jpx_block.zig`, `jpx_decode.zig`, `jpx_colour.zig` | JPEG 2000 decoding (ITU-T T.800, decision 0029): JP2 boxes and headers; packets and progression orders; the code-block coder (the arithmetic decoder is JBIG2's); dequantisation, wavelets and component transforms; channels as PDF uses them |
| `jbig2.zig`, `jbig2_arith.zig` | JBIG2 decoding (ITU-T T.88): arithmetic coding only (decision 0009) |
| `ccitt.zig` | CCITT fax decoding (T.4, T.6), used for images and their masks |
| `spans.zig` | Overlapping ranges (CMaps, CID widths) made disjoint, later definitions winning |

## Ownership

`Document` owns an arena with everything parsed from the file (objects, fonts, colour
spaces, functions, CMaps, CID to glyph maps). Each is parsed on first use and cached, so
using a thing again does not grow the arena. A colour space that looks up a name in a
page's resources is not cached, and objects are cached by address only when they are part
of the document (never an inline image's copied dictionary). The file's bytes are borrowed
for `open` and owned for `openReader`. Data that is only needed for a moment (decoded
content streams, operands, filter lists) goes into a scratch arena that `Renderer` resets
after every page; it comes from the document's allocator, so the allocator given to
`render` only has to outlive the list. A `DisplayList` owns its own arena. It points into
the document (fonts, image streams), so it must not outlive the `Document`.

## Display list conventions

Coordinates are in the page's default user space (origin bottom left, y up). Every drawing
command carries the `ctm` that maps its coordinates to user space, and
`DisplayList.base` maps user space to the displayed page (points, origin top left, y down,
crop box, `/UserUnit` and `/Rotate` applied). `Page`'s boxes stay in user space units, each
`Page.user_unit` points long. Sizes given to the annotation functions (ink width, text size)
are points on the displayed page. A point `p` is drawn at `p * ctm * base`, with the
row-vector convention of the specification.

`save` and `restore` bracket the graphics state; `clip` narrows the clip until the matching
`restore`. A `text` command carries font, size, rendering mode, the text matrix at the start
of the run, and per glyph the character code, CID, offset along the run, advance and Unicode
text. A Type 3 font draws its glyphs as the paths of its procedures and also emits the run as
invisible text (mode 3) so it can be extracted.

An annotation without a stored appearance, and a text or choice field whose form sets
`NeedAppearances`, gets one made in memory (`appearance.zig`,
`docs/decisions/0004-generated-appearances.md`), drawn like a stored one. Signature fields
get no more than their background and border. Links, stamps, carets, attachments and
sounds are not made.

A button whose appearance dictionary has states, none of them a drawing, counts as having
no appearance; if any state is one, a state without a drawing shows nothing.

**Flattening** (`flatten.widgets`) is an edit: it draws each widget's appearance (stored,
or made as above) at the end of the page content, gives the page resources of its own,
removes the widgets, and takes emptied fields out of the form and XFA with them. The old
content is wrapped in enough `q` and `Q` to make up for any it leaves unmatched; content
that cannot be decoded stops it (`error.UnreadableContent`). Signatures, hidden widgets
and widgets in optional content stay. The earlier values remain in the file.

**No text is traded for `?`.** Appearances made here use WinAnsi Helvetica, so before
making one, or trusting one, flattening works out what it would lose
(`appearance.textLoss`): a character of the text that would show, a value or caption cut
for its length. Such a widget stays (`Result.unencodable`) unless its stored appearance is
current and not provably Latin only, or `widgetsWith` has a font that covers it. "Latin
only" means every font is a simple one in `WinAnsiEncoding`, or a standard Latin font
without `/Encoding`: what `setText` and many fillers leave. **A stored appearance in any
other font is taken at its word**; whether it shows the value is not read from it. The
same check keeps `NeedAppearances` handling (when filling with an embedded font) from
replacing drawings with `?`: such a widget is left, and then the flag stays on. Rendering
still draws `?`, which changes nothing in the file. Everything judged or made from a
widget uses its inherited values as the update holds them.

`DisplayList.omissions` says what the page uses that the list leaves out or only
approximates. `incomplete` is set when content is missing: a stream that cannot be decoded,
a function that cannot be read, a shading that could not be turned into triangles, or nesting past
`max_depth`. The rest (soft masks that cannot be read, overprint,
annotations without an appearance, JBIG2, text without Unicode, vertical fonts,
`/Matte` on images that are not gray or RGB) is passed on approximately.

## New documents

`compose.Builder` writes a complete new file (`docs/decisions/0003-writing-new-documents.md`).
It creates, deletes, reorders, merges, splits and rotates pages. `write.Update` is the other
way to change a PDF: it appends to the file and keeps everything in it.

- **Copying.** `importPages` first numbers the chosen pages, then their annotations, then
  copies everything they refer to from a work list. A reference to the catalog, a page tree
  node, a structure element, the outline or a page not in the call becomes null, so nothing
  left out can come in through it. Objects are copied once per call.
- **What is rewritten.** Pages get their inherited attributes. A destination becomes an
  explicit array to the new page, or is dropped. Of actions, `GoTo` (as a destination),
  `URI` and `Named` stay; others, `/Next` chains and the `/AA` entries of pages and
  annotations are dropped. Layers that were copied go into `/OCProperties` with their
  default on or off state.
- **Forms** (`compose_form.zig`). The source's field tree is read down `/Kids` from
  `/AcroForm /Fields`. A field with a widget on an imported page is kept, with the groups
  above it, its value, and only those kids. A widget outside the tree loses `/Parent` and
  is only an annotation. `/DA` and `/Q` of the form dictionary are written on the top level
  fields, and its `/DR` fonts are merged into one dictionary. A later call's top level
  field or font whose name is taken gets `_2`, `_3` and so on, and `/DA` follows the font.
  `NeedAppearances` stays if a source had it. Signature values are dropped (they sign
  another file); so are calculation order, scripts and XFA.
- **Bookmarks** (`compose_outline.zig`). One that leads to an imported page is kept, and
  so is a heading above it, without a destination of its own if its target is gone. Titles,
  colour, style and open state stay. Each call's bookmarks follow the earlier ones.
  Bookmarks with other actions, web links included, are dropped.
- **Memory.** Pages and objects are serialized as they are copied, and the source can be
  closed after the call. `compose.Options` limits the size and the number of objects. A
  call that fails adds nothing.
- **Output** (`compose_pack.zig`). PDF 1.7 (2.0 if a source is). Objects that are not
  streams go into Flate-compressed object streams of at most 200, found through a
  compressed cross-reference stream (7.5.7, 7.5.8). Stored stream data is copied without
  being re-encoded. On the files compared, the reversed copies came to less in total than
  their originals (200 files: 45.6 MB to 41.8 MB; 7 long manuals: 40.1 MB to 36.5 MB).
  Those are totals; a single file need not come out smaller.
- **Not carried over:** document information and metadata, page labels, document
  attachments, structure and output intents. **It is not redaction:** a resource dictionary
  that pages share is copied whole, and a field with widgets on several pages keeps its
  value when only one of those pages is imported.
- **Encrypted sources** need `ImportOptions.allow_decrypted_output`, unless the new document
  is encrypted (`Options.encryption`). Repaired sources are fine.

## Signatures

`signature.zig` lists signatures and what they cover (ISO 32000-1 12.8; decision 0006,
step S1). It does no cryptography.

- **What is listed:** the value of each signature field that the form lists, then any
  signature that only the permissions dictionary names (`DocMDP`, `UR3`). A later change
  can take a signature out of the form, so an empty list does not mean "never signed".
- **Where the dictionary is.** The coverage rules need byte positions, so the dictionary
  is parsed again from the file text, undecrypted. One inside an object stream has no
  place in the file and is unsound (`not_in_file`).
- **Sound coverage** means all of: the file did not need repair; `/ByteRange` is four
  direct whole numbers, `[0 a b c]` with `0 < a < b` and `c > 0`, inside the file; the gap
  is exactly this dictionary's `/Contents` in hexadecimal, found by position, and not all
  zeros; the signed bytes end with `%%EOF` (and white space); and opened on their own,
  without repair, they lead to the dictionary at the same offset, through a field their
  own form lists or through their permissions dictionary.
- **Sources of the rules:** the verification algorithm of Mladenov et al. (CCS 2019,
  listing 2), except that content after the signed bytes is reported in `After` instead
  of refusing the signature, so that earlier signatures of a file stay usable. The checks
  of position and of the signed revision are pdf-zig's additions.
- **Changes** compare where the two cross-reference tables take each object from, and
  which objects the trailers name. This says which objects differ, not what that does to
  a page, and **can be empty although the file changed** (content appended without a table
  that a repairing reader would show). `After.nothing` is only reported when white space
  alone follows. Whether changes are permitted is not judged.
- **Limits.** Any number of fields can name one large dictionary, so: `max_examined`
  signatures are read (the rest are `not_examined`); values are limited by
  `max_value_bytes` and `max_all_values_bytes`; claims and lock names share
  `max_listed_bytes`; `max_changes` objects are listed and the rest counted. Each examined
  signature opens its signed revision again, so time grows with signatures times file size.
- **Ownership.** Results are allocated from the caller's arena and do not borrow from the
  document, except `signedRevision`, a slice of the document's bytes. Temporary parses and
  the reopened revision are freed before `list` returns.

### The verifier interface

`verify.zig` asks a verifier that the program supplies whether a listed signature's signed
bytes are unaltered (decision 0006, step S2). **Experimental.** The core does no cryptography.

- **`check` does what must not differ between backends.** The verifier is not asked unless
  the coverage is sound, the signature fits the document it is checked against (ranges in
  bounds, and the gap decodes to this value) and `/SubFilter` names a known format. It is
  handed slices of the document's own bytes. It refuses `intact` without a certificate or
  key size, and the two reasons only `check` can know. It decides what is weak.
- **A verifier's contract:** exactly one signer; `intact` only if both the digest of the
  signed bytes and the signature were checked; `altered` only for a check that was made
  and failed, otherwise `not_checked` with a reason; zeros may follow the structure in
  the value, and nothing else; the value may be BER.
- **What the types enforce:** `intact` carries the certificate, digest and key.
- **What nothing enforces:** that the answer is true. A backend is security code.
- `check` is not a re-check of coverage: pass it what `signature.list` returned.
- The report has no "valid", and has no field yet for the chain, revocation or a verified
  time (S3).
- **Ownership:** the verifier's answer is allocated from the caller's arena. The report
  also refers to the signature's data. The request is borrowed for the call only.

### pdf_openssl

`src/openssl/`, built only with `-Dopenssl=true`; the build translates the installed
headers (`c.h`, which refuses releases before 3.5) and links `libcrypto`.

- Except for `adbe.x509.rsa_sha1`, the value is read with `d2i_CMS_ContentInfo` (BER),
  and only zeros may follow it. It must be signed data with one signer, detached for
  `adbe.pkcs7.detached` and `ETSI.CAdES.detached` and not for the others.
- `CMS_verify` runs with `CMS_BINARY` and `CMS_NO_SIGNER_CERT_VERIFY`. Detached content is
  read from the two signed pieces through a source `BIO`, without joining them. For
  `adbe.pkcs7.sha1` the content in the value is verified, then compared with the SHA-1 of
  the signed bytes.
- `altered` is answered only for OpenSSL's "verification failure", or that SHA-1
  mismatch. A missing certificate and an unknown digest have their own reasons; every
  other failure is `verifier_failed`.
- **Time stamps** (RFC 3161): the content must be labelled `TSTInfo`; its signature is
  verified, then its imprint compared with the digest of the signed bytes.
- **The named certificate:** an ESS `signingCertificate` or `signingCertificateV2` signed
  attribute is compared with the verifying certificate by
  `OSSL_ESS_check_signing_certs`, which needs no chain validation. CAdES and time stamps
  must have one; in other formats it is checked when present. A mismatch is `altered`.
  Only the first certificate an attribute names is compared: further ones limit which
  certificates a chain may use (RFC 5035), and **that limit is not enforced.** OpenSSL
  has no way to ask for the first alone, so the attribute is written again as DER with
  only that entry.
- **`adbe.x509.rsa_sha1`:** the first certificate of `/Cert`, an RSA key, and a PKCS #1
  v1.5 signature. The digest is read from the recovered block only to know what to
  compute (SHA-1, SHA-2, RIPEMD-160); `EVP_PKEY_verify` makes the comparison.
- The digest reported is the weakest of the signer's, both of RSA-PSS and a time stamp
  imprint's.
- The certificate in the evidence is the one whose key verified. Unless
  `certificate_bound`, another certificate with the same key could have taken its place.
- OpenSSL allocates for itself; its failures are `verifier_failed`, not
  `error.OutOfMemory`. Calls clear the thread's OpenSSL error queue, and use the default
  library context.
- **Limits:** the value is at most `signature.max_value_bytes`. What OpenSSL's parser
  does with it is not otherwise bounded by pdf-zig.

`test/backend/` holds the signed files and answers that every backend is tested with.

### Validation data

`dss.read` returns the certificates, CRLs and OCSP responses of a file's Document Security
Store (ETSI EN 319 142-1, 5.4.2), as bytes that nothing has checked. A stream is taken
once however often it is named; entries per array, bytes per item and all the decoding for
one store are limited, and `Store.complete` says if anything was left out. `VRI` is not
read.

### The judge interface

`trust.check` asks a judge that the program supplies whether the certificate of an intact
signature leads to something the caller trusts, and whether it was revoked (decision
0008). **Experimental.** `pdf_openssl` has a judge, described below.

- **Held to by `check`:** the judge is asked only for an intact signature whose integrity
  report fits this document, and only with anchors for its purpose (signers and time
  stamps have separate lists; directly trusted certificates are for signers). "Trusted"
  must name one of the anchors given, or a directly trusted certificate equal to the
  signer's. Revocation is taken only with a trusted chain, and its times must fit the
  time checked.
- **Not held to:** whether the chain really leads there, and what revocation data says.
- The judge gets the caller's certificates, CRLs and OCSP responses, those of the
  signature dictionary's `/Cert` and of `dss.read`, and the signature value, which may
  carry more. All are untrusted.
- The time is `Options.now`, which the caller provides, unless a time stamp proves an
  earlier one (below).
- **`pdf_openssl`'s judge** checks chains. OpenSSL builds them with the caller's anchors
  as its only trusted certificates (no store; partial chains allowed) at security level 2,
  and checks signatures, dates, authorities, constraints and extensions. The purpose of
  the signer's certificate is checked by our rules (0008). A directly trusted certificate
  is never in the trusted list, so it issues nothing. OpenSSL does not try a second
  issuer, so added certificates can make a good chain fail.
- **Revocation** (`revocation.zig`) is then judged for each certificate below the anchor,
  by the rules in 0008, without OpenSSL's own CRL checking. Any authentic revocation
  counts; "not revoked" needs current, complete, strongly signed data for every one of
  them. Data comes from the request and from the signature value (its CRLs and its
  `adbe-revocationInfoArchival` attribute, read by a small bounded DER walk).
- A judge is told both the time to check at and the present (`Request.time`, `.now`),
  and for a time stamp authority when the token was made (`.stamped`), since what a
  revocation does to a token depends on it.

### Time stamps

The rules are in 0008, and `trust.check` applies them, so that they do not differ between
backends. It looks at the document time stamps whose first signed piece holds all that the
signature signed, newest first, each judged at the earliest time that the used ones after
it prove; then at the signature time stamps. The verifier finds those, in the CMS, and
says what bytes each must be over (`verify.Evidence.time_stamps`); they are then checked
by the same verifier as any `ETSI.RFC3161` value. An authority is asked about twice: at
the time it is judged at, which gives its revocation, and at its token's own time. At most
32 document and 8 signature time stamps are looked at, and each document one means
hashing the bytes it covers.

## JBIG2

`jbig2.decode` takes the globals and one image's data, as PDF holds them, and gives packed
bits (1 is black, JBIG2's sense; `image.decode` turns them to PDF's). It depends only on
an allocator and `jbig2.Limits`.

- **Hostile input:** every size and count is checked before memory is asked for; segments
  refer only to earlier ones; nothing recurses on what the file says; and **work is
  counted** (pixels decoded and combined, and a charge for each symbol, instance, class of
  heights, export run and set of statistics), since a few bytes can ask for any amount.
  Safety checks stay on in every build mode.
- **Memory:** one byte for each pixel, and symbols are kept. Some books share one set of
  symbols between all their pages, which each image then decodes whole: such a file can
  exceed the default limits.
- **Errors:** `Unsupported` for what is not built, `TooLarge` for a limit and `BadData`
  for broken rules. `image.decode` hands the first two to the caller's codec, saying
  that such data has not been screened.

## Signing

`sign.sign` writes the file followed by an incremental update that signs it (ISO 32000-1
12.8; decision 0007, which has the full rules). **Experimental.** pdf-zig does no
cryptography and never sees a private key.

- **Order:** everything that can be refused is checked first. The update is then built in
  memory with a zeroed `/Contents` of the reserved size and a placeholder `/ByteRange`; the
  signature dictionary is the last object, so its place is found from the end. The signer is
  handed the two pieces around the value, and its answer is written into the room.
- **Read back:** the result is opened on its own, without repair, and `signature.list` must
  show the new signature as sound, covering the whole file, with nothing after it, holding
  the signer's bytes. Only then is anything written to the caller.
- **Refusals:** certifications, field locks and seed values that forbid the signature, or
  cannot be read, refuse it. Most seed value constraints are not interpreted: requiring
  anything is enough.
- **The signer** says the most room it needs, so it is asked once. It reads no clock from
  pdf-zig, which has none: the caller gives the time. A time stamp comes through the
  caller's `TimeStamper`; pdf-zig makes no network requests.
- **`pdf_openssl`'s signer** (`signer.zig`) holds the key in OpenSSL and builds the value
  with its CMS functions. It signs exactly three attributes (content type, message digest,
  signing certificate version 2) for both formats. A time stamp is checked by the
  backend's own verifier, and its nonce compared, before it is added.

## Drawing

`draw.Canvas` records content for a page of a given size. Its coordinates are the page as
seen (points, top left origin, y down); it writes PDF's y-up numbers itself, and
`transform` is given in canvas coordinates. Every call checks first and adds nothing when
it fails, so the content is always valid: numbers are finite and bounded, path operators
come in the order of 8.2, and `restore` has its `save`. Saved states left open are closed
when the page is made.

Text is one line, in one of the twelve built-in text fonts or an embedded TrueType font. A
character the font lacks is `error.MissingGlyph`. The built-in fonts take WinAnsi and are
**not embedded**, so each reader substitutes its own, which may lack a character
(Poppler's Courier substitute on one system had no euro sign). Images are JPEG files stored as they are (gray or three
components, 8 bit) or raw gray or RGB pixels, Flate compressed, with alpha as a soft mask.
`compose.Builder.addPage` makes the page; fonts and equal images are stored once.

**Forms and text boxes** can be written in an embedded font (`form.Typeface`: a font and a
`draw.Embedder`, which a `Stamp` also has, so that one copy serves everything in an
update). The font draws the appearance; `/DA` keeps the field's own font (a box:
Helvetica), so another program editing the value later writes with that. Text is laid out
by the same code as before, over units that are WinAnsi bytes or glyph numbers with their
widths. A missing character or a preview-and-print font is refused before anything
changes. Because a form with `NeedAppearances` would have readers redraw the field in its
own font, the flag is turned off, after the other widgets that relied on it get stored
appearances: text and choice fields with values, and widgets with no drawing at all (a
button gets both its states). Those take pdf-zig's style, which differs from some
readers' (bevelled borders, the shape of a radio button).

**Embedded fonts** (`truetype.zig`, `font_embed.zig`). `truetype.Font.init` copies a
`.ttf` file and reads `head`, `hhea`, `maxp`, `hmtx`, `loca`, `glyf`, a Unicode `cmap`
(format 4 or 12), `OS/2`, `post` and `name`, checking every read; CFF fonts and
collections are `error.UnsupportedFont`. `fsType` is honoured as decision 0005 says. It is
written as a Type 0 font (`Identity-H`) over a `CIDFontType2` with a `ToUnicode` map, once
per document or update, with the glyphs of every page: the subset keeps glyph numbers,
empties the unused glyphs, ends after the last used one and keeps the hinting tables. A
font that forbids subsetting is embedded whole. When two characters share a glyph, the
lower numbered one is what reads back. There is **no shaping**: `canvas.text` places each
character's glyph left to right; `canvas.glyphs` takes glyphs and positions from a
caller's shaper. Over 220 installed fonts, Poppler and MuPDF drew each subset exactly as
they drew the whole font.

**Stamps** (`draw.Stamp`) put a canvas on a page of an existing file, in a `write.Update`.
The canvas becomes a form XObject with its own resources, placed by a matrix from the page
as seen into user space, so it is upright at any rotation, crop box and `/UserUnit`; its
top left is the page's, and drawing outside it is cut off. The same canvas on many pages is
one object. `.over` wraps the old content in enough `q` and `Q` to make up for any it
leaves unmatched, and fails with `error.UnreadableContent` if it cannot be decoded;
`.under` goes in front and needs no reading, but a page that paints all of itself hides it.
The page gets resources of its own, under names not in use. As any update, it refuses
encrypted and repaired files. Embedded fonts are written by `Stamp.finish`; until then the
update is `error.UnfinishedFonts`.

## Resource limits

All input is untrusted. The limits, and why each counts what it does, are in
`docs/decisions/0002-work-limits.md`.

- `document.Options`: file size, object numbers, decoded stream size, data retained in the
  document, `/Prev` chain length.
- `interp.Options`: per page, the operators, content bytes (every reuse counted), commands,
  glyphs and path segments; the nesting of forms, patterns and Type 3 glyphs.
- Fixed: object syntax nesting 64; objects loaded from inside one another 32; filters per
  stream 16; graphics state stack 4096; page tree depth 256 and 2^20 pages.
- Listings (`form.fields`, `annot.list`, `outline.read`) copy at most
  `write.max_listed_bytes` of strings and arrays; name-tree lookups have a node budget.

A page over an `interp.Options` limit or the graphics state limit returns
`error.LimitExceeded`. A page tree branch that is too deep is skipped and
`PageList.truncated` set.

## Errors and memory

A failed allocation must not look like a missing object. `Document.oom_events` counts
failures inside functions that answer with a value; nothing produced while it changes is
cached, and `open`, `PageList.build`, `pages.contents`, `decodeStream`, `Renderer.render`
and `Update.write` return `error.OutOfMemory`. A later call can then succeed.

## Repair

When `startxref` or a cross-reference section is unusable, the catalog is unreachable, or an
object is not where the table says, `Document.rebuild` scans the file for `N G obj`, trailers
and cross-reference streams and registers objects found inside object streams. What comes
later in the file is newer, for trailers, definitions (direct or in an object stream) and
guessed catalogs. A surviving encryption dictionary is used even if no trailer names it. A
repair that fails leaves the document as it was. Failed candidate parses share a budget, so
repair takes time in proportion to the file. A repaired file cannot be edited.

## Text extraction

Glyphs are grouped by writing direction (horizontal first) and measured along and across
their baseline. In reading order, lines form around the baselines with the most text, and
smaller raised or lowered pieces join the nearest one within half a font size.

## Not supported

- Signatures (decisions 0006 to 0008, `pdf_openssl`): the checks follow those decisions,
  **not PAdES validation** (ETSI EN 319 102-1, not read), and CAdES is not checked for
  conformance to its profiles. Nothing is fetched, so revocation rests on data at hand.
  Whether changes after signing are permitted is not judged.
- Writing encrypted files by any method but AES-256 (revision 6), and writing certificate
  encryption.
- Embedding fonts with CFF outlines (`.otf`) or from collections (`.ttc`), and text
  shaping.
- Public-key (certificate) encryption without `pdf_openssl`: `error.UnsupportedEncryption`.
- SASLprep's normalization (NFKC) is not applied to R5 and R6 passwords. A password
  typed in composed form, as keyboards usually give it, is unaffected; one with
  decomposed accents, or compatibility characters that the writer normalized, will not
  open the file. Permission bits (`/P`) are recorded, not enforced.
- Shadings of type 1 and 4 to 7 are turned into triangles (`mesh.zig`, decision 0021), so very
  large zoom can show facets. Types 2 and 3 are colour stops.
- Transparency (decision 0021): groups are `begin_group` and `end_group`, soft masks of the graphics
  state are lists of their own. Blending is left to the renderer, in RGB: a group's colour space is
  not honoured. `AIS` is not read. (Soft masks of images are applied to their pixels.)
- Predefined CMaps other than Identity need the data of the optional `pdf_cjk` module
  (decision 0010). Without it they are treated as the identity (CIDs equal codes), so CJK text
  without `/ToUnicode` may have no Unicode.
- Image codecs: of JPX, components of more than 16 bits, part 2 extensions and ICC profiles inside the
  file are not handled (the dictionary's colour space or the channel count decides); of JPEG the arithmetic,
  lossless, hierarchical and 12-bit kinds are not (`image.decode` returns such data with
  the codec name, for the viewer to decode and pass to `image.fromSamples`; a mask in one
  of them is reported as `Pixels.pending_mask`). Of JBIG2, colour and the template of 12
  adaptive pixels are not decoded, and are handed on the same way.
- Text clipping (modes 4 to 7) is passed on as `clip_text`, with the runs whose glyph shapes
  make the clip: the library has no outlines to make a path of them.
- A reference whose generation is not the object's is the null object (7.3.10), as in Poppler. In a repaired file generations are not compared.

## Encryption

`Document.load` derives the file key (`crypt.zig`) as soon as the cross-reference data is read
and before any other object is cached, from `Options.password` (empty by default). The
password is tried as given. If that fails and it is UTF-8, it is tried once more: up to
R4 in PDFDocEncoding (Adobe's ExtensionLevel 3 supplement to ISO 32000, algorithm 3.2),
and for R5 and R6 with SASLprep's character mapping (the same supplement, algorithm 3.2a;
RFC 4013). Strings are
decrypted when an object is loaded. Stream data is decrypted when it is decoded (`Stream.encrypted`
with the object number and generation), so decrypted content can live in a scratch arena.
Objects inside object streams are not decrypted separately; the object stream is. Cross-reference
streams, the encryption dictionary itself, a stream with an identity `/Crypt` filter and, with
`/EncryptMetadata false`, the metadata stream are left alone. A stream naming another filter
with `/Crypt` is decrypted with that filter's method, and embedded files with that of `/EFF`
when it differs. A method that is not recognised is an error, never treated as unencrypted.

A public-key file (`/Adobe.PubSec`) takes its key from `Options.certificate`: the caller's
object opens a recipient's envelope (`pdf_openssl.RecipientKey` does it with CMS) and
`Crypt.initRecipient` derives the key from the seed and all the envelopes.

A password that is not the user's is tried as the owner's (up to R4 by recovering the user
password from `/O`; for R5 and R6 against `/O` with `/U`).

**Writing a new document** (`compose.Options.encryption`): `crypt.create` makes a random file key
and the dictionary's entries (AES-256, R6). Streams and object streams are encrypted as they are
serialized; the encryption dictionary and the cross-reference stream are not. With
`attachments_only` the strings and other streams stay clear and each embedded file also names
`StdCF` in its own `/Filter`, for readers that skip `/EFF`.

## Scripts (`pdf_js`)

The optional module of `-Djs=true` (decision 0026), in `src/js/`: `shim.c` over QuickJS-ng,
fetched when set, and `engine.zig`, which passes strings across it. It links libc. Limits on
memory, stack and time; **the time limit does not reach built-in loops** (0026, step B).

`session.zig` reads the document and runs its scripts either in the caller's process or through
`worker.zig`: the engine alone in a second process, whose messages are bounded and treated as
hostile, and which is killed past its deadline. `apply.zig` writes the changes into an update.

## Text layout, outlines, writing, annotations and forms

`text.zig` (`layout`), `outline.zig`, `link.zig`, `write.zig`, `annot.zig` and `form.zig` sit on top of
the reader. Reading stays in the document arena; everything an edit creates lives in the
`write.Update`'s own arena and is written once.

- **Coordinates.** Reading annotations and fields returns rectangles in PDF user space (y up).
  Creating annotations takes rectangles on the *displayed page* (points, top left origin, y down,
  the space `text.Layout` and `DisplayList.base` use) and converts them with the page's base matrix.
- **Incremental update.** `write.Update.write` emits the original bytes unchanged, the new and
  changed objects (keeping their generations), a cross-reference section (a table, or a
  stream when the file's last section is one) with `/Prev`, and a trailer with a new second
  `/ID` string. An empty update writes the file unchanged. An encrypted file is edited with its own method and key (the
  encryption dictionary is carried to the new trailer; the AES initialization vectors are derived
  from the key, object and data, so nothing random is needed). Files whose cross-reference data had
  to be rebuilt, at open or during editing, or with a method that cannot be written, are refused
  (`error.Repaired`, `error.Encrypted`), as is signing an encrypted file.
- **Undo.** An edit only appends, so cutting the bytes back to their earlier length undoes it.
- **What is touched.** Only objects the edit needs: an annotated page gets an `/Annots` array
  of its own (an array object may be shared), outline edits find items by walking the tree,
  and a reference that does not lead where it should is never written through.
- **Appearance streams.** Highlights draw with the Multiply blend mode; notes, text boxes and
  filled text fields have their own streams, so any reader shows them. List boxes are
  drawn too.
