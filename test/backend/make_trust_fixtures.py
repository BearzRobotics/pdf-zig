#!/usr/bin/env python3
# usage: make_trust_fixtures.py
# Writes the certificates, revocation data and signed files that every judge of
# trust is tested with, into `trust/` next to this script, using `openssl` 3.4
# or later. The keys are made for one run and thrown away, so each run gives
# other files. No key is written.
#
# Certificates are valid from 2020 to 2040 unless a case is about dates, so
# that the tests can ask about fixed times.
import os, sys, tempfile

sys.dont_write_bytecode = True
import make_fixtures
import make_revocation_fixtures
import make_stamp_fixtures
from make_fixtures import make, openssl, pkcs1, time_stamp

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "trust")

LONG = ("20200101000000Z", "20400101000000Z")
PAST = ("20200101000000Z", "20250101000000Z")
FUTURE = ("20350101000000Z", "20400101000000Z")

CA = ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign,cRLSign"]
ENTITY = ["basicConstraints=critical,CA:FALSE"]
SIGNER = ENTITY + ["keyUsage=critical,digitalSignature", "extendedKeyUsage=emailProtection"]
STAMPER = ENTITY + ["keyUsage=critical,digitalSignature", "extendedKeyUsage=critical,timeStamping"]


class Authority:
    def __init__(self, work):
        self.work, self.serial = work, 1000

    def path(self, name):
        return os.path.join(self.work, name)

    def key(self, name, kind):
        """A key of `kind`, in `name`.key."""
        arguments = {"rsa": ["RSA", "-pkeyopt", "rsa_keygen_bits:2048"],
                     "rsa_short": ["RSA", "-pkeyopt", "rsa_keygen_bits:1024"],
                     "ec": ["EC", "-pkeyopt", "ec_paramgen_curve:prime256v1"]}[kind]
        openssl("genpkey", "-algorithm", *arguments, "-out", self.path(name + ".key"))

    def copy_key(self, source, name):
        with open(self.path(source + ".key"), "rb") as f, open(self.path(name + ".key"), "wb") as g:
            g.write(f.read())

    def issue(self, name, extensions, issuer=None, kind="rsa", dates=LONG, digest="sha256", subject=None):
        """The certificate `name`, issued by `issuer` or by itself."""
        self.key(name, kind)
        request, config = self.path(name + ".csr"), self.path(name + ".ext")
        openssl("req", "-new", "-key", self.path(name + ".key"), "-subj", f"/CN=pdf-zig test {subject or name}",
                "-out", request)
        with open(config, "w") as f:
            f.write("[x]\nsubjectKeyIdentifier=hash\n" + "".join(e + "\n" for e in extensions))
        if issuer:
            by = ["-CA", self.path(issuer + ".crt"), "-CAkey", self.path(issuer + ".key")]
        else:
            by = ["-key", self.path(name + ".key")]
        self.serial += 1
        openssl("x509", "-req", "-in", request, *by, "-" + digest, "-set_serial", str(self.serial),
                "-not_before", dates[0], "-not_after", dates[1], "-extfile", config, "-extensions", "x",
                "-out", self.path(name + ".crt"))
        with open(os.path.join(OUT, name + ".der"), "wb") as f:
            f.write(openssl("x509", "-in", self.path(name + ".crt"), "-outform", "DER"))


def certificates(authority):
    issue = authority.issue
    issue("root", CA)
    issue("other_root", CA)
    issue("inter", ["basicConstraints=critical,CA:TRUE,pathlen:0", CA[1]], "root")
    issue("leaf", SIGNER, "inter")
    issue("leaf_ec", SIGNER, "inter", kind="ec")
    issue("self_signed", SIGNER)

    # Dates.
    issue("leaf_expired", SIGNER, "inter", dates=PAST)
    issue("leaf_future", SIGNER, "inter", dates=FUTURE)
    issue("inter_expired", CA, "root", dates=PAST)
    issue("under_expired_inter", SIGNER, "inter_expired")
    issue("root_expired", CA, dates=PAST)
    issue("under_expired_root", SIGNER, "root_expired")
    issue("self_expired", SIGNER, dates=PAST)

    # Certificates that may not issue others.
    issue("plain", SIGNER, "root")
    issue("under_plain", SIGNER, "plain")
    issue("no_constraints", ["keyUsage=critical,keyCertSign"], "root")
    issue("under_no_constraints", SIGNER, "no_constraints")
    issue("no_cert_sign", [CA[0], "keyUsage=critical,digitalSignature"], "root")
    issue("under_no_cert_sign", SIGNER, "no_cert_sign")
    # `inter` allows no authority below it.
    issue("inter_below", CA, "inter")
    issue("under_inter_below", SIGNER, "inter_below")

    # Eight authorities between the signer and the root, and nine.
    above = "root"
    for number in range(1, 10):
        issue(f"deep{number}", CA, above, kind="ec")
        above = f"deep{number}"
    issue("under_deep8", SIGNER, "deep8")
    issue("under_deep9", SIGNER, "deep9")

    # Authorities with an extension that must be understood and is not, or that
    # cannot be read.
    issue("inter_critical", CA + ["1.2.3.4=critical,ASN1:UTF8String:x"], "root")
    issue("under_inter_critical", SIGNER, "inter_critical")
    issue("inter_unreadable", CA + ["2.5.29.37=DER:0500"], "root")
    issue("under_inter_unreadable", SIGNER, "inter_unreadable")
    issue("root_critical", CA + ["1.2.3.4=critical,ASN1:UTF8String:x"])
    issue("under_root_critical", SIGNER, "root_critical")

    # An authority that may issue certificates, not revocation lists.
    issue("no_crl_sign", [CA[0], "keyUsage=critical,keyCertSign"], "root")
    issue("under_no_crl_sign", SIGNER, "no_crl_sign")

    # Who may answer OCSP requests for `inter`.
    responder = lambda *usage: ENTITY + list(usage)
    answers = "extendedKeyUsage=OCSPSigning"
    issue("responder", responder("keyUsage=critical,digitalSignature", answers), "inter")
    issue("responder_no_usage", responder(), "inter")
    issue("responder_any", responder("extendedKeyUsage=anyExtendedKeyUsage"), "inter")
    issue("responder_of_root", responder(answers), "root")
    issue("responder_expired", responder(answers), "inter", dates=PAST)
    issue("responder_encipher", responder("keyUsage=critical,keyEncipherment", answers), "inter")
    issue("responder_short", responder(answers), "inter", kind="rsa_short")
    # With a strong key, in a certificate signed with SHA-1.
    issue("responder_sha1", responder(answers), "inter", digest="sha1")
    # Issued under `inter`'s name by another key.
    issue("impostor", CA, subject="inter")
    issue("responder_impostor", responder(answers), "impostor")

    issue("responder_critical", responder(answers, "1.2.3.4=critical,ASN1:UTF8String:x"), "inter")
    # Signed with `inter`'s key, but under another issuer name.
    authority.copy_key("inter", "renamed")
    openssl("req", "-x509", "-new", "-key", authority.path("renamed.key"), "-days", "2",
            "-subj", "/CN=pdf-zig test renamed", "-out", authority.path("renamed.crt"))
    issue("responder_renamed", responder(answers), "renamed")

    # Weak links.
    issue("leaf_short", SIGNER, "inter", kind="rsa_short")
    issue("leaf_sha1", SIGNER, "inter", digest="sha1")
    issue("inter_short", CA, "root", kind="rsa_short")
    issue("under_short_inter", SIGNER, "inter_short")
    issue("root_short", CA, kind="rsa_short")
    issue("under_short_root", SIGNER, "root_short")
    issue("self_short", SIGNER, kind="rsa_short")

    # What a signer's certificate may be used for.
    usage = lambda *lines: ENTITY + list(lines)
    issue("usage_none", ENTITY, "inter")
    issue("usage_non_repudiation", usage("keyUsage=critical,nonRepudiation"), "inter")
    issue("usage_encipher", usage("keyUsage=critical,keyEncipherment", "extendedKeyUsage=emailProtection"), "inter")
    issue("usage_server", usage("keyUsage=critical,digitalSignature", "extendedKeyUsage=serverAuth"), "inter")
    issue("usage_document", usage("extendedKeyUsage=1.3.6.1.5.5.7.3.36"), "inter")
    issue("usage_any", usage("extendedKeyUsage=anyExtendedKeyUsage"), "inter")
    issue("usage_adobe", usage("extendedKeyUsage=1.2.840.113583.1.1.5"), "inter")
    issue("usage_microsoft", usage("extendedKeyUsage=1.3.6.1.4.1.311.10.3.12"), "inter")
    # Other vendors' usages, which are not accepted.
    issue("usage_adobe_neighbour", usage("extendedKeyUsage=1.2.840.113583.1.1.7"), "inter")
    issue("usage_entrust", usage("extendedKeyUsage=2.16.840.1.114027.40.11"), "inter")
    issue("usage_server_and_email", usage("extendedKeyUsage=serverAuth,emailProtection"), "inter")
    issue("unknown_critical", SIGNER + ["1.2.3.4=critical,ASN1:UTF8String:x"], "inter")
    issue("self_server", usage("extendedKeyUsage=serverAuth"))
    # An extended key usage that cannot be read: it holds a NULL.
    issue("usage_unreadable", usage("2.5.29.37=DER:0500"), "inter")
    issue("self_unreadable", usage("2.5.29.37=DER:0500"))

    # Time-stamping authorities.
    issue("stamper", STAMPER, "inter")
    issue("stamper_no_usage_bits", ENTITY + [STAMPER[2]], "inter")
    issue("stamper_not_critical", ENTITY + ["extendedKeyUsage=timeStamping"], "inter")
    issue("stamper_and_email", ENTITY + ["extendedKeyUsage=critical,timeStamping,emailProtection"], "inter")
    issue("stamper_no_purpose", ENTITY, "inter")
    issue("stamper_for_email", ENTITY + ["extendedKeyUsage=critical,emailProtection"], "inter")
    issue("stamper_expired", STAMPER, "inter", dates=PAST)
    issue("stamper_encipher", ENTITY + ["keyUsage=critical,digitalSignature,keyEncipherment", STAMPER[2]], "inter")


def with_dss(name, source, certificates=(), crls=(), ocsps=()):
    """`source` with an update that adds a `DSS` holding these."""
    with open(os.path.join(OUT, source + ".pdf"), "rb") as f:
        data = bytearray(f.read())
    previous = int(data[data.rindex(b"startxref") + 9:].split()[0])
    streams, arrays, number = {}, b"", 6
    for key, items in ((b"Certs", certificates), (b"CRLs", crls), (b"OCSPs", ocsps)):
        references = []
        for item in items:
            streams[number] = b"<< /Length %d >>\nstream\n%s\nendstream" % (len(item), item)
            references.append(b"%d 0 R" % number)
            number += 1
        arrays += b" /%s [%s]" % (key, b" ".join(references))
    bodies = {1: b"<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] /SigFlags 3 >> /DSS <<" + arrays + b" >> >>"}
    bodies.update(streams)
    offsets = {}
    for n, body in bodies.items():
        offsets[n] = len(data)
        data += b"%d 0 obj\n%s\nendobj\n" % (n, body)
    table = len(data)
    data += b"xref\n1 1\n%010d 00000 n \n6 %d\n" % (offsets[1], len(streams))
    data += b"".join(b"%010d 00000 n \n" % offsets[n] for n in sorted(streams))
    data += b"trailer\n<< /Size %d /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n" % (number, previous, table)
    with open(os.path.join(OUT, name + ".pdf"), "wb") as f:
        f.write(data)


def with_stamp(name, source, stamper):
    """`source` with an update that adds a document time stamp. `stamper(bytes)`
    makes the token over what it covers."""
    with open(os.path.join(OUT, source + ".pdf"), "rb") as f:
        data = bytearray(f.read())
    previous = int(data[data.rindex(b"startxref") + 9:].split()[0])
    size = int(data[data.rindex(b"/Size") + 5:].split()[0])
    field, value = size, size + 1
    dss = data[data.rindex(b"\n1 0 obj") + 1:]
    catalog = dss[:dss.index(b"endobj")].split(b"\n", 1)[1].strip()
    catalog = catalog.replace(b"/Fields [4 0 R]", b"/Fields [4 0 R %d 0 R]" % field)
    room, hole = make_fixtures.ROOM, make_fixtures.RANGE
    bodies = {1: catalog,
              field: b"<< /FT /Sig /T (stamp) /V %d 0 R >>" % value,
              value: b"<< /Type /DocTimeStamp /SubFilter /ETSI.RFC3161 /ByteRange " + hole +
              b" /Contents <" + b"0" * room + b"> >>"}
    offsets = {}
    for n, body in bodies.items():
        offsets[n] = len(data)
        data += b"%d 0 obj\n%s\nendobj\n" % (n, body)
    table = len(data)
    data += b"xref\n1 1\n%010d 00000 n \n%d 2\n" % (offsets[1], field)
    data += b"".join(b"%010d 00000 n \n" % offsets[n] for n in (field, value))
    data += b"trailer\n<< /Size %d /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n" % (size + 2, previous, table)
    at = data.index(hole, offsets[value])
    start = data.index(b"/Contents <", at) + len(b"/Contents ")
    stop = start + room + 2
    data[at:at + len(hole)] = (b"[0 %d %d %d]" % (start, stop, len(data) - stop)).ljust(len(hole))
    digits = stamper(bytes(data[:start] + data[stop:])).hex().encode()
    if len(digits) > room:
        sys.exit(f"{name}: the token does not fit")
    data[start + 1:stop - 1] = digits.ljust(room, b"0")
    with open(os.path.join(OUT, name + ".pdf"), "wb") as f:
        f.write(data)


def signed_files(authority):
    work = authority.work
    make_fixtures.HERE = OUT
    # The value carries the signer and the authority that issued it.
    make(work, "signed_with_chain", ["leaf"], ["-certfile", authority.path("inter.crt")])
    # The value carries the signer only.
    make(work, "signed_leaf_only", ["leaf"])
    with open(os.path.join(OUT, "inter.der"), "rb") as f:
        inter = f.read()
    with_dss("signed_with_dss", "signed_leaf_only", [inter])
    made = make_revocation_fixtures.make_all(authority, OUT)
    with_dss("signed_dss_revocation", "signed_leaf_only", [inter], [made["crl_root"]], [made["ocsp_leaf"]])
    with_dss("signed_dss_revoked", "signed_leaf_only", [inter], [made["crl_root"], made["crl_inter_revoked"]])
    make_revocation_fixtures.signed_files(authority, make, made)
    make_stamp_fixtures.signed_files(authority, make, with_dss, with_stamp, made)
    chain = b""
    for name in ("leaf", "inter"):
        with open(os.path.join(OUT, name + ".der"), "rb") as f:
            chain += b" <" + f.read().hex().encode() + b">"
    make(work, "signed_x509", [], sub_filter="adbe.x509.rsa_sha1", signer=pkcs1(work, "leaf", "sha256"),
         extra=b" /Cert [" + chain + b"]")
    # A document time stamp.
    for suffix in (".crt", ".key"):
        with open(authority.path("stamper" + suffix), "rb") as f, open(authority.path("tsa" + suffix), "wb") as g:
            g.write(f.read())
    make(work, "signed_stamp", [], sub_filter="ETSI.RFC3161", signer=time_stamp(work))


def main():
    os.makedirs(OUT, exist_ok=True)
    with tempfile.TemporaryDirectory() as work:
        authority = Authority(work)
        certificates(authority)
        signed_files(authority)
    print("written to", OUT)


if __name__ == "__main__":
    main()
