// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! QuickJS-ng behind `shim.c` (decision 0026, step B).
//!
//! **Scripts of a file are hostile input.** An engine has a limit on memory, on
//! its stack and on the time of each call, and one function leads out of it.
//! It has no files, processes or network: `quickjs-libc.c` is not built. These
//! are limits, **not an operating system sandbox**: a memory error in the
//! engine is a memory error in the caller's process.
//!
//! **QuickJS-ng can crash when an allocation fails,** which the memory limit
//! brings about as running out of memory does. Two places are fixed at build
//! (`patch.zig`); there is at least one more, in its parser.
//!
//! **The time limit does not reach every loop.** The engine looks at the clock
//! while script code and regular expressions run, not inside its built-in
//! functions: `includes`, `reverse` and others on an array said to be four
//! billion long run on for minutes or more, in little memory. A caller that
//! must not hang runs scripts on a thread or in a process it can give up on.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Most bytes the engine may hold.
    memory_limit: usize = 64 << 20,
    /// Most bytes of the calling thread's stack it may use.
    stack_limit: usize = 512 << 10,
    /// Most time one call may take.
    time_limit: std.Io.Duration = .fromMilliseconds(2000),
};

/// The function scripts call their host with (`callExternalFunction`).
pub const Host = struct {
    ptr: *anyopaque = undefined,
    /// `args` is a JSON array, empty when there is none. The answer is JSON, or
    /// null for `undefined`; it is copied before the next call.
    call: ?*const fn (ptr: *anyopaque, name: []const u8, args: []const u8) Allocator.Error!?[]const u8 = null,
};

/// An embedded module: its source and the name it is imported by.
pub const Module = struct { name: []const u8, source: [:0]const u8 };

pub const Error = Allocator.Error || error{
    /// The script threw, or could not be compiled: see `message`.
    ScriptFailed,
    /// The script passed `time_limit`. The engine can still be used.
    TimeLimit,
};

const PzHost = extern struct {
    ptr: *anyopaque,
    calloc: *const fn (?*anyopaque, usize, usize) callconv(.c) ?*anyopaque,
    malloc: *const fn (?*anyopaque, usize) callconv(.c) ?*anyopaque,
    free: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void,
    realloc: *const fn (?*anyopaque, ?*anyopaque, usize) callconv(.c) ?*anyopaque,
    usable_size: *const fn (?*const anyopaque) callconv(.c) usize,
    interrupted: *const fn (?*anyopaque) callconv(.c) c_int,
    source: *const fn (?*anyopaque, [*:0]const u8, *usize) callconv(.c) ?[*]const u8,
    call: *const fn (?*anyopaque, [*]const u8, usize, [*]const u8, usize, *?[*]const u8, *usize) callconv(.c) c_int,
};

const PzEngine = opaque {};
extern fn pz_new(host: *const PzHost, memory_limit: usize, stack_limit: usize) ?*PzEngine;
extern fn pz_free(e: *PzEngine) void;
extern fn pz_eval(e: *PzEngine, source: [*]const u8, len: usize) c_int;
extern fn pz_module(e: *PzEngine, name: [*:0]const u8, source: [*]const u8, len: usize) c_int;
extern fn pz_start(e: *PzEngine, source: [*]const u8, len: usize) c_int;
extern fn pz_dispatch(e: *PzEngine, name: [*]const u8, name_len: usize, json: [*]const u8, len: usize) c_int;
extern fn pz_text(e: *const PzEngine) ?[*:0]const u8;
extern fn pz_interrupted(e: *const PzEngine) c_int;

/// Before each block: its size.
const header = 16;
const alignment: std.mem.Alignment = .@"16";

pub const Engine = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    host: Host,
    modules: []const Module,
    handle: *PzEngine,
    deadline: std.Io.Timestamp,
    /// The caller's allocator failed during the current call.
    out_of_memory: bool = false,
    /// The host's last answer, with a zero byte after it.
    answer: std.ArrayList(u8) = .empty,

    /// `modules` must outlive the engine.
    pub fn create(gpa: Allocator, io: std.Io, options: Options, host: Host, modules: []const Module) Allocator.Error!*Engine {
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .host = host,
            .modules = modules,
            .handle = undefined,
            .deadline = .zero,
        };
        self.restartClock();
        const callbacks: PzHost = .{
            .ptr = self,
            .calloc = cCalloc,
            .malloc = cMalloc,
            .free = cFree,
            .realloc = cRealloc,
            .usable_size = cUsableSize,
            .interrupted = cInterrupted,
            .source = cSource,
            .call = cCall,
        };
        self.handle = pz_new(&callbacks, options.memory_limit, options.stack_limit) orelse return error.OutOfMemory;
        return self;
    }

    pub fn destroy(self: *Engine) void {
        const gpa = self.gpa;
        pz_free(self.handle);
        self.answer.deinit(gpa);
        gpa.destroy(self);
    }

    /// Runs a script and gives its value as text, valid until the next call.
    pub fn eval(self: *Engine, source: []const u8) Error![]const u8 {
        const z = try self.gpa.dupeSentinel(u8, source, 0);
        defer self.gpa.free(z);
        self.restartClock();
        try self.check(pz_eval(self.handle, z.ptr, source.len));
        return self.message();
    }

    /// Runs an embedded module and what it imports.
    pub fn run(self: *Engine, name: [:0]const u8, source: [:0]const u8) Error!void {
        self.restartClock();
        try self.check(pz_module(self.handle, name.ptr, source.ptr, source.len));
    }

    /// Runs a script whose value is the function that `dispatch` calls.
    pub fn start(self: *Engine, source: []const u8) Error!void {
        const z = try self.gpa.dupeSentinel(u8, source, 0);
        defer self.gpa.free(z);
        self.restartClock();
        try self.check(pz_start(self.handle, z.ptr, source.len));
    }

    pub fn dispatch(self: *Engine, name: []const u8, json: []const u8) Error!void {
        const z = try self.gpa.dupeSentinel(u8, json, 0);
        defer self.gpa.free(z);
        self.restartClock();
        try self.check(pz_dispatch(self.handle, name.ptr, name.len, z.ptr, json.len));
    }

    /// The last value or error as text, valid until the next call.
    pub fn message(self: *const Engine) []const u8 {
        return std.mem.span(pz_text(self.handle) orelse return "");
    }

    fn restartClock(self: *Engine) void {
        self.out_of_memory = false;
        self.deadline = std.Io.Timestamp.now(self.io, .awake).addDuration(self.options.time_limit);
    }

    fn check(self: *Engine, ok: c_int) Error!void {
        if (self.out_of_memory) return error.OutOfMemory;
        if (ok != 0) return;
        if (pz_interrupted(self.handle) != 0 and self.expired()) return error.TimeLimit;
        return error.ScriptFailed;
    }

    fn expired(self: *Engine) bool {
        return std.Io.Timestamp.now(self.io, .awake).nanoseconds >= self.deadline.nanoseconds;
    }

    fn from(ptr: ?*anyopaque) *Engine {
        return @ptrCast(@alignCast(ptr.?));
    }

    fn block(ptr: *anyopaque) []align(16) u8 {
        const base: [*]align(16) u8 = @ptrFromInt(@intFromPtr(ptr) - header);
        const size = @as(*const usize, @ptrCast(base)).*;
        return base[0 .. header + size];
    }

    fn allocate(self: *Engine, size: usize) ?[*]u8 {
        const total = std.math.add(usize, size, header) catch return null;
        const bytes = self.gpa.alignedAlloc(u8, alignment, total) catch {
            self.out_of_memory = true;
            return null;
        };
        @as(*usize, @ptrCast(bytes.ptr)).* = size;
        return bytes.ptr + header;
    }

    fn cMalloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        return from(ptr).allocate(size);
    }

    fn cCalloc(ptr: ?*anyopaque, count: usize, size: usize) callconv(.c) ?*anyopaque {
        const n = std.math.mul(usize, count, size) catch return null;
        const out = from(ptr).allocate(n) orelse return null;
        @memset(out[0..n], 0);
        return out;
    }

    fn cFree(ptr: ?*anyopaque, p: ?*anyopaque) callconv(.c) void {
        from(ptr).gpa.free(block(p orelse return));
    }

    fn cRealloc(ptr: ?*anyopaque, p: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        const self = from(ptr);
        const old = block(p orelse return self.allocate(size));
        const out = self.allocate(size) orelse return null;
        const n = @min(size, old.len - header);
        @memcpy(out[0..n], old[header..][0..n]);
        self.gpa.free(old);
        return out;
    }

    fn cUsableSize(p: ?*const anyopaque) callconv(.c) usize {
        return block(@constCast(p orelse return 0)).len - header;
    }

    fn cInterrupted(ptr: ?*anyopaque) callconv(.c) c_int {
        return @intFromBool(from(ptr).expired());
    }

    fn cSource(ptr: ?*anyopaque, name: [*:0]const u8, len: *usize) callconv(.c) ?[*]const u8 {
        for (from(ptr).modules) |m| if (std.mem.eql(u8, m.name, std.mem.span(name))) {
            len.* = m.source.len;
            return m.source.ptr;
        };
        return null;
    }

    fn cCall(ptr: ?*anyopaque, name: [*]const u8, name_len: usize, args: [*]const u8, args_len: usize, out: *?[*]const u8, out_len: *usize) callconv(.c) c_int {
        const self = from(ptr);
        const call = self.host.call orelse return 1;
        const before = std.Io.Timestamp.now(self.io, .awake);
        // The user answering a dialog is not the script running.
        defer self.deadline = self.deadline.addDuration(before.durationTo(std.Io.Timestamp.now(self.io, .awake)));
        const answer = call(self.host.ptr, name[0..name_len], args[0..args_len]) catch {
            self.out_of_memory = true;
            return 0;
        };
        if (answer) |bytes| {
            self.answer.clearRetainingCapacity();
            self.answer.ensureTotalCapacity(self.gpa, bytes.len + 1) catch {
                self.out_of_memory = true;
                return 0;
            };
            self.answer.appendSliceAssumeCapacity(bytes);
            self.answer.appendAssumeCapacity(0);
            out.* = self.answer.items.ptr;
            out_len.* = bytes.len;
        }
        return 1;
    }
};
