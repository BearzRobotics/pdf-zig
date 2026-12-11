// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The script worker as a program of its own (decision 0026), for the tests
//! and for an application that is not its own worker.

const std = @import("std");
const pdf_js = @import("pdf_js");

pub fn main(init: std.process.Init) u8 {
    return pdf_js.worker.run(init.gpa, init.io);
}
