//! OpenAI-compatible chat-completions client. Non-streaming; one
//! round-trip per turn. The base URL is configurable so any
//! OpenAI-shaped gateway works (LiteLLM, Ollama, llama.cpp, vLLM).
const std = @import("std");
const model = @import("model.zig");

pub const default_base_url = "https://api.openai.com/v1";

pub const Config = struct {
    base_url: []const u8 = default_base_url,
    api_key: []const u8 = "",
    model: []const u8 = "gpt-4o-mini",
    /// Per-request timeout.
    timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(120_000), .clock = .boot } },
    /// Maximum response body bytes accepted.
    max_body: std.Io.Limit = .limited(8 * 1024 * 1024),
    temperature: f64 = 0.0,
    /// Retries on transient 429/503 before giving up.
    max_retries: usize = 8,
    /// Base delay for exponential backoff on transient failures.
    retry_base_ms: i64 = 2000,
    /// Cap on a single backoff delay.
    retry_max_ms: i64 = 30_000,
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
    /// The raw tool_calls array JSON, for verbatim transcript replay.
    tool_calls_json: []const u8,
};

pub const Error = error{
    HttpStatus,
    BadJson,
    OutOfMemory,
} || std.http.Client.FetchError || std.Io.Writer.Error;

// ---- Wire types (snake_case mirrors the API; std.json maps field names
// ---- verbatim so no rename machinery is needed).

const WireToolCall = struct {
    id: []const u8 = "",
    type: []const u8 = "",
    function: struct {
        name: []const u8 = "",
        arguments: []const u8 = "",
    } = .{},
};

const WireMessage = struct {
    role: []const u8 = "assistant",
    content: ?[]const u8 = null,
    tool_calls: ?[]WireToolCall = null,
};

const WireChoice = struct {
    index: i64 = 0,
    message: WireMessage = .{},
    finish_reason: ?[]const u8 = null,
};

const WireError = struct {
    message: []const u8 = "",
    type: []const u8 = "",
    // Gateways disagree: NIM sends a number, OpenAI a string.
    code: ?std.json.Value = null,
};

const WireResponse = struct {
    choices: []WireChoice = &.{},
    // `error` is a keyword; @"..." keeps the wire name intact.
    @"error": ?WireError = null,
};

// ---- Request building.

/// Serialize the transcript plus tools as a chat-completions request
/// body. Messages are replayed verbatim from stored JSON where the
/// caller supplies it (assistant-with-tool-calls and tool results);
/// plain user text is built here.
pub fn buildRequestBody(
    alloc: std.mem.Allocator,
    cfg: Config,
    transcript: []const model.Message,
    tools: []const Tool,
) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"model\":");
    try std.json.Stringify.value(cfg.model, .{}, w);
    try w.print(",\"temperature\":{d}", .{cfg.temperature});
    try w.writeAll(",\"messages\":[");
    for (transcript, 0..) |m, i| {
        if (i > 0) try w.writeByte(',');
        try writeMessage(w, m);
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

fn writeMessage(w: *std.Io.Writer, m: model.Message) std.Io.Writer.Error!void {
    // Assistant messages carrying tool calls are replayed verbatim so the
    // ids/arguments match what the model saw when it made them.
    if (m.role == .assistant and m.tool_calls_json != null) {
        try w.writeAll("{\"role\":\"assistant\",\"content\":");
        try std.json.Stringify.value(m.content, .{}, w);
        try w.writeAll(",\"tool_calls\":");
        try w.writeAll(m.tool_calls_json.?);
        try w.writeByte('}');
        return;
    }
    try w.writeAll("{\"role\":");
    try std.json.Stringify.value(m.role.name(), .{}, w);
    try w.writeAll(",\"content\":");
    try std.json.Stringify.value(m.content, .{}, w);
    if (m.role == .tool) {
        try w.writeAll(",\"tool_call_id\":");
        try std.json.Stringify.value(m.tool_call_id orelse "", .{}, w);
    }
    try w.writeByte('}');
}

// ---- Response parsing.

/// Parse a chat-completions response body. Returned slices are
/// allocated from `alloc` (independent of `body`).
pub fn parseResponse(alloc: std.mem.Allocator, body: []const u8) Error!Reply {
    const parsed = std.json.parseFromSliceLeaky(WireResponse, alloc, body, .{
        .ignore_unknown_fields = true,
    }) catch return error.BadJson;
    if (parsed.@"error") |e| {
        std.debug.print("llm: api error {s}: {s}\n", .{ e.type, e.message });
        return error.HttpStatus;
    }
    if (parsed.choices.len == 0) return error.BadJson;
    const choice = parsed.choices[0];

    var calls_aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer calls_aw.deinit();
    var calls = std.ArrayList(ToolCall).empty;
    errdefer calls.deinit(alloc);
    if (choice.message.tool_calls) |tc| {
        try calls_aw.writer.writeAll("[");
        for (tc, 0..) |c, i| {
            if (i > 0) try calls_aw.writer.writeByte(',');
            try calls_aw.writer.writeAll("{\"id\":");
            try std.json.Stringify.value(c.id, .{}, &calls_aw.writer);
            try calls_aw.writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
            try std.json.Stringify.value(c.function.name, .{}, &calls_aw.writer);
            try calls_aw.writer.writeAll(",\"arguments\":");
            try std.json.Stringify.value(c.function.arguments, .{}, &calls_aw.writer);
            try calls_aw.writer.writeAll("}}");
            try calls.append(alloc, .{
                .id = try alloc.dupe(u8, c.id),
                .name = try alloc.dupe(u8, c.function.name),
                .arguments_json = try alloc.dupe(u8, c.function.arguments),
            });
        }
        try calls_aw.writer.writeAll("]");
    } else {
        try calls_aw.writer.writeAll("[]");
    }

    return .{
        .content = try alloc.dupe(u8, choice.message.content orelse ""),
        .tool_calls = try calls.toOwnedSlice(alloc),
        .finish_reason = try alloc.dupe(u8, choice.finish_reason orelse ""),
        .tool_calls_json = try calls_aw.toOwnedSlice(),
    };
}

// ---- Transport.

/// One chat-completions round-trip, retrying on transient 429/503
/// with linear backoff (NIM's free tier throttles bursts).
pub fn complete(
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: Config,
    transcript: []const model.Message,
    tools: []const Tool,
) Error!Reply {
    var attempt: usize = 0;
    while (true) {
        attempt += 1;
        return completeOnce(alloc, io, cfg, transcript, tools) catch |e| {
            const transient = e == error.HttpStatus and last_status == 429 or e == error.HttpStatus and last_status == 503;
            if (!transient or attempt >= cfg.max_retries) return e;
            const scale: u6 = @intCast(@min(attempt - 1, 16));
            const delay_ms: i64 = @min(cfg.retry_base_ms << scale, cfg.retry_max_ms);
            std.debug.print("llm: HTTP {d}, retrying in {d}ms ({d}/{d})\n", .{ last_status, delay_ms, attempt, cfg.max_retries });
            (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(delay_ms), .clock = .boot } }).sleep(io) catch {};
            continue;
        };
    }
}

/// Status of the most recent request (for retry classification).
threadlocal var last_status: u16 = 0;

fn completeOnce(
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: Config,
    transcript: []const model.Message,
    tools: []const Tool,
) Error!Reply {
    const body = try buildRequestBody(alloc, cfg, transcript, tools);
    defer alloc.free(body);

    var url_buf: [512]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "{s}/chat/completions", .{cfg.base_url}) catch return error.HttpStatus;

    var auth_buf: [256]u8 = undefined;
    const auth = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{cfg.api_key}) catch return error.HttpStatus;

    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    var response_aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer response_aw.deinit();

    const result = client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .response_writer = &response_aw.writer,
        .extra_headers = &.{
            .{ .name = "authorization", .value = auth },
            .{ .name = "content-type", .value = "application/json" },
        },
        .keep_alive = false,
    }) catch |e| {
        std.debug.print("llm: request failed: {s}\n", .{@errorName(e)});
        return e;
    };
    last_status = @backingInt(result.status);
    if (result.status != .ok) {
        const got = response_aw.written();
        // Keep the diagnostic on one line: the error body is ours to mutate.
        for (got) |*c| {
            if (c.* == '\n') c.* = ' ';
        }
        const snippet = got[0..@min(got.len, 512)];
        std.debug.print("llm: HTTP {d}: {s}\n", .{ @backingInt(result.status), snippet });
        return error.HttpStatus;
    }

    return parseResponse(alloc, response_aw.written());
}
