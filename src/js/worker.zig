// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The engine in a process of its own (decision 0026, amendment).
//!
//! `run` is the whole program of that process: an engine with the scripting
//! layer, driven over its standard input and output. It never sees the
//! document. `Client` is the caller's end. A worker that crashes, or passes the
//! time limit and is killed, costs the session and nothing else.
//!
//! **What comes back from the worker is untrusted:** a script that takes the
//! engine over writes what it likes. Every message is bounded, and a wrong one
//! ends the session. This contains crashes and hangs; it is **not** a sandbox:
//! the worker runs with the user's rights.
//!
//! A message is a tag, a 32-bit length and that many bytes. The caller sends
//! load (`L`), dispatch (`D`) and answers (`A`); the worker sends host calls
//! (`C`), each answered before it goes on, and results (`R`).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const c = std.c;
const engine = @import("engine.zig");
const sandbox = @import("sandbox.zig");
const Engine = engine.Engine;

/// Whether this system can run the worker.
pub const supported = switch (builtin.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

/// Most bytes of one message from the worker.
const max_from_worker = 6 << 20;
/// Most bytes of one host call's arguments; more is not sent.
const max_arguments = 4 << 20;
/// Most bytes of one message to the worker, which trusts its caller.
const max_to_worker = 256 << 20;
/// Beyond the engine's time limit, before the caller kills.
const grace: std.Io.Duration = .fromMilliseconds(2000);
/// Starting the process and loading the scripting layer.
const startup: std.Io.Duration = .fromMilliseconds(5000);

pub const Error = engine.Error || error{
    /// The worker could not be started, died, or sent what it should not.
    WorkerFailed,
};

const Status = enum(u8) { ok, out_of_memory, script_failed, time_limit };

pub const Client = struct {
    gpa: Allocator,
    io: std.Io,
    options: engine.Options,
    host: engine.Host,
    child: std.process.Child,
    fd: c.fd_t,
    /// The process is gone.
    dead: bool = false,
    incoming: std.ArrayList(u8) = .empty,
    /// Of the call under way.
    deadline: std.Io.Timestamp = .zero,

    /// Starts `argv`, which must end up in `run`, and loads `data` into it.
    pub fn start(gpa: Allocator, io: std.Io, argv: []const []const u8, options: engine.Options, host: engine.Host, data: []const u8) Error!*Client {
        if (!supported) return error.WorkerFailed;
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);

        var fds: [2]c.fd_t = undefined;
        // Neither end is to stay open in a program another thread starts.
        const cloexec: u32 = if (@hasDecl(c.SOCK, "CLOEXEC")) c.SOCK.CLOEXEC else 0;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM | cloexec, 0, &fds) != 0) return error.WorkerFailed;
        errdefer _ = c.close(fds[0]);
        const theirs: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        const spawned = std.process.spawn(io, .{
            .argv = argv,
            .stdin = .{ .file = theirs },
            .stdout = .{ .file = theirs },
            .stderr = .ignore,
        });
        _ = c.close(fds[1]);
        const child = spawned catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.WorkerFailed;
        self.* = .{ .gpa = gpa, .io = io, .options = options, .host = host, .child = child, .fd = fds[0] };
        errdefer {
            self.stop();
            self.incoming.deinit(gpa);
        }

        var head: [24]u8 = undefined;
        std.mem.writeInt(u64, head[0..8], options.memory_limit, .little);
        std.mem.writeInt(u64, head[8..16], options.stack_limit, .little);
        std.mem.writeInt(u64, head[16..24], @intCast(std.math.clamp(options.time_limit.nanoseconds, 0, std.math.maxInt(u64))), .little);
        // Loading makes several calls of the engine, each with the limit.
        self.deadline = self.now().addDuration(startup).addDuration(.{ .nanoseconds = options.time_limit.nanoseconds *| 3 });
        try self.call('L', &.{ &head, data });
        return self;
    }

    pub fn destroy(self: *Client) void {
        const gpa = self.gpa;
        self.stop();
        self.incoming.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn dispatch(self: *Client, name: []const u8, json: []const u8) Error!void {
        if (self.dead) return error.WorkerFailed;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(name.len), .little);
        self.deadline = self.now().addDuration(self.options.time_limit).addDuration(grace);
        try self.call('D', &.{ &len, name, json });
    }

    fn stop(self: *Client) void {
        if (self.dead) return;
        self.dead = true;
        _ = c.close(self.fd);
        // The number may soon be another file's.
        self.fd = -1;
        // Not a request: the worker may be in a loop, or taken over.
        if (self.child.id) |pid| _ = c.kill(pid, .KILL);
        _ = self.child.wait(self.io) catch self.child.kill(self.io);
    }

    /// Sends one message and serves host calls until the result. Anything that
    /// leaves the two out of step ends the worker.
    fn call(self: *Client, tag: u8, parts: []const []const u8) Error!void {
        const status = self.exchange(tag, parts) catch |err| {
            self.stop();
            return err;
        };
        // The worker's own result: it is still in step and can be used again.
        return switch (status) {
            .ok => {},
            .out_of_memory => error.OutOfMemory,
            .script_failed => error.ScriptFailed,
            .time_limit => error.TimeLimit,
        };
    }

    fn exchange(self: *Client, tag: u8, parts: []const []const u8) Error!Status {
        try self.send(tag, parts);
        while (true) {
            var header: [5]u8 = undefined;
            try self.receive(&header);
            const len = std.mem.readInt(u32, header[1..5], .little);
            if (len > max_from_worker) return error.WorkerFailed;
            try self.incoming.resize(self.gpa, len);
            const body = self.incoming.items;
            try self.receive(body);
            switch (header[0]) {
                'R' => {
                    if (body.len != 1) return error.WorkerFailed;
                    return std.enums.fromInt(Status, body[0]) orelse error.WorkerFailed;
                },
                'C' => try self.answer(body),
                else => return error.WorkerFailed,
            }
        }
    }

    fn answer(self: *Client, body: []const u8) Error!void {
        if (body.len < 4) return error.WorkerFailed;
        const name_len = std.mem.readInt(u32, body[0..4], .little);
        if (name_len > body.len - 4) return error.WorkerFailed;
        const before = self.now();
        var reply: ?[]const u8 = null;
        if (self.host.call) |f| reply = try f(self.host.ptr, body[4..][0..name_len], body[4 + name_len ..]);
        // The user answering a dialog is not the script running.
        self.deadline = self.deadline.addDuration(before.durationTo(self.now()));
        if (reply) |bytes| try self.send('A', &.{ &.{1}, bytes }) else try self.send('A', &.{&.{0}});
    }

    fn now(self: *Client) std.Io.Timestamp {
        return std.Io.Timestamp.now(self.io, .awake);
    }

    /// Waits for `events` on the socket until the deadline.
    fn ready(self: *Client, events: i16) Error!void {
        while (true) {
            const left = self.now().durationTo(self.deadline).toMilliseconds();
            if (left <= 0) return error.TimeLimit;
            var fds = [1]c.pollfd{.{ .fd = self.fd, .events = events, .revents = 0 }};
            const n = c.poll(&fds, 1, @intCast(@min(left, std.math.maxInt(c_int))));
            if (n > 0) return;
            if (n < 0 and std.posix.errno(n) != .INTR) return error.WorkerFailed;
        }
    }

    fn send(self: *Client, tag: u8, parts: []const []const u8) Error!void {
        var total: usize = 0;
        for (parts) |p| total += p.len;
        if (total > max_to_worker) return error.WorkerFailed;
        var header: [5]u8 = undefined;
        header[0] = tag;
        std.mem.writeInt(u32, header[1..5], @intCast(total), .little);
        try self.sendAll(&header);
        for (parts) |p| try self.sendAll(p);
    }

    fn sendAll(self: *Client, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            try self.ready(c.POLL.OUT);
            // A dead worker must not raise SIGPIPE in the caller.
            const n = c.send(self.fd, rest.ptr, rest.len, c.MSG.NOSIGNAL | c.MSG.DONTWAIT);
            if (n < 0) switch (std.posix.errno(n)) {
                .INTR, .AGAIN => continue,
                else => return error.WorkerFailed,
            };
            rest = rest[@intCast(n)..];
        }
    }

    fn receive(self: *Client, into: []u8) Error!void {
        var rest = into;
        while (rest.len > 0) {
            try self.ready(c.POLL.IN);
            const n = c.recv(self.fd, rest.ptr, rest.len, 0);
            if (n < 0) switch (std.posix.errno(n)) {
                .INTR, .AGAIN => continue,
                else => return error.WorkerFailed,
            };
            if (n == 0) return error.WorkerFailed;
            rest = rest[@intCast(n)..];
        }
    }
};

// ---- the worker --------------------------------------------------------

const Server = struct {
    gpa: Allocator,
    /// The last answer, for the engine.
    answer: std.ArrayList(u8) = .empty,
    /// Armed while the engine runs.
    alarm_seconds: c_uint = 0,

    /// Ends the process when the caller is gone: there is nobody to tell.
    fn readAll(into: []u8) void {
        var rest = into;
        while (rest.len > 0) {
            const n = c.read(0, rest.ptr, rest.len);
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            if (n <= 0) c._exit(0);
            rest = rest[@intCast(n)..];
        }
    }

    fn writeAll(bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = c.write(1, rest.ptr, rest.len);
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            if (n <= 0) c._exit(0);
            rest = rest[@intCast(n)..];
        }
    }

    fn send(tag: u8, parts: []const []const u8) void {
        var total: usize = 0;
        for (parts) |p| total += p.len;
        var header: [5]u8 = undefined;
        header[0] = tag;
        std.mem.writeInt(u32, header[1..5], @intCast(total), .little);
        writeAll(&header);
        for (parts) |p| writeAll(p);
    }

    fn receive(self: *Server, into: *std.ArrayList(u8)) Allocator.Error!u8 {
        var header: [5]u8 = undefined;
        readAll(&header);
        const len = std.mem.readInt(u32, header[1..5], .little);
        if (len > max_to_worker) c._exit(1);
        try into.resize(self.gpa, len);
        readAll(into.items);
        return header[0];
    }

    fn hostCall(ptr: *anyopaque, name: []const u8, args: []const u8) Allocator.Error!?[]const u8 {
        const self: *Server = @ptrCast(@alignCast(ptr));
        const sent = if (args.len > max_arguments) "" else args;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(name.len), .little);
        // A dialog may take the user any time.
        _ = c.alarm(0);
        send('C', &.{ &len, name, sent });
        if (try self.receive(&self.answer) != 'A' or self.answer.items.len == 0) c._exit(1);
        _ = c.alarm(self.alarm_seconds);
        return if (self.answer.items[0] == 0) null else self.answer.items[1..];
    }
};

/// The worker's whole program: call it and exit with its return. An
/// application can be its own worker, by calling this when it is started with
/// an argument of its choosing.
pub fn run(gpa: Allocator, io: std.Io) u8 {
    if (!supported) return 1;
    serve(gpa, io) catch return 1;
    return 0;
}

fn serve(gpa: Allocator, io: std.Io) !void {
    // A core file would hold what is in the document's fields.
    std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {};
    var server: Server = .{ .gpa = gpa };
    defer server.answer.deinit(gpa);
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(gpa);

    if (try server.receive(&message) != 'L' or message.items.len < 24) return error.Protocol;
    const head = message.items[0..24];
    const options: engine.Options = .{
        .memory_limit = std.math.cast(usize, std.mem.readInt(u64, head[0..8], .little)) orelse return error.Protocol,
        .stack_limit = std.math.cast(usize, std.mem.readInt(u64, head[8..16], .little)) orelse return error.Protocol,
        .time_limit = .{ .nanoseconds = std.mem.readInt(u64, head[16..24], .little) },
    };
    // If the caller dies while a script is in a loop, nobody else ends this.
    server.alarm_seconds = std.math.cast(c_uint, @divTrunc(options.time_limit.nanoseconds, std.time.ns_per_s) *| 3 + 10) orelse std.math.maxInt(c_int);
    _ = c.alarm(server.alarm_seconds);

    const e = try Engine.create(gpa, io, options, .{ .ptr = &server, .call = Server.hostCall }, sandbox.modules);
    defer e.destroy();
    var status = statusOf(sandbox.load(gpa, e, message.items[24..]));
    while (true) {
        _ = c.alarm(0);
        Server.send('R', &.{&.{@backingInt(status)}});
        if (try server.receive(&message) != 'D' or message.items.len < 4) return error.Protocol;
        const name_len = std.mem.readInt(u32, message.items[0..4], .little);
        if (name_len > message.items.len - 4) return error.Protocol;
        _ = c.alarm(server.alarm_seconds);
        status = statusOf(e.dispatch(message.items[4..][0..name_len], message.items[4 + name_len ..]));
    }
}

fn statusOf(result: engine.Error!void) Status {
    result catch |err| return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.ScriptFailed => .script_failed,
        error.TimeLimit => .time_limit,
    };
    return .ok;
}
