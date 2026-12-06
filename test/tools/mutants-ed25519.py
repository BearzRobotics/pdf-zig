# Safeguards of decision 0018, step A (Ed25519 signing).
# Run: python3 test/tools/mutate.py test/tools/mutants-ed25519.py -- -Dopenssl=true
G = "src/openssl/signer.zig"
M = [
 ("digest", G, [("c.EVP_PKEY_ED25519 => return c.EVP_sha512().?,", "c.EVP_PKEY_ED25519 => return c.EVP_sha256().?,")]),
 ("no ed25519", G, [("            c.EVP_PKEY_ED25519 => return c.EVP_sha512().?,\n", "")]),
 ("format", G, [("        if (c.EVP_PKEY_get_base_id(self.key) == c.EVP_PKEY_ED25519 and request.format != .cades_detached) return error.KeyNotForFormat;\n", "")]),
 ("format kind", G, [("c.EVP_PKEY_get_base_id(self.key) == c.EVP_PKEY_ED25519 and request.format != .cades_detached", "c.EVP_PKEY_get_base_id(self.key) == c.EVP_PKEY_ED25519 and request.format == .rfc3161")]),
 ("format other keys", G, [("c.EVP_PKEY_get_base_id(self.key) == c.EVP_PKEY_ED25519 and request.format != .cades_detached", "c.EVP_PKEY_get_base_id(self.key) != c.EVP_PKEY_RSA and request.format != .cades_detached")]),
]
