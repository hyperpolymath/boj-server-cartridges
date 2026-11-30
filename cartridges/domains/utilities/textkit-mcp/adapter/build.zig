// SPDX-License-Identifier: MPL-2.0
// Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
//
// textkit-mcp/adapter/build.zig

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ffi_mod = b.createModule(.{
        .root_source_file = b.path("../ffi/textkit_ffi.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The sibling FFI library links libc (see ../ffi/build.zig); the
    // adapter embeds the same source, so it must link it too.
    ffi_mod.link_libc = true;

    const adapter_mod = b.createModule(.{
        .root_source_file = b.path("textkit_adapter.zig"),
        .target = target,
        .optimize = optimize,
    });
    adapter_mod.addImport("textkit_ffi", ffi_mod);
    adapter_mod.addAnonymousImport("cartridge_manifest", .{
        .root_source_file = b.path("../cartridge.json"),
    });

    const adapter = b.addExecutable(.{
        .name = "textkit_adapter",
        .root_module = adapter_mod,
    });
    b.installArtifact(adapter);

    const run_step = b.step("run", "Run the textkit-mcp adapter");
    run_step.dependOn(&b.addRunArtifact(adapter).step);

    const adapter_tests = b.addTest(.{ .root_module = adapter_mod });
    const run_tests = b.addRunArtifact(adapter_tests);
    const test_step = b.step("test", "Run textkit-mcp adapter tests");
    test_step.dependOn(&run_tests.step);
}
