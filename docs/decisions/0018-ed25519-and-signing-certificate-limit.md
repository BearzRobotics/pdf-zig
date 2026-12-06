# 0018: Ed25519 signing, and the limit a signature puts on its chain

Status: **accepted** by the maintainer (2026-12-05); steps A and B are built (see the end), with the answers proposed at the end (questions
1 to 3; and the scan work stays in the plan). Stage 6, from stage 3's leftovers (decision 0007 put
Ed25519 signing off; decision 0008 left the chain limit of RFC 5035 unenforced).

## Problem

Two limits that earlier decisions recorded and said to look at again:

1. **No Ed25519 signing.** `SigningKey` takes RSA (2048 bits or more) and ECDSA on P-256, P-384
   and P-521. Verification already handles Ed25519 (`verify.Key.kind`, `revocation.strong`).
   Decision 0007 left signing out because RFC 8419 requires SHA-512 and it was not known how
   widely readers accept it.
2. **The limit of RFC 5035 is not enforced.** The `signingCertificateV2` attribute names the
   signer's certificate first. Of any further `ESSCertIDv2` the RFC says (5035 section 3, and
   the same for 2634's `ESSCertID` in section 4): "the certificates after the first one limit the
   set of certificates that are used during validation … public key certificates (limiting path
   validation) … If only the signing certificate is present, there are no restrictions." pdf-zig
   checks the first one and ignores the rest, so a chain may be built from certificates the
   signer did not allow.

## Read for this note

- RFC 8419 (EdDSA in CMS), 3.1, **with signed attributes**, which every pdf-zig signature has:
  `SignerInfo.digestAlgorithm` MUST be `id-sha512` with the parameters absent;
  `message-digest` MUST be the SHA-512 of the content; `signatureAlgorithm` MUST be `id-Ed25519`
  (1.3.101.112), parameters absent. Ed448 needs SHAKE256 (512-bit output) instead.
- RFC 5035 as quoted above.
- **Tried with OpenSSL 3.5.5** (`openssl cms -sign -cades -nosmimecap -md …` with an Ed25519
  key): the CMS code takes the digest it is given, **including SHA-256, which RFC 8419 forbids**,
  and `cms -verify` accepts either. So pdf-zig must ask for SHA-512 itself, and must not assume
  OpenSSL picks it.
- **Not read:** whether ETSI EN 319 142-1 and its cryptographic suites (TS 119 312) allow
  Ed25519 for PAdES, and whether ISO 32000-2 12.8.3 does (it names RSA and ECDSA; I have not
  read it for EdDSA). **Not known:** which readers accept an Ed25519 signature in a PDF. Both are
  to be tried with the local tools (`pdfsig`, OpenSSL) and said, not assumed.

## Proposal

### A. Ed25519 signing

- `SigningKey.digest()` returns **SHA-512 for an Ed25519 key** (OpenSSL's `EVP_PKEY_ED25519`).
  Everything else about signing is as for the other keys: the same signed attributes (content
  type, message digest, signing certificate v2, no signing time), the same chain in the value,
  the same checks of the certificate (purpose, validity at the time of signing). Room: the
  signature is 64 bytes, so the room by `EVP_PKEY_get_size` is more than enough.
- **Only for `ETSI.CAdES.detached`.** `adbe.pkcs7.detached` is the older Adobe form, and nothing
  I have read allows EdDSA in it. A request for `.pkcs7_detached` with an Ed25519 key fails with
  a new `SignerError.KeyNotForFormat`, writing nothing. (Widening it later breaks nothing.)
- **Ed448 stays refused** (`UnsupportedKey`): SHAKE256 as a CMS digest is rarer still, and
  nobody asked.
- A time stamp authority's key may already be Ed25519 (the token is checked by the verifier);
  no change. A certificate signed by an Ed25519 issuer already builds a chain (OpenSSL) and
  counts as strong (`revocation.strong`).
- `pdfsign` needs no change: it takes any key `SigningKey` takes. (`--pades` is then required
  for Ed25519; the refusal says so.)

### B. The limit of RFC 5035

- The verifier, which already reads the attribute to compare the first entry, also returns the
  **other entries** as a new field of `verify.Evidence`: `certificate_limit: ?[]const CertHash`
  (`digest: Digest`, `hash: []const u8`), null when the attribute lists only the signer's.
  `issuerSerial` is not used: the hash is enough to name a certificate, and matching less is
  the narrower choice.
- `trust.Request` carries it, and **`judge.build` offers OpenSSL only the intermediate
  certificates that match an entry** (the signer's own and the anchors are not subject to it).
  An entry whose hash algorithm pdf-zig cannot compute matches nothing. A chain that needs an
  intermediate outside the list is then **not built**: the answer is `untrusted`, as for any
  chain that cannot be built, because the signer did say what it allowed.
- Because `needed`, `add` and `level` build chains through `judge.build`, they follow the same
  limit with no further code.
- A time-stamp token's own signing-certificate attribute is read the same way (its signer is
  judged by the same code).

## Steps

A. Ed25519: `SigningKey`, `KeyNotForFormat`, tests, cross-checks (`openssl cms -verify`, OpenSSL's
view of the attributes, `pdfsig` on a file signed by pdf-zig). B. The limit: `Evidence`, `Request`,
`judge.build`, tests. One commit each; each safeguard removed in turn
(`test/tools/mutate.py`); Debug tests with and without `-Dopenssl=true`; no release without
the maintainer's approval.

## Tests

- **A:** an Ed25519 leaf under an Ed25519 root and under an RSA root, signed as CAdES with and
  without a signature time stamp, then verified, judged trusted, and given `needed`, `add` and a
  document time stamp; the value's `digestAlgorithm` is SHA-512 and its `signatureAlgorithm`
  `id-Ed25519` with no parameters (read back from the DER); a value signed over altered bytes is
  refused; `pdf_openssl`'s verifier says Ed25519, 256 bits; `pkcs7_detached` is refused with
  nothing written; Ed448 and a tampered certificate are refused; and `openssl cms -verify` from
  the command line accepts the value (a tool check, recorded here, not a unit test).
- **B:** a signature naming the signer and two intermediates of a three-link chain builds; one
  that names only the signer builds, as before; one whose list misses the intermediate that the
  chain needs does not; an entry with an unknown hash algorithm matches nothing; an entry that
  hashes another certificate matches nothing; duplicate entries and an oversized list (a limit
  on entries read, 64) do not matter or are bounded; a certificate hidden in the store
  (`/DSS`) is not used if the list leaves it out.

## Not here

Ed448. Ed25519 in `adbe.pkcs7.detached`. `issuerSerial` matching. Attribute certificates in the
list (they are skipped). A change to how the first entry is compared. Any claim of PAdES
conformance.

## Questions for the maintainer

1. **Ed25519 only in `ETSI.CAdES.detached`** (proposed), or in both formats?
2. **A chain that needs an intermediate outside the signer's list is `untrusted`** (proposed).
   The alternative is `not_checked`, which says pdf-zig does not know; but the signer did say.
3. Ed448: leave refused (proposed)?
4. Order: this design, then the scans item (JBIG2 Huffman and MMR). **Answered (2026-12-05): the
   maintainer wants the scan work built;** it is not dropped.

## As built: step A, Ed25519 signing

`SigningKey` now takes an Ed25519 key (`signer.zig`: SHA-512 as its digest, `KeyNotForFormat` for
`adbe.pkcs7.detached`, which pdfsign reports). As proposed. Ed448 is still `UnsupportedKey`.

**Checked:**
- A value read back from the DER has SHA-512 as the signer's digest and the message digest (64
  bytes) and `id-Ed25519` as the signature algorithm, **with no parameters on either** (RFC 8419
  3.1), signed under an RSA root and an Ed25519 root. It verifies, is judged trusted (including a
  signature time stamp), is `altered` when a signed byte changes, and goes on to the data for its
  chain (B-LT) and a document time stamp (B-LTA) as an RSA signature does. The tests that gave the
  key kinds take Ed25519 too; the format refusal writes nothing; Ed448 is refused.
- `openssl cms -verify` (OpenSSL 3.5.5, command line) accepts the value of a file made by
  `pdfsign --pades` with an Ed25519 key, over exactly the two byte ranges.
- **Poppler's `pdfsig` 26.01 says "Signature is Invalid"** for that file, where the same file with an RSA
  key is "Valid" (both with the certificate untrusted). It reads the bytes and the format; its NSS
  library probably does not take EdDSA in CMS. **So Ed25519 signatures are not readable by every
  program**: say so wherever the option is offered. Adobe's and other readers were not tried.
- Each safeguard removed in turn (`test/tools/mutants-ed25519.py -- -Dopenssl=true`): all caught.
- **Not checked:** whether ETSI and ISO 32000-2 allow Ed25519 in PAdES (not read); no conformance is
  claimed.

## As built: step B, the limit of RFC 5035

As proposed. `verify.Evidence.certificate_limit: ?[]const CertHash` (with `CertHash.matches`, which
computes SHA-1, SHA-224/256/384/512 and SHA-3 and says no for any other digest); the verifier
(`openssl.zig`, `certificateLimit`) reads the entries after the first of both attribute versions
(version 2's digest is SHA-256 when its algorithm is left out), keeps 64, ignores `issuerSerial`,
and returns null when only the signer's is named. `trust.Request.limit` carries it, for the
signer and for each time-stamp token (the token's own attribute); `judge.build` takes into its
help pool only certificates that match, so anything that builds a chain follows it (`needed`,
`add`, `level`). The signer's own certificate and the anchors are not subject to it. A chain that
needs a certificate outside the list is `untrusted` (`no_anchor`).

**One thing changed under it:** the fixtures `stamped_names_more` and `stamped_names_more_older`
(a token whose attribute names the stamper and the root, not the authority between) were judged
as trusted while the limit was ignored; they are now `untrusted`, which RFC 5035 says they should
be. The tests (`signer_tests.zig`, the `Naming` signer): no extra entries, either version, the
authority named alone or with the root in either order, by SHA-1 or SHA-384, then not named,
another certificate named, an algorithm not computed, 70 entries with the authority at the 4th
(used) and the 67th (past the 64 kept, so not), and the same for a certificate held in the file's
store. Each safeguard removed in turn (`test/tools/mutants-limit.py -- -Dopenssl=true`): all 18
caught. Not checked against another implementation.
