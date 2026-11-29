# Used by make_trust_fixtures.py: time-stamp tokens, revocation data about the
# time-stamping authorities, and signed files that stamps date. `openssl ts`
# stamps the present only, so tokens are encoded here; `openssl` only signs. They
# must be made in the run that makes the certificates, as the keys are thrown away.
import hashlib, os

import make_fixtures
from make_revocation_fixtures import (
    AT, DIGESTS, NEXT, NULL, THIS, Certificate, children, crl, explicit, extension, generalized, integer, octets,
    ocsp, oid, revoked, sequence, signature_value, single, tlv, DAY_AFTER, DAY_BEFORE)

TST_INFO = "1.2.840.113549.1.9.16.1.4"
SIGNATURE_STAMP = "1.2.840.113549.1.9.16.2.14"
# When the old signatures were stamped, and when the first authority's stamp was
# stamped again.
MADE, AGAIN = "20220601000000Z", "20240601000000Z"


def token(authority, carried, data, made=MADE, accuracy=None, digest="sha256", named=None, older=False):
    """A time-stamp token over `data` (RFC 3161). `accuracy` is (seconds,
    milliseconds). `named` are the certificates the attribute that names the
    signer lists, in order, and `older` has it in its first form, with SHA-1."""
    sha256 = sequence(oid(DIGESTS["sha256"]), NULL)
    stated = []
    if accuracy:
        seconds, millis = accuracy
        inside = ([integer(seconds)] if seconds else []) + ([tlv(0x80, bytes([millis]))] if millis else [])
        stated = [sequence(*inside)]
    content = sequence(integer(1), oid("1.2.3.4.1"),
                       sequence(sequence(oid(DIGESTS[digest]), NULL), octets(hashlib.new(digest, data).digest())),
                       integer(7), generalized(made), *stated)
    attribute = lambda name, value: sequence(oid(name), tlv(0x31, value))
    attributes = [attribute("1.2.840.113549.1.9.3", oid(TST_INFO)),
                  attribute("1.2.840.113549.1.9.4", octets(hashlib.sha256(content).digest())),
                  # signingCertificate (RFC 2634), or its version 2, which names by SHA-256.
                  attribute("1.2.840.113549.1.9.16.2." + ("12" if older else "47"), sequence(sequence(*[
                      sequence(octets(hashlib.new("sha1" if older else "sha256", one.der).digest()))
                      for one in named or [authority]])))]
    inside = b"".join(sorted(attributes))
    info = sequence(integer(1), sequence(authority.issuer, authority.serial), sha256, tlv(0xa0, inside),
                    sequence(oid("1.2.840.113549.1.1.1"), NULL), octets(authority.sign(tlv(0x31, inside))))
    signed = sequence(integer(3), tlv(0x31, sha256), sequence(oid(TST_INFO), explicit(0, octets(content))),
                      tlv(0xa0, authority.der + b"".join(c.der for c in carried)), tlv(0x31, info))
    return sequence(oid("1.2.840.113549.1.7.2"), explicit(0, signed))


def make_data(authority, keep):
    """Revocation data about the authorities, kept by name."""
    certificate = lambda name: Certificate(authority, name)
    root, inter, stamper = certificate("root"), certificate("inter"), certificate("stamper")

    def listing(name, reason=None, date=AT, more=()):
        keep(name, crl(inter, THIS, NEXT, [(stamper, date, reason, more)]))

    listing("crl_stamper_revoked")
    for reason in (0, 1, 3, 4, 5, 6, 9):
        listing(f"crl_stamper_reason_{reason}", reason)
    listing("crl_stamper_superseded_before", 4, "20220101000000Z")
    listing("crl_stamper_superseded_invalid_since", 4,
            more=[extension("2.5.29.24", generalized("20220101000000Z"))])
    keep("crl_root_compromises_inter", crl(root, THIS, NEXT, [(inter, AT, 2, ())]))
    # While the first authority of the long-term case was still valid.
    keep("crl_inter_2024", crl(inter, "20240101000000Z", "20250101000000Z"))

    def response(name, status=None, **more):
        answers = [single(stamper, inter, status or tlv(0x80, b""), DAY_BEFORE, DAY_AFTER)]
        keep(name, ocsp(inter, answers, DAY_BEFORE, **more))

    response("ocsp_stamper")
    response("ocsp_stamper_revoked", revoked(AT))
    response("ocsp_stamper_superseded", revoked(AT, 4))


def signed_files(authority, make, with_dss, with_stamp, made):
    """Signed files of a signer whose certificate has since expired."""
    certificate = lambda name: Certificate(authority, name)
    expired, inter, stamper = certificate("leaf_expired"), certificate("inter"), certificate("stamper")
    old_stamper = certificate("stamper_expired")

    def value(*stamps):
        def signer(path):
            with open(path, "rb") as f:
                return signature_value(expired, [inter], f.read(), stamps=stamps)
        return signer

    def by(who=stamper, **more):
        return lambda signature: token(who, [inter], signature, **more)

    # What was known of the signer in 2022, and what is known of the authority now.
    then = [made["crl_root_2022"], made["crl_inter_2022"]]
    now = [made["crl_root"], made["crl_inter"]]

    def stamped(name, *stamps, crls=then + now):
        make(authority.work, name + "_bare", [], signer=value(*stamps))
        with_dss(name, name + "_bare", [], crls)

    stamped("stamped", by())
    stamped("stamped_accuracy", by(accuracy=(5, 1)))
    stamped("stamped_unproven", by(), crls=then)
    stamped("stamped_revoked", by(), crls=then + [made["crl_root"], made["crl_stamper_revoked"]])
    stamped("stamped_superseded", by(), crls=then + [made["crl_root"], made["crl_stamper_reason_4"]])
    # The attribute naming the signer also names a certificate that is not
    # carried, which limits chains (RFC 5035); in the second, names it first.
    root = certificate("root")
    stamped("stamped_names_more", by(named=[stamper, root]))
    stamped("stamped_names_more_older", by(named=[stamper, root], older=True))
    stamped("stamped_named_second", by(named=[root, stamper]))
    stamped("stamped_other_bytes", lambda signature: token(stamper, [inter], signature + b"x"))
    stamped("stamped_sha1", by(digest="sha1"))
    stamped("stamped_by_email", by(certificate("leaf")))
    # Two stamps: one that cannot be relied on, and a later one that can.
    stamped("stamped_twice", by(certificate("leaf")), by(made=AGAIN), crls=then + now)

    # Dated by a time stamp over the document instead.
    make(authority.work, "stamped_document_bare", [], signer=value())
    with_dss("stamped_document_data", "stamped_document_bare", [], then + now)
    with_stamp("stamped_document", "stamped_document_data", lambda data: token(stamper, [inter], data))

    # Long term: the first authority has expired, and a second one stamped the
    # document, with what was then known of the first, while it was valid.
    make(authority.work, "stamped_long_bare", [], signer=value(by(old_stamper)))
    with_dss("stamped_long_data", "stamped_long_bare", [old_stamper.der],
             then + now + [made["crl_inter_2024"]])
    with_stamp("stamped_long", "stamped_long_data", lambda data: token(stamper, [inter], data, made=AGAIN))

    # The steps on the way to those.
    for file in os.listdir(make_fixtures.HERE):
        if file.startswith("stamped") and file.endswith(("_bare.pdf", "_data.pdf")):
            os.remove(os.path.join(make_fixtures.HERE, file))
