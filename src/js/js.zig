// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! `pdf_js`: the scripts of PDF files run on QuickJS-ng (decision 0026).
//! Optional: built with `-Djs=true`.

pub const engine = @import("engine.zig");
pub const Engine = engine.Engine;
pub const sandbox = @import("sandbox.zig");
pub const session = @import("session.zig");
pub const Session = session.Session;
pub const apply = @import("apply.zig").apply;
pub const worker = @import("worker.zig");

test {
    _ = @import("engine_tests.zig");
    _ = @import("sandbox_tests.zig");
    _ = @import("session.zig");
    _ = @import("session_tests.zig");
    _ = @import("apply_tests.zig");
}
