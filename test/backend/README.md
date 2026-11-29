# Signature backend tests

What every `pdf.verify.Verifier` must answer. `conformance.zig` holds the expected
answers; a backend's tests call its `run` and `hostile` (see
`src/openssl/openssl_tests.zig`, and the `-Dopenssl` part of `build.zig`).

The `.pdf` files are made by `make_fixtures.py` (needs the `openssl` command). Each run
makes new keys, signs and throws the keys away, so every file changes: run it only to add
or change a case, and commit all of them.

## Judges of trust

`judges.zig` holds what every `pdf.trust.Judge` must answer about certificate chains and
revocation: `run`, `revocation`, `signed`, `hostile`, `hostileRevocation` and
`hostileStamps`. The
certificates, revocation data and signed files in `trust/` are made by
`make_trust_fixtures.py` (needs `openssl` 3.4 or later), which like the other script
throws the keys away. It uses `make_revocation_fixtures.py`, which encodes CRLs, OCSP
responses and signature values itself, so that they can be dated and broken at will, and
`make_stamp_fixtures.py`, which does the same for time-stamp tokens (`openssl ts` stamps
the present only; its `-verify` was used to check the encoding).

A backend that lacks a format or algorithm says so in its own expectations, with the
reason it answers; it must never answer `intact` or `altered` for what it did not check.
## Signers

There are no shared cases for `pdf.sign.Signer` yet. `pdf_openssl`'s is tested by
`src/openssl/signer_tests.zig`, which makes its keys, certificates and time stamp
authority as it runs.

Today the expected answers assume a backend with everything `pdf_openssl` has.
