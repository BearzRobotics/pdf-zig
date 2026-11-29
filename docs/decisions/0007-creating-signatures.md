# 0007: Creating signatures

Status: **accepted** by the maintainer, 2026-11-28. Nothing is implemented yet. Part of stage 3
and of release 0.8.0; it is built after S3 (decision 0006).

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

**ETSI EN 319 142-1 V1.1.1:** clauses 5.1 to 5.5 and the first part of table 1 (6.3) were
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
