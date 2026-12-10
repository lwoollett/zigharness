//! A tiny MCP v2 server for the integration test. Speaks exactly what
//! mcp.zig speaks: newline-delimited JSON-RPC over stdio, modern-era
//! `_meta` on every request, `server/discover` + `tools/list` +
//! `tools/call` (one echo tool). Reads one line at a time; exits at EOF.
const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const alloc = init.arena.allocator();
    const io = init.io;
    var in_buf: [8192]u8 = undefined;
    var fr = std.Io.File.stdin().reader(io, &in_buf);
    const r = &fr.interface;

    while (true) {
        const line_opt = r.takeDelimiter('\n') catch break;
        const line = line_opt orelse break; // EOF: shutdown signal
        const trimmed = std.mem.trim(u8, line, " \r");
        if (trimmed.len == 0) continue;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, trimmed, .{}) catch {
            try writeJson(io, "{{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{{\"code\":-32700,\"message\":\"parse error\"}}}}\n");
            continue;
        };
        if (parsed != .object) continue;
        const obj = parsed.object;
        // Notifications (no id) get no reply.
        const id_v = obj.get("id") orelse continue;
        const id = switch (id_v) {
            .integer => |n| n,
            else => continue,
        };
        const method_v = obj.get("method") orelse continue;
        if (method_v != .string) continue;
        const method = method_v.string;

        if (std.mem.eql(u8, method, "server/discover")) {
            var aw: std.Io.Writer.Allocating = .init(alloc);
            defer aw.deinit();
            try aw.writer.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"resultType\":\"complete\"," ++
                    "\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{{\"tools\":{{}}}}," ++
                    "\"_meta\":{{\"io.modelcontextprotocol/serverInfo\":{{\"name\":\"echo-test-server\",\"version\":\"0.1.0\"}}}}," ++
                    "\"instructions\":\"Echo server for tests.\"}}}}\n",
                .{id},
            );
            try writeJson(io, aw.written());
        } else if (std.mem.eql(u8, method, "tools/list")) {
            var aw: std.Io.Writer.Allocating = .init(alloc);
            defer aw.deinit();
            try aw.writer.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"resultType\":\"complete\",\"tools\":[" ++
                    "{{\"name\":\"echo\",\"description\":\"Echo the text back.\"," ++
                    "\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"text\":{{\"type\":\"string\"}}}},\"required\":[\"text\"]}}}}," ++
                    "{{\"name\":\"boom\",\"description\":\"Always fails.\"," ++
                    "\"inputSchema\":{{\"type\":\"object\",\"properties\":{{}}}}}}" ++
                    "]}}}}\n",
                .{id},
            );
            try writeJson(io, aw.written());
        } else if (std.mem.eql(u8, method, "tools/call")) {
            const params = obj.get("params") orelse continue;
            if (params != .object) continue;
            const name = if (params.object.get("name")) |n|
                (if (n == .string) n.string else "")
            else
                "";
            if (std.mem.eql(u8, name, "echo")) {
                var text: []const u8 = "";
                if (params.object.get("arguments")) |a| {
                    if (a == .object) {
                        if (a.object.get("text")) |t| {
                            if (t == .string) text = t.string;
                        }
                    }
                }
                var aw: std.Io.Writer.Allocating = .init(alloc);
                defer aw.deinit();
                try aw.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"resultType\":\"complete\"," ++
                    "\"content\":[{{\"type\":\"text\",\"text\":", .{id});
                try std.json.Stringify.value(text, .{}, &aw.writer);
                try aw.writer.writeAll("}],\"isError\":false}}\n");
                try writeJson(io, aw.written());
            } else {
                var aw: std.Io.Writer.Allocating = .init(alloc);
                defer aw.deinit();
                try aw.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"resultType\":\"complete\"," ++
                    "\"content\":[{{\"type\":\"text\",\"text\":\"boom called\"}}],\"isError\":true}}}}\n", .{id});
                try writeJson(io, aw.written());
            }
        } else {
            var aw: std.Io.Writer.Allocating = .init(alloc);
            defer aw.deinit();
            try aw.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"method not found\"}}}}\n", .{id});
            try writeJson(io, aw.written());
        }
    }
    return 0;
}

var out_buf: [4096]u8 = undefined;
var stdout_fw: ?std.Io.File.Writer = null;

fn writeJson(io: std.Io, bytes: []const u8) !void {
    if (stdout_fw == null) stdout_fw = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &stdout_fw.?.interface;
    try w.writeAll(bytes);
    try w.flush();
}


// rebuilt
