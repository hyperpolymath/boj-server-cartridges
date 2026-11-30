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
    host_error,

    pub fn json(self: Outcome) []const u8 {
        return switch (self) {
            .verified => "{\"checker\":\"cake_lpr\",\"verdict\":\"verified\"}",
            .rejected => "{\"checker\":\"cake_lpr\",\"verdict\":\"rejected\"}",
            .invalid_input => "{\"checker\":\"cake_lpr\",\"verdict\":null,\"error\":\"invalid_input\"}",
            .checker_error => "{\"checker\":\"cake_lpr\",\"verdict\":null,\"error\":\"checker_error\"}",
            .host_error => "{\"checker\":\"cake_lpr\",\"verdict\":null,\"error\":\"host_error\"}",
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
        return if (err == error.OutOfMemory) .host_error else .invalid_input;
    };
    defer parsed.deinit();
    if (!isText(parsed.value.cnf) or !isText(parsed.value.witness)) return .invalid_input;
    if (@import("builtin").os.tag != .linux) return .host_error;
    const io = shim.io();
    const Event = union(enum) { result: Outcome, deadline: std.Io.Cancelable!void };
    var events: [2]Event = undefined;
    var select = std.Io.Select(Event).init(io, &events);
    defer select.cancelDiscard();
    select.concurrent(.deadline, std.Io.sleep, .{ io, .fromSeconds(5), .awake }) catch return .host_error;
    select.concurrent(.result, runObserved, .{parsed.value}) catch return .host_error;
    return switch (select.await() catch return .host_error) {
        .result => |outcome| outcome,
        .deadline => .checker_error,
    };
}

fn runObserved(request: Request) Outcome {
    return run(request) catch |err| switch (err) {
        error.StreamTooLong => .checker_error,
        else => .host_error,
    };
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
    });
    defer allocator.free(completed.stdout);
    defer allocator.free(completed.stderr);
    return classify(completed.term, completed.stdout, completed.stderr);
}

fn classify(term: std.process.Child.Term, stdout: []const u8, stderr: []const u8) Outcome {
    if (term != .exited or term.exited != 0) return .checker_error;
    if (stderr.len == 0 and std.mem.eql(u8, stdout, "s VERIFIED UNSAT\n")) return .verified;
    if (stdout.len != 0) return .checker_error;
    if (std.mem.eql(u8, stderr, "c empty clause not derived at end of proof\n") or
        std.mem.startsWith(u8, stderr, "c Checking failed at line: ")) return .rejected;
    if (std.mem.startsWith(u8, stderr, "c DIMACS parse failed at line: ")) return .invalid_input;
    return .checker_error;
}

test "checker transcript classification" {
    const expect = std.testing.expectEqual;
    const ok: std.process.Child.Term = .{ .exited = 0 };
    const marker = "s VERIFIED UNSAT\n";
    try expect(Outcome.verified, classify(ok, marker, ""));
    try expect(Outcome.checker_error, classify(ok, marker, "warning\n"));
    try expect(Outcome.checker_error, classify(ok, "s VERIFIED UNSAT", ""));
    try expect(Outcome.checker_error, classify(ok, marker ++ marker, ""));
    try expect(Outcome.checker_error, classify(.{ .exited = 1 }, marker, ""));
    if (@import("builtin").os.tag == .linux)
        try expect(Outcome.checker_error, classify(.{ .signal = .TERM }, marker, ""));
    try expect(Outcome.checker_error, classify(ok, "", ""));
    try expect(Outcome.rejected, classify(ok, "", "c empty clause not derived at end of proof\n"));
    try expect(Outcome.rejected, classify(ok, "", "c Checking failed at line: 2\n"));
    try expect(Outcome.invalid_input, classify(ok, "", "c DIMACS parse failed at line: 1\n"));
    try expect(Outcome.checker_error, classify(ok, "", "unknown\n"));
}

test "inline checker files are bounded ASCII text" {
    try std.testing.expect(isText("x" ** max_file_bytes));
    try std.testing.expect(!isText("x" ** (max_file_bytes + 1)));
    try std.testing.expect(isText("\t\r\n ~"));
    try std.testing.expect(!isText("a\x00b"));
    try std.testing.expect(!isText("\x80"));
}
