//! MCP client — protocol "v2" only (the modern 2026-07-28 spec).
//! No `initialize` handshake: every request carries its identity and
//! protocol version inline in `_meta`; `server/discover` is the probe,
//! `tools/list` + `tools/call` are mapped onto the harness's own tool
//! types. Transport is stdio: the server is a subprocess, one
//! newline-delimited JSON-RPC message per line, nothing but MCP
//! messages on its stdout. No v1/legacy fallbacks — a server that
//! answers the probe with an unrecognized error is a dead server.
const std = @import("std");
const llm = @import("llm.zig");

/// The only protocol version this client speaks.
pub const protocol_version = "2026-07-28";
const meta_protocol = "io.modelcontextprotocol/protocolVersion";
const meta_client_info = "io.modelcontextprotocol/clientInfo";
const meta_client_caps = "io.modelcontextprotocol/clientCapabilities";
const result_complete = "complete";
const err_unsupported_version = -32022;

/// How long a server may take to answer while it starts: long enough for
/// one that is downloaded first (`npx`), short of looking like a hang.
const start_timeout_ms: i64 = 60_000;
/// How long one tool call may take, as for `bash`.
const call_timeout_ms: i64 = 600_000;
/// A line longer than this is a server run wild, not a reply.
const max_line_bytes: usize = 16 * 1024 * 1024;

pub const McpError = error{
    SpawnFailed,
    ProtocolError,
    UnsupportedProtocolVersion,
    BadJson,
    OutOfMemory,
    /// The server did not answer in time.
    Timeout,
    /// The user interrupted the turn while the server was working.
    Interrupted,
} || std.Io.Writer.Error;

pub const ServerInfo = struct {
    name: []const u8,
    version: []const u8,
};

/// Config for one server: a name and how to launch it. The child
/// inherits the harness's environment and working directory; its
/// stderr passes through to the harness's stderr for debugging.
pub const ServerConfig = struct {
    name: []const u8,
    argv: []const []const u8,
};

/// A live connection to one MCP server. All request/response I/O is
/// synchronous on the calling thread, but never blocks for long without
/// looking at `interrupt` and the timeout: a server that hangs must not
/// hang the harness. Notifications from the server are read and skipped.
/// Strings the harness keeps are duped into `alloc`.
pub const Connection = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    /// Server's own identity, from the discover result ("" when absent).
    info: ServerInfo,
    /// The config name this connection came from; prefixes tool names.
    server_name: []const u8,
    /// Optional server `instructions`, for the system prompt.
    instructions: []const u8 = "",
    /// Tools from tools/list, renamed `<server>__<tool>` so two servers
    /// cannot collide.
    tools: []llm.Tool,
    /// Original MCP tool name for each entry of `tools`.
    tool_names: [][]const u8,
    next_id: i64 = 1,
    closed: bool = false,
    /// A timed-out call leaves the wire in an unknown state — a stale
    /// reply or a dead server. The connection answers ProtocolError from
    /// then on; the caller reconnects for a fresh process.
    broken: bool = false,
    /// Set to give up on the request in flight; the turn points it at its
    /// own flag.
    interrupt: ?*std.atomic.Value(bool) = null,
    /// How long one request may take in all.
    timeout_ms: i64 = start_timeout_ms,
    /// Read from the server and not yet used up. It outlives a request:
    /// one read can bring in the start of the next message.
    inbox: std.ArrayList(u8) = .empty,
    /// How much of `inbox` the line last handed out takes up.
    used: usize = 0,

    /// Close stdin (the stdio shutdown signal), wait for the exit, and
    /// SIGKILL if wait fails. Idempotent; safe on error paths.
    ///
    /// wait() cleans up (closes) the child's pipe fds itself, so this
    /// must not close them again first — a double close is a BADF
    /// panic in std.Io.Threaded, not a benign errno.
    pub fn deinit(self: *Connection) void {
        if (self.closed) return;
        self.closed = true;
        if (self.child.id) |id| {
            const pid: std.posix.pid_t = @intCast(id);
            // The child exits at EOF on its stdin only if IT closed; a
            // wedged server never does. TERM → a grace slice → KILL, so
            // the child is dead before the one blocking wait() that
            // reaps — it cannot hang on a live child, and it closes the
            // pipes. (The old reaper called std.os.linux.waitpid — a
            // Linux syscall number — which is SIGSYS on macOS and
            // crashed the test runner at the first teardown.)
            std.posix.kill(pid, .TERM) catch {};
            (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .boot } }).sleep(self.io) catch {};
            std.posix.kill(pid, .KILL) catch {};
            _ = self.child.wait(self.io) catch {};
        }
    }

    fn requestId(self: *Connection) i64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    /// Send one request and wait for the matching response, skipping
    /// (and ignoring) any notifications that arrive first. Returns the
    /// raw `result` JSON object; a JSON-RPC error reply is McpError.
    pub fn request(self: *Connection, method: []const u8, params_json: []const u8) McpError!std.json.Value {
        if (self.broken) return error.ProtocolError;
        const deadline = nowMs(self.io) + self.timeout_ms;
        const id = self.requestId();
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":", .{id});
        try std.json.Stringify.value(method, .{}, w);
        try w.writeAll(",\"params\":");
        try w.writeAll(if (params_json.len > 0) params_json else "{}");
        try w.writeAll("}\n");
        self.send(aw.written(), deadline) catch |e| {
            // A send that gave up mid-message leaves the server reading
            // a partial request: every later reply would be shifted.
            if (e == error.Timeout) self.broken = true;
            return e;
        };
        return self.waitResponse(id, deadline) catch |e| {
            // A response timeout on a server that has stopped or died
            // means the wire is unusable — every later call would just
            // time out again. A live-but-slow server keeps running and
            // draining: not broken.
            if (e == error.Timeout and self.childNotRunning()) self.broken = true;
            return e;
        };
    }

    /// True when the server process is stopped (job-control STOP) or
    /// exited but unreaped. A merely slow server stays runnable: false.
    fn childNotRunning(self: *Connection) bool {
        const id = self.child.id orelse return true;
        const pid: std.posix.pid_t = @intCast(id);
        var buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "/proc/{d}/stat", .{pid}) catch return false;
        var stat: [256]u8 = undefined;
        const n = blk: {
            const file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch
                return true; // no /proc entry: the process is gone (and unreaped)
            defer file.close(self.io);
            var r = file.reader(self.io, &.{});
            const read = r.interface.readSliceShort(&stat) catch break :blk 0;
            break :blk read;
        };
        if (n == 0) return true;
        // Field 3 (state) sits after the comm paren: ") " then one char.
        const close_paren = std.mem.indexOf(u8, stat[0..n], ") ") orelse return false;
        const state = stat[close_paren + 2 .. close_paren + 3];
        return state[0] == 'T' or state[0] == 'Z';
    }

    /// Write a whole message. A server that has stopped reading lets the
    /// pipe fill, so go by what it has room for: a pipe that polls
    /// writable takes 512 bytes (the least POSIX allows `PIPE_BUF` to be)
    /// without blocking.
    fn send(self: *Connection, message: []const u8, deadline: i64) McpError!void {
        const stdin = self.child.stdin orelse return error.ProtocolError;
        var rest = message;
        while (rest.len > 0) {
            self.waitReady(stdin, std.posix.POLL.OUT, deadline) catch |e| {
                // Half a message is on its way, and whatever came after
                // would be read as the rest of it: this server is done.
                if (rest.len < message.len) self.deinit();
                return e;
            };
            const part = rest[0..@min(rest.len, 512)];
            stdin.writeStreamingAll(self.io, part) catch return error.ProtocolError;
            rest = rest[part.len..];
        }
    }

    /// Wait until `file` can be read or written without blocking.
    fn waitReady(self: *Connection, file: std.Io.File, events: i16, deadline: i64) McpError!void {
        while (true) {
            if (self.interrupt) |flag| if (flag.load(.acquire)) return error.Interrupted;
            if (nowMs(self.io) >= deadline) return error.Timeout;
            var fds = [1]std.posix.pollfd{.{ .fd = file.handle, .events = events, .revents = 0 }};
            const ready = std.posix.poll(&fds, 100) catch return error.ProtocolError;
            if (ready > 0) return;
        }
    }

    /// The next line from the server, valid until the next call.
    fn nextLine(self: *Connection, deadline: i64) McpError![]const u8 {
        const stdout = self.child.stdout orelse return error.ProtocolError;
        self.inbox.replaceRangeAssumeCapacity(0, self.used, &.{});
        self.used = 0;
        var seen: usize = 0;
        while (true) {
            if (std.mem.indexOfScalarPos(u8, self.inbox.items, seen, '\n')) |end| {
                self.used = end + 1;
                return self.inbox.items[0..end];
            }
            seen = self.inbox.items.len;
            if (seen > max_line_bytes) return error.ProtocolError;
            try self.waitReady(stdout, std.posix.POLL.IN, deadline);
            var buf: [16 * 1024]u8 = undefined;
            const n = std.posix.read(stdout.handle, &buf) catch return error.ProtocolError;
            if (n == 0) return error.ProtocolError; // EOF before a response
            try self.inbox.appendSlice(self.alloc, buf[0..n]);
        }
    }

    pub fn discover(self: *Connection) McpError!void {
        return connDiscover(self);
    }

    pub fn listTools(self: *Connection) McpError!void {
        return connListTools(self);
    }

    fn waitResponse(self: *Connection, want_id: i64, deadline: i64) McpError!std.json.Value {
        while (true) {
            const trimmed = std.mem.trim(u8, try self.nextLine(deadline), " \r\n");
            if (trimmed.len == 0) continue;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, self.alloc, trimmed, .{}) catch
                return error.BadJson;
            if (parsed != .object) return error.BadJson;
            const obj = parsed.object;
            const rid: std.json.Value = obj.get("id") orelse .null;
            // A late answer to a request that was given up on is not an
            // answer to this one, error or not. (String ids are never
            // ours.) An error with no id is about a message the server
            // could not read, and the last one it was sent is this.
            const ours = rid == .integer and rid.integer == want_id;
            if (obj.get("error")) |e| if (ours or rid == .null) return rpcError(e);
            if (!ours) continue;
            const result = obj.get("result") orelse return error.ProtocolError;
            if (result != .object) return error.BadJson;
            // resultType absent means complete (spec's leniency rule).
            if (result.object.get("resultType")) |rt| {
                if (rt != .string or !std.mem.eql(u8, rt.string, result_complete)) {
                    return error.ProtocolError;
                }
            }
            // (trace removed)
            return result;
        }
    }

    fn rpcError(e: std.json.Value) McpError {
        if (e != .object) return error.ProtocolError;
        const code = e.object.get("code") orelse return error.ProtocolError;
        if (code == .integer and code.integer == err_unsupported_version) {
            return error.UnsupportedProtocolVersion;
        }
        return error.ProtocolError;
    }
};

/// Launch `argv`, probe with `server/discover` (the modern-era probe;
/// no v1/legacy fallbacks), then `tools/list`. On success all strings
/// live in `alloc`; on error the child is always cleaned up.
pub fn connect(
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: ServerConfig,
) McpError!Connection {
    const child = std.process.spawn(io, .{
        .argv = cfg.argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
        .pgid = 0,
    }) catch return error.SpawnFailed;

    var conn = Connection{
        .alloc = alloc,
        .io = io,
        .child = child,
        .info = .{ .name = "", .version = "" },
        .server_name = cfg.name,
        .tools = &.{},
        .tool_names = &.{},
    };
    errdefer conn.deinit();

    try conn.discover();
    try conn.listTools();
    conn.timeout_ms = call_timeout_ms;
    return conn;
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// The `_meta` block every modern request must carry: our protocol
/// version, identity, and (empty) capabilities.
fn metaJson(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("\"_meta\":{{\"{s}\":\"{s}\",\"{s}\":{{\"name\":\"zigharness\",\"version\":\"0.1.0\"}},\"{s}\":{{}}}}", .{
        meta_protocol, protocol_version, meta_client_info, meta_client_caps,
    });
}

fn connRequest(conn: *Connection, method: []const u8, inner: []const u8) McpError!std.json.Value {
    // inner is the params content WITHOUT the wrapping _meta; build
    // params = { <inner><, "_meta":...> } — the comma lives on the
    // _meta side so an empty inner produces `{ "_meta":... }`.
    var aw: std.Io.Writer.Allocating = .init(conn.alloc);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{");
    if (inner.len > 0) {
        try w.writeAll(inner);
        try w.writeByte(',');
    }
    try metaJson(w);
    try w.writeAll("}");
    return conn.request(method, aw.written());
}

fn dupesque(alloc: std.mem.Allocator, v: ?std.json.Value) ![]const u8 {
    const s = if (v) |x| (switch (x) {
        .string => |str| str,
        else => "",
    }) else "";
    return alloc.dupe(u8, s);
}

fn connDiscover(conn: *Connection) McpError!void {
    const result = try connRequest(conn, "server/discover", "");
    const versions = result.object.get("supportedVersions") orelse return error.ProtocolError;
    if (versions != .array) return error.ProtocolError;
    var ok = false;
    for (versions.array.items) |v| {
        if (v == .string and std.mem.eql(u8, v.string, protocol_version)) ok = true;
    }
    if (!ok) return error.UnsupportedProtocolVersion;
    // serverInfo rides in the result's own `_meta`.
    var name: []const u8 = "";
    var version: []const u8 = "";
    if (result.object.get("_meta")) |m| {
        if (m == .object) {
            if (m.object.get("io.modelcontextprotocol/serverInfo")) |si| {
                if (si == .object) {
                    name = try dupesque(conn.alloc, si.object.get("name"));
                    version = try dupesque(conn.alloc, si.object.get("version"));
                }
            }
        }
    }
    conn.info = .{ .name = name, .version = version };
    if (result.object.get("instructions")) |ins| {
        if (ins == .string and ins.string.len > 0) {
            conn.instructions = try conn.alloc.dupe(u8, ins.string);
        }
    }
}

fn connListTools(conn: *Connection) McpError!void {
    const result = try connRequest(conn, "tools/list", "");
    const arr = result.object.get("tools") orelse return error.ProtocolError;
    if (arr != .array) return error.ProtocolError;

    var tools: std.ArrayList(llm.Tool) = .empty;
    errdefer tools.deinit(conn.alloc);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(conn.alloc);
    for (arr.array.items) |item| {
        if (item != .object) continue;
        const t = item.object;
        const name_v = t.get("name") orelse continue;
        if (name_v != .string or name_v.string.len == 0) continue;
        const mcp_name = name_v.string;
        // Harness-facing name is prefixed with the server name so two
        // servers (or an MCP tool and a built-in) cannot collide.
        const facing = std.fmt.allocPrint(conn.alloc, "{s}__{s}", .{ conn.server_name, mcp_name }) catch
            return error.OutOfMemory;
        const desc = try dupesque(conn.alloc, t.get("description"));
        var schema: []const u8 = "{}";
        if (t.get("inputSchema")) |s| {
            var aw: std.Io.Writer.Allocating = .init(conn.alloc);
            std.json.Stringify.value(s, .{}, &aw.writer) catch return error.OutOfMemory;
            schema = aw.toOwnedSlice() catch return error.OutOfMemory;
        }
        try tools.append(conn.alloc, .{
            .name = facing,
            .description = desc,
            .parameters_json = schema,
        });
        try names.append(conn.alloc, try conn.alloc.dupe(u8, mcp_name));
    }
    conn.tools = try tools.toOwnedSlice(conn.alloc);
    conn.tool_names = try names.toOwnedSlice(conn.alloc);
}

/// Call a discovered tool. `mcp_name` is the ORIGINAL tool name (from
/// `tool_names`, not the prefixed facing name). Returns the text
/// content blocks concatenated; `isError: true` maps to `failed`.
pub fn callTool(
    conn: *Connection,
    mcp_name: []const u8,
    arguments_json: []const u8,
) McpError!Result {
    var aw: std.Io.Writer.Allocating = .init(conn.alloc);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("\"name\":");
    try std.json.Stringify.value(mcp_name, .{}, w);
    try w.writeAll(",\"arguments\":");
    try w.writeAll(if (arguments_json.len > 0) arguments_json else "{}");
    const result = try connRequest(conn, "tools/call", aw.written());

    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(conn.alloc);
    var failed = false;
    if (result.object.get("isError")) |e| {
        if (e == .bool and e.bool) failed = true;
    }
    if (result.object.get("content")) |content| {
        if (content == .array) {
            for (content.array.items) |block| {
                if (block != .object) continue;
                const b = block.object;
                const type_v = b.get("type") orelse continue;
                if (type_v != .string or !std.mem.eql(u8, type_v.string, "text")) continue;
                const text_v = b.get("text") orelse continue;
                if (text_v != .string) continue;
                if (text.items.len > 0) text.append(conn.alloc, '\n') catch return error.OutOfMemory;
                text.appendSlice(conn.alloc, text_v.string) catch return error.OutOfMemory;
            }
        }
    }
    const text_owned = try text.toOwnedSlice(conn.alloc);
    return .{ .text = text_owned, .failed = failed };
}

pub const Result = struct {
    text: []const u8,
    failed: bool,
};

/// Connect to every configured server. A server that fails to launch
/// or handshake is skipped (with a note) — one dead server must not
/// take the session down. `notes` receives one line per skipped or
/// connected server for the UI to show.
pub fn connectAll(
    alloc: std.mem.Allocator,
    io: std.Io,
    cfgs: []const ServerConfig,
    notes: *std.ArrayList([]const u8),
) ![]*Connection {
    var conns: std.ArrayList(*Connection) = .empty;
    errdefer {
        for (conns.items) |c| c.deinit();
        conns.deinit(alloc);
    }
    for (cfgs) |cfg| {
        if (connect(alloc, io, cfg)) |conn| {
            const c = try alloc.create(Connection);
            c.* = conn;
            try conns.append(alloc, c);
            const note = try std.fmt.allocPrint(alloc, "mcp {s}: {d} tool(s) from {s}", .{ cfg.name, conn.tools.len, if (conn.info.name.len > 0) conn.info.name else "unknown server" });
            try notes.append(alloc, note);
        } else |e| {
            const note = try std.fmt.allocPrint(alloc, "mcp {s}: unavailable ({s})", .{ cfg.name, @errorName(e) });
            try notes.append(alloc, note);
        }
    }
    return conns.toOwnedSlice(alloc);
}

/// Shut every connection down (stdin close → wait → kill).
pub fn closeAll(conns: []*Connection) void {
    for (conns) |c| c.deinit();
}
