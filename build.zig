// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! pdf-zig build script. `zig build test` runs the tests; with `-Dopenssl=true`
//! also those of the `pdf_openssl` module, which needs OpenSSL 3.5 or later, and
//! with `-Djs=true` those of `pdf_js`. A change is only tested when they pass.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The library module, importable by consumers as @import("pdf").
    const mod = b.addModule("pdf", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The optional signature verifier. A dependent asks for it with the same
    // option: `b.dependency("pdf", .{ .openssl = true })`.
    const with_openssl = b.option(bool, "openssl", "Build pdf_openssl, which verifies signatures with OpenSSL 3.5 or later") orelse false;
    // OpenSSL's headers, which the signer's tests use too.
    const openssl_headers: ?*std.Build.Module = if (with_openssl) headers: {
        const headers = b.addTranslateC(.{
            .root_source_file = b.path("src/openssl/c.h"),
            .target = target,
            .optimize = optimize,
        }).createModule();
        headers.linkSystemLibrary("crypto", .{});
        break :headers headers;
    } else null;
    const openssl_mod: ?*std.Build.Module = if (openssl_headers) |headers| openssl: {
        break :openssl b.addModule("pdf_openssl", .{
            .root_source_file = b.path("src/openssl/openssl.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "pdf", .module = mod }, .{ .name = "c", .module = headers } },
        });
    } else null;

    // The predefined CMaps of Chinese, Japanese and Korean fonts, from Adobe's
    // `cmap-resources` (BSD-3-Clause), which is fetched only when this is set.
    // A dependent asks for it with the same option and imports `pdf_cjk`.
    const with_cjk = b.option(bool, "cjk", "Build pdf_cjk, the predefined CMaps of Chinese, Japanese and Korean fonts, from Adobe's cmap-resources (fetched when set)") orelse false;
    var cmap_resources_path: ?std.Build.LazyPath = null;
    var mapping_resources_path: ?std.Build.LazyPath = null;
    const cjk_mod: ?*std.Build.Module = if (with_cjk) cjk: {
        const resources = b.lazyDependency("cmap_resources", .{}) orelse break :cjk null;
        const mapping = b.lazyDependency("mapping_resources", .{}) orelse break :cjk null;
        cmap_resources_path = resources.path("");
        mapping_resources_path = mapping.path("");
        // The generator runs where the build does, whatever the target.
        const cmap_host = b.createModule(.{
            .root_source_file = b.path("src/cmap.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        });
        const generator = b.addExecutable(.{
            .name = "generate_cjk",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/cjk/generate.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
                .imports = &.{.{ .name = "cmap", .module = cmap_host }},
            }),
        });
        const run = b.addRunArtifact(generator);
        run.addDirectoryArg(resources.path(""));
        run.addDirectoryArg(mapping.path(""));
        const data = run.addOutputFileArg("cjk.bin");
        const module = b.addModule("pdf_cjk", .{
            .root_source_file = b.path("src/cjk/cjk.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        });
        module.addAnonymousImport("cjk.bin", .{ .root_source_file = data });
        break :cjk module;
    } else null;

    // The optional script engine (decision 0026): QuickJS-ng, fetched only when
    // this is set, without `quickjs-libc.c`.
    const with_js = b.option(bool, "js", "Build pdf_js, which runs the scripts of a file on QuickJS-ng (fetched when set)") orelse false;
    const js_mod: ?*std.Build.Module = if (with_js) js: {
        const quickjs = b.lazyDependency("quickjs_ng", .{}) orelse break :js null;
        const module = b.addModule("pdf_js", .{
            .root_source_file = b.path("src/js/js.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        });
        module.addIncludePath(quickjs.path(""));
        const flags: []const []const u8 = &.{ "-D_GNU_SOURCE", "-fno-sanitize=undefined" };
        // `quickjs.c` with the fixes of `src/js/patch.zig`.
        const patcher = b.addExecutable(.{
            .name = "patch_quickjs",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/js/patch.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
            }),
        });
        const patch = b.addRunArtifact(patcher);
        patch.addFileArg(quickjs.path("quickjs.c"));
        module.addCSourceFile(.{ .file = patch.addOutputFileArg("quickjs.c"), .flags = flags });
        module.addCSourceFiles(.{ .root = quickjs.path(""), .files = &.{ "libregexp.c", "libunicode.c", "dtoa.c" }, .flags = flags });
        module.addCSourceFile(.{ .file = b.path("src/js/shim.c"), .flags = flags });
        break :js module;
    } else null;

    // A small program for trying the library out: `zig build` then `zig-out/bin/pdfinfo FILE`.
    const example_options = b.addOptions();
    example_options.addOption(bool, "openssl", with_openssl);
    example_options.addOption(bool, "cjk", cjk_mod != null);
    example_options.addOption(bool, "js", js_mod != null);

    const pdfinfo = b.addExecutable(.{
        .name = "pdfinfo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfinfo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfinfo);

    const pdfmeta = b.addExecutable(.{
        .name = "pdfmeta",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfmeta.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfmeta);

    const pdftext = b.addExecutable(.{
        .name = "pdftext",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdftext.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    pdftext.root_module.addOptions("build_options", example_options);
    if (cjk_mod) |cjk| pdftext.root_module.addImport("pdf_cjk", cjk);
    if (openssl_mod) |backend| pdftext.root_module.addImport("pdf_openssl", backend);
    b.installArtifact(pdftext);

    const pdfdump = b.addExecutable(.{
        .name = "pdfdump",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfdump.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfdump);

    const pdfmark = b.addExecutable(.{
        .name = "pdfmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfmark.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfmark);

    const pdffill = b.addExecutable(.{
        .name = "pdffill",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdffill.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    pdffill.root_module.addOptions("build_options", example_options);
    if (js_mod) |js| pdffill.root_module.addImport("pdf_js", js);
    b.installArtifact(pdffill);

    const pdfsvg = b.addExecutable(.{
        .name = "pdfsvg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfsvg.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    pdfsvg.root_module.addOptions("build_options", example_options);
    if (cjk_mod) |cjk| pdfsvg.root_module.addImport("pdf_cjk", cjk);
    b.installArtifact(pdfsvg);

    const pdfimg = b.addExecutable(.{
        .name = "pdfimg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfimg.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfimg);

    const pdfpages = b.addExecutable(.{
        .name = "pdfpages",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfpages.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfpages);

    const pdfsurvey = b.addExecutable(.{
        .name = "pdfsurvey",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfsurvey.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    pdfsurvey.root_module.addOptions("build_options", example_options);
    if (cjk_mod) |cjk| pdfsurvey.root_module.addImport("pdf_cjk", cjk);
    b.installArtifact(pdfsurvey);

    const pdfdraw = b.addExecutable(.{
        .name = "pdfdraw",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfdraw.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfdraw);

    const pdfstamp = b.addExecutable(.{
        .name = "pdfstamp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfstamp.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfstamp);
    const pdfsigs = b.addExecutable(.{
        .name = "pdfsigs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfsigs.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfsigs);
    // With OpenSSL, `pdfsigs` also says whether the signed bytes are unaltered.
    const sigs_options = b.addOptions();
    sigs_options.addOption(bool, "openssl", with_openssl);
    pdfsigs.root_module.addOptions("build_options", sigs_options);
    if (openssl_mod) |backend| pdfsigs.root_module.addImport("pdf_openssl", backend);

    // Signing takes OpenSSL; without it the program only says so.
    const pdfsign = b.addExecutable(.{
        .name = "pdfsign",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfsign.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfsign);
    pdfsign.root_module.addOptions("build_options", sigs_options);
    if (openssl_mod) |backend| pdfsign.root_module.addImport("pdf_openssl", backend);

    // Long-term validation data (decision 0017); also takes OpenSSL.
    const pdfvalidate = b.addExecutable(.{
        .name = "pdfvalidate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pdfvalidate.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        }),
    });
    b.installArtifact(pdfvalidate);
    pdfvalidate.root_module.addOptions("build_options", sigs_options);
    if (openssl_mod) |backend| pdfvalidate.root_module.addImport("pdf_openssl", backend);

    // Encrypted sample files for the tests (made with qpdf; see test/fixtures/README.md).
    for ([_][]const u8{
        "plain",          "enc_rc4_40",         "enc_rc4_128",          "enc_aes_128",           "enc_aes_256",
        "enc_aes_256_pw", "enc_rc4_128_pw",     "enc_rc4_40_pw",        "enc_rc4_v4_clearmeta",  "enc_aes_128_clearmeta",
        "enc_aes_256_r5", "enc_aes_128_objstm", "enc_rc4_r3_pdfdoc_pw", "enc_aes_128_pdfdoc_pw", "enc_aes_256_mapped_pw",
    }) |name| {
        mod.addAnonymousImport(b.fmt("{s}.pdf", .{name}), .{ .root_source_file = b.path(b.fmt("test/fixtures/{s}.pdf", .{name})) });
    }

    // CCITT fax samples (Ghostscript tiffg3/tiffg32d/tiffg4 output wrapped in a PDF) and the
    // bitmap Ghostscript renders for the same page; see test/fixtures/README.md.
    for ([_][]const u8{ "jpeg_rgb.jpg", "jpeg_progressive.jpg", "jpeg_gray.jpg", "jpeg_cmyk.jpg", "fax_g3_1d.pdf", "fax_g3_2d.pdf", "fax_g4.pdf", "fax_ref.pbm", "lzw_libtiff.bin", "fax_runs.bin", "jpeg/gray.jpg", "jpeg/gray.raw", "jpeg/s444.jpg", "jpeg/s444.raw", "jpeg/s422.jpg", "jpeg/s422.raw", "jpeg/s420.jpg", "jpeg/s420.raw", "jpeg/cmyk.jpg", "jpeg/cmyk.raw", "jpeg/restart.jpg", "jpeg/restart.raw", "jpeg/progressive.jpg", "jpeg/progressive.raw", "jpeg/progressive_gray.jpg", "jpeg/progressive_gray.raw", "jpeg/progressive_restart.jpg", "jpeg/progressive_restart.raw", "jpeg/progressive_flat.jpg", "jpeg/progressive_flat.raw", "jpx/gray.jp2", "jpx/rgb.jp2", "jpx/rgba.jp2", "jpx/deep.jp2", "jpx/bare.j2k", "jpx/lossy.jp2", "jpx/tiles.jp2", "jpx/layers.jp2", "jpx/rlcp.jp2", "jpx/rpcl.jp2", "jpx/pcrl.jp2", "jpx/cprl.jp2", "jpx/offset.jp2", "jpx/offset_rpcl.jp2", "jpx/offset_pcrl.jp2", "jpx/gray.raw", "jpx/rgb.raw", "jpx/rgba.raw", "jpx/deep.raw", "jpx/bare.raw", "jpx/lossy.raw", "jpx/tiles.raw", "jpx/layers.raw", "jpx/rlcp.raw", "jpx/rpcl.raw", "jpx/pcrl.raw", "jpx/cprl.raw", "jpx/offset.raw", "jpx/offset_rpcl.raw", "jpx/offset_pcrl.raw", "jpx/style_bypass.j2k", "jpx/style_bypass.raw", "jpx/style_reset.j2k", "jpx/style_reset.raw", "jpx/style_termall.j2k", "jpx/style_termall.raw", "jpx/style_causal.j2k", "jpx/style_causal.raw", "jpx/style_pterm.j2k", "jpx/style_pterm.raw", "jpx/style_segment.j2k", "jpx/style_segment.raw", "jpx/style_bypass_termall.j2k", "jpx/style_bypass_termall.raw", "jpx/style_all.j2k", "jpx/style_all.raw", "jpx/roi.j2k", "jpx/roi.raw", "jpx/noise_bypass.j2k", "jpx/noise_bypass.raw", "jpx/noise_plain.j2k", "jpx/noise_plain.raw", "jpx/noise_causal_segment.j2k", "jpx/noise_causal_segment.raw", "jpx/derived.j2k", "jpx/derived.raw", "jpx/tiny_offset.j2k", "jpx/tiny_offset.raw", "jpx/thin_offset.j2k", "jpx/thin_offset.raw", "jpx/wide_offset.j2k", "jpx/wide_offset.raw", "jpx/odd_offset.j2k", "jpx/odd_offset.raw", "jpx/lossy_noise.j2k", "jpx/lossy_noise.raw" }) |name| {
        mod.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("test/fixtures/{s}", .{name})) });
    }

    for ([_][]const u8{ "generic.jb2", "generic_tpgd.jb2", "mmr.jb2", "mmr_inverted.jb2", "symbols.jb2", "text.jb2", "text_poppler.pbm" }) |name| {
        mod.addAnonymousImport(b.fmt("jbig2/{s}", .{name}), .{ .root_source_file = b.path(b.fmt("test/fixtures/jbig2/{s}", .{name})) });
    }

    const test_step = b.step("test", "Run unit tests and compile the example programs");
    // A change that breaks an example must fail the tests too.
    for ([_]*std.Build.Step.Compile{ pdfinfo, pdfmeta, pdftext, pdfdump, pdfmark, pdffill, pdfsvg, pdfimg, pdfpages, pdfsurvey, pdfdraw, pdfstamp, pdfsigs, pdfsign, pdfvalidate }) |example| {
        test_step.dependOn(&example.step);
    }
    const unit = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    if (cjk_mod) |cjk| {
        // The data against Adobe's text.
        const cjk_options = b.addOptions();
        cjk_options.addOptionPathDirectory("cmap_resources", cmap_resources_path.?);
        cjk_options.addOptionPathDirectory("mapping_resources", mapping_resources_path.?);
        const cjk_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/cjk/cjk_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "pdf", .module = mod }, .{ .name = "pdf_cjk", .module = cjk } },
        }) });
        cjk_tests.root_module.addOptions("build_options", cjk_options);
        test_step.dependOn(&b.addRunArtifact(cjk_tests).step);
    }

    if (js_mod) |js| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = js })).step);
        // The script worker, and the tests that start it.
        const worker = b.addExecutable(.{ .name = "pdfjs-worker", .root_module = b.createModule(.{
            .root_source_file = b.path("src/js/worker_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf_js", .module = js }},
        }) });
        const worker_options = b.addOptions();
        worker_options.addOptionPath("worker_path", worker.getEmittedBin());
        const worker_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/js/worker_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "pdf", .module = mod }, .{ .name = "pdf_js", .module = js } },
        }) });
        worker_tests.root_module.addOptions("test_options", worker_options);
        test_step.dependOn(&b.addRunArtifact(worker_tests).step);
    }

    if (openssl_mod) |backend| {
        // The files and expected answers that every verification backend shares.
        const conformance = b.createModule(.{
            .root_source_file = b.path("test/backend/conformance.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pdf", .module = mod }},
        });
        for ([_][]const u8{
            "rsa",                   "ecdsa",               "rsa_pss",           "sha1",        "short_key",      "ber",
            "no_attributes",         "pkcs7_sha1",          "pkcs7_sha1_other",  "two_signers", "no_certificate", "attached",
            "attached_same",         "pkcs7_sha1_detached", "rsa_pss_sha1_mask", "cades",       "cades_unnamed",  "named",
            "named_swapped",         "unnamed_swapped",     "stamp",             "stamp_sha1",  "stamp_other",    "stamp_not_token",
            "stamp_content_as_data", "x509_sha1",           "x509_sha256",       "x509_other",  "x509_wrong_key", "x509_no_certificate",
            "x509_md5",
        }) |name| {
            conformance.addAnonymousImport(b.fmt("{s}.pdf", .{name}), .{ .root_source_file = b.path(b.fmt("test/backend/{s}.pdf", .{name})) });
        }
        const backend_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/openssl/openssl_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "pdf", .module = mod },
                .{ .name = "pdf_openssl", .module = backend },
                .{ .name = "conformance", .module = conformance },
                .{ .name = "c", .module = openssl_headers.? },
            },
        }) });
        test_step.dependOn(&b.addRunArtifact(backend_tests).step);
    }
}
