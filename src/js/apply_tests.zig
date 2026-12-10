// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What scripts changed, written to the file and read back (decision 0026,
//! step E).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const apply = @import("apply.zig").apply;
const session = @import("session.zig");

const bodies = [_][]const u8{
    "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R 6 0 R 8 0 R 9 0 R] >> >>",
    "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [4 0 R 5 0 R 7 0 R 8 0 R 9 0 R] >>",
    // A read-only total, as calculated fields are.
    "<< /Type /Annot /Subtype /Widget /FT /Tx /Ff 1 /T (total) /Rect [0 0 100 20] /F 4 >>",
    "<< /Type /Annot /Subtype /Widget /FT /Btn /T (box) /V /Off /Rect [0 30 9 39] /AP << /N << /Yes 10 0 R /Off 10 0 R >> >> >>",
    "<< /FT /Tx /T (name) /MaxLen 3 /Kids [7 0 R] >>",
    "<< /Type /Annot /Subtype /Widget /Parent 6 0 R /Rect [0 50 100 70] >>",
    "<< /Type /Annot /Subtype /Widget /FT /Ch /T (list) /Ff 2097152 /Opt [(a) (b) (c)] /Rect [0 80 100 140] >>",
    "<< /Type /Annot /Subtype /Widget /FT /Tx /T (other) /Rect [0 150 100 170] /F 4 >>",
    "<< /Type /XObject /Subtype /Form /BBox [0 0 9 9] /Length 0 >>\nstream\n\nendstream",
};

/// The objects, numbered from 1 (the catalog), with their cross-reference table:
/// a file without one counts as repaired, and is not edited.
fn file(a: Allocator, objects: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.7\n");
    const offsets = try a.alloc(usize, objects.len);
    for (objects, offsets, 1..) |body, *at, n| {
        at.* = out.items.len;
        try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ n, body });
    }
    const table = out.items.len;
    try out.print(a, "xref\n0 {d}\n0000000000 65535 f \n", .{objects.len + 1});
    for (offsets) |at| try out.print(a, "{d:0>10} 00000 n \n", .{at});
    try out.print(a, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ objects.len + 1, table });
    return out.items;
}

fn find(fields: []const pdf.form.Field, name: []const u8) pdf.form.Field {
    for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f;
    unreachable;
}

test "apply: values, their formatted text, flags and display" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try pdf.Document.open(testing.allocator, try file(a, &bodies), .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    const fields = try pdf.form.fields(a, &doc, list);
    var upd = try pdf.write.Update.init(testing.allocator, &doc);
    defer upd.deinit();

    const changes = [_]session.Change{
        .{ .widget = 4, .value = .{ .text = "1" }, .formatted = "$1.00", .json = "" },
        // The later change counts.
        .{ .widget = 4, .value = .{ .text = "43" }, .formatted = "$43.00", .json = "" },
        .{ .widget = 5, .value = .{ .text = "Yes" }, .json = "" },
        // Over `MaxLen`, and a state the box has not.
        .{ .widget = 7, .value = .{ .text = "abcd" }, .read_only = true, .required = true, .json = "" },
        .{ .widget = 8, .value = .{ .many = &.{ "a", "c" } }, .json = "" },
        .{ .widget = 9, .display = .hidden, .json = "" },
        .{ .widget = 99, .value = .{ .text = "x" }, .json = "" },
    };
    try testing.expectEqual(1, try apply(&upd, fields, &changes));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try upd.write(testing.allocator, &out.writer);
    var after = try pdf.Document.open(testing.allocator, out.written(), .{});
    defer after.deinit();
    const list2 = try pdf.pages.PageList.build(&after);
    const read = try pdf.form.fields(a, &after, list2);
    try testing.expectEqualStrings("43", find(read, "total").value);
    // Still read only for the user.
    try testing.expect(find(read, "total").read_only);
    try testing.expect(find(read, "box").widgets[0].on);
    try testing.expectEqualStrings("", find(read, "name").value);
    try testing.expect(find(read, "name").read_only and find(read, "name").required);
    try testing.expectEqual(2, find(read, "list").selected.len);
    const hidden = after.resolve(.{ .ref = .{ .num = 9, .gen = 0 } }).asDict().?;
    // Hidden, which overrides the Print flag it had.
    try testing.expectEqual(2 | 4, after.getInt(hidden, "F").?);

    var renderer = pdf.Renderer.init(&after, .{});
    defer renderer.deinit();
    var dl = try renderer.render(testing.allocator, pdf.pages.page(&after, list2, 0).?);
    defer dl.deinit();
    var layout = try pdf.text.layout(testing.allocator, &dl);
    defer layout.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, layout.text, "$43.00") != null);
    try testing.expect(std.mem.indexOf(u8, layout.text, "$1.00") == null);
}

test "apply: a password shows its mask, not a formatted text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const written = try file(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [4 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /Ff 8192 /T (pin) /Rect [0 0 100 20] >>",
    });
    var doc = try pdf.Document.open(testing.allocator, written, .{});
    defer doc.deinit();
    const fields = try pdf.form.fields(a, &doc, try pdf.pages.PageList.build(&doc));
    var upd = try pdf.write.Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try testing.expectEqual(0, try apply(&upd, fields, &.{.{ .widget = 4, .value = .{ .text = "9911" }, .formatted = "PIN 9911", .json = "" }}));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try upd.write(testing.allocator, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written()[written.len..], "9911") == null);
    // As many marks as the value has characters, not as the formatted text.
    var after = try pdf.Document.open(testing.allocator, out.written(), .{});
    defer after.deinit();
    var renderer = pdf.Renderer.init(&after, .{});
    defer renderer.deinit();
    var dl = try renderer.render(testing.allocator, pdf.pages.page(&after, try pdf.pages.PageList.build(&after), 0).?);
    defer dl.deinit();
    var layout = try pdf.text.layout(testing.allocator, &dl);
    defer layout.deinit(testing.allocator);
    try testing.expectEqualStrings("****", std.mem.trim(u8, layout.text, " \n"));
}
