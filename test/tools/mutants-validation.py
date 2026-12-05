# Safeguards of decision 0017, step A (what revocation data a chain needs).
# Run: python3 test/tools/mutate.py test/tools/mutants-validation.py -- -Dopenssl=true
V = "src/openssl/validation.zig"
T = "src/trust.zig"
M = [
 ("scheme", V, [('if (!http and !std.ascii.startsWithIgnoreCase(url, "https://")) return false;', "")]),
 ("scheme case", V, [("const http = std.ascii.startsWithIgnoreCase(url, \"http://\");", "const http = std.mem.startsWith(u8, url, \"http://\");")]),
 ("no host", V, [("if (rest.len == 0 or rest[0] == '/') return false;", "if (rest.len == 0) return false;")]),
 ("empty host", V, [("if (rest.len == 0 or rest[0] == '/') return false;", "if (rest[0] == '/') return false;")]),
 ("plain chars", V, [("if (ch <= 0x20 or ch >= 0x7f) return false;", "if (ch == 0) return false;")]),
 ("high chars", V, [("if (ch <= 0x20 or ch >= 0x7f) return false;", "if (ch <= 0x20) return false;")]),
 ("url length", V, [("if (url.len > max_url_bytes) return false;", "")]),
 ("ocsp limit", V, [("const url = std.mem.span(text);\n                if (taken >= max_urls or !usable(url)) {", "const url = std.mem.span(text);\n                if (!usable(url)) {")]),
 ("crl limit", V, [("                    if (taken >= max_urls or !usable(url)) {", "                    if (!usable(url)) {")]),
 ("ocsp reset", V, [("        taken = 0;\n", "")]),
 ("anchor asked", V, [("for (0..found.count -| 1) |i| {", "for (0..found.count) |i| {")]),
 ("crl uri", V, [("if (general.type != c.GEN_URI) continue;", "")]),
 ("ocsp issuer", V, [("c.OCSP_cert_to_id(null, certificate, issuer)", "c.OCSP_cert_to_id(null, certificate, if (true) certificate else issuer)")]),
 ("left out ocsp", V, [("                if (taken >= max_urls or !usable(url)) {\n                    left_out += 1;", "                if (taken >= max_urls or !usable(url)) {\n                    left_out += 0;")]),
 ("chain order", V, [("const issuer = found.links[i + 1];", "const issuer = found.links[0];")]),
 ("request intact", T, [("        .altered, .not_checked => return null,\n    };\n    if (verify.signedPieces", "        .altered, .not_checked => unreachable,\n    };\n    if (verify.signedPieces")]),
 ("request coverage", T, [("if (verify.signedPieces(doc, s) == null or !std.meta.eql(integrity.coverage, s.coverage)) return null;", "if (verify.signedPieces(doc, s) == null) return null;")]),
 ("request anchors", T, [("    const direct: []const []const u8 = if (purpose == .signer) options.trusted_certificates else &.{};\n    if (anchors.len == 0 and direct.len == 0) return null;\n    var store", "    const direct: []const []const u8 = if (purpose == .signer) options.trusted_certificates else &.{};\n    var store")]),
]
