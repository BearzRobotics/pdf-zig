# Safeguards of decision 0017, step C (document time stamps).
# Run: python3 test/tools/mutate.py test/tools/mutants-doc-stamp.py -- -Dopenssl=true
S = "src/sign.zig"
G = "src/openssl/signer.zig"
M = [
 ("sign format", S, [("    if (options.format == .rfc3161) return error.WrongFormat;\n", "")]),
 ("certification", S, [("    if (!stamp) try checkCertification(doc, signatures, options);", "    try checkCertification(doc, signatures, options);")]),
 ("type", S, [('.name = if (stamp) "DocTimeStamp" else "Sig"', '.name = "Sig"')]),
 ("date", S, [('    if (!stamp) try entries.append(a, .{ .key = "M"', '    try entries.append(a, .{ .key = "M"')]),
 ("subfilter", S, [('.rfc3161 => "ETSI.RFC3161",', '.rfc3161 => "adbe.pkcs7.detached",')]),
 ("stamp format", S, [("        .format = .rfc3161,\n        .time = options.time,", "        .format = .pkcs7_detached,\n        .time = options.time,")]),
 ("key refuses", G, [("        if (request.format == .rfc3161) return error.SigningFailed;\n", "")]),
 ("stamper refuses", G, [("        if (request.format != .rfc3161) return error.SigningFailed;\n", "")]),
 ("sha384", G, [(".sha384 => .{ c.NID_sha384, hashPieces(std.crypto.hash.sha2.Sha384,", ".sha384 => .{ c.NID_sha384, hashPieces(std.crypto.hash.sha2.Sha256,")]),
 ("sha512", G, [(".sha512 => .{ c.NID_sha512, hashPieces(std.crypto.hash.sha2.Sha512,", ".sha512 => .{ c.NID_sha512, hashPieces(std.crypto.hash.sha2.Sha256,")]),
 ("both pieces", G, [("    h.update(pieces[1]);\n", "")]),
 ("first piece", G, [("    h.update(pieces[0]);\n", "")]),
 ("token checked", G, [("        if (checked.integrity != .intact or checked.weak.any()) return error.BadTimeStamp;\n        return token;", "        if (checked.weak.any()) return error.BadTimeStamp;\n        return token;")]),
 ("token strength", G, [("if (checked.integrity != .intact or checked.weak.any()) return error.BadTimeStamp;\n        return token;", "if (checked.integrity != .intact) return error.BadTimeStamp;\n        return token;")]),
 ("token of these bytes", G, [(".format = .rfc3161, .value = token, .signed = request.signed });\n        if (checked", ".format = .rfc3161, .value = token, .signed = .{ request.signed[0], \"\" } });\n        if (checked")]),
 ("room", G, [("    fn stampSize(_: *anyopaque, _: bool) usize {\n        return time_stamp_room;", "    fn stampSize(_: *anyopaque, _: bool) usize {\n        return 100;")]),
]
