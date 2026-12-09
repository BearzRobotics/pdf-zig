// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Layers: the list, the order, radio-button groups, visibility expressions,
//! usage rules and the session's own choices (decision 0024, step C).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const layers = pdf.layers;
const it = @import("interp_tests.zig");

/// Groups 5, 6 and 7 ("A", "B", "C"), and 8 for a membership or expression.
const content = "/OC /A BDC 0 0 1 1 re f EMC /OC /B BDC 0 0 2 2 re f EMC /OC /C BDC 0 0 3 3 re f EMC /OC /M BDC 0 0 4 4 re f EMC";
const resources = "/Properties << /A 5 0 R /B 6 0 R /C 7 0 R /M 8 0 R >>";

fn file(a: Allocator, config: []const u8, groups: [3][]const u8, member: []const u8) ![]u8 {
    const catalog = try std.fmt.allocPrint(a, " /OCProperties << /OCGs [5 0 R 6 0 R 7 0 R] /D << {s} >> >>", .{config});
    return it.pageIn(a, catalog, content, resources, &.{ groups[0], groups[1], groups[2], member }, "");
}

const plain = [3][]const u8{
    "<< /Type /OCG /Name (A) >>",
    "<< /Type /OCG /Name (B) >>",
    "<< /Type /OCG /Name (C) >>",
};
const everything = "<< /Type /OCMD /OCGs [5 0 R 6 0 R 7 0 R] /P /AnyOn >>";

/// Sizes (right edges) of the rectangles drawn, as a bit set: 1 for the first, 2, 4, 8.
fn drawn(r: *pdf.Renderer, doc: *pdf.Document) !u8 {
    const pl = try pdf.pages.PageList.build(doc);
    var list = try r.render(testing.allocator, pdf.pages.page(doc, pl, 0).?);
    defer list.deinit();
    var bits: u8 = 0;
    for (list.commands) |c| if (c == .fill) {
        const f = c.fill;
        var max: f64 = 0;
        for (f.path) |seg| switch (seg) {
            .line => |p| max = @max(max, p.x),
            else => {},
        };
        bits |= @as(u8, 1) << @intCast(@as(u32, @intFromFloat(max)) - 1);
    };
    return bits;
}

fn open(bytes: []const u8) !pdf.Document {
    return pdf.Document.open(testing.allocator, bytes, .{});
}

test "the list: names, intent, state, lock, usage, order and radio groups" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try file(a, "/OFF [6 0 R] /Locked [7 0 R] /RBGroups [[5 0 R 6 0 R] [7 0 R]] " ++
        "/Order [5 0 R [6 0 R] (Set) [(Inner) 7 0 R] [8 0 R]]", .{
        "<< /Type /OCG /Name (A) /Intent [/View /Design] >>",
        "<< /Type /OCG /Name <FEFF00DF> /Intent /Design /Usage << /View << /ViewState /OFF >> /Print << /PrintState /ON >> >> >>",
        "<< /Type /OCG /Name (C) /Usage << /Export << /ExportState /OFF >> >> >>",
    }, everything);
    var doc = try open(bytes);
    defer doc.deinit();
    const l = try layers.list(a, &doc);
    try testing.expectEqual(@as(usize, 3), l.layers.len);
    try testing.expectEqualStrings("A", l.layers[0].name);
    try testing.expectEqual(layers.Intent.all, l.layers[0].intent);
    try testing.expect(l.layers[0].on and !l.layers[0].locked);
    try testing.expectEqualStrings("\u{DF}", l.layers[1].name);
    try testing.expectEqual(layers.Intent.design, l.layers[1].intent);
    try testing.expect(!l.layers[1].on);
    try testing.expectEqual(layers.Usage{ .view = false, .print = true }, l.layers[1].usage);
    try testing.expect(l.layers[2].locked);
    try testing.expectEqual(@as(?bool, false), l.layers[2].usage.export_);
    try testing.expectEqual(@as(usize, 2), l.radio_groups.len);
    try testing.expectEqualSlices(u32, &.{ 5, 6 }, l.radio_groups[0]);
    // A, with B below it; a labelled set with C; a set of the member.
    try testing.expectEqual(@as(usize, 4), l.order.len);
    try testing.expectEqual(@as(?u32, 5), l.order[0].layer);
    try testing.expectEqual(@as(?u32, 6), l.order[0].children[0].layer);
    try testing.expectEqualStrings("Set", l.order[1].label.?);
    try testing.expectEqualStrings("Inner", l.order[2].label.?);
    try testing.expectEqual(@as(?u32, 7), l.order[2].children[0].layer);
    try testing.expectEqual(@as(?u32, 8), l.order[3].children[0].layer);
}

test "no layers: nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try it.pageIn(a, "", "", "", &.{}, "");
    var doc = try open(bytes);
    defer doc.deinit();
    const l = try layers.list(a, &doc);
    try testing.expectEqual(layers.Layers{}, l);
}

test "the default configuration decides what is drawn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try open(try file(a, "/OFF [6 0 R]", plain, everything));
    defer doc.deinit();
    var r = pdf.Renderer.init(&doc, .{});
    defer r.deinit();
    try testing.expectEqual(@as(u8, 1 | 4 | 8), try drawn(&r, &doc));
    try testing.expect(r.layerOn(5) and !r.layerOn(6));
}

test "the session's own choices; radio groups and locks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try open(try file(a, "/BaseState /OFF /ON [5 0 R] /RBGroups [[5 0 R 6 0 R]] /Locked [7 0 R]", plain, everything));
    defer doc.deinit();
    var r = pdf.Renderer.init(&doc, .{});
    defer r.deinit();
    try testing.expectEqual(@as(u8, 1 | 8), try drawn(&r, &doc));
    // B on: A, in its radio group, goes off.
    try testing.expect(try r.setLayer(6, true));
    try testing.expectEqual(@as(u8, 2 | 8), try drawn(&r, &doc));
    // C is locked: refused, and nothing changes. 99 is no group at all.
    try testing.expect(!try r.setLayer(7, true));
    try testing.expect(!try r.setLayer(99, true));
    try testing.expectEqual(@as(u8, 2 | 8), try drawn(&r, &doc));
    try testing.expect(try r.setLayer(6, false));
    // All three are off now, so the membership that needs one on hides too.
    try testing.expectEqual(@as(u8, 0), try drawn(&r, &doc));
    // The file is as it was.
    try testing.expect(!r.layerOn(5) and !r.layerOn(6));
}

test "a locked group of a radio set stays as it is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try open(try file(a, "/RBGroups [[5 0 R 6 0 R]] /Locked [5 0 R]", plain, everything));
    defer doc.deinit();
    var r = pdf.Renderer.init(&doc, .{});
    defer r.deinit();
    try testing.expect(try r.setLayer(6, true));
    try testing.expect(r.layerOn(5));
}

test "visibility expressions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { ve: []const u8, shown: bool }{
        .{ .ve = "[/And 5 0 R 6 0 R]", .shown = false }, // B is off
        .{ .ve = "[/Or 5 0 R 6 0 R]", .shown = true },
        .{ .ve = "[/Not 6 0 R]", .shown = true },
        .{ .ve = "[/Not [/Or 5 0 R 7 0 R]]", .shown = false },
        .{ .ve = "[/And 5 0 R [/Or 6 0 R [/Not 7 0 R]]]", .shown = false },
        .{ .ve = "[/And 5 0 R [/Or 6 0 R [/Not 6 0 R]]]", .shown = true },
        .{ .ve = "[/And]", .shown = true },
        .{ .ve = "[/Or]", .shown = true },
        .{ .ve = "[/Xor 6 0 R]", .shown = true },
        .{ .ve = "[6 0 R]", .shown = true },
        .{ .ve = "[/Not]", .shown = true },
    };
    for (cases) |c| {
        // The expression takes the place of /OCGs and /P: these would hide it.
        const member = try std.fmt.allocPrint(a, "<< /Type /OCMD /OCGs [6 0 R] /P /AnyOn /VE {s} >>", .{c.ve});
        var doc = try open(try file(a, "/OFF [6 0 R]", plain, member));
        defer doc.deinit();
        var r = pdf.Renderer.init(&doc, .{});
        defer r.deinit();
        const bits = try drawn(&r, &doc);
        try testing.expectEqual(c.shown, bits & 8 != 0);
    }
}

test "an expression that is too deep, too big or circular is visible and ends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var deep: std.ArrayList(u8) = .empty;
    for (0..40) |_| try deep.appendSlice(a, "[/Not ");
    try deep.appendSlice(a, "6 0 R");
    for (0..40) |_| try deep.append(a, ']');
    var wide: std.ArrayList(u8) = .empty;
    try wide.appendSlice(a, "[/And");
    for (0..3000) |_| try wide.appendSlice(a, " 5 0 R");
    try wide.appendSlice(a, " 6 0 R]");
    for ([_][]const u8{ deep.items, wide.items, "9 0 R" }) |ve| {
        // Object 9 is an expression that contains itself.
        const member = try std.fmt.allocPrint(a, "<< /Type /OCMD /VE {s} >>", .{ve});
        const bytes = try it.pageIn(a, " /OCProperties << /OCGs [5 0 R 6 0 R 7 0 R] /D << /OFF [6 0 R] >> >>", content, resources, &.{ plain[0], plain[1], plain[2], member, "[/Not 9 0 R]" }, "");
        var doc = try open(bytes);
        defer doc.deinit();
        var r = pdf.Renderer.init(&doc, .{});
        defer r.deinit();
        const bits = try drawn(&r, &doc);
        try testing.expect(bits & 8 != 0);
    }
}

test "usage rules by event" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = "/AS [<< /Event /View /Category [/View] /OCGs [5 0 R 6 0 R] >> << /Event /Print /Category [/Print] /OCGs [5 0 R 6 0 R 7 0 R] >>] /OFF [6 0 R]";
    const groups = [3][]const u8{
        "<< /Type /OCG /Name (A) /Usage << /View << /ViewState /OFF >> /Print << /PrintState /ON >> >> >>",
        "<< /Type /OCG /Name (B) /Usage << /View << /ViewState /ON >> /Print << /PrintState /OFF >> >> >>",
        "<< /Type /OCG /Name (C) /Usage << /Print << /PrintState /OFF >> /Export << /ExportState /OFF >> >> >>",
    };
    const bytes = try file(a, config, groups, everything);
    const Case = struct { event: layers.Event, bits: u8 };
    // View: A off by its usage, B on (the rule overrides the file's /OFF), C untouched.
    // Print: A on, B off, C off. Export: no rule applies, so only /OFF counts.
    for ([_]Case{ .{ .event = .view, .bits = 2 | 4 | 8 }, .{ .event = .print, .bits = 1 | 8 }, .{ .event = .export_, .bits = 1 | 4 | 8 } }) |c| {
        var doc = try open(bytes);
        defer doc.deinit();
        var r = pdf.Renderer.init(&doc, .{ .layer_event = c.event });
        defer r.deinit();
        try testing.expectEqual(c.bits, try drawn(&r, &doc));
    }
    // The list gives the file's own state, with no rule applied.
    var plain_doc = try open(bytes);
    defer plain_doc.deinit();
    const listed = try layers.list(a, &plain_doc);
    try testing.expect(listed.layers[0].on and !listed.layers[1].on);
    // The viewer's own choice comes after the rules.
    var doc = try open(bytes);
    defer doc.deinit();
    var r = pdf.Renderer.init(&doc, .{});
    defer r.deinit();
    try testing.expect(try r.setLayer(5, true));
    try testing.expectEqual(@as(u8, 1 | 2 | 4 | 8), try drawn(&r, &doc));
}

test "one purpose saying off is enough" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = "/AS [<< /Event /View /Category [/View /Print] /OCGs [5 0 R 6 0 R] >>]";
    const groups = [3][]const u8{
        "<< /Type /OCG /Name (A) /Usage << /View << /ViewState /ON >> /Print << /PrintState /OFF >> >> >>",
        "<< /Type /OCG /Name (B) /Usage << /View << /ViewState /OFF >> /Print << /PrintState /ON >> >> >>",
        plain[2],
    };
    var doc = try open(try file(a, config, groups, everything));
    defer doc.deinit();
    var r = pdf.Renderer.init(&doc, .{});
    defer r.deinit();
    try testing.expectEqual(@as(u8, 4 | 8), try drawn(&r, &doc));
}

test "a hostile configuration is bounded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var order: std.ArrayList(u8) = .empty;
    for (0..30) |_| try order.appendSlice(a, "[5 0 R ");
    for (0..30) |_| try order.append(a, 0x5d);
    const config = try std.fmt.allocPrint(a, "/Order [{s}] /RBGroups [[5 0 R 5 0 R 1 2 (x)] 7 [] [[5 0 R]]] /Locked 3 /AS [1 << /Event /View >> << /Category 4 >>] /OFF [(x) 1 5 0 R]", .{order.items});
    var doc = try open(try file(a, config, plain, everything));
    defer doc.deinit();
    const l = try layers.list(a, &doc);
    try testing.expectEqual(@as(usize, 3), l.layers.len);
    try testing.expect(!l.layers[0].on);
    var depth: usize = 0;
    var nodes = l.order;
    while (nodes.len > 0 and nodes[0].children.len > 0) : (nodes = nodes[0].children) depth += 1;
    try testing.expect(depth <= layers.max_depth);
}

test "every allocation failing in turn" {
    var outer = std.heap.ArenaAllocator.init(testing.allocator);
    defer outer.deinit();
    const bytes = try file(outer.allocator(), "/OFF [6 0 R] /RBGroups [[5 0 R 6 0 R]] /Order [5 0 R [6 0 R]] /AS [<< /Event /View /Category [/View] /OCGs [5 0 R] >>]", plain, everything);
    var fail: usize = 0;
    while (fail < 300) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail, .resize_fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(fa.allocator());
        defer arena.deinit();
        var doc = pdf.Document.open(fa.allocator(), bytes, .{}) catch continue;
        defer doc.deinit();
        var r = pdf.Renderer.init(&doc, .{});
        defer r.deinit();
        const got = layers.list(arena.allocator(), &doc);
        const set = r.setLayer(5, true);
        if (!fa.has_induced_failure) {
            try testing.expectEqual(@as(usize, 3), (try got).layers.len);
            try testing.expect(try set);
            break;
        }
    }
}
