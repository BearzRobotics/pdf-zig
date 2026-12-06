# Safeguards of decision 0018, step B (the signing-certificate limit of RFC 5035).
# Run: python3 test/tools/mutate.py test/tools/mutants-limit.py -- -Dopenssl=true
O = "src/openssl/openssl.zig"
J = "src/openssl/judge.zig"
V = "src/verify.zig"
T = "src/trust.zig"
M = [
 ("no limit read", O, [("        .certificate_limit = limit,\n", "        .certificate_limit = if (limit == null) null else null,\n")]),
 ("limit none when empty", O, [("return if (limited) out.items else null;", "return null;")]),
 ("limited flag", O, [("            limited = true;\n", "            limited = false;\n")]),
 ("skip first", O, [("var entries = first.rest;", "var entries = certificates.contents[0 .. first.whole.len * 0 + certificates.contents.len];")]),
 ("v1 digest", O, [("var digest: verify.Digest = if (nid == c.NID_id_smime_aa_signingCertificate) .sha1 else .sha256;", "var digest: verify.Digest = .sha256;")]),
 ("v2 default digest", O, [("if (nid == c.NID_id_smime_aa_signingCertificate) .sha1 else .sha256;", "if (nid == c.NID_id_smime_aa_signingCertificate) .sha1 else .sha1;")]),
 ("v2 algorithm", O, [("digest = digestNamed(algorithm.contents);", "digest = digestNamed(algorithm.contents[0..0]);")]),
 ("max entries", O, [("const max_limit_entries = 64;", "const max_limit_entries = 100;")]),
 ("sha384 oid", O, [("0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02 }, .sha384", "0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01 }, .sha384")]),
 ("unknown matches", V, [(".md5, .ripemd160, .other => false,", ".md5, .ripemd160, .other => true,")]),
 ("match sha1", V, [(".sha1 => hashes(std.crypto.hash.Sha1, der, self.hash),", ".sha1 => false,")]),
 ("match sha256", V, [(".sha256 => hashes(sha2.Sha256, der, self.hash),", ".sha256 => false,")]),
 ("match sha384", V, [(".sha384 => hashes(sha2.Sha384, der, self.hash),", ".sha384 => false,")]),
 ("judge ignores limit", J, [("    help.limit = request.limit;\n", "")]),
 ("take unlimited", J, [("if (self.limit) |named| if (!permitted(certificate, named)) {", "if (false) if (self.limit) |named| if (!permitted(certificate, named)) {")]),
 ("permitted always", J, [("    return false;\n}\n\n/// Adds those of `list`", "    return true;\n}\n\n/// Adds those of `list`")]),
 ("trust signer limit", T, [("    request.limit = evidence.certificate_limit;\n    if (purpose == .time_stamp) {", "    if (purpose == .time_stamp) {")]),
 ("trust stamp limit", T, [("        question.limit = evidence.certificate_limit;\n", "")]),
]
