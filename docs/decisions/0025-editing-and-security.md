# 0025: Editing and security

Status: **accepted** by the maintainer, 2026-12-09 (steps A to E as designed; F left to the viewer; G built in the openssl module only). Section 4 of "Left to do" (`docs/ROADMAP.md`). A release follows this section.

## Problem

Edits stop where the file is encrypted or damaged, and some edits a viewer needs are missing:

- bookmarks can be added at the top level and removed, but not renamed, moved or added under a parent;
- annotations: text markup, notes, ink and free text can be made; shapes, lines, stamps and links
  cannot, an existing annotation's colour, place and size cannot be changed, and removing one leaves
  its replies behind;
- references are resolved by object number alone; the generation is never compared;
- an encrypted file cannot be edited (`error.Encrypted`) and no encrypted file can be written;
  a document cannot be given an owner password; the embedded-file crypt filter (`/EFF`) is read
  but not written;
- a password that needs full Unicode normalisation (NFKC) is tried after SASLprep's character
  mapping only; the public-key security handler is refused.

## Proposal

One commit per step, each with tests and a safeguard check, docs and viewer notes.

### A. Bookmarks (`outline.zig`)

- `outline.rename(upd, num, title)`; `outline.move(upd, num, parent, before)` where `parent` is an
  item's object number or null for the top level, and `before` the sibling to go in front of
  (null for the end); `outline.addUnder(upd, parent, page_num, title, top)`. All find items by
  walking, as `add` does, and keep `/Parent`, `/Prev`, `/Next`, `/First`, `/Last` and `/Count`
  right. A move into the item's own subtree is refused (`error.WouldLoop`).

### B. Annotations (`annot.zig`)

- New: `addShape` (square, circle: interior and border colour, width), `addLine` (two points, end
  styles), `addStamp` (a rectangle and a standard name such as `Approved`, `Draft`, drawn as a text
  appearance), `addLink` (a rectangle and a destination, or a URI). Each has an appearance stream,
  as the existing ones do.
- Changing: `setColor`, `setRect` (the appearance is made again for the new size), `setBorder`.
- `remove` takes the replies with it (`/IRT` chains; a reply's popup too), bounded and loop-safe.

### C. Generation numbers

Resolve a reference only when the generation in it is the one of the entry (a freed or reused
number gives null, as the standard says). Measure first on the maintainer's collection (counts
only): how many files have references whose generation differs from the table's. If damaged files
would then show less than today, treat a mismatch as a match when the file was repaired. Decide
on the numbers.

### D. Editing encrypted files

`Update.init` accepts an encrypted source whose key was found (the password was right). Objects
are held in plain form while editing and encrypted as they are written, with the file's own
method and key (RC4, AES-128 or AES-256), using each object's number and generation (strings
in objects and in streams' dictionaries, and stream data). The encryption dictionary and `/ID`
are carried to the new trailer; the update does not change the key. A file whose method cannot be
written is still refused.

### E. Writing encrypted files

- `write.Encryption { user_password, owner_password, permissions, method }` for a new document
  (`compose`) and for a whole-file rewrite of an existing one: **AES-256 (V5, R6)** only, as
  the standard now requires; the file key comes from the system's random source; `/U`, `/UE`,
  `/O`, `/OE`, `/Perms` and `/EncryptMetadata`. Older methods are not offered for writing.
- **Owner password** and permissions: an owner password different from the user's, the permission
  bits, and the `/EFF` crypt filter for embedded files (`/EFF /StdCF` writes attachments with the
  stream filter of their own).
- Tests: files written are read back by pdf-zig, qpdf and Poppler (`pdfinfo`, `pdftotext`);
  `qpdf --check` and `--show-encryption` where it is installed.

### F. Password normalisation (NFKC)

The viewer normalises. Doing it here needs about 77 KB of Unicode tables unpacked, for a case that
only matters when a password uses characters that decompose (compatibility forms such as the
ligature "fi" or full-width letters). See the question.

### G. Certificate (public-key) encryption

Read only: a document encrypted with `/Filter /Adobe.PubSec` opens when the caller gives a
certificate and private key (PEM or PKCS#8 and X.509). Built into `pdf_openssl` only (CMS
`EnvelopedData` is parsed and decrypted by OpenSSL 3.5); the core library stays free of it.
`Options.certificate` names them; without the openssl module the error stays
`UnsupportedEncryption`. Writing public-key files is not proposed.

## Testing

Round trips through pdf-zig and, where installed, qpdf and Poppler; hostile input for every
walk (loops in `/Next`, `/IRT`, and deep outlines); every allocation failing; safeguards removed in
turn for each step.

## Alternatives

| Option | For | Against |
|---|---|---|
| **AES-256 only for writing** (proposed) | the standard's current method; small | files for readers older than 2011 cannot be made |
| RC4 and AES-128 as well | works with old readers | weak or superseded methods; more code and more to get wrong |
| Rewrite encrypted files whole instead of appending | one key choice | loses the undo-by-truncation of every other edit |
| Normalise (NFKC) in the library | a password with compatibility forms opens | 77 KB of tables for a rare case the viewer can handle |

## Decisions

- F: the viewer normalises passwords (NFKC); the library keeps SASLprep's character mapping. `HANDOFF-viewer.md` says so.
- G: read-only certificate encryption, in `pdf_openssl` only.

## As built

### Step A: bookmarks

`outline.rename`, `outline.move` and `outline.addUnder` as designed, in `src/outline.zig`, with `src/outline_edit_tests.zig`. `remove` now shares its parts (`unlink`, `recountChain`) with them. A refused `move` (loop, unknown item, `before` not a child of the new parent) changes nothing in the update. The result was also read by MuPDF (`mutool show outline`) as expected.

### Step B: annotations

`annot.addShape`, `addLine`, `addStamp`, `addLink`, `setColor`, `setBorder`, `setRect` and the reply-taking `remove`, with `src/annot_edit_tests.zig`. Appearances come from `appearance.make` (which now draws arrow ends, `/LE` `OpenArrow` and `ClosedArrow`; other end styles are not drawn) except for stamps, which are drawn as the words in Helvetica-Bold inside a border. `setBorder` and `setRect` take the annotation's page. A link has no appearance and a border of width zero.

### Step C: generation numbers

Measured first on a random sample of 3000 PDFs of the maintainer's collection (read only; counts only): 2998 opened, 4 of them repaired; of 2 829 346 references, **1** had a generation other than the object's, in one file that was not repaired. A mismatch is therefore the null object (`Document.resolve`), as the standard says and Poppler does; a repaired file is not checked, as its generations cannot be trusted. Looking up a page for a destination still goes by number alone.

### Step D: editing encrypted files

`Update.init` accepts an encrypted source; `Update.write` encrypts each written object's strings and stream data (`crypt.Crypt.encrypt`), carries `/Encrypt` to the new trailer and leaves `/ID`'s first string. A stream taken from the file is decrypted under its own number first; streams with their own `/Crypt` filter and metadata under `/EncryptMetadata false` are written as the file's rules say. The AES initialization vector is HMAC-SHA256 of the object number, generation and data under the file key, so writing needs no random source and the same edit gives the same bytes; equal data in the same object encrypts alike. Signing an encrypted file stays refused, as the signature's `/Contents` must not be encrypted and that is not written.

Checked with `src/crypt_write_tests.zig` on the ten encrypted fixtures (RC4 40 and 128, AES-128, AES-256 R5 and R6, object streams, clear metadata); MuPDF decrypts the added stream and note on all ten and Poppler opens all ten.

### Step E: writing encrypted files

`write.Encryption` (`crypt.Setup`) is an option of `compose.Builder`: an `std.Io` for the random key and salts, the two passwords, `Permissions` and `attachments_only`. There is no `method` field, as only AES-256 R6 is written. There is no separate whole-file rewrite function: an existing document is rewritten by importing its pages, which carries what `importPages` carries and no more. `/EncryptMetadata` is always true. The file is headed `%PDF-2.0`.

Two things the design did not foresee, both because the library could not read what it was to write: **the owner password now opens files** (algorithm 7 up to R4, algorithm 2.A for R5 and R6), and **`/EFF` is now read**.

**`/EFF` is poorly supported by readers.** With attachments only, MuPDF and Poppler ignore `/EFF`. Each embedded file stream therefore also names its filter itself (`/Filter [/Crypt ...]`), which MuPDF follows; Poppler 26.01 still cannot save such an attachment. `/CheckSum` is left out in this mode, as it would stand unencrypted. The files' names and descriptions are in the clear, and this library, like MuPDF, asks for the password to open the document although the standard would allow reading it without.

Checked with `src/encrypt_new_tests.zig`; the owner password on eleven fixtures made by qpdf. By hand: Poppler (`pdftotext`, `pdfinfo`, `pdfdetach`) and MuPDF (`mutool draw`, `show`) open the new files with either password and refuse wrong ones. **qpdf was not run** (it cannot open files on the development machine).

### Step F: password normalisation

Nothing built; `HANDOFF-viewer.md` says that the viewer normalises.

### Step G: certificate encryption

`Document.Options.certificate` is a `crypt.Certificate`, an interface with one call: open an envelope. `pdf_openssl.RecipientKey` implements it with `CMS_decrypt`; the library derives the file key itself (SHA-1, or SHA-256 for V5, over the seed, every recipient object and, when metadata is clear, four `FF` bytes). `/SubFilter` s3, s4 and s5 are read; crypt filters that encrypt must be one and the same. `recipient_permissions` records the permissions; they are not enforced. A key that is no recipient's gives `PasswordRequired`. An edited file stays encrypted with the same key (`write.Update`); writing new public-key files is not offered.

A caveat of OpenSSL's protection against padding oracles: for an RSA recipient entry that names the certificate but was made for another key, it returns random bytes rather than an error. Only a content of 20 or 24 bytes is accepted, and nothing in the file can confirm the key, so such a case (two certificates with the same issuer and serial) could open as unreadable content.

Content ciphers of OpenSSL's legacy provider (RC2, which very old files may use) are not available.

Checked with `src/openssl/recipient_tests.zig` (keys made at run time) and, by hand, `test/tools/pubsec-check.py`: 14 files written by pyHanko 0.38 (s4 RC4 40 and 128, s5 RC4, AES-128 with and without clear metadata, AES-256 with and without a MAC; RSA and P-256 recipients) opened for their recipient and were refused for a stranger. The ISO 32004 integrity MAC is not checked.
