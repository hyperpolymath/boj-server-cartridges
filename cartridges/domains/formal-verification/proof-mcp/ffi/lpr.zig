// SPDX-License-Identifier: MPL-2.0
const std = @import("std");
const shim = @import("cartridge_shim.zig");

const Request = struct { cnf: []const u8, witness: []const u8 };
const allocator = std.heap.smp_allocator;
pub const max_request_bytes = 16 * 1024;
const max_file_bytes = 4096;
const executable = "/usr/local/libexec/boj/cake_lpr";

pub const Outcome = enum {
    verified,
    rejected,
    invalid_input,
    checker_error,

    pub fn json(self: Outcome) []const u8 {
        return switch (self) {
            .verified => "{\"checker\":\"cake_lpr\",\"verdict\":\"verified\"}",
            .rejected => "{\"checker\":\"cake_lpr\",\"verdict\":\"rejected\"}",
            .invalid_input => "{\"checker\":\"cake_lpr\",\"verdict\":null,\"error\":\"invalid_input\"}",
            .checker_error => "{\"checker\":\"cake_lpr\",\"verdict\":null,\"error\":\"checker_error\"}",
        };
    }
};

fn isText(bytes: []const u8) bool {
    if (bytes.len > max_file_bytes) return false;
    for (bytes) |byte| switch (byte) {
        ' '...'~', '\t', '\r', '\n' => {},
        else => return false,
    };
    return true;
}

pub fn check(args: []const u8) Outcome {
    if (args.len > max_request_bytes) return .invalid_input;
    const parsed = std.json.parseFromSlice(Request, allocator, args, .{}) catch |err| {
        return if (err == error.OutOfMemory) .checker_error else .invalid_input;
    };
    defer parsed.deinit();
    if (!isText(parsed.value.cnf) or !isText(parsed.value.witness)) return .invalid_input;
    if (@import("builtin").os.tag != .linux) return .checker_error;
    return run(parsed.value) catch .checker_error;
}

fn run(request: Request) !Outcome {
    const io = shim.io();
    var scratch = try std.Io.Dir.openDirAbsolute(io, "/tmp", .{});
    defer scratch.close(io);
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    var storage: [48]u8 = undefined;
    const name = try std.fmt.bufPrint(&storage, "boj-lpr-{x}", .{&nonce});
    try scratch.createDir(io, name, .fromMode(0o700));
    defer scratch.deleteTree(io, name) catch {};
    var dir = try scratch.openDir(io, name, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "formula.cnf", .data = request.cnf });
    try dir.writeFile(io, .{ .sub_path = "witness.lpr", .data = request.witness });

    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const completed = try std.process.run(allocator, io, .{
        .argv = &.{ executable, "--CML_HEAP_SIZE=32", "--CML_STACK_SIZE=8", "formula.cnf", "witness.lpr" },
        .cwd = .{ .dir = dir },
        .environ_map = &environment,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(5) }) },
    });
    defer allocator.free(completed.stdout);
    defer allocator.free(completed.stderr);
    return classify(completed);
}

fn classify(result: std.process.RunResult) Outcome {
    if (result.term != .exited or result.term.exited != 0) return .checker_error;
    if (result.stderr.len == 0 and std.mem.eql(u8, result.stdout, "s VERIFIED UNSAT\n")) return .verified;
    if (result.stdout.len != 0) return .checker_error;
    if (std.mem.eql(u8, result.stderr, "c empty clause not derived at end of proof\n") or
        std.mem.startsWith(u8, result.stderr, "c Checking failed at line: ")) return .rejected;
    if (std.mem.startsWith(u8, result.stderr, "c DIMACS parse failed at line: ")) return .invalid_input;
    return .checker_error;
}
