# 0007: Creating signatures

Status: **accepted** by the maintainer, 2026-11-28, and **built** (see "As built" at the end).
Part of stage 3 and of release 0.8.0.

## What the maintainer has said

- They have no signing hardware.
- Signatures can be visible or invisible: both.
- Time stamps: the viewer makes the network request. If pdf-zig supports them, it gives
  only the framework.
- No particular standard is required, though others who use the library may need one.
  Support for higher standards should be opt-in.
- **The time stamp framework is in 0.8.0.**
- **Opt-in PAdES B-B and B-T are both in 0.8.0**, subject to what the standard turns out
  to require, which has to be read first.
- On keys they asked what others do by default, with `~/.ssh` only as an example of a
  familiar place. They accepted the proposal below: no default place in pdf-zig, DKDE's
  own when the user asks, and PKCS #12 and PEM files in 0.8.0.

## Problem

pdf-zig can say what a signature covers, but cannot make one. A signature must leave every
earlier byte as it was, cover the whole new file except its own value, and use a private
key that pdf-zig should have as little to do with as possible.

## Proposal

### How a signature is made

1. An incremental update adds the signature dictionary, with room reserved for
   `/Contents`, in an existing empty signature field or a new one.
2. The update is laid out, `/ByteRange` is filled in, and a **signer** is given the two
   signed pieces. It returns the signature value.
3. The value is put in the reserved room, padded with zeros. A value that does not fit is
   an error; nothing is returned.
4. Before the file is returned, `signature.list` must find the new signature with sound
   coverage of the whole file.

Like the verifier, the signer is an interface. The core does no cryptography and **never
sees a private key**. `pdf_openssl` implements it with OpenSSL 3.5's CMS functions, so we
write no CMS encoder.

### Keys

**pdf-zig looks in no default place.** The signer is made from bytes the program passes
in: a PKCS #12 file (`.p12`, `.pfx`) or a PEM key and certificate chain, and a password.
Which file, and where it lives, is the application's business. pdf-zig writes no key
anywhere, and creates no keys or certificates.

For other programs there is no one place like `~/.ssh`. `pdfsig(1)` (Poppler, as
installed here) uses certificate stores that other software manages: an NSS database (a
directory it is given, a Firefox profile, `/etc/pki/nssdb` or `~/.pki/nssdb`) or GnuPG's
S/MIME store under `~/.gnupg`.

**For DKDE** (the viewer's choice, recorded here for its handoff):

- Let the user choose a key file, and remember its path. Do not copy it without asking.
- If the viewer offers to keep it, use `$XDG_DATA_HOME/dkde/signing/`
  (`~/.local/share/dkde/signing/`), directory mode 0700, files 0600, still encrypted.
  Never store the password in a file.
- **Not `~/.ssh`:** it belongs to SSH, whose key files carry no certificate.

Reading NSS or GnuPG stores, and hardware tokens, are left for later. The interface takes
no key, so a signer for them can be added without changing the core.

### Kinds and appearance

- Approval signatures, and certification (`DocMDP`) with its permission level. A
  certification must be the document's first signature (12.8.2.2), and a document
  certified to allow no changes is not signed again. **Other restrictions that earlier
  signatures set, such as field locks, need their own checks**, to be designed and tested
  before pdf-zig says it respects them.
- **Invisible** (a widget with an empty rectangle) or **visible**: the program draws the
  appearance on a `draw.Canvas`, with text, images or embedded fonts. pdf-zig draws
  nothing that claims validity. A picture of a signature proves nothing.
- Name, reason, location and contact are optional claims.

### Profiles: higher standards are opt-in

| Profile | Writes | When |
|---|---|---|
| Default | `adbe.pkcs7.detached`, with the signed attribute naming the certificate | first version |
| PAdES baseline B-B | `ETSI.CAdES.detached` and what the standard requires | opt-in, first version; its text must be read first |
| B-T | B-B with a signature time stamp | opt-in, first version, with the time stamp framework |
| B-LT, B-LTA | revocation data and document time stamps | later: they build on S3 |

**ETSI EN 319 142-1 V1.1.1** (see "What the sources say" below, which replaces this): clauses 5.1 to 5.5 and the first part of table 1 (6.3) were
read on 2026-11-28; **the rest of the table and its requirements a to m, and ETSI EN 319
122-1, which it builds on, must be read before building these profiles.** Already seen for
B-B: `content-type`, `message-digest` and one signing certificate attribute are required;
the CMS `signing-time` attribute **shall not be present** and `/M` shall; `/Cert` shall
not; attributes of ETSI EN 319 122-1 that table 1 does not list shall not be present; MD5
is not allowed. So the signer must control which attributes OpenSSL adds. Writing `ETSI.CAdES.detached` is not by itself conformance, and pdf-zig will not
claim conformance without a check by an independent validator. Sending any file to an
online validator needs the maintainer's permission, and only test files with throwaway
keys would be sent.

### Time stamps: a framework only

**pdf-zig makes no network requests.** The program may pass a *time stamper*: a function
that is given the bytes of an RFC 3161 request and returns the bytes of the response. How
it reaches a service, which one, and any account, are its own business.

The backend builds the request over the signature value, checks that the response answers
that request (digest and nonce), and adds the token to the signature. A response that
fails the check is an error: no file is returned that silently lacks a time stamp that was
asked for. **Whether the time stamp service is to be trusted is a question for S3's
checks, not answered by creating the signature.** More room is reserved when a time
stamper is given.

### Refusals

Encrypted files and files that needed repair (which `write.Update` refuses today), RSA
keys under 2048 bits and SHA-1 or weaker digests, a certificate that does not match its
key, and a field that is already signed. New signatures use SHA-256 or stronger.

## What the sources say (read 2026-11-29, before building)

- **ISO 32000-1:2008** (Adobe's free copy): 7.12; 12.7.2 tables 218 and 219; 12.7.4.5
  tables 232 to 234; 12.8.1 tables 252 and 253; 12.8.2.2 and 12.8.2.4; 12.8.4.
- **ETSI EN 319 142-1 V1.3.1 (2026-11)**, the current version: clauses 4, 5 and 6, with
  table 1 and requirements a to z. **It replaces the V1.1.1 read earlier.**
- **ETSI EN 319 122-1 V1.3.1 (2023-06)**: clauses 4, 5.1, 5.2.1, 5.2.2, 5.3 and 6.2.1.

What matters for writing B-B and B-T:

- `/SubFilter /ETSI.CAdES.detached`; DER signed data with **one** signer, whose
  certificate is in it; the byte range is the whole revision but `/Contents`.
- Signed attributes: `content-type` (id-data), `message-digest`, and one signing
  certificate attribute, version 2 preferred. Attributes of EN 319 122-1 that table 1
  does not list are not allowed. The claimed time goes in `/M`; for a PDF 2.0 revision
  the CMS `signing-time` **shall not** be present beside it, otherwise it should not.
- `/Cert` shall not be present. MD5 is not allowed; SHA-1 not for new PDF 2.0 signatures.
- B-T adds trusted time, here the `signature-time-stamp` unsigned attribute, DER, one
  token over the signature field's value without tag and length.
- A PDF 1.7 file using `ETSI.CAdES.detached` shall declare it: `/Extensions /ESIC` with
  `/BaseVersion /1.7` and `/ExtensionLevel 2` (142-1 5.6.1). A PDF 2.0 file shall not.
  ISO 32000-1 7.12.3 also wants the file's version to be at least the base version.
- **142-1 5.4.4 says PAdES signatures are validated by ETSI EN 319 102-1.** pdf-zig's
  checks follow decision 0008, not that standard, **which has not been read.** Nothing
  may call them PAdES validation.

**Tried with OpenSSL 3.5.5:** with `CMS_CADES`, `CMS_NOSMIMECAP` and
`CMS_NO_SIGNING_TIME`, the signed attributes are exactly `content-type`,
`message-digest` and `signingCertificateV2`, for RSA and ECDSA keys. All three flags are
in the 3.5.0 header. It also signs with an Ed25519 key and SHA-256, where RFC 8419 3.1
requires SHA-512.

## Rules in detail

### The interface

`pdf.sign.sign(gpa, doc, options, signer, writer)` writes the signed file, or nothing.
A **signer** gives an upper limit for the size of its value, and then the value for two
signed pieces and a format (`adbe.pkcs7.detached` or `ETSI.CAdES.detached`). A **time
stamper** is a function from an RFC 3161 request to the response; the signer uses it.
Neither the core nor the interface carries a key. The library reads no clock: **the
caller gives the time**, written as `/M`.

The file is signed as it is. To fill fields and sign, write the filled file first, open
it and sign that: each is then a revision of its own.

Before anything is written out, the result is read back: `signature.list` must find the
new signature in its field, with sound coverage of the whole file, nothing after it, and
the signer's value in it.

### What is written

- The signature dictionary: `/Type`, `/Filter /Adobe.PPKLite`, `/SubFilter`,
  `/ByteRange` and `/Contents` first, so that no text of a claim can come before them,
  then `/M` and the claims that were given.
- The field: an existing empty signature field, or a new one, merged with its widget, on
  a page. A new invisible widget has an empty rectangle; both kinds are marked to print
  and locked. `/SigFlags` is set to 3.
- A visible signature's appearance is a canvas the caller drew, of the widget's size.
  pdf-zig adds nothing to it. `NeedAppearances` is left as it is.
- A certification: a `/Reference` with the `DocMDP` transform and its `/P`, and
  `/Perms /DocMDP` in the catalog.
- A field with a `/Lock`: a `/Reference` with the `FieldMDP` transform, copied from it
  (12.8.2.4).
- For PAdES in a file below PDF 2.0: the `ESIC` extension entry, and `/Version /1.7` if
  the file's version is lower. An entry already at level 2 or higher is left.

### Refusals

**Where a rule cannot be told to be kept, pdf-zig does not sign.**

- Encrypted and repaired files; a file with more signatures than are examined.
- A field that is not a signature field, has a value, or is not an indirect object; a
  new field's name that is taken or holds a `.`.
- A certification where anything is signed already.
- A file certified to allow no changes, or whose permission level cannot be read. Under
  a certification that allows signing, **only an existing empty field** is signed: a new
  field adds an annotation, which level 2 does not allow.
- A field that an earlier signature's lock covers, or a signed field's `/Lock` covers,
  including by an incomplete list of names. A lock covers a name and the names under it.
- A field with a seed value dictionary (`/SV`) that requires anything: any `Ff` bit, a
  required time stamp, or an `MDP` entry. pdf-zig does not read seed values further.
- A visible appearance whose size is not the widget's, or on a field with no or several
  widgets; an appearance for an empty rectangle.
- A signer's value larger than the room reserved.

### The OpenSSL signer

- Keys from **PKCS #12** or **PEM** bytes and a password. It never prompts. Files that
  use ciphers outside OpenSSL's default provider are not read.
- **RSA of 2048 bits or more, and ECDSA on P-256, P-384 and P-521.** RSA signs with
  SHA-256 and PKCS #1 v1.5 padding; ECDSA with the digest of its curve's size.
- Refused: a certificate that does not match the key; one not valid at the time given;
  one that pdf-zig's own signer purpose rule (0008) would refuse.
- The value holds the signer's certificate and the others the caller gave.
- **Time stamps:** the request carries a SHA-256 imprint of the signature value, a random
  nonce and asks for the certificate. The response must grant it, and its token must
  hold that imprint and nonce, be intact by this backend's own verifier and not weak.
  Anything else fails the signing. **Whether the authority is trusted is not asked.**

## Choices made while the maintainer was away (2026-11-29), to be reviewed

Each is the narrower option, and can be widened without breaking anything.

1. **No Ed25519 signing yet:** it would need SHA-512 (RFC 8419), and how widely readers
   accept it is unknown. Verification handles it as before.
2. The refusals above: under any certification only existing fields; locks and seed
   values refused rather than interpreted further.
3. The certificate rules of the OpenSSL signer, which refuse an expired certificate and
   one made for another purpose.
4. `ETSI.CAdES.detached` output is described as **following** the B-B and B-T
   requirements read above. **No conformance is claimed:** no independent validator has
   checked it.

## Alternatives

| Option | For | Against |
|---|---|---|
| **Signer makes the whole value** (proposed) | OpenSSL builds the CMS; the core stays small | a backend per kind of key store |
| The program supplies only the private key operation, pdf-zig builds the CMS | any key store with a "sign this digest" call fits | we write CMS encoding: much security code. 0006 expected the caller to supply the operation; a signer is still supplied by the caller |
| pdf-zig takes key file paths and has a default folder | least work for applications | a library that goes looking for private keys |

## Testing

Signed files checked by `signature.list`, by `pdf_openssl` and by Poppler's `pdfsig`
(MuPDF too if it can), including a second signature on a signed file, certification, each
refusal, a value that does not fit, a failing signer and time stamper, and every
allocation failing. Tests make throwaway keys; none is committed. As with S2 and S3, no
review by anyone but the author is assumed, and releases say so.

## Questions for the maintainer (all settled)

1. **Keys:** pdf-zig takes bytes and has no default folder; DKDE's familiar place is
   `~/.local/share/dkde/signing/`, used when the user asks it to keep a key? **Yes.**
2. **Key kinds:** PKCS #12 and PEM files in 0.8.0, other stores and hardware later?
   **Yes.**
3. Time stamp framework in 0.8.0? **Yes.**
4. Opt-in B-B and B-T in 0.8.0, B-LT and B-LTA later? **Yes, both.**

## As built (2026-11-29)

`src/sign.zig`, `src/openssl/signer.zig` and `examples/pdfsign.zig`, by the rules above.
Points that the rules do not say:

- The signer has no check of its own that a time stamp names its certificate: the
  verifier that checks the token calls it intact only if it does.
- In a PKCS #12 file with no certificate for the key, OpenSSL reports none, so the answer
  is `NoCertificate`, not `KeyMismatch`.
- A key file over 1 MiB is not read. At most 16 certificates go with the signer's.
- Room reserved for a time-stamp token is 32 KiB, and a longer response is refused.

**Checked:**

- Tests in `src/sign_tests.zig`, with a stand-in signer, and in
  `src/openssl/signer_tests.zig`, which makes keys, certificates and a time stamp
  authority as it runs.
- Each safeguard was removed in turn, to see that a test then fails: all in `sign.zig`
  do. In the signer, all but two do. Those two are kept although OpenSSL 3.5 already
  enforces them, so no test can fail without them: that a loaded certificate matches the
  key (loading only ever pairs them), and that a response with a token grants it (its
  parser refuses one that does not).
- Other programs, with throwaway keys: Poppler's `pdfsig` 26.01 and MuPDF's
  `mutool sign -v` accept RSA and ECDSA signatures in both formats, and a time-stamped
  one, with `openssl ts` as the authority. `openssl cms -verify` verifies the values;
  the signed attributes of those without a time stamp are the three listed above. qpdf
  could not be run on the test machine.
- All tests in the four build modes, with and without OpenSSL, and on musl
  (`scripts/test-musl.sh`).
- Valgrind on the backend tests (no error, no definite leak) and on `sign_tests.zig`
  alone (no error). The latter says little: with Zig's own allocator Valgrind does not
  see single allocations. The whole core test program does not finish under Valgrind:
  Zig's page allocator panics on an `mmap` that is refused there, in tests that allocate
  much.

**Not checked:** conformance to PAdES by any validator; Adobe's readers; keys from other
software than OpenSSL. Nobody but the author has reviewed it.
