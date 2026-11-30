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
    return run(parsed.value) catch |err| switch (err) {
        error.Timeout => .checker_error,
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
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(5) });
    var child = try std.process.spawn(io, .{
        .argv = &.{ executable, "--CML_HEAP_SIZE=32", "--CML_STACK_SIZE=8", "formula.cnf", "witness.lpr" },
        .cwd = .{ .dir = dir },
        .environ_map = &environment,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var storage_for_pipes: std.Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: std.Io.File.MultiReader = undefined;
    pipes.init(allocator, io, storage_for_pipes.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();
    const stdout = pipes.reader(0);
    const stderr = pipes.reader(1);
    while (pipes.fill(1024, .{ .deadline = deadline })) |_| {
        if (stdout.buffered().len > 4096 or stderr.buffered().len > 4096) return .checker_error;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try pipes.checkAnyError();
    // EOF on the pipes can precede process exit. Wait for the Linux process
    // descriptor to become readable under the same absolute deadline.
    try awaitExit(io, child.id.?, deadline);
    return classify(try child.wait(io), stdout.buffered(), stderr.buffered());
}

fn awaitExit(io: std.Io, pid: std.process.Child.Id, deadline: std.Io.Clock.Timestamp) !void {
    const linux = std.os.linux;
    const fd = linux.pidfd_open(pid, 0);
    if (linux.errno(fd) != .SUCCESS) return error.ProcessMonitorUnavailable;
    defer _ = linux.close(@intCast(fd));
    var fds = [_]linux.pollfd{.{ .fd = @intCast(fd), .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const remaining = deadline.durationFromNow(io).raw.toMilliseconds();
        if (remaining <= 0) return error.Timeout;
        const rc = linux.poll(&fds, 1, @intCast(remaining));
        switch (linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rc == 0) return error.Timeout;
                if (fds[0].revents & linux.POLL.IN != 0) return;
                return error.ProcessMonitorUnavailable;
            },
            else => return error.ProcessMonitorUnavailable,
        }
    }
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
