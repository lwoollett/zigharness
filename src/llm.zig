//! OpenAI-compatible chat-completions client, SSE streaming only. The
//! base URL is configurable so any OpenAI-shaped gateway works (LiteLLM,
//! Ollama, llama.cpp, vLLM, NIM).
const std = @import("std");
const model = @import("model.zig");

pub const default_base_url = "https://api.openai.com/v1";

pub const Config = struct {
    base_url: []const u8 = default_base_url,
    api_key: []const u8 = "",
    model: []const u8 = "gpt-4o-mini",
    /// Sampling temperature; null omits the field so the provider's
    /// default applies (a hard 0 makes some providers 400, e.g.
    /// gpt-5-nano).
    temperature: ?f64 = null,
    /// Retries on transient 429/503 before giving up.
    max_retries: usize = 8,
    /// Base delay for exponential backoff on transient failures.
    retry_base_ms: i64 = 2000,
    /// Cap on a single backoff delay.
    retry_max_ms: i64 = 30_000,
    /// Trace the transport to stderr (ZIGHARNESS_DEBUG).
    debug: bool = false,
    /// A receive with no data for this long is a stall. Must be generous:
    /// the TLS layer cannot resume mid-record, so a timeout ends the read.
    stall_timeout_ms: i64 = 120_000,
};

pub const Tool = struct {
    /// Tool name; must match a tools.zig handler.
    name: []const u8,
    description: []const u8,
    /// JSON Schema for the arguments object.
    parameters_json: []const u8,
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// Raw JSON arguments string, exactly as the model produced it.
    arguments_json: []const u8,
};

pub const Reply = struct {
    /// Assistant text; empty when the model only requested tools.
    content: []const u8,
    tool_calls: []ToolCall,
    finish_reason: []const u8,
    /// The tool_calls array as JSON, for verbatim transcript replay.
    tool_calls_json: []const u8,
    /// From the stream's usage trailer, when the endpoint sends one.
    usage: ?Usage = null,
};

pub const Usage = struct {
    prompt_tokens: i64 = 0,
    completion_tokens: i64 = 0,
    total_tokens: i64 = 0,
};

pub const Error = error{
    HttpStatus,
    BadJson,
    Interrupted,
    ReadFailed,
    StreamTooLong,
    UnsupportedCompressionMethod,
    /// The API refused the request as too long for the model's window.
    ContextLengthExceeded,
    /// No data arrived before the receive timeout.
    Stall,
    /// Sanitizing message content could not allocate.
    OutOfMemory,
} || std.http.Client.RequestError || std.http.Client.Request.ReceiveHeadError || std.Io.Writer.Error;

/// Callbacks for one streaming call. All run synchronously on the caller's
/// thread, inside `stream` — except `tick`, see there. The text they are
/// given is only good until they return.
pub const Handler = struct {
    ctx: *anyopaque = undefined,
    /// Each text delta, in order. Never called when the model only calls tools.
    on_text: *const fn (ctx: *anyopaque, text: []const u8) void = ignoreText,
    /// Reasoning/thinking deltas, where the model exposes them.
    on_reason: *const fn (ctx: *anyopaque, text: []const u8) void = ignoreReason,
    /// Progress for a busy indicator: "retry 2/8 after HTTP 503: …".
    on_status: *const fn (ctx: *anyopaque, msg: []const u8) void = ignoreStatus,
    /// Why the call is about to fail, in the API's own words, on one line.
    /// Not called when the error's name is all there is to say.
    on_error: *const fn (ctx: *anyopaque, msg: []const u8) void = ignoreStatus,
    /// Polled between chunks, throughout retry sleeps and while the model
    /// is silent, so the caller can abort. That last one is the watchdog's
    /// thread: look at atomics here and nothing else.
    tick: *const fn (ctx: *anyopaque) error{Interrupted}!void = ignoreTick,

    fn ignoreText(_: *anyopaque, _: []const u8) void {}
    fn ignoreReason(_: *anyopaque, _: []const u8) void {}
    fn ignoreStatus(_: *anyopaque, _: []const u8) void {}
    fn ignoreTick(_: *anyopaque) error{Interrupted}!void {}
};

// ---- Wire types (snake_case mirrors the API).

const WireToolCall = struct {
    index: u32 = 0,
    id: []const u8 = "",
    type: []const u8 = "",
    function: struct {
        name: []const u8 = "",
        arguments: []const u8 = "",
    } = .{},
};

const WireDelta = struct {
    role: ?[]const u8 = null,
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    tool_calls: ?[]WireToolCall = null,
};

const WireChoice = struct {
    index: u32 = 0,
    delta: WireDelta = .{},
    finish_reason: ?[]const u8 = null,
};

const WireError = struct {
    message: []const u8 = "",
    type: []const u8 = "",
    // Gateways disagree: NIM sends a number, OpenAI a string.
    code: ?std.json.Value = null,
};

const WireChunk = struct {
    choices: []WireChoice = &.{},
    // `error` is a keyword; @"..." keeps the wire name intact.
    @"error": ?WireError = null,
    usage: ?Usage = null,
};

// ---- Request building.

/// Serialize the transcript plus tools as a streaming chat-completions
/// request body. `system` (when non-empty) is the first message and is
/// never persisted: it is rebuilt per turn from the session's directory.
/// Messages are replayed verbatim from stored JSON where the caller
/// supplies it (assistant-with-tool-calls and tool results).
pub fn buildRequestBody(
    alloc: std.mem.Allocator,
    cfg: Config,
    system: []const u8,
    transcript: []const model.Message,
    tools: []const Tool,
) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"model\":");
    try std.json.Stringify.value(cfg.model, .{}, w);
    if (cfg.temperature) |temp| {
        try w.print(",\"temperature\":{d}", .{temp});
    }
    try w.writeAll(",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[");
    var first = true;
    if (system.len > 0) {
        try w.writeAll("{\"role\":\"system\",\"content\":");
        try std.json.Stringify.value(system, .{}, w);
        try w.writeByte('}');
        first = false;
    }
    for (transcript) |m| {
        if (!first) try w.writeByte(',');
        first = false;
        try writeMessage(alloc, w, m);
    }
    try w.writeAll("]");
    if (tools.len > 0) {
        try w.writeAll(",\"tools\":[");
        for (tools, 0..) |t, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
            try std.json.Stringify.value(t.name, .{}, w);
            try w.writeAll(",\"description\":");
            try std.json.Stringify.value(t.description, .{}, w);
            try w.writeAll(",\"parameters\":");
            try w.writeAll(t.parameters_json);
            try w.writeAll("}}");
        }
        try w.writeAll("]}");
    } else {
        try w.writeByte('}');
    }
    return aw.toOwnedSlice();
}

fn writeMessage(alloc: std.mem.Allocator, w: *std.Io.Writer, m: model.Message) Error!void {
    // A content slice that is not valid UTF-8 would be stringified as a
    // byte array, which the API rejects with a 400 (see
    // model.sanitizeUtf8) — and a resumed session would hit it forever.
    const content = try model.sanitizeUtf8(alloc, m.content);
    // Assistant messages carrying tool calls are replayed verbatim so the
    // ids/arguments match what the model saw when it made them.
    if (m.role == .assistant and m.tool_calls_json != null) {
        try w.writeAll("{\"role\":\"assistant\",\"content\":");
        try std.json.Stringify.value(content, .{}, w);
        try w.writeAll(",\"tool_calls\":");
        try w.writeAll(m.tool_calls_json.?);
        try w.writeByte('}');
        return;
    }
    try w.writeAll("{\"role\":");
    try std.json.Stringify.value(m.role.name(), .{}, w);
    try w.writeAll(",\"content\":");
    try std.json.Stringify.value(content, .{}, w);
    if (m.role == .tool) {
        try w.writeAll(",\"tool_call_id\":");
        try std.json.Stringify.value(m.tool_call_id orelse "", .{}, w);
    }
    try w.writeByte('}');
}

// ---- Stream assembly.

/// What one stream chunk contributed; slices are copied out of `alloc`.
pub const Deltas = struct {
    text: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
};

/// Assembles streamed chunks into one Reply. Pure: feed it the `data:`
/// payload of each SSE event (everything except `[DONE]`).
pub const Accumulator = struct {
    content: std.ArrayList(u8) = .empty,
    /// Indexed by the wire `index`; names and arguments arrive as
    /// fragments and are concatenated.
    calls: std.ArrayList(Call) = .empty,
    finish_reason: ?[]const u8 = null,
    usage: ?Usage = null,
    /// What the API said when `feed` fails on an error it sent.
    api_error: ?[]const u8 = null,

    const Call = struct {
        id: []const u8 = "",
        name: std.ArrayList(u8) = .empty,
        arguments: std.ArrayList(u8) = .empty,
    };

    pub fn deinit(self: *Accumulator, alloc: std.mem.Allocator) void {
        self.content.deinit(alloc);
        for (self.calls.items) |*c| {
            alloc.free(c.id);
            c.name.deinit(alloc);
            c.arguments.deinit(alloc);
        }
        self.calls.deinit(alloc);
        if (self.finish_reason) |f| alloc.free(f);
        if (self.api_error) |m| alloc.free(m);
        self.* = .{};
    }

    /// Feed one chunk. Returns the first choice's content delta (allocated
    /// from `alloc`) so the caller can forward it, or null.
    pub fn feed(self: *Accumulator, alloc: std.mem.Allocator, chunk_json: []const u8) Error!Deltas {
        const chunk = std.json.parseFromSliceLeaky(WireChunk, alloc, chunk_json, .{
            .ignore_unknown_fields = true,
        }) catch return error.BadJson;
        if (chunk.usage) |u| self.usage = u;
        if (chunk.@"error") |e| {
            if (self.api_error) |old| alloc.free(old);
            self.api_error = null;
            self.api_error = try alloc.dupe(u8, if (e.message.len > 0) e.message else e.type);
            return if (isContextLengthError(e.message)) error.ContextLengthExceeded else error.HttpStatus;
        }
        if (chunk.choices.len == 0) return .{}; // usage-only trailer
        const choice = chunk.choices[0];
        if (choice.finish_reason) |f| {
            if (self.finish_reason) |old| alloc.free(old);
            self.finish_reason = try alloc.dupe(u8, f);
        }
        if (choice.delta.tool_calls) |tcs| {
            for (tcs) |tc| try self.feedCall(alloc, tc);
        }
        var d = Deltas{};
        if (choice.delta.reasoning_content) |rc| {
            if (rc.len > 0) d.reasoning = try alloc.dupe(u8, rc);
        }
        const text = choice.delta.content orelse return d;
        try self.content.appendSlice(alloc, text);
        d.text = try alloc.dupe(u8, text);
        return d;
    }

    fn feedCall(self: *Accumulator, alloc: std.mem.Allocator, tc: WireToolCall) Error!void {
        const idx: usize = tc.index;
        while (self.calls.items.len <= idx) try self.calls.append(alloc, .{});
        const call = &self.calls.items[idx];
        if (tc.id.len > 0 and call.id.len == 0) call.id = try alloc.dupe(u8, tc.id);
        if (tc.function.name.len > 0) try call.name.appendSlice(alloc, tc.function.name);
        if (tc.function.arguments.len > 0) try call.arguments.appendSlice(alloc, tc.function.arguments);
    }

    /// The assembled reply. The accumulator is left empty.
    pub fn finish(self: *Accumulator, alloc: std.mem.Allocator) Error!Reply {
        var calls: std.ArrayList(ToolCall) = .empty;
        errdefer calls.deinit(alloc);
        var json_aw: std.Io.Writer.Allocating = .init(alloc);
        errdefer json_aw.deinit();
        try json_aw.writer.writeAll("[");
        for (self.calls.items, 0..) |c, i| {
            if (i > 0) try json_aw.writer.writeByte(',');
            // A call with no id cannot be answered; some gateways omit it
            // on fragments, never on the first chunk.
            const id = if (c.id.len > 0) c.id else "call_0";
            try json_aw.writer.writeAll("{\"id\":");
            try std.json.Stringify.value(id, .{}, &json_aw.writer);
            try json_aw.writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
            try std.json.Stringify.value(c.name.items, .{}, &json_aw.writer);
            try json_aw.writer.writeAll(",\"arguments\":");
            try std.json.Stringify.value(c.arguments.items, .{}, &json_aw.writer);
            try json_aw.writer.writeAll("}}");
            try calls.append(alloc, .{
                .id = id,
                .name = try alloc.dupe(u8, c.name.items),
                .arguments_json = try alloc.dupe(u8, c.arguments.items),
            });
        }
        try json_aw.writer.writeAll("]");
        const reply = Reply{
            .content = try self.content.toOwnedSlice(alloc),
            .tool_calls = try calls.toOwnedSlice(alloc),
            .finish_reason = self.finish_reason orelse "",
            .tool_calls_json = try json_aw.toOwnedSlice(),
            .usage = self.usage,
        };
        self.calls.clearRetainingCapacity();
        self.finish_reason = null;
        self.usage = null;
        return reply;
    }
};

// ---- Transport.

/// Status of the most recent request (for retry classification).
threadlocal var last_status: u16 = 0;
/// Any delta was forwarded during the current attempt: a stall after this
/// must not be retried, or text would be repeated.
threadlocal var delivered_any: bool = false;

/// One streaming round-trip, retrying on transient 429/503 with
/// exponential backoff. Retries only ever happen before the first chunk
/// (status errors), so text already delivered is never repeated.
pub fn stream(
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: Config,
    system: []const u8,
    transcript: []const model.Message,
    tools: []const Tool,
    handler: Handler,
) Error!Reply {
    const body = try buildRequestBody(alloc, cfg, system, transcript, tools);
    defer alloc.free(body);

    const url = try std.fmt.allocPrint(alloc, "{s}/chat/completions", .{cfg.base_url});
    defer alloc.free(url);
    // What went wrong with the latest attempt, when there is more to say
    // than the error's name.
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(alloc);
    const uri = std.Uri.parse(url) catch |e| {
        try why.print(alloc, "bad base url {s}: {s}", .{ cfg.base_url, @errorName(e) });
        handler.on_error(handler.ctx, why.items);
        return error.HttpStatus;
    };
    const auth = try std.fmt.allocPrint(alloc, "Bearer {s}", .{cfg.api_key});
    defer alloc.free(auth);

    var attempt: usize = 0;
    while (true) {
        attempt += 1;
        why.clearRetainingCapacity();
        return streamOnce(alloc, io, uri, auth, body, handler, cfg, &why) catch |e| {
            // An interrupt cuts a blocked call by closing its socket, and
            // what that surfaces as here is only the symptom.
            try handler.tick(handler.ctx);
            const transient = (e == error.HttpStatus and (last_status == 429 or last_status == 503)) or
                (e == error.Stall and !delivered_any);
            if (!transient or attempt >= cfg.max_retries) {
                if (why.items.len > 0) handler.on_error(handler.ctx, why.items);
                return e;
            }
            const scale: u6 = @intCast(@min(attempt - 1, 16));
            const delay_ms: i64 = @min(cfg.retry_base_ms << scale, cfg.retry_max_ms);
            const msg = try std.fmt.allocPrint(alloc, "retry {d}/{d} after {s}", .{ attempt, cfg.max_retries, if (why.items.len > 0) why.items else @errorName(e) });
            defer alloc.free(msg);
            handler.on_status(handler.ctx, msg);
            try sleepSlices(io, delay_ms, handler);
            continue;
        };
    }
}

/// Sleep in short slices so `tick` keeps running and Ctrl-C stays live.
fn sleepSlices(io: std.Io, total_ms: i64, handler: Handler) Error!void {
    var remaining = total_ms;
    const slice_ms: i64 = 100;
    while (remaining > 0) {
        try handler.tick(handler.ctx);
        const step = @min(remaining, slice_ms);
        (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(step), .clock = .boot } }).sleep(io) catch {};
        remaining -= step;
    }
}

fn streamOnce(
    alloc: std.mem.Allocator,
    io: std.Io,
    uri: std.Uri,
    auth: []const u8,
    body: []u8,
    handler: Handler,
    cfg: Config,
    why: *std.ArrayList(u8),
) Error!Reply {
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    const headers = [_]std.http.Header{
        .{ .name = "authorization", .value = auth },
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "accept", .value = "text/event-stream" },
    };
    var req = try openRequest(&client, uri, &headers, handler);
    defer req.deinit();
    delivered_any = false;
    var watchdog = Watchdog{
        .io = io,
        .handler = handler,
        .fd = req.connection.?.stream_reader.stream.socket.handle,
        .timeout_ms = cfg.stall_timeout_ms,
        .last_data_ms = std.atomic.Value(i64).init(clockMs(io)),
    };
    const watcher = std.Thread.spawn(.{}, Watchdog.main, .{&watchdog}) catch null;
    defer if (watcher) |t| {
        watchdog.done.set(io);
        t.join();
    };

    req.transfer_encoding = .{ .content_length = body.len };
    try req.sendBodyComplete(body);
    if (cfg.debug) std.debug.print("llm: request sent ({d} bytes), awaiting head\n", .{body.len});

    var response = req.receiveHead(&.{}) catch |e| return if (watchdog.fired.load(.acquire)) error.Stall else e;
    last_status = @backingInt(response.head.status);
    if (cfg.debug) std.debug.print("llm: head status={d} type={s} encoding={s} transfer={s}\n", .{
        @backingInt(response.head.status),
        response.head.content_type orelse "-",
        @tagName(response.head.content_encoding),
        @tagName(response.head.transfer_encoding),
    });
    // A single SSE line (one JSON chunk, possibly carrying a large
    // arguments fragment) must fit the reader's buffer.
    const transfer_buffer = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(transfer_buffer);
    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try alloc.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try alloc.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buffer.len > 0) alloc.free(decompress_buffer);
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(transfer_buffer, &decompress, decompress_buffer);

    if (response.head.status != .ok) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        reader.appendRemainingUnlimited(alloc, &text) catch {};
        try why.print(alloc, "HTTP {d}: ", .{@backingInt(response.head.status)});
        const said = apiMessage(alloc, text.items);
        try appendLine(alloc, why, if (said.len > 0) said else response.head.status.phrase() orelse "no reason given");
        return if (isContextLengthError(text.items)) error.ContextLengthExceeded else error.HttpStatus;
    }

    var acc: Accumulator = .{};
    defer acc.deinit(alloc);
    var lines: usize = 0;
    var saw_done = false;
    const started_ms = clockMs(io);
    while (true) {
        try handler.tick(handler.ctx);
        watchdog.last_data_ms.store(clockMs(io), .release);
        // NOT takeDelimiterExclusive: it tosses only the line, never the
        // delimiter, so the next call finds a zero-length line at the seek
        // position and spins forever. `takeDelimiter` consumes both.
        const line = reader.takeDelimiter('\n') catch |e| switch (e) {
            error.ReadFailed => return error.Stall, // cut before [DONE]
            else => |other| return other,
        } orelse break;
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (cfg.debug and lines < 400) {
            lines += 1;
            std.debug.print("llm: +{d}ms line {d} ({d} bytes): {s}\n", .{ clockMs(io) - started_ms, lines, line.len, trimmed[0..@min(trimmed.len, 90)] });
        }
        if (!std.mem.startsWith(u8, trimmed, "data:")) continue;
        const data = std.mem.trim(u8, trimmed[5..], " ");
        if (std.mem.eql(u8, data, "[DONE]")) {
            saw_done = true;
            break;
        }
        const d = acc.feed(alloc, data) catch |e| {
            if (acc.api_error) |m| try appendLine(alloc, why, m);
            return e;
        };
        if (d.text) |t| {
            delivered_any = true;
            handler.on_text(handler.ctx, t);
        }
        if (d.reasoning) |r| {
            delivered_any = true;
            handler.on_reason(handler.ctx, r);
        }
    }
    // EOF before [DONE]: the server hung up, or the watchdog cut a silent
    // stream. Either way the reply would be silently truncated.
    if (!saw_done) return error.Stall;
    return acc.finish(alloc);
}

/// Connect and build the request. Name lookup, TCP connect and the TLS
/// handshake all block before there is a socket for the watchdog to shut,
/// so they run as a task of their own, which an interrupt cancels. (glibc's
/// name lookup cannot be cancelled; it gives up by itself in seconds.)
fn openRequest(client: *std.http.Client, uri: std.Uri, headers: []const std.http.Header, handler: Handler) Error!std.http.Client.Request {
    const Open = struct {
        fn run(c: *std.http.Client, u: std.Uri, h: []const std.http.Header, done: *std.Io.Event) std.http.Client.RequestError!std.http.Client.Request {
            defer done.set(c.io);
            return c.request(.POST, u, .{ .redirect_behavior = .unhandled, .extra_headers = h, .keep_alive = false });
        }
    };
    const io = client.io;
    var done: std.Io.Event = .unset;
    // No thread to spare: connect on this one, as it always was.
    var task = io.concurrent(Open.run, .{ client, uri, headers, &done }) catch return Open.run(client, uri, headers, &done);
    while (true) {
        done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(watch_ms), .clock = .boot } }) catch {};
        if (done.isSet()) return task.await(io);
        handler.tick(handler.ctx) catch |e| {
            // It may still have connected at the last moment.
            if (task.cancel(io)) |opened| {
                var req = opened;
                req.deinit();
            } else |_| {}
            return e;
        };
    }
}

/// How often a blocked call looks for an interrupt.
const watch_ms: i64 = 50;

/// Ends a stream that has gone silent, or that the user interrupted while
/// it was. The client has no read timeout and the kernel's SO_RCVTIMEO
/// makes Io.Threaded panic on EAGAIN, so the watchdog shuts the socket
/// down, which wakes the blocked read with a normal EOF.
const Watchdog = struct {
    io: std.Io,
    handler: Handler,
    fd: std.posix.socket_t,
    timeout_ms: i64,
    last_data_ms: std.atomic.Value(i64),
    /// Set when the call is over. An event, not a flag looked at between
    /// sleeps: the caller joins this thread, so every model call used to
    /// wait out what was left of a 250 ms sleep.
    done: std.Io.Event = .unset,
    fired: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn main(w: *Watchdog) void {
        while (true) {
            w.done.waitTimeout(w.io, .{ .duration = .{ .raw = .fromMilliseconds(watch_ms), .clock = .boot } }) catch {};
            if (w.done.isSet()) return;
            const idle = clockMs(w.io) - w.last_data_ms.load(.acquire);
            const interrupted = if (w.handler.tick(w.handler.ctx)) |_| false else |_| true;
            if (interrupted or idle >= w.timeout_ms) {
                w.fired.store(true, .release);
                _ = std.c.shutdown(w.fd, std.posix.SHUT.RDWR);
                return;
            }
        }
    }
};

fn clockMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}

/// The message in an error response. Where it sits depends on the API
/// (OpenAI's `error.message`, Ollama's `error`, Google's array of one,
/// FastAPI's `detail`); a body of any other shape is its own message.
pub fn apiMessage(alloc: std.mem.Allocator, body: []const u8) []const u8 {
    var v = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{}) catch return body;
    if (v == .array and v.array.items.len > 0) v = v.array.items[0];
    for ([_][]const u8{ "error", "message", "detail" }) |key| {
        if (v == .object) v = v.object.get(key) orelse continue;
    }
    return if (v == .string and v.string.len > 0) v.string else body;
}

/// Append `text` as one line for people: its words, single spaces between
/// them, cut where it would fill more than a few rows.
fn appendLine(alloc: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const max = out.items.len + 300;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        try out.appendSlice(alloc, word);
        if (out.items.len > max) break;
        if (words.peek() != null) try out.append(alloc, ' ');
    }
    if (out.items.len <= max) return;
    var cut = max;
    while (out.items[cut] & 0xC0 == 0x80) cut -= 1; // not inside a character
    out.shrinkRetainingCapacity(cut);
    try out.appendSlice(alloc, "…");
}

/// Error-body sniff for "too long" refusals; gateways word it many ways.
pub fn isContextLengthError(message: []const u8) bool {
    var buf: [512]u8 = undefined;
    const n = @min(buf.len, message.len);
    const lower = std.ascii.lowerString(buf[0..n], message[0..n]);
    const needles = [_][]const u8{
        "context_length",
        "context length",
        "context window",
        "maximum context",
        "too many tokens",
        "prompt is too long",
        "exceeds the model",
    };
    for (needles) |needle| {
        if (std.mem.indexOf(u8, lower, needle) != null) return true;
    }
    return false;
}
