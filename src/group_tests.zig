// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Transparency groups and soft masks (ISO 32000-1 11.4, 11.6; decision 0021).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const display = pdf.display;
const it = @import("interp_tests.zig");

/// Everything returned lives in `a`.
fn render(a: Allocator, content: []const u8, resources: []const u8, objects: []const []const u8, options: pdf.interp.Options) !display.DisplayList {
    const bytes = try it.page(a, content, resources, objects, "");
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    var rend = pdf.Renderer.init(doc, options);
    const list = try pdf.pages.PageList.build(doc);
    return rend.render(a, pdf.pages.page(doc, list, 0).?);
}

fn form(a: Allocator, entries: []const u8, content: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Form /BBox [0 0 50 50] {s} /Length {d} >>\nstream\n{s}\nendstream", .{ entries, content.len, content });
}

/// The kinds of the commands, without `save`, `restore` and `clip`.
fn shape(a: Allocator, commands: []const display.Command) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (commands) |c| switch (c) {
        .save, .restore, .clip => {},
        .begin_group => try out.append(a, '['),
        .end_group => try out.append(a, ']'),
        else => try out.append(a, @tagName(c)[0]),
    };
    return out.items;
}

/// `save` and `restore`, and groups, nest properly in each other.
fn expectBalanced(commands: []const display.Command) !void {
    var open: [256]u8 = undefined;
    var n: usize = 0;
    for (commands) |c| switch (c) {
        .save, .begin_group => {
            open[n] = if (c == .save) 's' else 'g';
            n += 1;
        },
        .restore, .end_group => {
            try testing.expect(n > 0);
            n -= 1;
            try testing.expectEqual(@as(u8, if (c == .restore) 's' else 'g'), open[n]);
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 0), n);
}

fn firstGroup(commands: []const display.Command) !display.Group {
    for (commands) |c| if (c == .begin_group) return c.begin_group;
    return error.NoGroup;
}

const two = "0 0 10 10 re f 5 5 10 10 re f";
const half = "/ExtGState << /H << /ca 0.5 /CA 0.25 >> /M << /BM /Multiply >> >> /XObject << /F 5 0 R >>";

test "a group takes the alpha as a whole, and its parts start opaque" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dl = try render(a, "/H gs /F Do", half, &.{try form(a, "/Group << /S /Transparency >>", two)}, .{});
    try testing.expectEqualStrings("[ff]", try shape(a, dl.commands));
    try expectBalanced(dl.commands);
    const g = try firstGroup(dl.commands);
    try testing.expectEqual(@as(f64, 0.5), g.alpha);
    try testing.expect(g.mask == null and g.isolated and !g.knockout);
    for (dl.commands) |c| if (c == .fill) try testing.expectEqual(@as(f64, 1), c.fill.alpha);
    // A form that is not a group hands the alpha to each part (11.6.6).
    const plain = try render(a, "/H gs /F Do", half, &.{try form(a, "", two)}, .{});
    try testing.expectEqualStrings("ff", try shape(a, plain.commands));
    for (plain.commands) |c| if (c == .fill) try testing.expectEqual(@as(f64, 0.5), c.fill.alpha);
}

test "the wrapper is there only where it can show" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { entries: []const u8, content: []const u8, before: []const u8, want: []const u8, isolated: bool = true };
    for ([_]Case{
        .{ .entries = "/Group << /S /Transparency >>", .content = two, .before = "", .want = "ff" },
        // Isolation shows only when something inside blends.
        .{ .entries = "/Group << /S /Transparency /I true >>", .content = two, .before = "", .want = "ff" },
        .{ .entries = "/Group << /S /Transparency /I true >>", .content = "/M gs " ++ two, .before = "", .want = "[ff]" },
        .{ .entries = "/Group << /S /Transparency >>", .content = "/M gs " ++ two, .before = "", .want = "ff" },
        // Not isolated is only said when something blends with what is below.
        .{ .entries = "/Group << /S /Transparency >>", .content = "/M gs " ++ two, .before = "/H gs ", .want = "[ff]", .isolated = false },
        .{ .entries = "/Group << /S /Transparency >>", .content = two, .before = "/H gs ", .want = "[ff]" },
        .{ .entries = "/Group << /S /Transparency >>", .content = two, .before = "/M gs ", .want = "[ff]" },
        .{ .entries = "/Group << /S /Transparency /K true >>", .content = two, .before = "", .want = "[ff]" },
        .{ .entries = "/Group << /S /Other >>", .content = two, .before = "/H gs ", .want = "ff" },
    }) |case| {
        const f = try form(a, case.entries, case.content);
        const resources = "/ExtGState << /H << /ca 0.5 >> /M << /BM /Multiply >> >> /XObject << /F 5 0 R >>";
        // The form has no resources of its own and takes the page's.
        const dl = try render(a, try std.mem.concat(a, u8, &.{ case.before, "/F Do" }), resources, &.{f}, .{});
        try testing.expectEqualStrings(case.want, try shape(a, dl.commands));
        try expectBalanced(dl.commands);
        if (case.want[0] == '[') try testing.expectEqual(case.isolated, (try firstGroup(dl.commands)).isolated);
    }
}

const masked = "/ExtGState << /G << /SMask << /S /Luminosity /G 5 0 R >> /BM /Multiply >> /N << /SMask /None >> >>";

fn maskForm(a: Allocator, content: []const u8) ![]const u8 {
    return form(a, "/Group << /S /Transparency /CS /DeviceGray >> /Matrix [2 0 0 2 0 0]", content);
}

test "a soft mask is applied to each object by itself" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dl = try render(a, "3 0 0 3 0 0 cm /G gs " ++ two ++ " /N gs 0 0 1 1 re f", masked, &.{try maskForm(a, "0.5 g 0 0 10 10 re f")}, .{});
    try testing.expectEqualStrings("[f][f]f", try shape(a, dl.commands));
    try expectBalanced(dl.commands);
    var groups: usize = 0;
    var mask: ?*const display.SoftMask = null;
    for (dl.commands) |c| switch (c) {
        .begin_group => |g| {
            groups += 1;
            // The group blends; the object in it does not.
            try testing.expectEqualStrings("Multiply", g.blend);
            if (mask) |m| try testing.expectEqual(m, g.mask.?);
            mask = g.mask.?;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), groups);
    try testing.expectEqualStrings("Normal", dl.commands[1].fill.blend);
    const m = mask.?;
    try testing.expectEqual(display.MaskKind.luminosity, m.kind);
    try testing.expectEqual(@as(f32, 0), m.backdrop.r);
    try testing.expect(m.transfer == null);
    try expectBalanced(m.commands);
    try testing.expectEqualStrings("f", try shape(a, m.commands));
    // The group's matrix, then the one in force at `gs`.
    for (m.commands) |c| if (c == .fill) try testing.expectEqual(@as(f64, 6), c.fill.ctm.a);
    try testing.expect(!dl.omissions.soft_mask);
}

test "the mask's backdrop and transfer function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const res = "/ExtGState << /G << /SMask << /S /Luminosity /G 5 0 R /BC [0.25] /TR << /FunctionType 2 /Domain [0 1] /N 1 /C0 [1] /C1 [0] >> >> >> >>";
    const dl = try render(a, "/G gs 0 0 1 1 re f", res, &.{try maskForm(a, "")}, .{});
    const m = (try firstGroup(dl.commands)).mask.?;
    try testing.expectApproxEqAbs(@as(f32, 0.25), m.backdrop.g, 1e-6);
    try testing.expectEqual(@as(f32, 1), m.transfer.?[0]);
    try testing.expectEqual(@as(f32, 0), m.transfer.?[255]);
    try testing.expectApproxEqAbs(@as(f32, 0.8), m.transfer.?[51], 1e-6);
    // An alpha mask has no backdrop colour.
    const alpha = "/ExtGState << /G << /SMask << /S /Alpha /G 5 0 R /BC [0.25] /TR /Identity >> >> >>";
    const al = try render(a, "/G gs 0 0 1 1 re f", alpha, &.{try maskForm(a, "")}, .{});
    const am = (try firstGroup(al.commands)).mask.?;
    try testing.expectEqual(display.MaskKind.alpha, am.kind);
    try testing.expectEqual(@as(f32, 0), am.backdrop.r);
    try testing.expect(am.transfer == null and !al.omissions.soft_mask);
}

test "a group under a soft mask is masked once, as a whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const res = "/ExtGState << /G << /SMask << /S /Alpha /G 5 0 R >> >> >> /XObject << /F 6 0 R >>";
    const dl = try render(a, "/G gs /F Do", res, &.{ try maskForm(a, "0 0 5 5 re f"), try form(a, "/Group << /S /Transparency >>", two) }, .{});
    try testing.expectEqualStrings("[ff]", try shape(a, dl.commands));
    try testing.expect((try firstGroup(dl.commands)).mask != null);
}

test "an image's own mask takes the place of the graphics state's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const res = "/ExtGState << /G << /SMask << /S /Alpha /G 5 0 R >> >> >> /XObject << /P 6 0 R /Q 7 0 R /K 9 0 R >>";
    const image = "<< /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceGray {s} /Length 1 >>\nstream\nx\nendstream";
    const objects: []const []const u8 = &.{
        try maskForm(a, "0 0 5 5 re f"),
        try std.fmt.allocPrint(a, image, .{""}),
        try std.fmt.allocPrint(a, image, .{"/SMask 8 0 R"}),
        try std.fmt.allocPrint(a, image, .{""}),
        try std.fmt.allocPrint(a, image, .{"/Mask [0 0]"}),
    };
    const dl = try render(a, "/G gs /P Do /Q Do /K Do", res, objects, .{});
    try testing.expectEqualStrings("[i]ii", try shape(a, dl.commands));
}

test "masks that cannot be made leave the content unmasked and say so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try maskForm(a, "0 0 5 5 re f");
    const bad_filter = try form(a, "/Filter /NoSuchDecode", "x");
    for ([_]struct { []const u8, []const u8 }{
        .{ "<< /S /Wrong /G 5 0 R >>", ok },
        .{ "<< /G 5 0 R >>", ok },
        .{ "<< /S /Alpha >>", ok },
        .{ "<< /S /Alpha /G << >> >>", ok },
        .{ "/Bogus", ok },
        .{ "<< /S /Alpha /G 5 0 R >>", bad_filter },
    }) |case| {
        const res = try std.fmt.allocPrint(a, "/ExtGState << /G << /SMask {s} >> >>", .{case[0]});
        const dl = try render(a, "/G gs 0 0 1 1 re f", res, &.{case[1]}, .{});
        try testing.expectEqualStrings("f", try shape(a, dl.commands));
        try testing.expect(dl.omissions.soft_mask or dl.omissions.undecodable);
    }
    // A transfer function that cannot be used is dropped, the mask kept.
    for ([_][]const u8{ "/Square", "<< /FunctionType 99 >>", "<< /FunctionType 2 /Domain [0 1] /N 1 /C0 [0 0] /C1 [1 1] >>" }) |tr| {
        const res = try std.fmt.allocPrint(a, "/ExtGState << /G << /SMask << /S /Alpha /G 5 0 R /TR {s} >> >> >>", .{tr});
        const dl = try render(a, "/G gs 0 0 1 1 re f", res, &.{ok}, .{});
        try testing.expectEqualStrings("[f]", try shape(a, dl.commands));
        try testing.expect((try firstGroup(dl.commands)).mask.?.transfer == null);
        try testing.expect(dl.omissions.soft_mask);
    }
}

test "a mask made of itself, and masks without end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const res = "/ExtGState << /G << /SMask << /S /Alpha /G 5 0 R >> >> >>";
    // The mask's group sets the same mask again, at another scale each time.
    const loop = try form(a, "/Resources << /ExtGState << /G << /SMask << /S /Alpha /G 5 0 R >> >> >> >>", "2 0 0 2 0 0 cm /G gs 0 0 1 1 re f /G gs 0 0 1 1 re f");
    const dl = try render(a, "/G gs 0 0 1 1 re f", res, &.{loop}, .{});
    try testing.expectEqualStrings("[f]", try shape(a, dl.commands));
    try testing.expectEqualStrings("ff", try shape(a, (try firstGroup(dl.commands)).mask.?.commands));
    // A chain of different groups stops at the nesting limit.
    var objects: std.ArrayList([]const u8) = .empty;
    for (0..20) |i| {
        try objects.append(a, try form(a, try std.fmt.allocPrint(a, "/Resources << /ExtGState << /G << /SMask << /S /Alpha /G {d} 0 R >> >> >> >>", .{6 + i}), "/G gs 0 0 1 1 re f"));
    }
    const deep = try render(a, "/G gs 0 0 1 1 re f", res, objects.items, .{});
    try testing.expect(deep.omissions.too_deep);
}

test "a repeated gs runs the mask's group once; another matrix runs it again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const objects: []const []const u8 = &.{try maskForm(a, "0 0 5 5 re f")};
    const dl = try render(a, "/G gs 0 0 1 1 re f /N gs /G gs 0 0 1 1 re f 2 0 0 2 0 0 cm /G gs 0 0 1 1 re f", masked, objects, .{});
    var seen: [3]*const display.SoftMask = undefined;
    var n: usize = 0;
    for (dl.commands) |c| if (c == .begin_group) {
        seen[n] = c.begin_group.mask.?;
        n += 1;
    };
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqual(seen[0], seen[1]);
    try testing.expect(seen[0] != seen[2]);
}

test "hidden content and text extraction have no groups to match" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resources = "/ExtGState << /H << /ca 0.5 >> >> /XObject << /F 5 0 R >>";
    const f = try form(a, "/Group << /S /Transparency >>", two);
    const text_only = try render(a, "/H gs /F Do", resources, &.{f}, .{ .graphics = false });
    try testing.expectEqual(@as(usize, 0), text_only.commands.len);
}

test "groups count against the page's command limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const objects: []const []const u8 = &.{try maskForm(a, "0 0 5 5 re f")};
    const many: [50][]const u8 = @splat("0 0 1 1 re f ");
    const content = try std.mem.concat(a, u8, &.{ "/G gs ", try std.mem.concat(a, u8, &many) });
    try testing.expectError(error.LimitExceeded, render(a, content, masked, objects, .{ .max_commands = 100 }));
    _ = try render(a, content, masked, objects, .{ .max_commands = 200 });
}

test "a hidden group leaves nothing, not even half a wrapper" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resources = "/ExtGState << /H << /ca 0.5 >> >> /XObject << /F 5 0 R >> /Properties << /O 6 0 R >>";
    const bytes = try it.page(a, "/H gs /OC /O BDC /F Do EMC 0 0 1 1 re f", resources, &.{ try form(a, "/Group << /S /Transparency >>", two), "<< /Type /OCG /Name (x) >>" }, "");
    // The layer is off: the catalog is rewritten, which moves the objects, and
    // the file is repaired on reading.
    const off = try std.mem.replaceOwned(u8, a, bytes, "/Pages 2 0 R >>", "/Pages 2 0 R /OCProperties << /OCGs [6 0 R] /D << /OFF [6 0 R] >> >> >>");
    var doc = try pdf.Document.open(testing.allocator, off, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    try testing.expectEqualStrings("f", try shape(a, dl.commands));
    try expectBalanced(dl.commands);
}

test "a transfer function is held to the range of a mask" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // From -1 at 0 to 2 at 1, with no Range to clip it.
    const dl = try render(a, "/G gs 0 0 9 9 re f", "/ExtGState << /G << /SMask << /S /Alpha /G 5 0 R /TR 6 0 R >> >> >>", &.{
        try form(a, "/Group << /S /Transparency >>", "0 0 9 9 re f"),
        "<< /FunctionType 2 /Domain [0 1] /C0 [-1] /C1 [2] /N 1 >>",
    }, .{});
    const table = (try firstGroup(dl.commands)).mask.?.transfer.?;
    try testing.expectEqual(@as(f32, 0), table[0]);
    try testing.expectEqual(@as(f32, 1), table[255]);
}

test "a wrapper that is taken away again does not count against the limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "/F Do /F Do /F Do /F Do /F Do /F Do /F Do /F Do";
    const resources = "/XObject << /F 5 0 R >>";
    const objects = &.{try form(a, "/Group << /S /Transparency >>", "0 0 9 9 re f")};
    const dl = try render(a, content, resources, objects, .{});
    try testing.expectEqualStrings("ffffffff", try shape(a, dl.commands));
    // One to spare for the wrapper while it is there.
    _ = try render(a, content, resources, objects, .{ .max_commands = dl.commands.len + 1 });
}
