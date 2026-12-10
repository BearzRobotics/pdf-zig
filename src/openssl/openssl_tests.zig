// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The OpenSSL backend against what every backend must answer.

const std = @import("std");
const testing = std.testing;
const openssl = @import("pdf_openssl");
const conformance = @import("conformance");

test {
    _ = @import("recipient_tests.zig");
    _ = @import("signer_tests.zig");
}

test "pdf_openssl answers the shared signed files" {
    try conformance.run(openssl.verifier());
}

test "pdf_openssl judges the shared certificate chains" {
    try conformance.judges.run(openssl.judge());
}

test "pdf_openssl answers the shared revocation cases" {
    try conformance.judges.revocation(openssl.judge());
}

test "pdf_openssl is not turned round by changed revocation data" {
    try conformance.judges.hostileRevocation(openssl.judge());
}

test "pdf_openssl judges the signers of the shared signed files" {
    try conformance.judges.signed(openssl.judge(), openssl.verifier());
}

test "pdf_openssl is not turned round by a changed time stamp" {
    try conformance.judges.hostileStamps(openssl.judge(), openssl.verifier());
}

test "pdf_openssl never trusts a changed certificate" {
    try conformance.judges.hostile(openssl.judge());
}

test "pdf_openssl never calls changed or damaged files intact by mistake" {
    try conformance.hostile(openssl.verifier());
}
