#!/usr/bin/env python3
"""Checks pdf-zig's reading of certificate-encrypted files against pyHanko's writing.

    zig build -Dopenssl=true
    python3 test/tools/pubsec-check.py zig-out/bin/pdftext WORKDIR

Needs pyHanko (`pip install pyhanko`) and the `openssl` program. Keys, certificates
and files are made in WORKDIR, which must not be inside the repository.
"""
import io, os, subprocess, sys

from pyhanko.keys import load_cert_from_pemder
from pyhanko.pdf_utils import generic
from pyhanko.pdf_utils.crypt.api import SecurityHandlerVersion as V
from pyhanko.pdf_utils.crypt.pubkey import PubKeySecurityHandler, RecipientEncryptionPolicy
from pyhanko.pdf_utils.writer import PdfFileWriter

tool, work = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
os.makedirs(work, exist_ok=True)


def run(*args):
    subprocess.run(args, check=True, capture_output=True, cwd=work)


def identity(name, kind):
    key = ["-newkey", "rsa:2048"] if kind == "rsa" else ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256"]
    use = "keyEncipherment" if kind == "rsa" else "keyAgreement"
    run("openssl", "req", "-x509", *key, "-nodes", "-days", "1", "-subj", f"/CN={name}",
        "-addext", f"keyUsage=critical,{use}", "-keyout", f"{name}.key", "-out", f"{name}.crt")
    run("openssl", "pkcs12", "-export", "-inkey", f"{name}.key", "-in", f"{name}.crt",
        "-out", f"{name}.p12", "-passout", "pass:pw")
    return load_cert_from_pemder(os.path.join(work, f"{name}.crt"))


def document(handler):
    w = PdfFileWriter()
    content = generic.StreamObject(stream_data=b"BT /F 12 Tf 10 50 Td (Hello recipient) Tj ET")
    font = generic.DictionaryObject({generic.pdf_name("/Type"): generic.pdf_name("/Font"),
                                     generic.pdf_name("/Subtype"): generic.pdf_name("/Type1"),
                                     generic.pdf_name("/BaseFont"): generic.pdf_name("/Helvetica")})
    from pyhanko.pdf_utils.writer import PageObject
    resources = generic.DictionaryObject({generic.pdf_name("/Font"): generic.DictionaryObject(
        {generic.pdf_name("/F"): w.add_object(font)})})
    w.insert_page(PageObject(contents=w.add_object(content), media_box=[0, 0, 200, 100], resources=resources))
    w._assign_security_handler(handler)
    out = io.BytesIO()
    w.write(out)
    return out.getvalue()


certs = {"rsa": identity("rsa", "rsa"), "ec": identity("ec", "ec")}
identity("stranger", "rsa")
cases = [
    ("rc4-40-s4", dict(version=V.RC4_40, keylen_bytes=5, use_aes=False, use_crypt_filters=False)),
    ("rc4-128-s4", dict(version=V.RC4_LONGER_KEYS, keylen_bytes=16, use_aes=False, use_crypt_filters=False)),
    ("rc4-128-s5", dict(version=V.RC4_OR_AES128, keylen_bytes=16, use_aes=False)),
    ("aes-128", dict(version=V.RC4_OR_AES128, keylen_bytes=16)),
    ("aes-128-clear-metadata", dict(version=V.RC4_OR_AES128, keylen_bytes=16, encrypt_metadata=False)),
    ("aes-256", dict(version=V.AES256, keylen_bytes=32, pdf_mac=False)),
    ("aes-256-mac", dict(version=V.AES256, keylen_bytes=32)),
]
failed = 0
for who, cert in certs.items():
    for name, how in cases:
        policy = RecipientEncryptionPolicy(ignore_key_usage=True)
        try:
            handler = PubKeySecurityHandler.build_from_certs([cert], policy=policy, **how)
            data = document(handler)
        except Exception as err:  # pyHanko cannot make this one
            print(f"{who} {name}: not made ({type(err).__name__}: {err})")
            continue
        path = os.path.join(work, f"{who}-{name}.pdf")
        open(path, "wb").write(data)
        got = subprocess.run([tool, "-cert", f"{who}.p12", "-p", "pw", path], capture_output=True, text=True, cwd=work)
        no = subprocess.run([tool, "-cert", "stranger.p12", "-p", "pw", path], capture_output=True, text=True, cwd=work)
        ok = got.returncode == 0 and "Hello recipient" in got.stdout and "PasswordRequired" in no.stderr
        failed += not ok
        print(f"{who} {name}: {'ok' if ok else 'FAILED ' + got.stderr.strip() + ' / ' + no.stderr.strip()}")
sys.exit(1 if failed else 0)
