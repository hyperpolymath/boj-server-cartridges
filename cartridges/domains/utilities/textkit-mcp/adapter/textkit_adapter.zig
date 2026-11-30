// SPDX-License-Identifier: MPL-2.0
// Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
//
// Textkit's internal, stateless protocol bridge. All tool execution uses
// the same ADR-0006 FFI as the BoJ host. See README.adoc for wire formats.

const std = @import("std");
const ffi = @import("textkit_ffi");

const PORT: u16 = 9109;
const MAX_BODY = 16 * 1024;
const Response = struct {
    status: std.http.Status,
    body: []const u8,
    sse: bool = false,
};

fn failure(status: std.http.Status, body: []const u8) Response {
    return .{ .status = status, .body = body };
}

// Textkit has auth=none and no exposure predicate in its Idris2 ABI.
// Its adapter is nevertheless internal-only under ADR-0004. The listener
// below supplies the local-caller fact; an HTTP header cannot override it.
fn transactionAllowed(is_local: bool) bool {
    return is_local;
}

fn dispatch(tool: []const u8, args: []const u8, out: []u8) Response {
    var tool_z: [128]u8 = undefined;
    if (tool.len == 0 or tool.len >= tool_z.len or std.mem.indexOfScalar(u8, tool, 0) != null)
        return failure(.bad_request, "{\"error\":\"invalid-tool\"}");
    @memcpy(tool_z[0..tool.len], tool);
    tool_z[tool.len] = 0;

    var args_z: [MAX_BODY + 1]u8 = undefined;
    const json = if (args.len == 0) "{}" else args;
    if (json.len > MAX_BODY) return failure(.payload_too_large, "{\"error\":\"args-too-large\"}");
    if (std.mem.indexOfScalar(u8, json, 0) != null)
        return failure(.bad_request, "{\"error\":\"invalid-args\"}");
    @memcpy(args_z[0..json.len], json);
    args_z[json.len] = 0;

    var len = out.len;
    return switch (ffi.boj_cartridge_invoke(&tool_z, &args_z, out.ptr, &len)) {
        ffi.shim.RC_SUCCESS => .{ .status = .ok, .body = out[0..len] },
        ffi.shim.RC_UNKNOWN_TOOL => failure(.not_found, "{\"error\":\"unknown-tool\"}"),
        ffi.shim.RC_BAD_ARGS => failure(.bad_request, "{\"error\":\"bad-args\"}"),
        ffi.shim.RC_AUTH_DENIED => failure(.forbidden, "{\"error\":\"auth-denied\"}"),
        ffi.shim.RC_BUFFER_TOO_SMALL => failure(.internal_server_error, "{\"error\":\"buffer-too-small\"}"),
        else => failure(.internal_server_error, "{\"error\":\"invoke-failed\"}"),
    };
}

fn jsonString(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

// Deliberately a compatibility surface, not a GraphQL implementation:
// one unaliased field, with arguments in the JSON variables object.
fn graphqlTool(query: []const u8) ?[]const u8 {
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n{}");
    const first = tokens.next() orelse return null;
    const tool = if (std.mem.eql(u8, first, "query") or std.mem.eql(u8, first, "mutation"))
        tokens.next() orelse return null
    else
        first;
    if (tokens.next() != null) return null;
    const open = std.mem.indexOfScalar(u8, query, '{') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, query, '}') orelse return null;
    const prefix = std.mem.trim(u8, query[0..open], " \t\r\n");
    if (prefix.len != 0 and !std.mem.eql(u8, prefix, "query") and !std.mem.eql(u8, prefix, "mutation")) return null;
    if (close <= open or !std.mem.eql(u8, std.mem.trim(u8, query[open + 1 .. close], " \t\r\n"), tool) or
        std.mem.trim(u8, query[close + 1 ..], " \t\r\n").len != 0) return null;
    for (tool) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return null;
    return tool;
}

fn route(method: std.http.Method, target: []const u8, body: []const u8, is_local: bool, out: []u8) Response {
    if (!transactionAllowed(is_local)) return failure(.forbidden, "{\"error\":\"internal-only\"}");
    if (std.mem.eql(u8, target, "/health") or std.mem.eql(u8, target, "/status")) {
        if (method != .GET and method != .HEAD) return failure(.method_not_allowed, "{\"error\":\"method-not-allowed\"}");
        return .{ .status = .ok, .body = "{\"success\":true,\"state\":\"ready\",\"service\":\"textkit-mcp\"}" };
    }
    const query_at = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..query_at];
    const is_sse = std.mem.eql(u8, path, "/sse");
    const is_graphql = std.mem.eql(u8, path, "/graphql");
    const is_invoke = std.mem.eql(u8, path, "/invoke") or is_sse;
    const tool_prefix = "/tools/";
    const grpc_prefix = "/grpc/Textkit/";
    const prefix: ?[]const u8 = if (std.mem.startsWith(u8, path, tool_prefix)) tool_prefix else if (std.mem.startsWith(u8, path, grpc_prefix)) grpc_prefix else null;
    if (!is_invoke and !is_graphql and prefix == null) return failure(.not_found, "{\"error\":\"route-not-found\"}");
    if (method != .POST) return failure(.method_not_allowed, "{\"error\":\"method-not-allowed\"}");

    // Direct routes preserve the cartridge's own argument semantics,
    // including its documented optional text field and empty-body default.
    if (prefix) |p| {
        if (query_at != target.len or std.mem.indexOfScalar(u8, path[p.len..], '/') != null)
            return failure(.not_found, "{\"error\":\"route-not-found\"}");
        return dispatch(path[p.len..], body, out);
    }
    if (is_invoke and query_at != target.len) {
        const query = target[query_at + 1 ..];
        if (!std.mem.startsWith(u8, query, "tool=") or std.mem.indexOfScalar(u8, query, '&') != null)
            return failure(.bad_request, "{\"error\":\"invalid-tool-query\"}");
        var result = dispatch(query[5..], body, out);
        result.sse = is_sse;
        return result;
    }
    if (query_at != target.len) return failure(.bad_request, "{\"error\":\"invalid-query\"}");

    var arena: [256 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena);
    const allocator = fba.allocator();
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch
        return failure(.bad_request, "{\"error\":\"invalid-envelope\"}");
    defer parsed.deinit();
    if (parsed.value != .object) return failure(.bad_request, "{\"error\":\"invalid-envelope\"}");
    const tool = if (is_graphql)
        graphqlTool(jsonString(parsed.value, "query") orelse return failure(.bad_request, "{\"error\":\"missing-query\"}")) orelse
            return failure(.bad_request, "{\"error\":\"unsupported-query\"}")
    else
        jsonString(parsed.value, "tool") orelse return failure(.bad_request, "{\"error\":\"missing-tool\"}");
    const args_value = parsed.value.object.get(if (is_graphql) "variables" else "args");
    const args = if (args_value) |value| blk: {
        if (value != .object) return failure(.bad_request, "{\"error\":\"invalid-args\"}");
        break :blk std.json.Stringify.valueAlloc(allocator, value, .{}) catch
            return failure(.payload_too_large, "{\"error\":\"args-too-large\"}");
    } else if (is_graphql) "{}" else body;
    var result = dispatch(tool, args, out);
    result.sse = is_sse;
    return result;
}

fn respond(request: *std.http.Server.Request, result: Response) !void {
    var sse_buf: [4352]u8 = undefined;
    const body = if (result.sse) try std.fmt.bufPrint(&sse_buf, "event: {s}\ndata: {s}\n\nevent: done\ndata: {{}}\n\n", .{
        if (result.status == .ok) "result" else "error", result.body,
    }) else result.body;
    try request.respond(body, .{
        .status = result.status,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = if (result.sse) "text/event-stream" else "application/json" }},
    });
}

// std.http handles fragmented headers/bodies and chunked transfer encoding.
// Copy target before readerExpectContinue invalidates Head's string slices.
fn serve(reader: *std.Io.Reader, writer: *std.Io.Writer) !void {
    var server = std.http.Server.init(reader, writer);
    var request = try server.receiveHead();
    var target_buf: [2048]u8 = undefined;
    const target_len = request.head.target.len;
    if (target_len > target_buf.len) return respond(&request, failure(.uri_too_long, "{\"error\":\"target-too-long\"}"));
    @memcpy(target_buf[0..target_len], request.head.target);
    if (request.head.transfer_compression != .identity)
        return respond(&request, failure(.unsupported_media_type, "{\"error\":\"unsupported-content-encoding\"}"));
    if (request.head.transfer_encoding != .none and request.head.content_length != null)
        return respond(&request, failure(.bad_request, "{\"error\":\"ambiguous-body-framing\"}"));
    if ((request.head.content_length orelse 0) > MAX_BODY)
        return respond(&request, failure(.payload_too_large, "{\"error\":\"body-too-large\"}"));
    const method = request.head.method;
    const content_length = request.head.content_length;
    const has_body = content_length != null or request.head.transfer_encoding != .none;
    var body_buf: [MAX_BODY + 1]u8 = undefined;
    var body_reader_buf: [1024]u8 = undefined;
    const body_reader = try request.readerExpectContinue(&body_reader_buf);
    const body_len = if (has_body) body_reader.readSliceShort(&body_buf) catch
        return respond(&request, failure(.bad_request, "{\"error\":\"incomplete-body\"}")) else 0;
    if (body_len > MAX_BODY) return respond(&request, failure(.payload_too_large, "{\"error\":\"body-too-large\"}"));
    if (method.requestHasBody() and content_length != null and body_len != content_length.?)
        return respond(&request, failure(.bad_request, "{\"error\":\"incomplete-body\"}"));
    var out: [4096]u8 = undefined;
    try respond(&request, route(method, target_buf[0..target_len], body_buf[0..body_len], true, &out));
}

fn handleConnection(io: std.Io, stream: std.Io.net.Stream) void {
    defer stream.close(io);
    var read_buf: [8192]u8 = undefined;
    var write_buf: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);
    serve(&reader.interface, &writer.interface) catch {};
}

pub fn main() !void {
    if (ffi.boj_cartridge_init() != 0) return error.CartridgeInitFailed;
    defer ffi.boj_cartridge_deinit();
    const io = ffi.shim.io();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(PORT) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    std.log.info("textkit-mcp internal adapter on 127.0.0.1:{d}", .{PORT});
    while (true) {
        const stream = try server.accept(io);
        const thread = std.Thread.spawn(.{}, handleConnection, .{ io, stream }) catch |err| {
            stream.close(io);
            return err;
        };
        thread.detach();
    }
}

test "REST invokes the actual Textkit FFI and passes its result unchanged" {
    var out: [4096]u8 = undefined;
    for ([_][]const u8{ "/tools/encode_base64", "/invoke?tool=encode_base64", "/grpc/Textkit/encode_base64" }) |path| {
        const result = route(.POST, path, "{\"text\":\"hello world\"}", true, &out);
        try std.testing.expectEqual(.ok, result.status);
        try std.testing.expectEqualStrings("{\"base64\":\"aGVsbG8gd29ybGQ=\"}", result.body);
    }
}

test "envelopes extract args and preserve optional text" {
    var out: [4096]u8 = undefined;
    const result = route(.POST, "/invoke", "{\"tool\":\"encode_base64\",\"args\":{\"text\":\"hello world\"}}", true, &out);
    try std.testing.expectEqualStrings("{\"base64\":\"aGVsbG8gd29ybGQ=\"}", result.body);
    for ([_][]const u8{ "{\"tool\":\"encode_base64\"}", "{\"tool\":\"encode_base64\",\"args\":{}}" }) |body| {
        try std.testing.expectEqualStrings("{\"base64\":\"\"}", route(.POST, "/invoke", body, true, &out).body);
    }
    try std.testing.expectEqualStrings("{\"base64\":\"\"}", route(.POST, "/tools/encode_base64", "", true, &out).body);
}

test "manifest tool executes and JSON escapes cannot confuse envelope routing" {
    const manifest = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("cartridge_manifest"), .{});
    defer manifest.deinit();
    const tools = manifest.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("encode_base64", tools[0].object.get("name").?.string);
    var out: [4096]u8 = undefined;
    try std.testing.expectEqual(.ok, dispatch(tools[0].object.get("name").?.string, "{}", &out).status);
    const escaped = route(.POST, "/invoke", "{\"tool\":\"encode_\\u0062ase64\",\"args\":{\"text\":\"hello world\",\"tool\":\"unknown\"}}", true, &out);
    try std.testing.expectEqualStrings("{\"base64\":\"aGVsbG8gd29ybGQ=\"}", escaped.body);
    try std.testing.expectEqual(.not_found, route(.POST, "/invoke", "{\"tool\":\"unknown\",\"args\":{\"tool\":\"encode_base64\"}}", true, &out).status);
    try std.testing.expectEqual(.bad_request, route(.POST, "/invoke", "{\"args\":{\"tool\":\"encode_base64\"}}", true, &out).status);
}

test "SSE and GraphQL compatibility routes use the same FFI dispatch" {
    var out: [4096]u8 = undefined;
    const sse = route(.POST, "/sse", "{\"tool\":\"encode_base64\",\"text\":\"hello world\"}", true, &out);
    try std.testing.expect(sse.sse);
    try std.testing.expectEqualStrings("{\"base64\":\"aGVsbG8gd29ybGQ=\"}", sse.body);
    const gql = route(.POST, "/graphql", "{\"query\":\"mutation { encode_base64 }\",\"variables\":{\"text\":\"hello world\"}}", true, &out);
    try std.testing.expectEqualStrings("{\"base64\":\"aGVsbG8gd29ybGQ=\"}", gql.body);
}

test "unknown tools including former Gossamer stubs fail through the FFI" {
    var out: [4096]u8 = undefined;
    for ([_][]const u8{ "/tools/no_such_tool", "/tools/gossamer_get_version", "/grpc/Textkit/unknown" }) |path| {
        const result = route(.POST, path, "{}", true, &out);
        try std.testing.expectEqual(.not_found, result.status);
        try std.testing.expectEqualStrings("{\"error\":\"unknown-tool\"}", result.body);
    }
}

test "routes and envelope parsing cannot invoke a tool by substring or NUL" {
    var out: [4096]u8 = undefined;
    for ([_][]const u8{ "/invoke_extra", "/tools/encode_base64/extra", "/grpc/Other/encode_base64" }) |path|
        try std.testing.expectEqual(.not_found, route(.POST, path, "{}", true, &out).status);
    for ([_][]const u8{ "{", "[]", "{}", "{\"tool\":\"encode_base64\\u0000unknown\"}", "{\"tool\":\"encode_base64\",\"args\":null}" }) |body|
        try std.testing.expectEqual(.bad_request, route(.POST, "/invoke", body, true, &out).status);
    try std.testing.expectEqual(.bad_request, route(.POST, "/graphql", "{\"query\":\"{ unknown encode_base64 }\"}", true, &out).status);
    try std.testing.expect(graphqlTool("} { encode_base64 }") == null);
    try std.testing.expect(graphqlTool("query} { encode_base64 }") == null);
    try std.testing.expectEqual(.method_not_allowed, route(.GET, "/invoke?tool=encode_base64", "{}", true, &out).status);
}

test "transaction gate precedes dispatch and health names Textkit" {
    var out: [4096]u8 = undefined;
    try std.testing.expectEqual(.forbidden, route(.POST, "/tools/encode_base64", "{}", false, &out).status);
    try std.testing.expectEqualStrings("{\"success\":true,\"state\":\"ready\",\"service\":\"textkit-mcp\"}", route(.GET, "/health", "", true, &out).body);
}

test "HTTP parser reads a chunked request and writes the actual result" {
    var reader = std.Io.Reader.fixed("POST /tools/encode_base64 HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n16\r\n{\"text\":\"hello world\"}\r\n0\r\n\r\n");
    var storage: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try serve(&reader, &writer);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), "\r\n\r\n{\"base64\":\"aGVsbG8gd29ybGQ=\"}"));
}

test "HTTP parser rejects oversized bodies without invoking the cartridge" {
    var reader = std.Io.Reader.fixed("POST /tools/encode_base64 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 16385\r\n\r\n");
    var storage: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try serve(&reader, &writer);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "HTTP/1.1 413 "));
    try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), "{\"error\":\"body-too-large\"}"));
}

test "HTTP rejects truncated bodies and frames SSE error events" {
    var truncated = std.Io.Reader.fixed("POST /tools/encode_base64 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 22\r\n\r\n{\"text\":");
    var storage: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try serve(&truncated, &writer);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "HTTP/1.1 400 "));
    var sse = std.Io.Reader.fixed("POST /sse?tool=unknown HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n{}");
    writer = std.Io.Writer.fixed(&storage);
    try serve(&sse, &writer);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "HTTP/1.1 404 "));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "content-type: text/event-stream\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), "event: error\ndata: {\"error\":\"unknown-tool\"}\n\nevent: done\ndata: {}\n\n"));
}

test "HTTP rejects compressed arguments and malformed chunk framing" {
    for ([_][]const u8{
        "POST /tools/encode_base64 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\nContent-Encoding: gzip\r\n\r\n{}",
        "POST /tools/encode_base64 HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n",
        "POST /tools/encode_base64 HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\n",
    }, 0..) |wire, i| {
        var reader = std.Io.Reader.fixed(wire);
        var storage: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        try serve(&reader, &writer);
        try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), if (i == 0) "HTTP/1.1 415 " else "HTTP/1.1 400 "));
    }
}
