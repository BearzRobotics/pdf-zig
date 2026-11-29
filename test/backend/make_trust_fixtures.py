#!/usr/bin/env python3
# usage: make_trust_fixtures.py
# Writes the certificates, and the files signed with them, that every judge of
# trust is tested with, into `trust/` next to this script, using `openssl` 3.4
# or later. The keys are made for one run and thrown away, so each run gives
# other files. Only certificates and signed files are written.
#
# Certificates are valid from 2020 to 2040 unless a case is about dates, so
# that the tests can ask about fixed times.
import os, sys, tempfile

sys.dont_write_bytecode = True
import make_fixtures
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
    issue("stamper_encipher", ENTITY + ["keyUsage=critical,digitalSignature,keyEncipherment", STAMPER[2]], "inter")


def with_dss(name, source, certificate):
    """`source` with an update that adds a `DSS` holding `certificate`."""
    with open(os.path.join(OUT, source + ".pdf"), "rb") as f:
        data = bytearray(f.read())
    previous = int(data[data.rindex(b"startxref") + 9:].split()[0])
    bodies = {
        1: b"<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] /SigFlags 3 >> /DSS << /Certs [6 0 R] >> >>",
        6: b"<< /Length %d >>\nstream\n%s\nendstream" % (len(certificate), certificate),
    }
    offsets = {}
    for number, body in bodies.items():
        offsets[number] = len(data)
        data += b"%d 0 obj\n%s\nendobj\n" % (number, body)
    table = len(data)
    data += b"xref\n1 1\n%010d 00000 n \n6 1\n%010d 00000 n \n" % (offsets[1], offsets[6])
    data += b"trailer\n<< /Size 7 /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n" % (previous, table)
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
    with_dss("signed_with_dss", "signed_leaf_only", inter)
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
