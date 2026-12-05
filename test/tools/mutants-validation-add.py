# Safeguards of decision 0017, step B, the OpenSSL half (what is allowed into the store).
# Run: python3 test/tools/mutate.py test/tools/mutants-validation-add.py -- -Dopenssl=true
V = "src/openssl/validation.zig"
R = "src/openssl/revocation.zig"
M = [
 ("crl speaks", V, [("if (revocation.crlSpeaks(crl, chain)) {", "if (true) {")]),
 ("ocsp speaks", V, [("if (revocation.responseSpeaks(basic, chain)) {", "if (true) {")]),
 ("crl whole", V, [("    if (@intFromPtr(next) - @intFromPtr(der.ptr) != der.len) {\n        c.X509_CRL_free(crl);\n        return null;\n    }\n", "")]),
 ("response whole", V, [("    if (@intFromPtr(next) - @intFromPtr(der.ptr) != der.len) return null;\n    if (c.OCSP_response_status", "    if (c.OCSP_response_status")]),
# equivalent: a response that is not successful has no basic response to take, so none is read either way
#("response status", V, [("    if (c.OCSP_response_status(response) != c.OCSP_RESPONSE_STATUS_SUCCESSFUL) return null;\n    return c.OCSP_response_get1_basic", "    return c.OCSP_response_get1_basic")]),
 ("vri option", V, [(".vri_for = if (options.vri) request.value else null,", ".vri_for = if (options.vri or true) request.value else null,")]),
# equivalent: the signer's certificate cannot sign lists (key usage), and a chain is never shorter than two
 ("response signer", R, [("if (about(single, certificate, issuer) and speaker(response, issuer) != null) return true;", "if (about(single, certificate, issuer)) return true;")]),
 ("response subject", R, [("if (about(single, certificate, issuer) and speaker(response, issuer) != null) return true;", "if (speaker(response, issuer) != null and @intFromPtr(certificate) != 0 and @intFromPtr(single) != 0) return true;")]),
 ("response pairs", R, [("    for (chain[0 .. chain.len - 1], chain[1..]) |certificate, issuer| {\n        var i: c_int = 0;\n        while (i < c.OCSP_resp_count(response)) : (i += 1) {\n            const single = c.OCSP_resp_get0(response, i) orelse continue;\n            if (about(", "    for (chain[0 .. chain.len - 1], chain[0 .. chain.len - 1]) |certificate, issuer| {\n        var i: c_int = 0;\n        while (i < c.OCSP_resp_count(response)) : (i += 1) {\n            const single = c.OCSP_resp_get0(response, i) orelse continue;\n            if (about(")]),
 ("crl signed", R, [("    if (c.X509_NAME_cmp(c.X509_CRL_get_issuer(crl), c.X509_get_subject_name(issuer)) != 0) return false;\n    if (c.X509_get_extension_flags(issuer) & c.EXFLAG_KUSAGE != 0 and c.X509_get_key_usage(issuer) & c.KU_CRL_SIGN == 0) return false;\n    const key = c.X509_get0_pubkey(issuer) orelse return false;\n    return c.X509_CRL_verify(crl, key) == 1;", "    if (c.X509_NAME_cmp(c.X509_CRL_get_issuer(crl), c.X509_get_subject_name(issuer)) != 0) return false;\n    if (c.X509_get_extension_flags(issuer) & c.EXFLAG_KUSAGE != 0 and c.X509_get_key_usage(issuer) & c.KU_CRL_SIGN == 0) return false;\n    return true;")]),
 ("crl name", R, [("    if (c.X509_NAME_cmp(c.X509_CRL_get_issuer(crl), c.X509_get_subject_name(issuer)) != 0) return false;\n    if (c.X509_get_extension_flags(issuer) & c.EXFLAG_KUSAGE != 0 and c.X509_get_key_usage(issuer) & c.KU_CRL_SIGN == 0) return false;\n    const key = c.X509_get0_pubkey(issuer) orelse return false;\n    return", "    if (c.X509_get_extension_flags(issuer) & c.EXFLAG_KUSAGE != 0 and c.X509_get_key_usage(issuer) & c.KU_CRL_SIGN == 0) return false;\n    const key = c.X509_get0_pubkey(issuer) orelse return false;\n    return")]),
]
