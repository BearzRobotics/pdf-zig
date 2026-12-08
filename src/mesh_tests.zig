// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Shadings of type 1 and 4 to 7 (ISO 32000-1 8.7.4.5; decision 0021).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const display = pdf.display;
const mesh = @import("mesh.zig");
const it = @import("interp_tests.zig");

const Rendered = struct {
    commands: []const display.Command,
    omissions: display.Omissions,

    /// The triangles of every `sh`, in order.
    fn triangles(self: Rendered, a: Allocator) ![]const display.Triangle {
        var out: std.ArrayList(display.Triangle) = .empty;
        for (self.commands) |c| if (c == .shading) try out.appendSlice(a, c.shading.shading.triangles);
        return out.items;
    }
};

/// Renders `content` with `shading` as object 5, named `S`, and `extra` after
/// it. Everything returned lives in `a`.
fn render(a: Allocator, content: []const u8, shading: []const u8, extra: []const []const u8, options: pdf.interp.Options) !Rendered {
    var objects: std.ArrayList([]const u8) = .empty;
    try objects.append(a, shading);
    try objects.appendSlice(a, extra);
    const bytes = try it.page(a, content, "/Shading << /S 5 0 R >> /Pattern << /P << /PatternType 2 /Shading 5 0 R >> >>", objects.items, "");
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    var rend = pdf.Renderer.init(doc, options);
    const list = try pdf.pages.PageList.build(doc);
    const dl = try rend.render(a, pdf.pages.page(doc, list, 0).?);
    return .{ .commands = dl.commands, .omissions = dl.omissions };
}

/// A mesh shading object with its data in hexadecimal.
fn stream(a: Allocator, entries: []const u8, data: []const u8) ![]const u8 {
    var hex: std.ArrayList(u8) = .empty;
    for (data) |b| try hex.print(a, "{x:0>2}", .{b});
    return std.fmt.allocPrint(a, "<< {s} /Filter /ASCIIHexDecode /Length {d} >>\nstream\n{s}\nendstream", .{ entries, hex.items.len, hex.items });
}

/// Bytes 0 to 255 of a coordinate stand for -100 to 155, of a colour for 0 to 1.
const gray4 = "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [-100 155 -100 155 0 1]";

fn vertex(out: *std.ArrayList(u8), a: Allocator, flag: ?u8, x: i32, y: i32, comps: []const u8) !void {
    if (flag) |f| try out.append(a, f);
    try out.append(a, @intCast(x + 100));
    try out.append(a, @intCast(y + 100));
    try out.appendSlice(a, comps);
}

fn expectCorners(t: display.Triangle, want: [3][2]f64) !void {
    for (t, want) |v, w| {
        try testing.expectApproxEqAbs(w[0], v.p.x, 1e-9);
        try testing.expectApproxEqAbs(w[1], v.p.y, 1e-9);
    }
}

test "type 4: the edge flags say which side a vertex continues from" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: std.ArrayList(u8) = .empty;
    // a, b, c start; d continues side bc; e then continues side ac of (b, c, d).
    try vertex(&d, a, 0, 10, 10, &.{128});
    try vertex(&d, a, 2, 20, 10, &.{128}); // the flags of the second and third are ignored
    try vertex(&d, a, 1, 10, 20, &.{128});
    try vertex(&d, a, 1, 20, 20, &.{128});
    try vertex(&d, a, 2, 30, 30, &.{128});
    // A vertex that is cut short is not used.
    try d.appendSlice(a, &.{ 1, 140 });
    const r = try render(a, "/S sh", try stream(a, gray4, d.items), &.{}, .{});
    const t = try r.triangles(a);
    try testing.expectEqual(@as(usize, 3), t.len);
    try expectCorners(t[0], .{ .{ 10, 10 }, .{ 20, 10 }, .{ 10, 20 } });
    try expectCorners(t[1], .{ .{ 20, 10 }, .{ 10, 20 }, .{ 20, 20 } });
    try expectCorners(t[2], .{ .{ 20, 10 }, .{ 20, 20 }, .{ 30, 30 } });
    try testing.expectApproxEqAbs(@as(f32, 128.0 / 255.0), t[0][0].color.r, 1e-6);
    try testing.expect(!r.omissions.shading);
}

test "colours of a function are looked up after interpolating t" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: std.ArrayList(u8) = .empty;
    // t runs with x, from 0 at x = 0 to 1 at x = 100.
    try vertex(&d, a, 0, 0, 0, &.{0});
    try vertex(&d, a, 0, 100, 0, &.{255});
    try vertex(&d, a, 0, 0, 100, &.{0});
    const r = try render(a, "/S sh", try stream(a, gray4 ++ " /Function << /FunctionType 2 /Domain [0 1] /N 2 /C0 [0] /C1 [1] >>", d.items), &.{}, .{});
    const t = try r.triangles(a);
    try testing.expect(t.len > 16);
    for (t) |tri| {
        for (tri) |v| {
            const want = (v.p.x / 100) * (v.p.x / 100);
            try testing.expectApproxEqAbs(want, @as(f64, v.color.r), 1e-5);
        }
        // Fine enough that linear colour is close in the middle of each side.
        for (0..3) |i| {
            const p = tri[i];
            const q = tri[(i + 1) % 3];
            const x = (p.p.x + q.p.x) / 2;
            try testing.expectApproxEqAbs((x / 100) * (x / 100), (@as(f64, p.color.r) + q.color.r) / 2, 0.01);
        }
    }
    // Without a function, gray is linear and nothing is split.
    const plain = try render(a, "/S sh", try stream(a, gray4, d.items), &.{}, .{});
    try testing.expectEqual(@as(usize, 1), (try plain.triangles(a)).len);
}

test "type 5: triangles between the rows of a lattice" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = "/ShadingType 5 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /Decode [-100 155 -100 155 0 1] /VerticesPerRow 3";
    var d: std.ArrayList(u8) = .empty;
    for (0..3) |row| for (0..3) |col| try vertex(&d, a, null, @intCast(col * 10), @intCast(row * 10), &.{100});
    const r = try render(a, "/S sh", try stream(a, entries, d.items), &.{}, .{});
    const t = try r.triangles(a);
    try testing.expectEqual(@as(usize, 8), t.len);
    try expectCorners(t[0], .{ .{ 0, 0 }, .{ 10, 0 }, .{ 0, 10 } });
    try expectCorners(t[1], .{ .{ 10, 0 }, .{ 10, 10 }, .{ 0, 10 } });
    try expectCorners(t[7], .{ .{ 20, 10 }, .{ 20, 20 }, .{ 10, 20 } });
}

const coons_entries = "/ShadingType 6 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [-100 155 -100 155 0 1]";

/// The square of side 90 at the origin, its points in the order of table 85.
const square = [12][2]i32{
    .{ 0, 0 },   .{ 0, 30 },  .{ 0, 60 },  .{ 0, 90 }, .{ 30, 90 }, .{ 60, 90 },
    .{ 90, 90 }, .{ 90, 60 }, .{ 90, 30 }, .{ 90, 0 }, .{ 60, 0 },  .{ 30, 0 },
};

fn patchData(a: Allocator, d: *std.ArrayList(u8), flag: u8, points: []const [2]i32, colors: []const u8) !void {
    try d.append(a, flag);
    for (points) |p| try d.appendSlice(a, &.{ @intCast(p[0] + 100), @intCast(p[1] + 100) });
    try d.appendSlice(a, colors);
}

/// Every vertex in the rectangle has the bilinear mix of the colours at its
/// corners, given as (x0,y0), (x0,y1), (x1,y1), (x1,y0). Returns how many.
fn expectPatch(t: []const display.Triangle, rect: [4]f64, c: [4]u8) !usize {
    var n: usize = 0;
    for (t) |tri| {
        var inside = true;
        for (tri) |v| inside = inside and v.p.x > rect[0] - 0.01 and v.p.x < rect[2] + 0.01 and v.p.y > rect[1] - 0.01 and v.p.y < rect[3] + 0.01;
        if (!inside) continue;
        n += 1;
        for (tri) |v| {
            const u = (v.p.x - rect[0]) / (rect[2] - rect[0]);
            const w = (v.p.y - rect[1]) / (rect[3] - rect[1]);
            var k: [4]f64 = undefined;
            for (&k, c) |*x, b| x.* = @as(f64, @floatFromInt(b)) / 255;
            const want = (1 - u) * ((1 - w) * k[0] + w * k[1]) + u * ((1 - w) * k[3] + w * k[2]);
            try testing.expectApproxEqAbs(want, @as(f64, v.color.r), 1e-5);
        }
    }
    return n;
}

test "type 6: corner colours, and the side each edge flag continues from" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first: [4]u8 = .{ 0, 51, 153, 255 };
    // For each flag: the 8 further points of a second square beside the
    // shared side, and where its corners then lie.
    const Case = struct { flag: u8, points: [8][2]i32, rect: [4]f64, corners: [4]u8 };
    const cases = [_]Case{
        // f = 1: shared side from corner 2 to corner 3 (the top).
        .{
            .flag = 1,
            .points = .{ .{ 90, 120 }, .{ 90, 150 }, .{ 90, 155 }, .{ 60, 155 }, .{ 30, 155 }, .{ 0, 155 }, .{ 0, 133 }, .{ 0, 112 } },
            .rect = .{ 0, 90, 90, 155 },
            // (0,90) is the old c2, (90,90) the old c3; then the two new ones.
            .corners = .{ 51, 20, 10, 153 },
        },
        // f = 2: from corner 3 to corner 4 (the right).
        .{
            .flag = 2,
            .points = .{ .{ 112, 0 }, .{ 133, 0 }, .{ 155, 0 }, .{ 155, 30 }, .{ 155, 60 }, .{ 155, 90 }, .{ 133, 90 }, .{ 112, 90 } },
            .rect = .{ 90, 0, 155, 90 },
            // (90,0) old c4, (90,90) old c3, (155,90) new c4, (155,0) new c3.
            .corners = .{ 255, 153, 20, 10 },
        },
        // f = 3: from corner 4 to corner 1 (the bottom).
        .{
            .flag = 3,
            .points = .{ .{ 0, -30 }, .{ 0, -60 }, .{ 0, -90 }, .{ 30, -90 }, .{ 60, -90 }, .{ 90, -90 }, .{ 90, -60 }, .{ 90, -30 } },
            .rect = .{ 0, -90, 90, 0 },
            // (0,-90) new c3, (0,0) old c1, (90,0) old c4, (90,-90) new c4.
            .corners = .{ 10, 0, 255, 20 },
        },
    };
    for (cases) |case| {
        var d: std.ArrayList(u8) = .empty;
        try patchData(a, &d, 0, &square, &first);
        try patchData(a, &d, case.flag, &case.points, &.{ 10, 20 });
        const r = try render(a, "/S sh", try stream(a, coons_entries, d.items), &.{}, .{});
        const t = try r.triangles(a);
        const old = try expectPatch(t, .{ 0, 0, 90, 90 }, first);
        // The second patch's sides are not evenly spaced for f = 1 and 2, so
        // its colours are not linear in x and y: count it, check it exactly
        // only where they are.
        if (case.flag == 3) {
            try testing.expectEqual(t.len, old + try expectPatch(t, case.rect, case.corners));
        } else {
            try testing.expect(t.len > old);
            for (t[old..]) |tri| for (tri) |v| {
                try testing.expect(v.p.x >= case.rect[0] - 0.01 and v.p.y >= case.rect[1] - 0.01);
                for ([_]usize{ 0, 1, 2, 3 }) |corner| {
                    const x = if (corner < 2) case.rect[0] else case.rect[2];
                    const y = if (corner == 1 or corner == 2) case.rect[3] else case.rect[1];
                    if (std.math.hypot(v.p.x - x, v.p.y - y) < 0.01) {
                        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(case.corners[corner])) / 255, v.color.r, 1e-5);
                    }
                }
            };
        }
    }
}

test "type 7: the inner points move the inside of the patch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const colors: [4]u8 = .{ 0, 51, 153, 255 };
    const entries = "/ShadingType 7 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [-100 155 -100 155 0 1]";
    // In the order p11, p12, p22, p21 (table 86): evenly spaced, a plain square.
    var even: std.ArrayList(u8) = .empty;
    try patchData(a, &even, 0, &(square ++ [4][2]i32{ .{ 30, 30 }, .{ 30, 60 }, .{ 60, 60 }, .{ 60, 30 } }), &colors);
    const r = try render(a, "/S sh", try stream(a, entries, even.items), &.{}, .{});
    const t = try r.triangles(a);
    try testing.expectEqual(t.len, try expectPatch(t, .{ 0, 0, 90, 90 }, colors));
    // p11 pushed down and left: the inside moves, the sides stay.
    var bent: std.ArrayList(u8) = .empty;
    try patchData(a, &bent, 0, &(square ++ [4][2]i32{ .{ 5, 5 }, .{ 30, 60 }, .{ 60, 60 }, .{ 60, 30 } }), &colors);
    const b = try render(a, "/S sh", try stream(a, entries, bent.items), &.{}, .{});
    var moved = false;
    for (try b.triangles(a)) |tri| for (tri) |v| {
        try testing.expect(v.p.x > -0.01 and v.p.x < 90.01 and v.p.y > -0.01 and v.p.y < 90.01);
        // With u = v = 1/2 the plain square has a vertex at (45, 45).
        if (std.math.hypot(v.p.x - 45, v.p.y - 45) < 0.01) moved = true;
    };
    try testing.expect(!moved);
}

test "type 1: the function colours the domain, and the matrix places it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The function leaves x, y and 0: red follows x, green follows y.
    const shading = "<< /ShadingType 1 /ColorSpace /DeviceRGB /Domain [0 1 0 1] /Matrix [100 0 0 50 10 20] /Function 6 0 R /Background [0 0 1] >>";
    const func = "<< /FunctionType 4 /Domain [0 1 0 1] /Range [0 1 0 1 0 1] /Length 5 >>\nstream\n{ 0 }\nendstream";
    const r = try render(a, "/S sh", shading, &.{func}, .{});
    const t = try r.triangles(a);
    try testing.expect(t.len >= 2 * 32 * 32);
    for (t) |tri| for (tri) |v| {
        try testing.expectApproxEqAbs((v.p.x - 10) / 100, @as(f64, v.color.r), 1e-5);
        try testing.expectApproxEqAbs((v.p.y - 20) / 50, @as(f64, v.color.g), 1e-5);
    };
    try testing.expectEqual(@as(f32, 1), r.commands[0].shading.shading.background.?.b);
}

test "an Indexed space is looked up at the corners, then interpolated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Index 0 is black, 1 red, 2 white.
    const entries = "/ShadingType 4 /ColorSpace [/Indexed /DeviceRGB 2 <000000 FF0000 FFFFFF>] /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [-100 155 -100 155 0 255]";
    var d: std.ArrayList(u8) = .empty;
    try vertex(&d, a, 0, 0, 0, &.{0});
    try vertex(&d, a, 0, 10, 0, &.{2});
    try vertex(&d, a, 0, 0, 10, &.{0});
    const t = try (try render(a, "/S sh", try stream(a, entries, d.items), &.{}, .{})).triangles(a);
    // Black to white is one linear triangle; through index 1 it would be red.
    try testing.expectEqual(@as(usize, 1), t.len);
    try testing.expectEqual(@as(f32, 1), t[0][1].color.g);
}

test "a mesh is also a pattern's paint" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: std.ArrayList(u8) = .empty;
    try vertex(&d, a, 0, 0, 0, &.{9});
    try vertex(&d, a, 0, 10, 0, &.{9});
    try vertex(&d, a, 0, 0, 10, &.{9});
    const r = try render(a, "/Pattern cs /P scn 0 0 5 5 re f", try stream(a, gray4, d.items), &.{}, .{});
    for (r.commands) |c| if (c == .fill) {
        try testing.expectEqual(display.ShadingKind.mesh, c.fill.paint.shading.shading.kind);
        try testing.expectEqual(@as(usize, 1), c.fill.paint.shading.shading.triangles.len);
        return;
    };
    return error.NoFill;
}

test "shadings that cannot be read are left out and said to be" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: std.ArrayList(u8) = .empty;
    try vertex(&d, a, 0, 0, 0, &.{9});
    try vertex(&d, a, 0, 10, 0, &.{9});
    try vertex(&d, a, 0, 0, 10, &.{9});
    const base = "/ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [-100 155 -100 155 0 1]";
    const bad = [_][]const u8{
        try stream(a, "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 7 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [0 1 0 1 0 1]", d.items),
        try stream(a, "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 3 /BitsPerFlag 8 /Decode [0 1 0 1 0 1]", d.items),
        try stream(a, "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 3 /Decode [0 1 0 1 0 1]", d.items),
        try stream(a, "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [0 1 0 1]", d.items),
        try stream(a, "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [0 1 0 /x 0 1]", d.items),
        try stream(a, "/ShadingType 5 " ++ base ++ " /VerticesPerRow 1", d.items),
        try stream(a, "/ShadingType 5 " ++ base ++ " /VerticesPerRow 1000000000", d.items),
        try stream(a, "/ShadingType 4 " ++ base, d.items[0..7]),
        try stream(a, "/ShadingType 6 " ++ base, d.items),
        try stream(a, "/ShadingType 4 " ++ base ++ " /Function << /FunctionType 99 >>", d.items),
        "<< /ShadingType 4 " ++ base ++ " >>",
        "<< /ShadingType 1 /ColorSpace /DeviceRGB >>",
        "<< /ShadingType 1 /ColorSpace /DeviceGray /Domain [1 0 0 1] /Function << /FunctionType 2 /Domain [0 1] /N 1 >> >>",
    };
    for (bad) |shading| {
        const r = try render(a, "/S sh", shading, &.{}, .{});
        try testing.expectEqual(@as(usize, 0), (try r.triangles(a)).len);
        try testing.expect(r.omissions.shading or r.omissions.bad_function);
        try testing.expect(r.omissions.contentMissing());
    }
}

test "the page's budget coarsens a shading, then leaves it out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: std.ArrayList(u8) = .empty;
    try patchData(a, &d, 0, &square, &.{ 0, 255, 0, 255 });
    const shading = try stream(a, coons_entries, d.items);
    // At full detail a patch is 128 triangles or more; at the coarsest, 2.
    const full = try render(a, "/S sh", shading, &.{}, .{});
    try testing.expect((try full.triangles(a)).len >= 128);
    const coarse = try render(a, "/S sh", shading, &.{}, .{ .max_triangles = 40 });
    const t = try coarse.triangles(a);
    try testing.expect(t.len > 0 and t.len <= 40);
    try testing.expect(!coarse.omissions.shading);
    const none = try render(a, "/S sh", shading, &.{}, .{ .max_triangles = 1 });
    try testing.expectEqual(@as(usize, 0), (try none.triangles(a)).len);
    try testing.expect(none.omissions.shading);
    // Painting it again and again stays within the page's budget.
    const many: [200][]const u8 = @splat("/S sh ");
    const r = try render(a, try std.mem.concat(a, u8, &many), shading, &.{}, .{ .max_triangles = 1000 });
    try testing.expect((try r.triangles(a)).len <= 1000);
    try testing.expect(r.omissions.shading);
}

test "damaged mesh data of every type" {
    var rng = std.Random.DefaultPrng.init(2100);
    const random = rng.random();
    var data: [200]u8 = undefined;
    for (0..2000) |round| {
        random.bytes(&data);
        var budget: mesh.Budget = .{ .triangles = 3000, .work = 15000 };
        const made = mesh.fromStream(testing.allocator, .{ .space = .rgb }, .{
            .type = 4 + @as(u8, @intCast(round % 4)),
            .data = data[0..random.uintLessThan(usize, data.len + 1)],
            .bits_per_coordinate = ([_]u8{ 1, 8, 12, 24, 32 })[random.uintLessThan(usize, 5)],
            .bits_per_component = ([_]u8{ 1, 8, 12, 16 })[random.uintLessThan(usize, 4)],
            .bits_per_flag = ([_]u8{ 2, 4, 8 })[random.uintLessThan(usize, 3)],
            .decode = &.{ -1e300, 1e300, 0, 1, 0, 1, 0, 1, 0, 1 },
            .vertices_per_row = random.uintLessThan(usize, 6),
        }, &budget);
        if (made) |t| {
            testing.allocator.free(t);
        } else |err| try testing.expect(err == error.Bad or err == error.TooBig);
    }
}

fn buildAll(a: Allocator) !void {
    // Two patches, the second joined to the first.
    const data = [_]u8{0} ++ [_]u8{ 10, 10, 10, 40, 10, 70, 10, 90, 40, 90, 70, 90, 90, 90, 90, 70, 90, 40, 90, 10, 70, 10, 40, 10 } ++ [_]u8{ 0, 80, 160, 255 } ++
        [_]u8{ 1, 90, 90, 90, 90, 90, 90, 90, 90, 90, 90, 90, 90, 90, 90, 90, 90, 1, 2 };
    var budget: mesh.Budget = .{ .triangles = 100_000, .work = 500_000 };
    const one = try mesh.fromStream(a, .{ .space = .gray }, .{ .type = 6, .data = &data, .bits_per_coordinate = 8, .bits_per_component = 8, .bits_per_flag = 8, .decode = &.{ 0, 255, 0, 255, 0, 1 } }, &budget);
    a.free(one);
    const grid = [_]u8{ 0, 0, 1, 9, 0, 2, 0, 9, 3, 9, 9, 9, 4, 4, 4 } ++ [_]u8{ 5, 5, 5 };
    const two = try mesh.fromStream(a, .{ .space = .gray }, .{ .type = 5, .data = &grid, .bits_per_coordinate = 8, .bits_per_component = 8, .bits_per_flag = 0, .decode = &.{ 0, 255, 0, 255, 0, 1 }, .vertices_per_row = 3 }, &budget);
    a.free(two);
}

test "every allocation may fail" {
    try testing.checkAllAllocationFailures(testing.allocator, buildAll, .{});
}

test "a mesh's data counts as content each time it is painted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One triangle, and padding that is read to no effect.
    var d: std.ArrayList(u8) = .empty;
    try vertex(&d, a, 0, 0, 0, &.{9});
    try vertex(&d, a, 0, 10, 0, &.{9});
    try vertex(&d, a, 0, 0, 10, &.{9});
    try d.appendNTimes(a, 3, 400);
    const shading = try stream(a, gray4, d.items);
    _ = try render(a, "/S sh", shading, &.{}, .{ .max_content_bytes = 1000 });
    try testing.expectError(error.LimitExceeded, render(a, "/S sh /S sh /S sh", shading, &.{}, .{ .max_content_bytes = 1000 }));
}

test "what the guards of a mesh refuse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: std.ArrayList(u8) = .empty;
    try vertex(&d, a, 0, 0, 0, &.{9});
    try vertex(&d, a, 0, 10, 0, &.{9});
    try vertex(&d, a, 0, 0, 10, &.{9});
    // A colour range that is not a number, and a pattern's colour space.
    for ([_][]const u8{
        "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [0 1 0 1 0 /x]",
        "/ShadingType 4 /ColorSpace [/Pattern /DeviceGray] /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [0 1 0 1 0 1]",
    }) |entries| {
        const r = try render(a, "/S sh", try stream(a, entries, d.items), &.{}, .{});
        try testing.expectEqual(@as(usize, 0), (try r.triangles(a)).len);
        try testing.expect(r.omissions.shading);
    }
    // There is no edge flag 3 in a triangle mesh: the mesh ends there.
    try vertex(&d, a, 3, 20, 20, &.{9});
    try vertex(&d, a, 1, 30, 30, &.{9});
    const r = try render(a, "/S sh", try stream(a, gray4, d.items), &.{}, .{});
    try testing.expectEqual(@as(usize, 1), (try r.triangles(a)).len);
}

test "each vertex starts on a byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A 2 bit flag, two coordinates and a colour: 26 bits, padded to 4 bytes.
    const entries = "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 2 /Decode [0 255 0 255 0 1]";
    var d: std.ArrayList(u8) = .empty;
    for ([_][2]u8{ .{ 10, 20 }, .{ 60, 20 }, .{ 10, 90 } }) |p| {
        var bytes: [4]u8 = undefined;
        // Ones in the padding, which is to be ignored.
        std.mem.writeInt(u32, &bytes, (@as(u32, p[0]) << 22) | (@as(u32, p[1]) << 14) | (@as(u32, 51) << 6) | 0x3F, .big);
        try d.appendSlice(a, &bytes);
    }
    const t = try (try render(a, "/S sh", try stream(a, entries, d.items), &.{}, .{})).triangles(a);
    try testing.expectEqual(@as(usize, 1), t.len);
    try expectCorners(t[0], .{ .{ 10, 20 }, .{ 60, 20 }, .{ 10, 90 } });
    for (t[0]) |v| try testing.expectApproxEqAbs(@as(f32, 0.2), v.color.r, 1e-6);
}

test "colours that do not convert linearly are split" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = "/ShadingType 4 /ColorSpace /DeviceCMYK /BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [-100 155 -100 155 0 1 0 1 0 1 0 1]";
    var d: std.ArrayList(u8) = .empty;
    try vertex(&d, a, 0, 0, 0, &.{ 0, 0, 0, 0 });
    try vertex(&d, a, 0, 100, 0, &.{ 255, 255, 0, 255 });
    try vertex(&d, a, 0, 0, 100, &.{ 0, 0, 0, 0 });
    const t = try (try render(a, "/S sh", try stream(a, entries, d.items), &.{}, .{})).triangles(a);
    try testing.expect(t.len > 1);
    // The inks run with x, and every corner has their colour.
    const space: pdf.color.Space = .cmyk;
    for (t) |tri| for (tri) |v| {
        const k = v.p.x / 100;
        const want = space.toRgb(&.{ k, k, 0, k });
        try testing.expectApproxEqAbs(want.r, v.color.r, 1e-5);
        try testing.expectApproxEqAbs(want.b, v.color.b, 1e-5);
    };
}

test "a function that rises and falls between the corners is found" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // White for t from 0.2 to 0.3, else black: the ends and the middle agree.
    const flat = "<< /FunctionType 2 /Domain [0 1] /N 1 /C0 [{d}] /C1 [{d}] >>";
    const function = try std.fmt.allocPrint(a, " /Function << /FunctionType 3 /Domain [0 1] /Bounds [0.2 0.3] /Encode [0 1 0 1 0 1] /Functions [{s} {s} {s}] >>", .{
        try std.fmt.allocPrint(a, flat, .{ 0, 0 }),
        try std.fmt.allocPrint(a, flat, .{ 1, 1 }),
        try std.fmt.allocPrint(a, flat, .{ 0, 0 }),
    });
    var d: std.ArrayList(u8) = .empty;
    try vertex(&d, a, 0, 0, 0, &.{0});
    try vertex(&d, a, 0, 100, 0, &.{255});
    try vertex(&d, a, 0, 0, 100, &.{0});
    const t = try (try render(a, "/S sh", try stream(a, try std.mem.concat(a, u8, &.{ gray4, function }), d.items), &.{}, .{})).triangles(a);
    var white = false;
    for (t) |tri| for (tri) |v| {
        if (v.color.r == 1) white = true;
    };
    try testing.expect(white);
}

test "work is bounded apart from the triangles returned" {
    const data = [_]u8{ 0, 0, 0, 9, 0, 10, 0, 9, 0, 0, 10, 9 };
    const m: mesh.Mesh = .{ .type = 4, .data = &data, .bits_per_coordinate = 8, .bits_per_component = 8, .bits_per_flag = 8, .decode = &.{ 0, 255, 0, 255, 0, 1 } };
    var none: mesh.Budget = .{ .triangles = 100, .work = 0 };
    try testing.expectError(error.TooBig, mesh.fromStream(testing.allocator, .{ .space = .gray }, m, &none));
    var some: mesh.Budget = .{ .triangles = 100, .work = 1 };
    testing.allocator.free(try mesh.fromStream(testing.allocator, .{ .space = .gray }, m, &some));
    try testing.expectEqual(@as(usize, 0), some.work);
}

test "points that are not finite make no triangle" {
    const data = [_]u8{ 0, 255, 0, 9, 0, 10, 0, 9, 0, 0, 10, 9 };
    // The range of x is wider than the largest number.
    const m: mesh.Mesh = .{ .type = 4, .data = &data, .bits_per_coordinate = 8, .bits_per_component = 8, .bits_per_flag = 8, .decode = &.{ -1.7e308, 1.7e308, 0, 255, 0, 1 } };
    var budget: mesh.Budget = .{ .triangles = 100, .work = 500 };
    try testing.expectError(error.Bad, mesh.fromStream(testing.allocator, .{ .space = .gray }, m, &budget));
}
