# Changelog

## Unreleased

- **Tagged structure and reading order** (`structure.zig`, decision 0030): `structure.read` gives the
  structure tree (types after `/RoleMap`, `/Alt`, `/ActualText`, `/Lang`, attributes, marked content
  and object references), `structure.order` and `structure.text` the text of a page in the order of the
  tags, and `Reading.uncovered` how much of the page the tags miss. `display.Text` has `mcid`, `owner`
  and `artifact`. `pdftext -tagged` and `pdfinfo`'s `tagged=` use them. Read-only; writing tags comes with PDF/UA.
- **JPEG is decoded**, sequential and progressive (`jpeg.zig`, decision 0028): `image.decode` now gives pixels
  for such images and soft masks. `image.decodeWith(.{ .jpeg = false })` hands the data to the
  caller as before. Arithmetic, lossless and 12-bit data is still handed on.
- **JPEG 2000 is decoded** (`jpx.zig` and its parts, decision 0029): the codestream of part 1 with all
  progression orders, code-block styles, both wavelets and both colour transforms, and the JP2 file's
  palette, channel definitions and colour specification. `image.decode` gives pixels for `JPXDecode`
  images and soft masks, 8 bits whatever the depth; `/SMaskInData` is honoured.
  `image.decodeWith(.{ .jpx = false })` hands the data to the caller as before. Components of more
  than 16 bits, part 2 extensions and ICC profiles inside a file (the dictionary's `/ColorSpace`
  or the channel count is used) are not handled. Compared with OpenJPEG's output on images of our own.

## 0.14.0 (2026-12-11)

Actions, form scripts, media and the small things a file asks of a viewer: the core set of section
5 of the roadmap. Nothing a 0.13.0 program uses has changed. Nothing here has been vetted or
reviewed for security.

### Actions and form scripts (decision 0026)

- **Actions are read, wherever they sit:** `action.Reader` gives those of the catalog, pages,
  annotations, fields and outline items, and the document scripts. **Nothing is run** by the core
  library. `pdfinfo` lists them.
- **`pdf_js`, an optional module (`-Djs=true`), runs form scripts:** pdf.js's scripting layer on
  QuickJS-ng, with limits on memory, stack and time. `Session` gives what the scripts changed and
  what they ask of the viewer; `apply` writes the changes into an update. `pdffill --js` shows it.
- **Where scripts run is the caller's choice:** a **worker process**, which is killed past its
  deadline and whose messages are treated as hostile, or the caller's own process. In-process, a
  script can hang the program or crash it.
- `form.setTextShown` writes a value and shows another text, as a format script does.
- **A program that includes `pdf_js` distributes the whole under version 3 of the LGPL;** pdf.js's
  files are Apache 2.0, QuickJS-ng is MIT.

### Media and the rest (decision 0027)

- **Media:** `media.list` and `media.extract` give a page's sound, movies, screen renditions, 3D
  and rich media with their data. Nothing is played, opened or fetched.
- **Presentation:** `pages.presentation` (transition and display time). **Thumbnails:**
  `image.thumbnail`. **Article threads:** `thread.list`. **Portfolios:** `portfolio.read`
  (view, columns, sort order and each file's values).

## 0.13.0 (2026-12-10)

Colour management, replacement text, metadata, viewer preferences and layers, more editing, and
encryption: sections 1 to 4 of the roadmap. **A viewer built with 0.12.0 needs changes before it
compiles:** `color.Space` has the new case `.icc`, and `outline.EditError` has `WouldLoop`. Nothing
here has been vetted or reviewed for security.

### Editing and security (decision 0025)

- **Bookmarks can be renamed, moved and added under a parent:** `outline.rename`, `outline.move`
  and `outline.addUnder`. Links and counts are kept right; a move into the item's own subtree is
  refused (`error.WouldLoop`). `outline.EditError` has the new `WouldLoop`.
- **New annotations:** `annot.addShape` (square, circle), `addLine` (with arrow ends), `addStamp`
  (the standard names) and `addLink` (URI or page), each with an appearance where one is drawn.
  **Editing:** `setColor`, `setBorder`, `setRect`. **`remove` now also removes replies** (`/IRT`)
  and their popups. Arrow ends of lines made by other programs are drawn when their appearance is
  made here.
- **Encrypted files can be edited.** `write.Update` no longer refuses them: what it adds is
  encrypted with the file's method and key (RC4, AES-128, AES-256). Signing an encrypted file is
  still refused (`error.Encrypted`).
- **New documents can be encrypted:** `compose.Options.encryption` (`write.Encryption`) writes
  AES-256 (revision 6) with a user and an owner password and permission bits, or encrypts only
  the attached files. Importing from an encrypted file then needs no `allow_decrypted_output`.
- **The owner password opens a file** (all revisions); `Document.crypt.?.owner` says it was used.
- **`/EFF` is read:** attachments with a crypt filter of their own decrypt, and can be copied.
- **Certificate (public-key) encryption is read** with `pdf_openssl`: `Document.Options.certificate`
  from a `openssl.RecipientKey` (PKCS #12 or PEM) opens `/Adobe.PubSec` files of every form
  (RC4, AES-128, AES-256) for a recipient; `crypt.recipient_permissions` tells what it allows.
  Without a certificate such a file is still `UnsupportedEncryption`. `pdftext -cert` uses it.
- **A reference with the wrong generation is null** (7.3.10), unless the file was repaired. In a
  sample of 3000 files, 1 reference in 2.8 million in one file differed.

### Around the page (decision 0024)

- **XMP metadata is read:** `xmp.read` gives the catalog's packet and its common properties (title,
  description, creators, subjects, languages, creator tool, producer, keywords, dates, the PDF/A
  claim). `pdfmeta` prints them.
- **Viewer requests are read:** `viewer.read` gives the page layout and mode, the viewer preferences
  (window flags, reading direction, print scaling, duplex, copies, page ranges) and the opening
  action as a place or the kind of action. Nothing is run. `link.objectTarget` and
  `link.actionTarget` are public for it.
- **Layers:** `layers.list` gives the optional content groups (name, intent, state, lock, usage),
  the order and the radio-button groups. `Renderer.setLayer` and `layerOn` toggle for the session
  (radio groups and locks respected; the file is not changed). Visibility expressions (`/VE`) are
  evaluated, and `Options.layer_event` applies the automatic usage rules (`/AS`) for viewing,
  printing or exporting. Pages that name a usage state in an `/AS` rule now draw as that rule says.

### Replacement text (decision 0023)

- **`ActualText` of marked content is used:** text, search and selection give what the file says
  the glyphs stand for. `display.Glyph` has new fields `replacement` and `actual`, and `meaning()`;
  `Glyph.text` and drawing are unchanged.

### Colour (decision 0022)

- **`CalGray`, `CalRGB` and ICC profiles are converted to sRGB as they say** (`src/icc.zig`), instead
  of being taken as device colours. Rendering intents (`ri`, `RI`, an image's `Intent`) are honoured.
  Black point compensation is applied, so a printer's black is the screen's black.
- `color.Space` has a new case, `.icc`: **code that switches over a space must handle it.** An image
  that was `.rgb`, `.cmyk` or `.gray` may now be `.icc`; `components()` says how many samples it has.
- **Default colour spaces** (`DefaultGray`, `DefaultRGB`, `DefaultCMYK`) take the place of device
  spaces, and the CMYK profile of a document's **output intent** is used for `DeviceCMYK` otherwise;
  the new `interp.Options.output_intent` turns that off.
- **Overprinting and transfer functions are passed on:** painting commands have new fields
  `overprint` (and `Text.stroke_overprint`) and `transfer`. Colours are not changed by them.
- `omissions.color_profile` is new.

## 0.12.0 (2026-12-08)

Pages look right (mesh shadings, transparency groups and soft masks, `Matte`, text clipping), JBIG2
completed, a new license, and smaller items. **A viewer built with 0.11.0 needs changes before it
compiles.** Nothing here has been vetted or reviewed for security.

### License

- From 0.12.0 pdf-zig is `LGPL-2.1-or-later WITH Simple-Library-Usage-exception`: it may be linked,
  also statically, into a program under terms of the program's choice, with prominent notice that it
  uses pdf-zig (and its copyright notice among any the program shows). Earlier releases keep their
  terms. Material from others (the Adobe Glyph List, Adobe's font metrics and CMap data, the fax
  code tables from zigimg) keeps its own.

### Pages look right (decision 0021)

**A viewer built with 0.11.0 does not compile against this** until it handles the new cases; see
`docs/HANDOFF-viewer.md`, section 4.

- **Shadings of type 1 and 4 to 7** are drawn, as `ShadingKind.mesh`: a list of triangles with a
  colour at each corner. At most `Options.max_triangles` (200,000) for a page.
- **Transparency groups and soft masks:** new commands `begin_group` and `end_group`
  (`display.Group`, `display.SoftMask`). An object painted under a soft mask is a group of its own.
  Inside a group, alpha is 1, the blend mode `Normal` and there is no mask. Blending is in RGB; a
  group's colour space and `AIS` are not honoured.
- **Text clipping** (modes 4 to 7): new command `clip_text`.
- **`Matte`** of image soft masks is taken out of the pixels (`PendingMask.matte` is new). Exact for
  gray and RGB images, approximate for others (`omissions.matte`).
- `omissions.text_clip` and `omissions.group` are no longer set; `omissions.soft_mask` only when a
  mask or its transfer function cannot be used.
- A Type 3 font is now painted in rendering mode 7: only mode 3 means anything to it (9.3.6).

### New

- **Text from composite fonts without `ToUnicode`** (decision 0020): for an embedded TrueType or
  OpenType font, `Glyph.text` now comes from the program: its Unicode `cmap` read backwards, then the
  names in `post` (format 2, with the Macintosh standard names) or a name-keyed CFF charset. CID-keyed
  CFF has no names and stays empty. A `ToUnicode` map is still used alone. Two files in a sample of
  68,000 went from no text to the right text (Poppler's text for them is wrong).
- **Ed25519 signing** (decision 0018, step A): `SigningKey` takes an Ed25519 key and signs with
  SHA-512 as RFC 8419 requires, in `ETSI.CAdES.detached` only (`pdfsign --pades`);
  `SignerError.KeyNotForFormat` otherwise. OpenSSL verifies the value; **Poppler's `pdfsig` 26.01 calls
  it invalid**, so not every reader takes it.

### JBIG2

- **MMR generic regions** decode (decision 0019, step A) where they were `.codec`. `ccitt.decodeMmr` is
  new.
- **Huffman coding** decodes (step B): symbol dictionaries, text regions and custom code tables
  (segment type 53), with the standard tables B.1 to B.15. Checked against annex H of T.88 and
  ITU's conformance data TT9 and TT10.
- **Halftones** decode (step C): pattern dictionaries (type 16) and halftone regions (types 20, 22,
  23), by arithmetic coding or MMR, with skipping and all combination operators. Annex H of T.88 now
  decodes to the ITU's reference images in full. Colour and the other reserved segment types are still
  unsupported.

### Changed

- **The limit of RFC 5035 is enforced** (decision 0018, step B): certificates that a
  signing-certificate attribute names after the signer's limit which certificates a chain may be
  built from, for signatures and time-stamp tokens. A chain that needs another is `untrusted`.
  `verify.Evidence.certificate_limit` and `trust.Request.limit` are new.

## 0.11.0 (2026-12-05)

Stage 6, part one: forms and fonts, new documents, and long-term signatures (PAdES B-LT and
B-LTA). Nothing here has been vetted or reviewed for security.

### New

- **Symbol and ZapfDingbats** (decision 0012): without an embedded program they have their own
  encodings and widths (Annex D.5 and D.6), from Adobe's AFM files. A ZapfDingbats `4` is a check
  mark, and glyphs no longer all get the width 600.
- **MacExpertEncoding** has its table (Annex D.4), and glyph variants (`Asmall`,
  `fouroldstyle`) have the text of their plain character.
- Glyph names such as `f_f_i` have the text of their parts.

- **Document information** (decision 0016, step A): `docinfo.read` gives the eight standard entries of
  a file's information as UTF-8; `Builder.setInfoFrom(doc)` and `ImportOptions.info` carry them into a
  new document. `examples/pdfmeta` prints them. UTF-16LE text strings with a byte order mark are
  read (as written by some producers).

- **Page labels** (decision 0016, step B): `labels.read` and `Labels.label` give the label of
  each page (12.4.2: decimal, Roman, letters, prefixes, starts); `Builder.setPageLabels` writes them and
  `ImportOptions.page_labels` makes imported pages keep their labels. `pdfmeta --labels` prints them.

- **Attachments** (decision 0016, step C): `attachments.list` finds the files embedded in a document
  (the name tree of 7.11.4, and with `annotations` the file attachment annotations), `attachments.extract`
  gives a file's bytes within a limit the caller sets; `Builder.attach` adds a file and
  `ImportOptions.attachments` carries the document's files into a new one. `pdfmeta --attachments`
  lists them. pdf-zig never opens or runs an attachment: do not use its name as a path unchecked.

- **Long-term signatures, step A** (decision 0017, `pdf_openssl`): `validation.needed` lists, for
  each certificate of a signer's chain below its anchor, the OCSP responders and CRL distribution
  points to ask, with a ready OCSP request; `trust.requestFor` makes the question for a signature of
  a document. Nothing is fetched.

- **Long-term signatures, step B** (decision 0017): `dss.add` appends certificates, CRLs and OCSP
  responses to a file's Document Security Store by an incremental update, keeping what is there, and
  `validation.add` (`pdf_openssl`) lets in only what speaks for the signer's chain, listing what it
  refuses; `vri` also writes the signature's `VRI` entry. Nothing is fetched.

- **Long-term signatures, step C** (decision 0017): `sign.documentTimeStamp` adds a document time
  stamp (`/DocTimeStamp`, `ETSI.RFC3161`) over the whole file, including its store and earlier
  signatures, also to a certified file; `DocumentStamper` (`pdf_openssl`) gets and checks the token
  through the program's `TimeStamper` (SHA-256, SHA-384 or SHA-512). `sign` refuses
  `Format.rfc3161`.

- **Long-term signatures, step D** (decision 0017): `validation.level` (`pdf_openssl`) says from
  the structure what level (B-B, B-T, B-LT, B-LTA) a signature appears to have; **not a conformance
  check**. New example `pdfvalidate` (`level`, `needed`, `add`, `stamp`), and `pdfsign
  --stamp-command` for a signature time stamp. Time stamp services are reached only through a program
  the user names.

### Changed behaviour

- **Field text keeps clear of the border** (decision 0015): the text of a generated text-field
  appearance starts after the border's width plus 2 points (it started 2 points from the edge,
  under a wide border) and is clipped inside the border.
- **Border styles of generated widget appearances** (decision 0014): beveled, inset, underline
  and dashed borders (`/BS /S`, `/D`, and the old `/Border` dash) are drawn as Poppler draws
  them; all were solid before. MuPDF draws them all solid.
- **Colour inside uncoloured figures** (decision 0013): in a Type 3 glyph that begins with `d1`
  and in the cell of an uncoloured tiling pattern, colour operators and images that are not
  masks are ignored, as the standard says; the figure is drawn in the colour it is painted
  with. Glyphs that set colours after `d1` used to keep them.
- **Text of embedded Type 1 and CFF fonts with no `/Encoding`** (decision 0011): `Glyph.text`
  now follows the encoding inside the font program, as 9.6.6.2 says, instead of a guess from
  StandardEncoding. TeX documents with such fonts had dashes, quotes and ligatures wrong.
  Widths and drawing are as before.

## 0.10.0 (2026-12-02)

Stage 5, Asian text: vertical writing, the predefined CMaps of Chinese, Japanese and
Korean fonts, and Unicode for them (decision 0010). **Nobody but the author, an AI model
(Claude), has reviewed this code, and its security has not been vetted.** The new data
module is optional and off by default; the library without it reads as it did.

### New

- **Vertical writing** (decision 0010, step A): a composite font with a vertical CMap
  (`Identity-V`, a name ending in `V`, or `/WMode 1`) is placed as the standard says
  (9.4.4): glyphs run down, `/DW2` and `/W2` give the vertical metrics and the position
  vector, and `Tc`, `Tw`, `TJ` and `Tz` act as in 9.3 and 9.4. Text extraction reads such
  runs in columns, from the right to the left, each from the top down, and the boxes of
  `text.layout` follow the glyphs.

- **Predefined CMaps** (step B): `Document.Options.cmaps` takes a `cmap.Provider`, and
  the optional module `pdf_cjk` (`-Dcjk=true`) is one, with the CMaps of ISO 32000-1
  table 118, made at build time from Adobe's `cmap-resources` (BSD-3-Clause; fetched only
  with the option). Fonts with these CMaps then get the right code lengths, CIDs and
  widths. `usecmap` and `/WMode` are read in every CMap. `omissions.cmap` says when a
  font's CMap could not be found (its codes are then read as CIDs, as before).

- **Unicode for CJK fonts** (step C): with `pdf_cjk`, `Glyph.text` of a composite font in one
  of Adobe's collections (Japan1, GB1, CNS1, Korea1, KR) comes from the CID when `ToUnicode`
  has nothing (ISO 32000-1 9.10.2). `Font.collection` gives the registry, ordering,
  supplement and whether the font is embedded, so a viewer can pick a system font.
  `pdftext`, `pdfsvg` and `pdfsurvey` use `pdf_cjk` when built with `-Dcjk=true`.

### Changed behaviour

- **`display.Glyph` has new fields:** `y`, `advance_y`, `origin_x` and `origin_y`, and
  `display.Text` has `vertical`. For vertical text a viewer must draw each glyph at
  `(x, y)` of the run, where `y` was always 0. All have defaults, so horizontal text is as it was.
- `Omissions` has a new flag, `cmap` (the layout of the packed struct is the same size).
- `DisplayList.omissions.vertical_text` is no longer set. The field is still there.
- A `/W` or `/W2` list that reaches its limit of 200,000 entries now stops being read
  altogether; before, later entries of other kinds were still read.

## 0.9.0 (2026-12-01)

Stage 4, scans: pdf-zig decodes JBIG2 itself. **The decoder is new code for hostile data,
and nobody but its author has reviewed it.** No existing public function or error set
changed; behaviour did (below).

### New

- New module `jbig2`: a JBIG2 decoder (decision 0009) for arithmetic coding: generic and
  refinement regions, symbol dictionaries and text regions. It is written from ITU-T
  T.88 (08/2018), with limits on size and work.
- `examples/pdfsurvey` examines scanned pages: it decodes every image and mask on them
  and counts the results and slow decodings (the `scan:` words).

### Changed behaviour

- **`image.decode` now decodes JBIG2** and returns pixels, where it returned `.codec`
  before. JBIG2 that uses Huffman or MMR coding, halftones, colour or the template of 12
  adaptive pixels, **or that reaches one of the decoder's limits**, still returns
  `.codec`: such data has not been screened, and may have been made to use up time or
  memory. Damaged data gives `error.BadImage`. JBIG2 masks are handled the same way.
- `DisplayList.omissions.jbig2` is no longer set. The field is still there.

### Tested

On the JBIG2 images of a sample of 2,000 books (30% of them have JBIG2, many only as masks
of layered scans), at most 10 pages of each: 6,558 of 6,588 images are the same pixels as
Poppler decodes, **none differs**; 20 need halftones, which are not decoded, and 10 are
past the default limits. A decode takes about 40 to 75 ms for a page of 10 to 17
megapixels (one image at a time, ReleaseFast on one machine). Details and what was not
checked, including ITU's conformance streams, are in decision 0009.

## 0.8.0 (2026-11-29)

Checking and creating signatures, both **experimental** and **not reviewed by anyone but
their author**. No existing public function or error set changed since 0.7.0;
`flatten.Result` and `signature.Signature` each have a new field.

### Fixed

- **`flatten.widgets` could turn a field's text into `?` for good and remove the field**
  (text that WinAnsi lacks, such as Greek). It happened when the appearance was made here,
  when a form with `NeedAppearances` had another program's drawing replaced, and after
  `setText`, whose stored drawing has the `?`. Such widgets now stay and are counted in the
  new `flatten.Result.unencodable` (also part of `kept`). Long values, which were cut, and
  push button captions are covered too. New `flatten.widgetsWith` draws them with an
  embedded font. All released versions with flattening (0.5.0 to 0.7.0) have the fault.
- Filling a field with an embedded font could likewise redraw *other* fields of a form
  with `NeedAppearances` as `?`. They are now drawn with that font, or left alone, and
  then the flag stays on.
- A value inherited from a parent field that an update had changed was judged by its old
  value when appearances were made during that update.

### New

- New module `sign` (**experimental**): `sign.sign` writes a signature as an incremental
  update, through a signer that the program supplies; pdf-zig never sees a private key.
  `adbe.pkcs7.detached` or `ETSI.CAdES.detached`, invisible or showing the caller's
  canvas, in a new or an existing field, optionally certifying. It refuses where it cannot
  tell that a certification, field lock or seed value allows the signature. The rules are
  in decision 0007.
- `pdf_openssl.SigningKey` is such a signer, for keys from PKCS #12 or PEM bytes: RSA of
  2048 bits or more, ECDSA on P-256, P-384 and P-521, with optional time stamps through
  the program's function. New example `pdfsign`. With `ETSI.CAdES.detached` it follows
  PAdES baseline B-B and B-T as read; **no conformance is claimed.**
- New module `trust` (**experimental**): `trust.check` asks a judge the program supplies
  whether a signer's certificate is trusted and not revoked. `pdf_openssl.judge` is such a
  judge for certificate chains and revocation (CRLs and OCSP responses at hand; nothing is
  fetched). Nothing is trusted but what the program passes.
  A signer's certificate that limits its use must allow e-mail protection, document signing
  (RFC 9336, or Adobe's or Microsoft's usage for it) or any use.
  The time checked is the present, unless a signature or document time stamp that can be
  relied on proves an earlier one. By default that takes data showing that the time stamp
  authority was not revoked in a way that voids it (`accept_unchecked_time_stamps`).
- New module `dss`: reads the validation data a file carries (`/DSS`), unchecked.
- New module `verify` (**experimental**): `verify.check` asks a `verify.Verifier` that the
  program supplies whether a signature's signed bytes are unaltered. **It does not say who
  signed.**
- New optional module `pdf_openssl`, built with `-Dopenssl=true`: such a verifier on
  OpenSSL 3.5 or later, for `adbe.pkcs7.detached`, `adbe.pkcs7.sha1`,
  `ETSI.CAdES.detached`, `ETSI.RFC3161` time stamps and `adbe.x509.rsa_sha1`. It reports
  whether the signed data names the certificate (`Evidence.certificate_bound`) and a time
  stamp's time and accuracy, and the signature time stamps a signature carries.
  `signature.Signature` has the new `certificates` (from `/Cert`). Built
  that way,
  `pdfsigs` shows each signature's integrity. Without the option nothing changes.

## 0.7.0 (2026-11-28)

- New module `signature`: lists a document's signatures with what each claims (kind,
  certification level, field locks, name, date, reason), whether its byte range covers a
  whole revision but its own value, and which objects changed afterwards. **Nothing is
  verified.** New example `pdfsigs`, which can also save the signed revision.
- No existing public function or type changed.

## 0.6.0 (2026-11-27)

- Drawn text can use an embedded TrueType font: new `truetype.Font` and
  `draw.Font.embedded`, with `canvas.glyphs` for shaped text. Fonts are subset, honour
  their `fsType` embedding permissions, and keep their text searchable. `.otf` fonts with
  CFF outlines and `.ttc` collections are not read yet; there is no shaping.
- Forms and text boxes can be written in an embedded font: `form.setTextWith`,
  `setChoicesWith` and `resetWith`, `annot.addFreeTextWith` and `setContentsWith`, with a
  `form.Typeface`; new `draw.Embedder` stores a font once for all of an update. A form
  that asked for appearances (`NeedAppearances`) has the flag turned off, after its other
  widgets that relied on it are given appearances. Preview-and-print fonts are refused
  (`error.FontNotForForms`).
- **Fixed: of a dictionary key that a file repeats, the last now counts**, as in Poppler
  and MuPDF; the first did. A file with four `/AcroForm` entries had changes to its form
  written where those readers never looked. `write.dictWith` leaves one entry.
- New error cases, which switches need: `write.Error` has `UnfinishedFonts`;
  `form.Error` and `annot.Error` have `MissingGlyph`, `FontNotForForms` and `BadFont`;
  `compose.Error` and `draw.StampError` have `BadFont`. `draw.Font` has the new case
  `embedded`. `form.textForm`, `form.listForm`, `form.wrapLine` and `annot.freeTextForm`,
  the appearance builders, take the text as UTF-8 or units and a `form.Face`.

## 0.5.0 (2026-11-27)

Fields and marks that used to be blank are now drawn, forms can do more, and pdf-zig can
draw: new pages, and onto existing ones. No public function or type of 0.4.0 was removed
or had its signature changed.

### Check this when upgrading

- **Annotations and form fields without a stored appearance are now drawn**, and in a form
  with `NeedAppearances`, text and choice fields with a value are made again. So pages draw
  more, and **text extraction and search include those fields' values.**
  `interp.Options.generate_appearances` turns it off.
- `form.Error` has `NotMultiSelect` and `compose.Error` has `BadValue` and `PathOpen`:
  switches over them need the cases. `form.Field` has `multi_select` and `selected`.
- Filling a list box now writes its appearance; it no longer removes it and sets
  `NeedAppearances`.

### Forms

- New `form.setChoices` (several entries of a multi-select list) and `form.reset`.
- New `flatten.widgets`: makes a page's form widgets part of its content and takes those
  fields out of the form. Hidden widgets and signatures stay. **It is not redaction:** the
  earlier version stays in the file. `pdffill` has `--flatten`.
- Appearances are made for text, combo and list fields, check boxes, radio and push
  buttons, and for highlights and other text markup, squares, circles, lines, polygons,
  ink, free text and notes. New module `appearance`. They do not follow bevelled or inset
  border styles, and may place text taller than its box differently from other readers.
- A filled comb field with a border colour has lines between its cells.

### Creating and changing pages

- New `draw.Canvas` and `compose.Builder.addPage`: paths, colours, transparency, clipping,
  text in the twelve built-in text fonts, and JPEG or raw images, measured from the top
  left of the page. New example `pdfdraw`.
- New `draw.Stamp`: puts a canvas over or under pages of an existing file, upright at any
  rotation, crop box and `/UserUnit`. New example `pdfstamp`.
- New `compose.Builder.setInfo` (title, author and other document information).
- The built-in fonts cover WinAnsi (Western European) and are **not embedded**: a reader
  draws them with its own substitute, which may lack a character. There is no line
  wrapping, text shaping or embedding of other fonts yet.

### Also

- `DisplayList.omissions` says what a page uses that is left out or only approximated.
  `incomplete` means what it did. New example `pdfsurvey` and `test/tools/survey.py`.

### Fixed

- A button whose appearance states include no drawing at all was shown as nothing.
- `write.Update.write` reported `error.WriteFailed` when it ran out of memory; it now
  reports `error.OutOfMemory`.
- The `pdfsvg` example put the letters of a run too far apart.

## 0.4.0 (2026-11-27)

pdf-zig can now make new documents, to take PDFs apart and put them together. No public
function or type of 0.3.1 was removed or had its signature changed.

### Check this when upgrading

- Pages with `/UserUnit` now have their true size: `Page.displaySize` and
  `DisplayList.base` give points. **A viewer that applied `/UserUnit` itself must stop,
  or such pages are scaled twice.** `Page`'s boxes stay in user space units, and `Page`
  has the new `user_unit`. Sizes given to the annotation functions are points on the page.
- A page with a function-based or mesh shading (types 1 and 4 to 7), which is skipped,
  now has `DisplayList.incomplete` set.

### New

- `compose.Builder` makes a new document from blank pages and pages of other documents:
  create, delete, reorder, merge, split and rotate pages. Page content, annotations, links
  between imported pages, layers, fillable form fields and the bookmarks that lead to
  imported pages are carried over. Clashing form field and form font names get a number.
  The output uses compressed object streams. New example `pdfpages`.
  - Not carried: document information and metadata, page labels, document attachments,
    accessibility structure, scripts, signature values, links to other files and
    bookmarks with other actions. Encrypted sources are refused unless you allow an
    unencrypted copy. **Leaving a page out is not redaction.** See
    `docs/architecture.md`, "New documents". Drawing on new pages is not supported yet.
- `link.list`: the links of a page, with the page they go to, their URI or their named
  action. It follows none of them; check a URI's scheme before opening it.
- `Document.storedStreamData` and `Renderer.loadOcgs`, which `compose` uses. Parts of
  `outline`'s destination lookup are public too, for `link` and `compose`.

### Fixed

- Reading bookmarks could take time in proportion to bookmarks times named destinations
  on files built to make it so. After enough lookups the names are now indexed.

## 0.3.1 (2026-11-27)

Upgrade from 0.3.0 for the CMap fix. The only interface change is the new `form.Field.comb`.

- UTF-8 passwords with non-ASCII characters now open files encrypted at R2 to R4
  (they are converted to PDFDocEncoding). R5 and R6 passwords also get SASLprep's
  character mapping; its NFKC normalization is still not applied.
- In a composite font, a code outside the CMap's code space ranges now takes as many
  bytes as ISO 32000-1, 9.7.6.3 says. It could take too few, which shifted the rest of
  the string.
- Squiggly underlines are drawn as a zigzag, not a straight line.
- Filled comb text fields lay one character in each cell. `form.Field` has `comb`.

## 0.3.0 (2026-11-27)

A review of the whole library for bugs, and the fixes: crashes and hangs on small
malformed files, unbounded memory use, edits that could damage a saved file, and many
places where content was silently lost or wrong. The test suite grew from 114 to 306
tests. Treat every PDF as hostile: if you used 0.2.x on untrusted files, upgrade.

### License

0.3.0 is licensed under the GNU Library General Public License, version 2 or later
(`LGPL-2.0-or-later`). Releases up to 0.2.2 were published under the MIT License.

### Changes that need attention when upgrading

API:

- `write.Update.set` returns `error.InvalidObject` for object 0 or a number that is
  neither in the file nor from `add`; `add` returns `error.TooManyObjects` when numbers
  run out. Both are in `write.Error`.
- `form.Error` has `NotAnOption`; `outline.EditError` has `BadDestination`.
- `Renderer.fonts` is gone: fonts are cached in the `Document`.
- `crypt.Method` has `unsupported`; `encoding.Base` has `expert`.
- Switches over these error sets and enums need the new cases.

Behaviour:

- A password field's value is no longer written to `/V`; only the masked appearance is.
- Choice fields store the export value. A list box or non-editable combo box rejects
  text that is not one of its options.
- Annotation functions return `error.BadGeometry` for non-finite or huge numbers;
  colour components are clamped. `setContents` accepts only annotations and redraws
  text boxes. `annot.remove` also removes the popup.
- An annotated page gets its own `/Annots` array.
- Setting widgets that are written directly inside another object is `error.DirectObject`
  instead of a silent no-op.
- An unknown crypt filter or method is `error.UnsupportedEncryption` (it used to open
  with ciphertext as content).
- Pages that exceed the new limits return `error.LimitExceeded`; so does `q` nested more
  than 4096 deep (it used to be ignored past 256, corrupting the state).
- `filters.Result.rest` has full codec names (`DCTDecode`, not `DCT`).
- Text extraction orders rotated text along its baseline and forms lines differently,
  and spacing differs in places.
- Example programs exit with status 1 when a page fails and reject bad arguments.

Added:

- Limits: `interp.Options.max_content_bytes`, `max_glyphs`, `max_path_segments`
  (`max_commands` now counts pattern cells); `document.Options.max_retained_bytes`.
- `DisplayList.incomplete`, `PageList.truncated`, blend modes on text and shadings.
- `image.Pixels.pending_mask` and `image.withMaskSamples` for masks that need a codec;
  fax-coded masks are applied. **A viewer should check `pending_mask`.**
- `form.Field.exports` and `editable`; `write.Update.refTo`; 32-bit targets.

### Fixed, in short

- **Saved files:** object generations are kept; a bad `/Annots`, `/Size` or outline link
  can no longer overwrite or damage other objects; a repair during editing stops the
  write; bookmarks are no longer dropped; real numbers keep their value.
- **Crashes and hangs:** integer overflows and out-of-range conversions on file values,
  stack overflow on reference chains, exponential page, field, name and function trees,
  and quadratic repair, scanning, CMap and fax decoding.
- **Memory:** budgets for work done, not only per buffer; parsed objects cached instead
  of re-parsed per use; out of memory is reported instead of cached as missing objects.
- **Reading:** truncated Flate data, hybrid files, repair choosing stale data, crypt
  filters, inline images, CMap ranges and widths, Lab colour and images, `/None`
  separations, fax data with end-of-line codes, Type 3 fonts, optional content, text
  strings, and more.

## 0.2.2 and earlier

See the releases on GitHub.
