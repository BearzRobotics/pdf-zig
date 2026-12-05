# 0017: Long-term signatures: PAdES B-LT and B-LTA

Status: **accepted** by the maintainer (2026-12-05), with the answers proposed at the end: `VRI` on request,
the OCSP request built in pdf-zig, an existing `DSS` merged into, then scans. Stage 6, from stage 3's
leftovers (decision 0007 put B-LT and B-LTA "later: they build on S3"). All four steps are built (see the end).

## Problem

pdf-zig signs as `adbe.pkcs7.detached` or `ETSI.CAdES.detached` (B-B), and with a signature time
stamp (B-T). It *reads* the Document Security Store (`dss.zig`) and uses what it finds when it
verifies (decision 0008). It cannot yet **write** the two things that make a signature checkable
long after its certificates expire:

- **B-LT:** the validation data of a signature (the certificates of its chain, and the CRLs or OCSP
  responses that say they were not revoked) stored in the file, in the catalog's `/DSS`
  (ETSI EN 319 142-1, 5.4.2), added after signing by an incremental update.
- **B-LTA:** a **document time stamp** (a signature dictionary of `/Type /DocTimeStamp`, `/SubFilter
  /ETSI.RFC3161`) over the whole file including that store; later ones are added before the earlier
  one's authority expires, each covering the data of the last.

## What the maintainer has said (0007, 0008)

pdf-zig **makes no network requests**. A program supplies a `TimeStamper` and, for verifying, the
CRLs and OCSP responses. The same holds here: the library writes what it is given and says what
is needed; fetching is the program's business.

## Proposal

A new module `src/validation.zig`, and one function in `sign.zig`. Every function writes an
incremental update after the whole of the file given, so earlier signatures stay intact (a `DSS` and
a document time stamp are not restricted by `DocMDP`, 0008).

### 1. What is needed (`validation.needed`)

For signature `i` of a document: the chain pdf-zig builds for its signer (the same code as
verifying, so a chain pdf-zig cannot build is reported, not guessed), and for every certificate of
it below its anchor the places that speak for its revocation: the OCSP responder URLs (the
`id-ad-ocsp` access method of the authority information access extension) and the CRL
distribution point URLs, with a ready DER `OCSPRequest` for each (RFC 6960 4.1). The result is data;
**pdf-zig does not open the URLs**, and says that a URL from a certificate is untrusted input (a
program fetching it should refuse local addresses and bound size and time). The same for the
signature's own time stamp authority, and for the last document time stamp's.

### 2. Adding it (`validation.add`)

`validation.add(gpa, doc, data, w)`: `data` holds DER certificates, CRLs and OCSP responses the
program fetched (and, optionally, the signature they are for). It

- checks each with the verifying code (**a CRL or response that does not verify, or does not
  speak for a certificate of the chain, is refused, not stored**), and drops what the file's `DSS`
  already has (compared by bytes);
- writes each as a stream and **adds** them to `/DSS /Certs`, `/CRLs` and `/OCSPs`, keeping what is
  there (arrays are only appended to: an existing store is never shortened);
- with `vri = true`, writes a `/VRI` entry for the signature (see the questions), sorting the same
  data by signature.

Limits are those of reading (`dss.max_items`, `dss.max_item_bytes`, `dss.max_total_bytes`); a
store that would pass them is `error.TooLarge` and nothing is written.

### 3. A document time stamp (`sign.documentTimeStamp`)

`sign.documentTimeStamp(gpa, doc, options, stamper, w)`: adds an invisible signature field and a
`/DocTimeStamp` dictionary whose `/Contents` is the time stamp token for the SHA-256 (or SHA-384 or
SHA-512, as asked) hash of the byte ranges, got through the existing `TimeStamper`. It uses the
machinery of `sign`: the same placeholder, byte range and reserve, and fails writing nothing if the
token is longer than the room or its `messageImprint` is not the hash asked for. Only
`ETSI.RFC3161` is written (not Adobe's older `adbe.pkcs7` forms).

A signed document is made B-LTA by: `sign` with a time stamp (B-T), `validation.add`, then
`documentTimeStamp`; and kept so by repeating `validation.add` (for the last stamp's authority) and
`documentTimeStamp` before the last authority's certificate expires.

### 4. Reading it back: what a file claims (`validation.level`)

`validation.level(doc, i)` says, from structure only, which of B-B, B-T, B-LT and B-LTA the
signature appears to have: signature time stamp present, data for every certificate of its chain in
the store, a document time stamp after the store. **It is not a conformance check and says so**
(0007: no conformance is claimed without an independent validator).

### 5. The example

`pdfsign` gains `--add-validation FILE...` (DER files the user fetched) and `--doc-timestamp`
(through the same time stamp helper the other options use). The example fetches nothing either;
`pdfsign --needed` prints what `needed` returns, one URL or request per line, for a script to use.

## Steps

A. `needed` (chain, URLs, OCSP requests); B. `add` (the store, VRI); C. `documentTimeStamp`;
D. `level` and the example. One commit each. Tests from the standard where it has examples,
hostile inputs (huge stores, a cycle in the chain, URLs with odd schemes, a response for another
certificate), round trips through `trust.check` (with `-Dopenssl=true`), mutation runs for each
step, and a comparison with local tools where installed (`pdfsig`, OpenSSL's `ocsp` and `crl`,
pyHanko if present). **Sending files to an online validator needs the maintainer's permission**,
and only files with throwaway keys would be sent.

## Not here

Fetching anything. Ed25519 signing. LTV for the *time stamp authorities'* own chains beyond what
`needed` lists. Archive time stamps in the CAdES attribute sense (those are not PAdES). Signatures
in encrypted files (pdf-zig cannot write them).

## Questions for the maintainer

1. **VRI:** write it? ETSI makes it optional, and reading ignores it; some validators use it (the
   key is the SHA-1 of the signature's `/Contents`, in upper-case hex: to be checked against the
   text before building). Proposed: yes, off by default.
2. **OCSP requests:** build the DER `OCSPRequest` in pdf-zig (small, no dependency), or leave
   it to the program? Proposed: build it; it needs only SHA-1 or SHA-256 of two fields.
3. **A store with someone else's data:** when a file already has a `DSS`, merge (proposed) or
   refuse?
4. **Order:** this design, then the scans item (JBIG2 Huffman and MMR)?

## As built: step A, what is needed

`src/openssl/validation.zig` (`needed`, `Needed`, `Item`), `trust.requestFor`, and `judge.build`
(the chain building of the judge, now shared). As proposed, with these points:

- **It lives in `pdf_openssl`, not in the core.** The core has no certificate parser, and the chain
  is built by OpenSSL; `needed` takes the judge's own `trust.Request`, which `trust.requestFor` makes
  for a signature of a document (null if it is not intact, is of another document, or has no
  anchors). The writing steps (B and C) will have their file-writing half in the core, as proposed.
- **Checked at `options.now`.** Time stamps are not looked at: the chain is the one for the present.
- **URLs:** `http` and `https` only (any case), up to 2,048 bytes, printable ASCII without spaces,
  a host, at most 8 of each kind per certificate; others are counted in `left_out`. A name that is
  not a URI (a DNS name in a distribution point) is passed over, not counted.
- **The OCSP request** is made with OpenSSL (`OCSP_cert_to_id`, SHA-1 as most responders expect, no
  nonce), and a test compares its bytes with OpenSSL's own for each pair of certificates.
- The anchor's own revocation is never asked about.

**Checked:** tests with throwaway certificates (a chain of three with URLs on each certificate
and on the anchor, one that is its own anchor, the wrong anchor, junk, expiry; ten URLs of each kind;
hostile URLs: too long, no host, nothing after the scheme, a space, a byte over 0x7e, a DEL, another
scheme, capitals); and from a signed document, the question for its chain, refused for an altered
signature, a report of another signature and no anchors. Each safeguard removed in turn
(`test/tools/mutants-validation.py -- -Dopenssl=true`): all are caught, after tests for fourteen. Two
were left out: that a distribution point is a full name (the wrong choice reads a pointer that never
looks like a URL, so no test can tell), and a failure inside `OCSP_cert_to_id` (it needs OpenSSL to fail).

## As built: step B, adding the data

`dss.add` (core, `src/dss.zig`) and `validation.add` (`pdf_openssl`). As proposed, with these points:

- **Two halves.** The core writes: each item as a stream, appended to `/Certs`, `/CRLs` and `/OCSPs`
  of the catalog's `/DSS`, whether the store, its arrays or the catalog hold them directly or by
  reference. What is there is kept, **including entries `dss.read` cannot take**; an item whose bytes
  are in the store already is not written again. A `/DSS` or array of another kind is
  `error.DamagedStore` (nothing is guessed over); a store that would pass `max_items`,
  `max_item_bytes` or `max_total_bytes` (counting what it holds) is `error.TooLarge`. Nothing to add
  writes the file as it was. The OpenSSL half decides what may go in.
- **What is let in:** certificates that parse; CRLs signed by an issuer of the chain (name, key usage
  and signature); OCSP responses about a certificate of the chain, signed by its issuer or a delegate
  the issuer entitled (the judge's own rules). **Anything else is refused and listed** (`Refused`:
  kind, index, `unreadable` or `not_for_chain`); the rest is written. With no trusted chain nothing is
  written (`no_chain`). **Freshness is not looked at**: a program that wants current data asks `needed`.
- **VRI** (`Options.vri`): an entry `/Cert`, `/CRL`, `/OCSP` keyed by the upper-case hex SHA-1 of the
  signature's `/Contents` as `Signature.value` gives it (decoded, with the zero padding the file has).
  It names the data of the call, new or already in the store; an existing entry is added to.
  **Not checked against the ETSI text**: whether the padding belongs in the hash.
- **No extension is declared** for `/DSS` in files below PDF 2.0 (`sign` declares `ESIC` for
  `ETSI.CAdES.detached`); whether it should be is to be settled against the text.

**Checked:** tests of the core with stores held every way, doubled data, hostile stores and limits
(memory failure at every allocation); with OpenSSL, throwaway chains: good and refused CRLs (another
issuer, the signer's own, a wrong signature, a wrong name, junk, bytes after) and responses (another
signer, another certificate, not successful, junk, bytes after), and the judge then finding the
data in the file. Each safeguard removed in turn (`test/tools/mutants-dss-add.py`,
`mutants-validation-add.py -- -Dopenssl=true`): all caught after five tests were added. Three are
left out as equivalent (an unsuccessful response has no basic response either way; a CRL signed by the
signer cannot pass its key usage; a chain of one).

## As built: step C, the document time stamp

`sign.documentTimeStamp` (core) and `DocumentStamper` (`pdf_openssl`). As proposed, with these changes:

- **The token is got by a `Signer`, not a `TimeStamper` alone.** The core would otherwise need to
  build a `TimeStampReq`, read the response and read inside the token. Instead `documentTimeStamp`
  is `sign` with the new `Format.rfc3161` (`/SubFilter /ETSI.RFC3161`, `/Type /DocTimeStamp`, no
  `/M`, claims or references), and the signer it is given returns the token. `DocumentStamper`
  (`.stamper`, `.hash` of SHA-256, SHA-384 or SHA-512) hashes the two pieces, asks the program's
  `TimeStamper` with a nonce, and returns the token **only if** the response is granted, answers this
  request, and its token verifies for exactly these bytes with a digest and key that are not weak.
  Otherwise nothing is written. `sign` refuses `.rfc3161`, and the signing key and the stamper each
  refuse the other's format.
- **A certified file takes a stamp** (`checkCertification` is not applied); the stamp is a new
  invisible signature field (`StampOptions.field`, page and name), and the file read back must list
  it as covering all of it. A second stamp covers the first.
- **Whether the authority is trusted is for `trust.check` to say** (`time_stamp_anchors`).

**Checked:** with a throwaway authority: a stamp over a file with a signature and a store, all three
hashes, judged trusted; every spoiled answer of the authority refused as for signature time stamps
(wrong imprint, replay, refused digest, truncated, garbage and others), a weak authority key, a token
longer than the room, a bad time, the two kinds of signer swapped, a certified file, two stamps in a
row. Each safeguard removed in turn (`test/tools/mutants-doc-stamp.py -- -Dopenssl=true`): all caught.
Not yet checked: a stamp read by another tool (`pdfsig`, pyHanko), in the comparison of step D.

## As built: step D, the level and the example

`validation.level` (`pdf_openssl`) and `examples/pdfvalidate.zig`. As proposed, with these points:

- **`level` is in `pdf_openssl`**, not the core: it reads the signature value's CMS (for the signature
  time stamp attribute and the certificates) and builds the chain. It gives `?Level` (`b_b`, `b_t`,
  `b_lt`, `b_lta`), null for what is not an `ETSI.CAdES.detached` signature, a value that cannot be
  read, a document time stamp, an unsound coverage. **It says what is there, not that it would be
  accepted, and the doc says so.**
  - B-T: the signature has a signature time stamp attribute.
  - B-LT: and the store, with the value's certificates, makes a chain from the signer to the first
    certificate that issued itself (by name and signature, at most 16 links), with a CRL or OCSP
    response speaking for each certificate below that end (the same functions that `add` uses).
  - B-LTA: and a document time stamp made after the signature covers a file whose store holds all
    that (the file is read as it was up to the stamp).
  - Dates are not looked at, and nor is whether the chain ends at anyone trusted.
- **The example is `pdfvalidate`**, not new options of `pdfsign` (which has no time stamp helper and
  stays a signing tool): `level`, `needed` (one `crl URL` or `ocsp URL BASE64-REQUEST` line per
  place), `add` (`--cert`, `--crl`, `--ocsp`, `--vri`; DER or PEM; exit 1 if something was refused,
  after saving the rest), `stamp` (`--hash`). A time stamp service is reached only through a program the
  user names (`--command`, run with the name of a file that holds the DER request, printing the DER
  response); `pdfsign` got the same as `--stamp-command` so that a signature can be B-T. Nothing is
  fetched by pdf-zig and no file is overwritten.

**Checked:** tests of every step of the levels, with throwaway chains (a missing root, data of
another issuer, a name without the key, data for only one of three certificates, a stamp before the
store or before the signature, a chain longer than is followed, a byte range that is not sound);
each safeguard removed in turn (`test/tools/mutants-level.py -- -Dopenssl=true`): all caught after
four tests were added; four are left out as equivalent or untestable (said in the file). **Against
other tools** (OpenSSL's CLI made the certificates, CRL and time stamp authority; `pdfsign --pades
--stamp-command`, then `pdfvalidate add --vri`, then `stamp`): `level` went B-T, B-LT, B-LTA;
`openssl ts -verify` accepts the document time stamp over exactly the two byte ranges
(`-token_in`, root as CA); Poppler's `pdfsig` reads the first signature as valid and does not
verify the document time stamp (it lists it as a signature of unknown type, "not yet verified").
pyHanko and an independent PAdES validator were not available: **no conformance is claimed**,
and sending files to an online validator needs the maintainer's permission.

## Open points

The VRI key's input (with or without the zero padding of `/Contents`), and whether `/DSS` in a file
below PDF 2.0 needs an extension declaration, are not settled against the ETSI text.
