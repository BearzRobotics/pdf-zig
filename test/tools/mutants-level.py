# Safeguards of decision 0017, step D (the level a file appears to have).
# Run: python3 test/tools/mutate.py test/tools/mutants-level.py -- -Dopenssl=true
V = "src/openssl/validation.zig"
M = [
 ("not cades", V, [('    if (s.kind == .timestamp or !std.mem.eql(u8, s.sub_filter orelse "", "ETSI.CAdES.detached")) return null;', "    if (s.kind == .timestamp) return null;")]),
# equivalent (stamp kind): a time stamp is not ETSI.CAdES.detached either
#("stamp kind", V, [('    if (s.kind == .timestamp or !std.mem.eql(', '    if (!std.mem.eql(')]),
 ("unsound", V, [("        .unsound => return null,\n    };\n    c.ERR_clear_error();", "        .unsound => unreachable,\n    };\n    c.ERR_clear_error();")]),
# not tested (one signer): no signer here makes a value of two
#("one signer", V, [("if (infos == null or c.OPENSSL_sk_num(infos) != 1) return null;", "if (infos == null or c.OPENSSL_sk_num(infos) < 1) return null;")]),
 ("time stamp attribute", V, [("    if (c.CMS_unsigned_get_attr_by_NID(info, c.NID_id_smime_aa_timeStampToken, -1) < 0) return .b_b;\n", "")]),
 ("store", V, [("    if (!try storeHolds(a, doc, cms, info)) return .b_t;\n", "")]),
 ("stamp after", V, [("if (stamp.end <= covered.end or stamp.end > doc.data.len) continue;", "if (stamp.end > doc.data.len or covered.end == 0) continue;")]),
 ("stamp covers store", V, [("doc.data[0..stamp.end], doc.options)", "doc.data, doc.options)")]),
 ("stamp store held", V, [("        if (try storeHolds(a, &earlier, cms, info)) return .b_lta;", "        return .b_lta;")]),
 ("pool store", V, [("    for (store.certificates[0..@min(store.certificates.len, 64)]) |der| {", "    for (store.certificates[0..0]) |der| {")]),
 ("chain end", V, [("        if (issued(top, top)) break;", "        if (false and issued(top, top)) break;")]),
 ("chain length", V, [("        if (count == max_chain_links) return false;\n", "")]),
# equivalent (chain candidate): a certificate that issued itself has ended the chain already
#("chain candidate", V, [("if (candidate != top and issued(candidate, top)) break candidate;", "if (issued(candidate, top)) break candidate;")]),
 ("issuer signature", V, [("    return c.X509_verify(certificate, key) == 1;\n}", "    _ = key;\n    return true;\n}")]),
 ("revocation", V, [("        if (!spoken) return false;", "        if (!spoken and count > 100) return false;")]),
 ("ocsp", V, [("            if (revocation.responseSpeaks(response, pair)) break true;", "            if (false and revocation.responseSpeaks(response, pair)) break true;")]),
 ("crl", V, [("            if (revocation.crlSpeaks(crl, pair)) break true;", "            if (false and revocation.crlSpeaks(crl, pair)) break true;")]),
 ("every pair", V, [("    for (0..count - 1) |i| {\n        const pair", "    for (0..@min(count - 1, 1)) |i| {\n        const pair")]),
]
