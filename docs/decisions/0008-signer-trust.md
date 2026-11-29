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
document signing or "any". A certificate only for something else, such as a web server, is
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

**On real files** (counts only): 15 signatures of the maintainer's samples carried
certificates. Each was judged with the top certificates of its own value as anchors, which
proves nothing about trust and only exercises the rules. Today: 12 too weak (a certificate
issued with SHA-1) and 3 expired; at the claimed signing date those 3 are
**wrong purpose**. 14 of the 15 signer certificates have the extended key usage
`1.2.840.113583.1.1.5` and no other, and the fifteenth `1.3.6.1.4.1.311.10.3.12` with
`2.16.840.1.114027.40.11`. **So the purpose rule above would refuse every one of these
signers.** Whether to accept such usages is **open**; until it is settled the rule is as
accepted.

**Revocation and trusted time stamps are still to come.**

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
