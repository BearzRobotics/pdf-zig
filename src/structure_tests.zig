// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Tagged structure and reading order (ISO 32000-1 14.7 and 14.8; decision 0030).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const display = pdf.display;
const it = @import("interp_tests.zig");

const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>";

/// The `mcid` and `owner` of each text run (the owner counts with an MCID), with its text.
fn runs(a: Allocator, r: *it.Rendered) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (r.list.commands) |c| if (c == .text) {
        try out.print(a, "{d}/{d}{s}:", .{ c.text.mcid, c.text.owner, if (c.text.artifact) "A" else "" });
        for (c.text.glyphs) |g| try out.appendSlice(a, g.text);
        try out.append(a, ' ');
    };
    return out.items;
}

test "text runs know the marked-content sequence they are in" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "BT /F 10 Tf 10 50 Td " ++
        "(a) Tj /P << /MCID 0 >> BDC (b) Tj /Span << /Lang (en) >> BDC (c) Tj EMC /Span << /MCID 7 >> BDC (d) Tj EMC (e) Tj EMC " ++
        "/Artifact BMC (f) Tj /P << /MCID 9 >> BDC (z) Tj EMC EMC /Artifact << /Type /Pagination >> BDC (y) Tj EMC /P << /MCID 2 >> BDC (g) Tj ET /Fm Do EMC /Fm Do";
    const inside = "BT /F 10 Tf 10 20 Td (i) Tj /P << /MCID 3 >> BDC (j) Tj EMC (k) Tj ET";
    const form = try std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Form /BBox [0 0 200 100] /Resources << /Font << /F 5 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream", .{ inside.len, inside });
    const r = try it.render(try it.page(a, content, "/Font << /F 5 0 R >> /XObject << /Fm 6 0 R >>", &.{ font, form }, ""));
    defer it.done(r);
    try testing.expectEqualStrings("-1/0:a 0/0:b 0/0:c 7/0:d 0/0:e -1/0A:f 9/0A:z -1/0A:y 2/0:g 2/0:i 3/6:j 2/0:k -1/0:i 3/6:j -1/0:k ", try runs(a, r));
}
