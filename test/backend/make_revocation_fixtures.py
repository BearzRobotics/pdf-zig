# Used by make_trust_fixtures.py: revocation lists, OCSP responses and signed
# values that carry them. They are encoded here, so that each can be dated and
# broken as a case needs; `openssl` only signs. They must be made in the run
# that makes the certificates, as the keys are thrown away.
import hashlib, os

from make_fixtures import openssl, parts


def tlv(tag, contents):
    if len(contents) < 0x80:
        length = bytes([len(contents)])
    else:
        octets = len(contents).to_bytes((len(contents).bit_length() + 7) // 8, "big")
        length = bytes([0x80 | len(octets)]) + octets
    return bytes([tag]) + length + contents


def sequence(*items):
    return tlv(0x30, b"".join(items))


def integer(value, tag=0x02):
    return tlv(tag, value.to_bytes(value.bit_length() // 8 + 1, "big"))


def enumerated(value):
    return integer(value, 0x0a)


def oid(dotted):
    numbers = [int(n) for n in dotted.split(".")]
    out = bytearray()
    for number in [numbers[0] * 40 + numbers[1]] + numbers[2:]:
        group = [number & 0x7f]
        while number > 0x7f:
            number >>= 7
            group.append(0x80 | number & 0x7f)
        out += bytes(reversed(group))
    return tlv(0x06, bytes(out))


def octets(contents):
    return tlv(0x04, contents)


def generalized(date):
    """`date` as YYYYMMDDHHMMSSZ."""
    return tlv(0x18, date.encode())


def utc(date):
    return tlv(0x17, date[2:].encode())


def explicit(number, contents):
    return tlv(0xa0 | number, contents)


def extension(name, value, critical=False):
    return sequence(oid(name), *([tlv(0x01, b"\xff")] if critical else []), octets(value))


def children(element):
    """The elements inside `element`, each whole."""
    contents = parts(element)[1]
    while contents:
        rest = parts(contents)[2]
        yield contents[:len(contents) - len(rest)]
        contents = rest


NULL = b"\x05\x00"
DIGESTS = {"sha1": "1.3.14.3.2.26", "sha256": "2.16.840.1.101.3.4.2.1"}
SIGNATURES = {"sha1": "1.2.840.113549.1.1.5", "sha256": "1.2.840.113549.1.1.11"}


class Certificate:
    def __init__(self, authority, name):
        self.authority, self.name = authority, name
        self.der = openssl("x509", "-in", authority.path(name + ".crt"), "-outform", "DER")
        fields = list(children(next(children(self.der))))
        self.serial, self.issuer, self.subject, key = fields[1], fields[3], fields[5], fields[6]
        # The key's bits, without the count of unused ones.
        self.key_bits = parts(list(children(key))[1])[1][1:]

    def sign(self, what, digest="sha256"):
        path = self.authority.path("to_sign")
        with open(path, "wb") as f:
            f.write(what)
        return openssl("dgst", "-" + digest, "-sign", self.authority.path(self.name + ".key"), path)

    def signed(self, body, digest="sha256", extra=b""):
        """`body` followed by the algorithm and this certificate's signature."""
        return sequence(body, sequence(oid(SIGNATURES[digest]), NULL),
                        tlv(0x03, b"\x00" + self.sign(body, digest)), extra)


def crl(signer, this, following, entries=(), extensions=(), digest="sha256", name=None):
    """A revocation list. An entry is (certificate, date, reason, other
    extensions)."""
    listed = []
    for certificate, date, reason, more in entries:
        inside = ([extension("2.5.29.21", enumerated(reason))] if reason is not None else []) + list(more)
        listed.append(sequence(certificate.serial, utc(date), *([sequence(*inside)] if inside else [])))
    body = sequence(
        integer(1), sequence(oid(SIGNATURES[digest]), NULL), name or signer.subject, utc(this),
        *([utc(following)] if following else []), *([sequence(*listed)] if listed else []),
        *([explicit(0, sequence(*extensions))] if extensions else []))
    return signer.signed(body, digest)


GOOD, UNKNOWN = tlv(0x80, b""), tlv(0x82, b"")


def revoked(date, reason=None):
    return tlv(0xa1, generalized(date) + (explicit(0, enumerated(reason)) if reason is not None else b""))


def single(certificate, issuer, status, this, following, naming="sha1", extensions=()):
    digest = lambda data: octets(hashlib.new(naming, data).digest())
    identity = sequence(sequence(oid(DIGESTS[naming]), NULL), digest(issuer.subject), digest(issuer.key_bits),
                        certificate.serial)
    return sequence(identity, status, generalized(this),
                    *([explicit(0, generalized(following))] if following else []),
                    *([explicit(1, sequence(*extensions))] if extensions else []))


def ocsp(signer, answers, produced, named=None, carries=(), digest="sha256", extensions=(), status=0):
    """An `OCSPResponse` signed by `signer`, naming `named` or itself."""
    data = sequence(explicit(1, (named or signer).subject), generalized(produced), sequence(*answers),
                    *([explicit(1, sequence(*extensions))] if extensions else []))
    certificates = explicit(0, sequence(*[c.der for c in carries])) if carries else b""
    basic = signer.signed(data, digest, certificates)
    return sequence(enumerated(status),
                    explicit(0, sequence(oid("1.3.6.1.5.5.7.48.1.1"), octets(basic))))


def signature_value(signer, carried, signed, crls=(), archive=None, stamps=()):
    """A detached CMS signature over `signed`, with CRLs in the value and, if
    `archive` is (CRLs, OCSP responses), the signed attribute that holds
    revocation data (ISO 32000-1 12.8.3.3.2). Each of `stamps` makes a signature
    time stamp from the signature (RFC 3161, appendix A)."""
    sha256 = sequence(oid(DIGESTS["sha256"]), NULL)
    attribute = lambda name, value: sequence(oid(name), tlv(0x31, value))
    attributes = [attribute("1.2.840.113549.1.9.3", oid("1.2.840.113549.1.7.1")),
                  attribute("1.2.840.113549.1.9.4", octets(hashlib.sha256(signed).digest()))]
    if archive:
        fields = [explicit(number, sequence(*items)) for number, items in enumerate(archive) if items]
        attributes.append(attribute("1.2.840.113583.1.1.8", sequence(*fields)))
    inside = b"".join(sorted(attributes))
    made = signer.sign(tlv(0x31, inside))
    unsigned = [attribute("1.2.840.113549.1.9.16.2.14", stamp(made)) for stamp in stamps]
    info = sequence(integer(1), sequence(signer.issuer, signer.serial), sha256, tlv(0xa0, inside),
                    sequence(oid("1.2.840.113549.1.1.1"), NULL), octets(made),
                    *([tlv(0xa1, b"".join(sorted(unsigned)))] if unsigned else []))
    data = sequence(integer(1), tlv(0x31, sha256), sequence(oid("1.2.840.113549.1.7.1")),
                    tlv(0xa0, signer.der + b"".join(c.der for c in carried)),
                    *([tlv(0xa1, b"".join(crls))] if crls else []), tlv(0x31, info))
    return sequence(oid("1.2.840.113549.1.7.2"), explicit(0, data))


# Times. The tests check at the start of 2030.
THIS, NEXT = "20291201000000Z", "20310101000000Z"
DAY_BEFORE, DAY_AFTER = "20291231000000Z", "20300102000000Z"
AT = "20290601000000Z"


def make_all(authority, out):
    """Writes the revocation data into `out`; returns it by name."""
    import make_stamp_fixtures  # which uses this module
    certificate = lambda name: Certificate(authority, name)
    root, inter, leaf, other = [certificate(n) for n in ("root", "inter", "leaf", "other_root")]
    made = {}

    def keep(name, data):
        made[name] = data
        with open(os.path.join(out, name + ".der"), "wb") as f:
            f.write(data)

    def listing(reason=None, date=AT, more=()):
        return [(leaf, date, reason, more)]

    keep("crl_root", crl(root, THIS, NEXT))
    keep("crl_root_revokes_inter", crl(root, THIS, NEXT, [(inter, AT, None, ())]))
    keep("crl_inter", crl(inter, THIS, NEXT))
    keep("crl_inter_revoked", crl(inter, THIS, NEXT, listing()))
    keep("crl_inter_compromise", crl(inter, THIS, NEXT, listing(1)))
    keep("crl_inter_hold", crl(inter, THIS, NEXT, listing(6)))
    keep("crl_inter_removed", crl(inter, THIS, NEXT, listing(8)))
    keep("crl_inter_invalid_since", crl(inter, THIS, NEXT, listing(
        4, more=[extension("2.5.29.24", generalized("20270601000000Z"))])))
    keep("crl_inter_stale", crl(inter, "20280101000000Z", "20290101000000Z"))
    keep("crl_inter_stale_revoked", crl(inter, "20280101000000Z", "20290101000000Z",
                                        listing(date="20270601000000Z")))
    keep("crl_inter_future", crl(inter, "20300601000000Z", NEXT))
    keep("crl_inter_no_next", crl(inter, THIS, None))
    keep("crl_inter_sha1", crl(inter, THIS, NEXT, digest="sha1"))
    keep("crl_inter_sha1_revoked", crl(inter, THIS, NEXT, listing(), digest="sha1"))
    # Not complete, or with something that must be understood.
    partial = tlv(0x30, tlv(0x81, b"\xff"))
    keep("crl_inter_partial", crl(inter, THIS, NEXT, extensions=[extension("2.5.29.28", partial, True)]))
    keep("crl_inter_partial_unmarked", crl(inter, THIS, NEXT, extensions=[extension("2.5.29.28", partial)]))
    keep("crl_inter_partial_revoked", crl(inter, THIS, NEXT, listing(),
                                          extensions=[extension("2.5.29.28", partial, True)]))
    keep("crl_inter_delta", crl(inter, THIS, NEXT, extensions=[extension("2.5.29.27", integer(1))]))
    keep("crl_inter_critical", crl(inter, THIS, NEXT, extensions=[extension("1.2.3.4", NULL, True)]))
    # Not from the issuer.
    keep("crl_forged", crl(other, THIS, NEXT, name=inter.subject))
    keep("crl_forged_revoked", crl(other, THIS, NEXT, listing(), name=inter.subject))
    keep("crl_other_name", crl(inter, THIS, NEXT, listing(), name=other.subject))
    # An authority that may not sign revocation lists.
    keep("crl_no_crl_sign", crl(certificate("no_crl_sign"), THIS, NEXT))
    keep("crl_root_about_no_crl_sign", crl(root, THIS, NEXT))
    # For a time before `leaf_expired` expired, and one dated after.
    keep("crl_root_2022", crl(root, "20220101000000Z", "20230101000000Z"))
    keep("crl_inter_2022", crl(inter, "20220101000000Z", "20230101000000Z"))
    keep("crl_inter_after_expiry", crl(inter, "20260101000000Z", NEXT))

    def answer(status=GOOD, this=DAY_BEFORE, following=DAY_AFTER, about=leaf, of=inter, **more):
        return single(about, of, status, this, following, **more)

    def response(name, signer=inter, produced=DAY_BEFORE, answers=None, **more):
        keep(name, ocsp(signer, answers or [answer()], produced, **more))

    response("ocsp_leaf")
    response("ocsp_inter", root, answers=[answer(about=inter, of=root)])
    response("ocsp_leaf_revoked", answers=[answer(revoked(AT))])
    response("ocsp_leaf_compromise", answers=[answer(revoked(AT, 1))])
    response("ocsp_leaf_unknown", answers=[answer(UNKNOWN)])
    response("ocsp_leaf_stale", answers=[answer(this="20290101000000Z", following="20290601000000Z")])
    response("ocsp_leaf_old_revoked", answers=[answer(revoked(AT), "20290701000000Z", "20290702000000Z")])
    response("ocsp_leaf_future", answers=[answer(this="20300601000000Z", following=NEXT)])
    response("ocsp_leaf_no_next", answers=[answer(following=None)])
    response("ocsp_leaf_no_next_new", answers=[answer(this="20300101000000Z", following=None)])
    response("ocsp_leaf_named_with_sha256", answers=[answer(naming="sha256")])
    response("ocsp_leaf_second", answers=[answer(about=certificate("usage_none")), answer()])
    response("ocsp_other_certificate", answers=[answer(about=certificate("usage_none"))])
    response("ocsp_other_issuer", answers=[answer(of=root)])
    response("ocsp_leaf_sha1", digest="sha1")
    response("ocsp_leaf_critical", extensions=[extension("1.2.3.4", NULL, True)])
    response("ocsp_leaf_answer_critical", answers=[answer(extensions=[extension("1.2.3.4", NULL, True)])])
    response("ocsp_leaf_error", status=3)
    response("ocsp_leaf_forged", other, named=inter)
    response("ocsp_leaf_by_root", root)
    # Delegated responders.
    for name in ("responder", "responder_no_usage", "responder_any", "responder_of_root", "responder_expired",
                 "responder_encipher", "responder_short", "responder_impostor", "responder_critical",
                 "responder_renamed", "responder_sha1"):
        delegate = certificate(name)
        response("ocsp_by_" + name, delegate, carries=[delegate])
    delegate = certificate("responder_sha1")
    response("ocsp_by_responder_sha1_revoked", delegate, answers=[answer(revoked(AT))], carries=[delegate])
    delegate = certificate("responder")
    response("ocsp_by_responder_unsent", delegate)
    response("ocsp_by_responder_revoked", delegate, answers=[answer(revoked(AT))], carries=[delegate])
    make_stamp_fixtures.make_data(authority, keep)
    return made


def signed_files(authority, make, made):
    """Signed files that carry revocation data themselves."""
    certificate = lambda name: Certificate(authority, name)
    leaf, inter = certificate("leaf"), certificate("inter")

    def value(**more):
        def signer(path):
            with open(path, "rb") as f:
                return signature_value(leaf, [inter], f.read(), **more)
        return signer

    make(authority.work, "signed_value_crls", [], signer=value(crls=[made["crl_inter"], made["crl_root"]]))
    make(authority.work, "signed_archive",
         [], signer=value(archive=([made["crl_root"]], [made["ocsp_leaf"]])))
    make(authority.work, "signed_archive_revoked",
         [], signer=value(archive=([made["crl_root"], made["crl_inter_revoked"]], [])))
