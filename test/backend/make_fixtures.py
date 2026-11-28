#!/usr/bin/env python3
# usage: make_fixtures.py
# Writes the signed files every verification backend is tested with, next to
# this script, using `openssl`. The keys are made for one run and thrown away,
# so each run gives other files. The files expire with nothing: the tests never
# check a certificate's dates or chain.
import hashlib, os, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
RANGE = b"[0 AAAAAAAAAA BBBBBBBBBB CCCCCCCCCC]"
ROOM = 16384  # hexadecimal digits kept for the value

def openssl(*arguments):
    r = subprocess.run(("openssl",) + arguments, capture_output=True, timeout=120)
    if r.returncode != 0:
        sys.exit(f"openssl {arguments[0]}: " + r.stderr.decode("utf8", "replace")[:400])
    return r.stdout

def unsigned(sub_filter, extra=b""):
    bodies = [
        b"<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] /SigFlags 3 >> >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 200] >>",
        b"<< /Type /Page /Parent 2 0 R /Annots [4 0 R] >>",
        b"<< /Type /Annot /Subtype /Widget /FT /Sig /T (signed) /Rect [0 0 0 0] /V 5 0 R >>",
        b"<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /" + sub_filter.encode() +
        extra + b" /ByteRange " + RANGE + b" /Contents <" + b"0" * ROOM + b"> >>",
    ]
    out = bytearray(b"%PDF-1.7\n")
    offsets = []
    for number, body in enumerate(bodies, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n%s\nendobj\n" % (number, body)
    table = len(out)
    out += b"xref\n0 6\n0000000000 65535 f \n" + b"".join(b"%010d 00000 n \n" % o for o in offsets)
    out += b"trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % table
    return out

def parts(der):
    """The tag, contents and rest of the DER element at the start of `der`."""
    length, at = der[1], 2
    if length & 0x80:
        at += length & 0x7f
        length = int.from_bytes(der[2:at], "big")
    return der[:1], der[at:at + length], der[at + length:]

def indefinite(element, depth):
    """`element` with the lengths of its first `depth` levels left open, as BER
    allows and streaming signers write them. Nothing signed lies that high."""
    tag, contents, _ = parts(element)
    if depth == 0 or not tag[0] & 0x20:
        return element[:len(element) - len(parts(element)[2])]
    inner = b""
    while contents:
        rest = parts(contents)[2]
        inner += indefinite(contents[:len(contents) - len(rest)], depth - 1)
        contents = rest
    return tag + b"\x80" + inner + b"\x00\x00"

def make(work, name, keys, options=(), sub_filter="adbe.pkcs7.detached", digest="sha256", content=None, encode=None,
         signer=None, extra=b""):
    """Signs the file's signed bytes, or `content(signed bytes)`, with `keys`.
    `signer(path of what to sign)` makes the value in another way."""
    data = unsigned(sub_filter, extra)
    at = data.index(RANGE)
    start = data.index(b"/Contents <") + len(b"/Contents ")
    stop = start + ROOM + 2
    data[at:at + len(RANGE)] = (b"[0 %d %d %d]" % (start, stop, len(data) - stop)).ljust(len(RANGE))
    signed = bytes(data[:start] + data[stop:])
    path = os.path.join(work, "in.bin")
    with open(path, "wb") as f:
        f.write(content(signed) if content else signed)
    if signer:
        value = signer(path)
    else:
        signers = []
        for key in keys:
            signers += ["-signer", os.path.join(work, key + ".crt"), "-inkey", os.path.join(work, key + ".key")]
        value = openssl("cms", "-sign", "-binary", "-md", digest, "-in", path, "-outform", "DER", *signers, *options)
    if encode:
        value = encode(value)
    digits = value.hex().encode()
    if len(digits) > ROOM:
        sys.exit(f"{name}: the value does not fit")
    data[start + 1:stop - 1] = digits.ljust(ROOM, b"0")
    with open(os.path.join(HERE, name + ".pdf"), "wb") as f:
        f.write(data)

def certificate(work, name):
    """The certificate `name`, DER."""
    return openssl("x509", "-in", os.path.join(work, name + ".crt"), "-outform", "DER")

def swapped(work):
    """Replaces the signer's certificate in a value with another for the same
    key, of the same length. A value that names its signer by key (`-keyid`)
    still verifies with it."""
    was, now = certificate(work, "twin_a"), certificate(work, "twin_b")
    if len(was) != len(now):
        sys.exit("the twin certificates differ in length; run again")
    def encode(value):
        if value.count(was) != 1:
            sys.exit("the certificate is not in the value")
        return value.replace(was, now)
    return encode

def time_stamp(work, digest="sha256", over=None):
    """A signer that makes an RFC 3161 time-stamp token, over the signed bytes
    or over `over`."""
    config = os.path.join(work, "tsa.cnf")
    with open(config, "w") as f:
        f.write(f"[tsa]\ndefault_tsa = one\n[one]\nserial = {work}/serial\nsigner_digest = sha256\n"
                "default_policy = 1.2.3.4.1\ndigests = sha1, sha256\ness_cert_id_alg = sha256\n")
    with open(os.path.join(work, "serial"), "w") as f:
        f.write("01\n")
    def signer(path):
        if over is not None:
            with open(path, "wb") as f:
                f.write(over)
        query, token = os.path.join(work, "query.tsq"), os.path.join(work, "token.der")
        openssl("ts", "-query", "-data", path, "-" + digest, "-cert", "-out", query)
        openssl("ts", "-reply", "-config", config, "-queryfile", query, "-signer", os.path.join(work, "tsa.crt"),
                "-inkey", os.path.join(work, "tsa.key"), "-token_out", "-out", token)
        with open(token, "rb") as f:
            return f.read()
    return signer

def stamp_content_as_data(work):
    """A signer that signs what a true token of the file would hold, but as
    ordinary data: it is no time-stamp token, though its content reads as one."""
    def signer(path):
        token = os.path.join(work, "inner.der")
        with open(token, "wb") as f:
            f.write(time_stamp(work)(path))
        content = os.path.join(work, "tstinfo.der")
        openssl("cms", "-verify", "-noverify", "-binary", "-inform", "DER", "-in", token, "-out", content)
        return openssl("cms", "-sign", "-binary", "-nodetach", "-cades", "-md", "sha256", "-in", content, "-outform", "DER",
                       "-signer", os.path.join(work, "tsa.crt"), "-inkey", os.path.join(work, "tsa.key"))
    return signer

def pkcs1(work, key, digest, over=None):
    """A signer for `adbe.x509.rsa_sha1`: a DER octet string with the bare
    signature."""
    def signer(path):
        if over is not None:
            with open(path, "wb") as f:
                f.write(over)
        signature = openssl("dgst", "-" + digest, "-sign", os.path.join(work, key + ".key"), path)
        return b"\x04\x82" + len(signature).to_bytes(2, "big") + signature
    return signer

def main():
    with tempfile.TemporaryDirectory() as work:
        for key, algorithm in (("rsa", ["rsa:2048"]), ("rsa_other", ["rsa:2048"]), ("rsa_short", ["rsa:1024"]),
                               ("ec", ["ec", "-pkeyopt", "ec_paramgen_curve:prime256v1"])):
            openssl("req", "-x509", "-nodes", "-days", "2", "-newkey", *algorithm, "-subj", f"/CN=pdf-zig test {key}",
                    "-keyout", os.path.join(work, key + ".key"), "-out", os.path.join(work, key + ".crt"))
        openssl("req", "-x509", "-nodes", "-days", "2", "-newkey", "rsa:2048", "-subj", "/CN=pdf-zig test tsa",
                "-addext", "extendedKeyUsage=critical,timeStamping",
                "-keyout", os.path.join(work, "tsa.key"), "-out", os.path.join(work, "tsa.crt"))
        # One key, two certificates that differ in a name only.
        twin = os.path.join(work, "twin_a.key")
        openssl("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", twin)
        for name in ("twin_a", "twin_b"):
            openssl("req", "-x509", "-new", "-key", twin, "-days", "2", "-set_serial", "0x1234567890",
                    "-subj", f"/CN=pdf-zig test {name[-1]}", "-out", os.path.join(work, name + ".crt"))
        make(work, "rsa", ["rsa"])
        make(work, "ecdsa", ["ec"], digest="sha384")
        make(work, "rsa_pss", ["rsa"], ["-keyopt", "rsa_padding_mode:pss"])
        # SHA-256 outside, SHA-1 in the mask.
        make(work, "rsa_pss_sha1_mask", ["rsa"], ["-keyopt", "rsa_padding_mode:pss", "-keyopt", "rsa_mgf1_md:sha1"])
        make(work, "sha1", ["rsa"], digest="sha1")
        make(work, "short_key", ["rsa_short"])
        # BER with indefinite lengths, as most real files have it.
        # ContentInfo, its [0], SignedData.
        make(work, "ber", ["rsa"], encode=lambda value: indefinite(value, 3))
        make(work, "no_attributes", ["rsa"], ["-noattr"])
        make(work, "two_signers", ["rsa", "rsa_other"])
        make(work, "no_certificate", ["rsa"], ["-nocerts"])
        # The value carries the content it signs: here other bytes than the
        # file's, which must not be what gets checked.
        make(work, "attached", ["rsa"], ["-nodetach"], content=lambda signed: b"something else")
        # The same with the file's own bytes: still not a detached signature.
        make(work, "attached_same", ["rsa"], ["-nodetach"])
        make(work, "pkcs7_sha1", ["rsa"], ["-nodetach"], "adbe.pkcs7.sha1",
             content=lambda signed: hashlib.sha1(signed).digest())
        # A sound signature over the digest of other bytes.
        make(work, "pkcs7_sha1_other", ["rsa"], ["-nodetach"], "adbe.pkcs7.sha1",
             content=lambda signed: hashlib.sha1(signed + b"x").digest())
        # The old format claimed with a detached value.
        make(work, "pkcs7_sha1_detached", ["rsa"], (), "adbe.pkcs7.sha1")
        cades = "ETSI.CAdES.detached"
        make(work, "cades", ["rsa"], ["-cades"], cades)
        # Claimed to be CAdES, without the attribute CAdES needs.
        make(work, "cades_unnamed", ["rsa"], (), cades)
        # An ordinary signature that names its certificate all the same.
        make(work, "named", ["rsa"], ["-cades"])
        twin = [os.path.join(work, "twin_a.crt"), os.path.join(work, "twin_a.key")]
        by_key = lambda *more: lambda path: openssl("cms", "-sign", "-binary", "-md", "sha256", "-in", path,
                                                    "-outform", "DER", "-keyid", "-signer", twin[0], "-inkey", twin[1], *more)
        make(work, "named_swapped", [], signer=by_key("-cades"), encode=swapped(work))
        make(work, "unnamed_swapped", [], signer=by_key(), encode=swapped(work))
        stamp = "ETSI.RFC3161"
        make(work, "stamp", [], sub_filter=stamp, signer=time_stamp(work))
        make(work, "stamp_sha1", [], sub_filter=stamp, signer=time_stamp(work, "sha1"))
        make(work, "stamp_other", [], sub_filter=stamp, signer=time_stamp(work, over=b"something else"))
        # A signature that is no time-stamp token.
        make(work, "stamp_not_token", ["rsa"], ["-nodetach"], stamp)
        make(work, "stamp_content_as_data", [], sub_filter=stamp, signer=stamp_content_as_data(work))
        old = "adbe.x509.rsa_sha1"
        holds = lambda key: b" /Cert <" + certificate(work, key).hex().encode() + b">"
        make(work, "x509_sha1", [], sub_filter=old, signer=pkcs1(work, "rsa", "sha1"), extra=holds("rsa"))
        make(work, "x509_sha256", [], sub_filter=old, signer=pkcs1(work, "rsa", "sha256"), extra=holds("rsa"))
        make(work, "x509_other", [], sub_filter=old, signer=pkcs1(work, "rsa", "sha1", over=b"something else"), extra=holds("rsa"))
        make(work, "x509_wrong_key", [], sub_filter=old, signer=pkcs1(work, "rsa", "sha1"), extra=holds("rsa_other"))
        make(work, "x509_no_certificate", [], sub_filter=old, signer=pkcs1(work, "rsa", "sha1"))
        make(work, "x509_md5", [], sub_filter=old, signer=pkcs1(work, "rsa", "md5"), extra=holds("rsa"))
    print("written to", HERE)

if __name__ == "__main__":
    main()
