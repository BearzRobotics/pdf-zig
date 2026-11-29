# 0008: Whether a signer is trusted (S3)

Status: **accepted** by the maintainer, 2026-11-28, as proposed. How far it is built is at the end, under "As
built so far". This details step S3 of decision 0006.

## Problem

`intact` says that the holder of some key signed the bytes. S3 asks whether that key's
certificate leads to someone the caller trusts, whether it had been revoked, and at what
time those questions are asked. **A wrong "trusted" is worse than no answer.**

## What OpenSSL 3.5 gives

From `openssl-verification-options(1)` and `X509_VERIFY_PARAM_set_flags(3)` of 3.5.5:
it builds and checks a chain from the signer to a trust anchor in a store the program
fills; checks validity dates at the current time or one that is set; checks key and
signature strength by security level; and can require CRLs. It does not backtrack when
several certificates could be the issuer. For CMS the default purpose is `smimesign`,
meant for e-mail. A self-signed certificate in the store without trust attributes counts
as trusted for every use. OCSP has separate functions, whose pages are still to be read.

## Proposal

### Answers

The report gains separate answers; none implies another, and there is still no "valid".

| Answer | Values |
|---|---|
| Chain | reaches a trusted anchor; does not, with why; not checked |
| Revocation | revoked; not revoked, with how old the data is; not checked |
| Time used | now; or from a time stamp whose own chain was trusted |

They are made only for an intact signature. Missing or unusable revocation data is **not
checked**, never "not revoked". A time the signer claims is never used.

### Trust anchors

The core and `pdf_openssl` have **no anchors of their own** and do not read OpenSSL's or
the system's store. The program passes the certificates it trusts. With none, the chain
is "not checked". Certificates carried in the signature or the file only help to build a
chain and are never trusted. Anchors for documents and for time stamps are separate lists.

A caller may also trust one signer's certificate directly, for instance a self-signed one
the user has checked.

### What a certificate may be used for

Requiring `smimesign` would refuse certificates made for signing documents. Proposed for
signers: if the certificate limits its key usage, it must allow `digitalSignature` or
`nonRepudiation`; if it has an extended key usage, that must include e-mail protection,
document signing or "any" (two vendors' document-signing usages were added later; see "As built
so far"). A certificate only for something else, such as a web server, is
refused. Certificates above it must be valid CA certificates. Time stamp certificates must
be for time stamping.

This is this project's policy, not a standard's. The identifier and rules for document
signing (RFC 9336, as I recall it) **are to be read before this is built.**

### Time

The chain is checked at the present time, unless a signature time stamp or a later
document time stamp is intact **and** its certificate reaches a time stamp anchor; then at
its time. So a signature without a trusted time stamp stops being trusted when its
certificate expires. The report says which time was used.

### Revocation

**pdf-zig fetches nothing.** It uses CRLs and OCSP responses that the signature or the
file carries (the `DSS` dictionary, whose definition is outside ISO 32000-1 and must be
read first) and ones the program supplies. How a program gets them is its business. Each
must be signed by someone entitled to speak for the issuer, and be recent enough for the
time used; what "recent enough" means is settled from RFC 5280 and RFC 6960 while
building.

### Strength

Chains must meet OpenSSL's security level 2. A chain that fails only for this is reported
as such. This is separate from the signature's own `Weaknesses`.

### Where it lives

`verify` grows a second, separate step with its own verifier function, so that a backend
may offer integrity only. `pdf_openssl` implements it. Listing and integrity are
unchanged.

## What the sources say (read 2026-11-28, before building)

Read: RFC 9336; RFC 5280 4.2.1.3, 4.2.1.12 and 6.3; RFC 6960 2.2, 3.2 and 4.2.2; RFC 3161
2.3 (through a fetching tool that returned the texts); ETSI EN 319 142-1 V1.1.1 5.4 (its
text extracted from ETSI's PDF).

- **Document signing** is the extended key usage `id-kp 36` (1.3.6.1.5.5.7.3.36; the
  dotted form is derived). RFC 9336 requires no key usage bits and leaves accepted
  combinations to the relying party (3, 4), naming "any" and an absent extension as
  examples one *may* exclude. Accepting them, as proposed above, is our policy.
- **Both extensions count:** a certificate may only be used as both its key usage and its
  extended key usage allow (RFC 5280 4.2.1.12).
- **Time stamp certificates:** RFC 3161 2.3 requires of the authority one extended key
  usage extension, critical, holding only `id-kp-timeStamping`. We will require it.
- **CRLs:** signed by an issuer whose key usage, if present, has `cRLSign`; usable while
  the time checked is before `nextUpdate` (RFC 5280 6.3.3, which sets no maximum age).
- **OCSP:** signed by the issuing CA, or by a certificate it issued directly with
  `id-kp-OCSPSigning`; `thisUpdate` not in the future, `nextUpdate`, if present, later
  than now (RFC 6960 3.2, 4.2.2). Locally configured responders are not offered.
- **`DSS`** (ETSI 5.4.2): a catalog entry with `Certs`, `CRLs` and `OCSPs`, arrays of
  references to streams of DER, usable for any signature. `VRI` is optional and only
  sorts the same data by signature; **it will not be read.** Updates that add a `DSS` or a
  document time stamp are not restricted by `DocMDP`.

**To settle while building, conservatively:** checked at a time stamp's past time, a
certificate revoked at or before it is revoked; one revoked later is reported as such, not
as "not revoked", and revocation for a compromised key counts whenever it is dated. An
OCSP answer without `nextUpdate` is used only if its `thisUpdate` is not before the time
checked.

## Revocation rules in detail

Written before building them. RFC 5280 and RFC 6960 settle part; the rest is **this
project's choice, made to err towards "not checked"**. "Time checked" is the time the
chain is checked at; "now" is the present. They differ only under a trusted time stamp, so
a judge is told both.

**What is asked about.** Every certificate of the trusted chain below its anchor, each
against its issuer in that chain. With nothing below an anchor (a directly trusted
certificate, or the signer as its own anchor) the answer is **not checked**, never
vacuously "not revoked".

**Where data comes from:** the caller, the file's `DSS`, the CRLs of the signature value
and its signed `adbe-revocationInfoArchival` attribute (ISO 32000-1 12.8.3.3.2). At most
1024 CRLs and 1024 OCSP responses are read. Nothing counts unless its signature verifies.

**Who may speak.** A CRL: the certificate's issuer itself, under its name, with `cRLSign`
if it limits key usage. Separate CRL keys and indirect CRLs are not supported. An OCSP
response: the issuer, or a certificate the issuer signed itself with `id-kp-OCSPSigning`
(not "any"), valid when the response was produced. Whether *that* certificate was
revoked is not checked. Responders configured locally are not offered.

**"Revoked"** from any authentic source counts, however old or partial it is, and even if
weakly signed: a revocation is not undone by newer data. This includes
`certificateHold`, although a hold can be lifted. The earlier of the revocation date and
the invalidity date is used. Key compromise (also of the authority) counts whatever its
date; otherwise a date after the time checked is "revoked later".

**"Not revoked"** needs, for each certificate, one authentic source that is all of:

- signed with a digest and key that meet security level 2;
- not dated after now;
- current at the time checked: before `nextUpdate`. An OCSP answer without one needs
  `thisUpdate` not before the time checked; a CRL without one is not used;
- **not dated after the certificate expired**, since issuers may drop expired
  certificates from their lists;
- without critical extensions that are not handled. A CRL must be complete: no delta
  CRL, no `issuingDistributionPoint`. **Many large authorities split their CRLs, so for
  them only OCSP can answer;**
- for OCSP, status "good" ("unknown" answers nothing).

**The whole chain:** revoked if any certificate is; otherwise "not checked" if any has no
answer, even when another was revoked later; otherwise "revoked later" if any was;
otherwise "not revoked", dated by the oldest of the sources relied on (for each
certificate its newest).

## Time stamp rules in detail

Written before building them. Sources, read 2026-11-29: RFC 3161 2.4.2, 4 and appendix A,
and ETSI EN 319 142-1 V1.1.1 5.4.3 and 6.3. **What the sources do not settle is this
project's choice, made to err towards the present time.**

**Two kinds of proof that something existed by a time:**

- a **signature time stamp**: the unsigned attribute `id-aa-timeStampToken`
  (1.2.840.113549.1.9.16.2.14) of a signature, whose imprint is of that signature's
  `signature` field (RFC 3161 appendix A). It proves that signature;
- a **document time stamp** (`ETSI.RFC3161`) with sound coverage, whose **first** signed
  piece holds the whole signed revision of the other signature, value included. It proves
  everything in it, signature time stamps among it.

**A time stamp is used only if all of these hold:**

- it is intact, with the signing certificate named in it, over the bytes just said;
- neither its digests nor its key are weak (`verify.Weaknesses`);
- the time it proves, `genTime` plus its stated accuracy, is not after now;
- its certificate reaches a **time stamp anchor** and passes the time stamp purpose, both
  at the time it is judged at (below) and at its own time;
- data shows that no certificate of its chain below the anchor was revoked in a way that
  voids it. **Where that cannot be told, the time stamp is not used**, unless the caller
  asks for unchecked ones to be accepted (the maintainer's choice, 2026-11-29). So a time
  stamp whose authority is itself the anchor is only used that way;
- if a later time stamp that is used proves it existed, its own time is not later than
  that one's.

**When a time stamp is itself judged:** at the earliest time proven for it by a later
document time stamp that is used, otherwise now. So they are judged newest first, and a
chain of them carries trust past the expiry of the older authorities.

**An authority's revocation** (RFC 3161 4): its earlier time stamps survive only if the
revocation gives one of the reasons `unspecified`, `affiliationChanged`, `superseded` or
`cessationOfOperation`, and is dated after the time stamp. With **no reason**, or any
other, all its time stamps are void. This is applied to the authority's own certificate.
For those above it, a compromise voids whatever its date, and any other revocation only
if dated at or before the time stamp. A judge is told the time stamp's time, so that it
can answer "revoked later" and still say when some other certificate has no answer.

**Which time the signature is checked at:** the earliest proven by a used time stamp,
otherwise now. The signer's chain must be valid, and revocation is judged, at that time.
The claimed signing time is never used.

**Reported:** the time, which kind of proof gave it, and for each time stamp considered
whether it was used, and its chain and revocation answers.

**Bounds:** at most 32 document time stamps and 8 signature time stamps for a signature.

**Interface:** the verifier's evidence gains the signature time stamps, each with the
bytes it must be over, and the accuracy of a token's time. `pdf-zig` has them checked
like any time stamp, with the same verifier. `trust.check` therefore also takes the
verifier and the document's signatures.

## As built so far

The `DSS` reader (`src/dss.zig`) and the judge interface (`src/trust.zig`), with a
stand-in judge in its tests; eleven of `check`'s safeguards were removed one at a time. A
trusted chain has to name the caller's anchor it ends at, so that a judge cannot say
"trusted" without one.

**Chains** are judged by `pdf_openssl` (`src/openssl/judge.zig`), with shared cases in
`test/backend/judges.zig`. Settled while building:

- OpenSSL gets the caller's anchors as the whole trusted list, with no store, and with
  partial chains allowed, so an anchor need not be a root. A directly trusted certificate
  is kept out of that list; its dates, strength, extensions and purpose are checked here.
- **A directly trusted certificate must still pass the signer's purpose rule.**
- At most eight authorities between signer and anchor, and 2048 certificates of help.
- A time stamp certificate that limits its key usage may allow only `digitalSignature`
  and `nonRepudiation`, the two that RFC 5280 4.2.1.12 names for time stamping.
- **Limit:** OpenSSL takes the first issuer that matches and does not go back. Added
  certificates, in the unsigned parts of a signature or the file, can so make a good
  chain fail ("no anchor" or "bad signature"). They cannot make a bad one trusted.

**Vendors' usages**, accepted by the maintainer on 2026-11-29: signers may also have
`1.2.840.113583.1.1.5` (Adobe) or `1.3.6.1.4.1.311.10.3.12` (Microsoft). They do not
count for time stamps. No other vendor's usage is accepted.

- Adobe's list of its identifiers (`adobe.com/devnet-docs/acrobatetk/tools/DigSigDC/oids.html`)
  calls `Security.5` "authenticdocumentstrust": used in the extended key usage, and its
  presence says the credential can be used for Certified Document Services. The full
  number is **derived** from Adobe's arc, and a secondary registry (oid-base.com) agrees.
- Microsoft's documentation of `IX509ExtensionEnhancedKeyUsage` lists
  `XCN_OID_KP_DOCUMENT_SIGNING`, with that number: "can be used for signing documents".
- RFC 9336 calls a vendor's usage "not favorable" for a document that vendor does not
  govern. We accept these two because real signers' certificates have them **in place of**
  the standard one. A chain to an anchor the caller chose is still required.
- `2.16.840.1.114027.40.11`, seen on one signer next to Microsoft's, is not accepted: no
  source for its meaning was found.

**On real files** (counts only): 15 signatures of the maintainer's samples carried
certificates. Each was judged with the top certificates of its own value as anchors, which
**proves nothing about trust** and only exercises the rules. 14 of the 15 signer
certificates have Adobe's usage and no other, and the fifteenth Microsoft's with the one
not accepted, so the first rule refused them all. Today: 12 are too weak (a certificate
issued with SHA-1) and 3 expired. With the present taken to be the claimed signing date,
those 3 reach a trusted chain, and revocation from the data they carry is **not revoked**
for all 3. No other tool's answer was compared.

**Revocation** is judged by `pdf_openssl` (`src/openssl/revocation.zig`) by the rules
above, after the chain is trusted, with shared cases in `test/backend/judges.zig`. The
CRLs and OCSP responses in them are written by the tests' own encoder
(`test/backend/make_revocation_fixtures.py`), to make data that `openssl`'s commands will
not; those commands were used to check its genuine and forged signatures.

- OpenSSL's CRL checking is not used: it knows no OCSP, and does not report a revocation
  after the time checked as that. OpenSSL parses the data and verifies its signatures;
  what each signer may say is decided here.
- At most eight certificates carried in an OCSP response are looked at.

**Trusted time stamps** are applied by `trust.check` itself, by the rules above, with
stand-in tests in `src/trust_tests.zig` and real tokens in `test/backend/judges.zig`.
`pdf_openssl` finds signature time stamps and applies the authority's revocation rule.
The tokens are written by the tests' own encoder
(`test/backend/make_stamp_fixtures.py`); `openssl ts -verify` accepted the one tried.

- `trust.check` now takes the document's signatures and the verifier.
- `Revocation.revoked.key_compromise` is renamed `any_date`, since for a time stamp
  authority a revocation without a reason counts the same way.
- Where several certificates of a chain are revoked, the earliest date is given and
  `any_date` if any of them counts whenever dated. Before, the second was lost when the
  other certificate's revocation was earlier.

**On real files** (counts only): 5 of the 19 signatures looked at carry a signature time
stamp, and none of the files has a document time stamp. 4 stamps are weak (SHA-1, RSA
1024 bits). The fifth showed the fault in the integrity step noted in 0006; with that
corrected it is intact and, with the top certificate of its own token as the anchor, is
**not used for want of revocation data**, and used when unchecked ones are accepted.

**ETSI EN 319 142-1 V1.3.1** (2026-11, read 2026-11-29) replaces the V1.1.1 read for
these rules. Its 5.4.4 says that PAdES signatures are validated by ETSI EN 319 102-1.
**pdf-zig's checks are this decision's rules; that standard has not been read, and no
PAdES validation is claimed.**

## Alternatives

| Option | For | Against |
|---|---|---|
| **Only anchors the program passes** (proposed) | nothing is trusted by surprise | every program must manage a list |
| The system's CA store | works with no setup | it is gathered mainly for web servers; being in it does not make a CA fit to name document signers |
| A built-in list such as a vendor's or the EU trusted lists | familiar results | a list to keep current, with its own formats, terms and network use |

## Testing

Throwaway certificate hierarchies made by the tests' script: good chains, wrong anchors,
a leaf that issues a certificate (`CA:FALSE`), expiry before and after a trusted time
stamp, untrusted time stamps, revoked certificates by CRL and OCSP, stale, forged and
unrelated revocation data, wrong purposes and weak links. Each safeguard is removed once
to see a test fail. Comparison with `pdfsig` where it can be given the same anchors.

## Questions for the maintainer (all answered yes)

1. **Anchors:** only what the program passes, none by default, and for DKDE a list that
   starts empty, to which the user adds certificates?
2. **Purposes:** the rule above, rather than OpenSSL's e-mail default?
3. **Time:** today's date unless a trusted time stamp exists, never the signer's claim?
4. **Revocation:** offline only, from the file and from what the program supplies, with
   "not checked" when there is nothing? **Fetching by the viewer, through the same kind of
   framework as time stamps, comes after 0.8.0.**
