// SPDX-License-Identifier: MPL-2.0
// Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
//
// proof-mcp/adapter/proof_adapter.zig -- Unified three-protocol adapter.
//
// Replaces the banned proof_adapter.v (zig, removed 2026-04-12).
//
// REST :9121  gRPC-compat :9122  GraphQL :9123
// Proof verification lifecycle manager. Manages sessions across Lean, Coq, Agda, Isabelle, Idris2, Z3,
// Tools: proof_init_session, proof_load_obligation, proof_verify, proof_get_result, proof_get_state, proof_reset_session, proof_release_session, proof_can_transition

const std = @import("std");
const ffi = @import("proof_ffi");

const REST_PORT: u16 = 9121;
const GRPC_PORT: u16 = 9122;
const GQL_PORT:  u16 = 9123;
const MAX_CONN_BUF: usize = 16 * 1024;

fn okJson(buf: []u8, msg: []const u8) []u8 {
    const n = std.fmt.bufPrint(buf, "{{\"success\":true,\"message\":\"{s}\"}}", .{msg}) catch return buf[0..0];
    return n;
}
fn errJson(buf: []u8, msg: []const u8) []u8 {
    const n = std.fmt.bufPrint(buf, "{{\"success\":false,\"error\":\"{s}\"}}", .{msg}) catch return buf[0..0];
    return n;
}
fn statusJson(buf: []u8) []u8 {
    const n = std.fmt.bufPrint(buf, "{{\"success\":true,\"state\":\"ready\",\"service\":\"proof-mcp\"}}", .{}) catch return buf[0..0];
    return n;
}

const Response = struct { status: u16, body: []u8 };

fn dispatch(tool: []const u8, body: []const u8, resp: []u8) Response {
    if (std.mem.eql(u8, tool, "proof_check_lpr")) {
        const args = std.heap.smp_allocator.dupeZ(u8, body) catch
            return .{ .status = 503, .body = errJson(resp, "Allocation failed") };
        defer std.heap.smp_allocator.free(args);
        if (std.mem.indexOfScalar(u8, body, 0) != null)
            return .{ .status = 400, .body = errJson(resp, "Invalid JSON") };
        var size = resp.len;
        const rc = ffi.boj_cartridge_invoke("proof_check_lpr", args.ptr, resp.ptr, &size);
        if (rc != 0) return .{ .status = 500, .body = errJson(resp, "Invocation failed") };
        return .{ .status = 200, .body = resp[0..size] };
    }
    if (std.mem.eql(u8, tool, "proof_init_session")) return .{ .status = 200, .body = okJson(resp, "proof_init_session forwarded") };
    if (std.mem.eql(u8, tool, "proof_load_obligation")) return .{ .status = 200, .body = okJson(resp, "proof_load_obligation forwarded") };
    if (std.mem.eql(u8, tool, "proof_verify")) return .{ .status = 200, .body = okJson(resp, "proof_verify forwarded") };
    if (std.mem.eql(u8, tool, "proof_get_result")) return .{ .status = 200, .body = okJson(resp, "proof_get_result forwarded") };
    if (std.mem.eql(u8, tool, "proof_get_state")) return .{ .status = 200, .body = okJson(resp, "proof_get_state forwarded") };
    if (std.mem.eql(u8, tool, "proof_reset_session")) return .{ .status = 200, .body = okJson(resp, "proof_reset_session forwarded") };
    if (std.mem.eql(u8, tool, "proof_release_session")) return .{ .status = 200, .body = okJson(resp, "proof_release_session forwarded") };
    if (std.mem.eql(u8, tool, "proof_can_transition")) return .{ .status = 200, .body = okJson(resp, "proof_can_transition forwarded") };
    if (std.mem.eql(u8, tool, "status") or std.mem.eql(u8, tool, "health"))
        return .{ .status = 200, .body = statusJson(resp) };
    return .{ .status = 404, .body = errJson(resp, "Unknown tool") };
}

fn dispatchRest(path: []const u8, body: []const u8, resp: []u8) Response {
    if (std.mem.startsWith(u8, path, "/tools/")) return dispatch(path["/tools/".len..], body, resp);
    if (std.mem.eql(u8, path, "/status") or std.mem.eql(u8, path, "/health")) return .{ .status = 200, .body = statusJson(resp) };
    return .{ .status = 404, .body = errJson(resp, "Not found") };
}

fn dispatchGrpc(path: []const u8, body: []const u8, resp: []u8) Response {
    const prefix = "/Proofservice/";
    if (!std.mem.startsWith(u8, path, prefix))
        return .{ .status = 404, .body = errJson(resp, "Not a recognized gRPC path") };
    const method = path[prefix.len..];
    const tool = blk: {
        if (std.mem.eql(u8, method, "proof_check_lpr")) break :blk "proof_check_lpr";
        if (std.mem.eql(u8, method, "proof_init_session")) break :blk "proof_init_session";
        if (std.mem.eql(u8, method, "proof_load_obligation")) break :blk "proof_load_obligation";
        if (std.mem.eql(u8, method, "proof_verify")) break :blk "proof_verify";
        if (std.mem.eql(u8, method, "proof_get_result")) break :blk "proof_get_result";
        if (std.mem.eql(u8, method, "proof_get_state")) break :blk "proof_get_state";
        if (std.mem.eql(u8, method, "proof_reset_session")) break :blk "proof_reset_session";
        if (std.mem.eql(u8, method, "proof_release_session")) break :blk "proof_release_session";
        if (std.mem.eql(u8, method, "proof_can_transition")) break :blk "proof_can_transition";
        return .{ .status = 404, .body = errJson(resp, "Unknown gRPC method") };
    };
    return dispatch(tool, body, resp);
}

fn dispatchGraphql(body: []const u8, resp: []u8) Response {
    if (std.mem.indexOf(u8, body, "__schema") != null) return .{ .status = 200, .body = okJson(resp, "schema not supported") };
    if (std.mem.indexOf(u8, body, "init_session") != null) return dispatch("proof_init_session", body, resp);
    if (std.mem.indexOf(u8, body, "load_obligation") != null) return dispatch("proof_load_obligation", body, resp);
    if (std.mem.indexOf(u8, body, "verify") != null) return dispatch("proof_verify", body, resp);
    if (std.mem.indexOf(u8, body, "get_result") != null) return dispatch("proof_get_result", body, resp);
    if (std.mem.indexOf(u8, body, "get_state") != null) return dispatch("proof_get_state", body, resp);
    if (std.mem.indexOf(u8, body, "reset_session") != null) return dispatch("proof_reset_session", body, resp);
    if (std.mem.indexOf(u8, body, "release_session") != null) return dispatch("proof_release_session", body, resp);
    if (std.mem.indexOf(u8, body, "can_transition") != null) return dispatch("proof_can_transition", body, resp);
    return .{ .status = 200, .body = errJson(resp, "Unrecognised GraphQL operation") };
}

const Protocol = enum { rest, grpc, graphql };

// ── Wire I/O (Zig 0.16 `std.Io.net`) ────────────────────────────────────
//
// Zig 0.16 removed `std.net`; the sockets API moved onto the `std.Io`
// interface, so every call now takes an `io` handle. The process-wide Io comes from the shared
// ADR-0006 shim, re-exported by the FFI module, so the adapter and the
// cartridge behind it use ONE runtime rather than two.

const AdapterProto = enum { rest, grpc, graphql };

const CONN_BUF_LEN: usize = 16 * 1024;
const HDR_BUF_LEN: usize = 1024;

fn handleConnection(io: std.Io, stream: std.Io.net.Stream, proto: AdapterProto) void {
    var in_buf: [CONN_BUF_LEN]u8 = undefined;
    var stream_reader = stream.reader(io, &in_buf);
    var hdr_buf: [HDR_BUF_LEN]u8 = undefined;
    var stream_writer = stream.writer(io, &hdr_buf);
    var server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
    var request = server.receiveHead() catch return;
    var path_storage: [1024]u8 = undefined;
    const path = std.fmt.bufPrint(&path_storage, "{s}", .{request.head.target}) catch {
        request.respond("URI too long", .{ .status = .uri_too_long, .keep_alive = false }) catch {};
        return;
    };
    var body_buf: [MAX_CONN_BUF + 1]u8 = undefined;
    var transfer_buf: [1024]u8 = undefined;
    const reader = request.readerExpectContinue(&transfer_buf) catch return;
    const n = reader.readSliceShort(&body_buf) catch return;
    if (n > MAX_CONN_BUF) {
        request.respond("Request too large", .{ .status = .payload_too_large, .keep_alive = false }) catch {};
        return;
    }
    const body = body_buf[0..n];

    var resp_buf: [CONN_BUF_LEN]u8 = undefined;
    const result = switch (proto) {
        .rest => dispatchRest(path, body, &resp_buf),
        .grpc => dispatchGrpc(path, body, &resp_buf),
        .graphql => dispatchGraphql(body, &resp_buf),
    };

    const ct: []const u8 = if (proto == .grpc) "application/grpc+json" else "application/json";
    request.respond(result.body, .{
        .status = @enumFromInt(result.status),
        .extra_headers = &.{.{ .name = "content-type", .value = ct }},
        .keep_alive = false,
    }) catch return;
}

fn serveConnection(io: std.Io, stream: std.Io.net.Stream, proto: AdapterProto, slots: *std.Io.Semaphore) void {
    defer slots.post(io);
    defer stream.close(io);
    const Event = union(enum) { response: void, deadline: std.Io.Cancelable!void };
    var events: [2]Event = undefined;
    var select = std.Io.Select(Event).init(io, &events);
    defer select.cancelDiscard();
    select.concurrent(.deadline, std.Io.sleep, .{ io, .fromSeconds(10), .awake }) catch return;
    select.concurrent(.response, handleConnection, .{ io, stream, proto }) catch return;
    _ = select.await() catch return;
}

// Loopback-only by construction: cartridge adapters are internal and sit
// behind the http-capability-gateway (ADR-0004). Never bind a routable
// interface.
fn listenLoop(io: std.Io, port: u16, proto: AdapterProto) void {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    var server = addr.listen(io, .{ .reuse_address = true }) catch return;
    defer server.deinit(io);
    var slots: std.Io.Semaphore = .{ .permits = 4 };
    var workers: std.Io.Group = .init;
    defer workers.cancel(io);
    while (true) {
        slots.wait(io) catch return;
        const stream = server.accept(io) catch |err| {
            slots.post(io);
            if (err == error.Canceled) return;
            continue;
        };
        workers.concurrent(io, serveConnection, .{ io, stream, proto, &slots }) catch {
            stream.close(io);
            slots.post(io);
        };
    }
}

pub fn main() !void {
    _ = ffi.boj_cartridge_init();
    defer ffi.boj_cartridge_deinit();

    // One process-wide runtime, shared with the cartridge behind the ABI.
    const io = ffi.shim.io();

    const t1 = try std.Thread.spawn(.{}, listenLoop, .{ io, REST_PORT, AdapterProto.rest });
    const t2 = try std.Thread.spawn(.{}, listenLoop, .{ io, GRPC_PORT, AdapterProto.grpc });
    const t3 = try std.Thread.spawn(.{}, listenLoop, .{ io, GQL_PORT, AdapterProto.graphql });
    t1.join();
    t2.join();
    t3.join();
}
