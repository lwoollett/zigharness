//! Persistent model. A Session owns an ordered Seq of Turns; each Turn
//! is one LLM round-trip (the assistant reply plus the tool calls it
//! made, in order, with their results). Strings are stored verbatim —
//! the transcript is rebuilt for the LLM from Turns on resume.
const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;
const SeqRef = zom.SeqRef;

pub const Role = enum(u8) {
    user = 0,
    assistant = 1,
    tool = 2,

    pub fn name(self: Role) []const u8 {
        return switch (self) {
            .user => "user",
            .assistant => "assistant",
            .tool => "tool",
        };
    }
};

/// A chat-completions message as sent to the LLM. `tool_calls` is
/// JSON (the OpenAI `tool_calls` array) when role == assistant and the
/// model asked for tools; null otherwise. `tool_call_id` is set on
/// role == tool.
pub const Message = struct {
    role: Role,
    content: []const u8,
    tool_calls_json: ?[]const u8 = null,
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
};

pub const Turn = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };

    /// 1-based index within the session.
    index: i64,
    /// Messages produced this turn, in order, as a JSON array of
    /// chat-completions message objects. One object per Message; the
    /// assistant message first, then one tool message per tool call.
    /// Stored as one blob rather than child objects: a Turn is the
    /// unit of replay and nothing queries inside it.
    messages_json: []const u8,
    /// Wall-clock ms when the turn completed.
    finished_ms: i64,
};

pub const Session = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };

    /// CWD the session was started in; tools run there on resume.
    cwd: []const u8,
    /// Model name used for the session.
    model: []const u8,
    /// Wall-clock ms at creation.
    created_ms: i64,
    /// Ordered Turn sequence, owned by the session (deleted with it).
    turns: ?SeqRef(Turn) = null,
};

pub const Root = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    /// Serial of the most recently used session (resume default).
    last_session: i64 = 0,
};

pub fn registerAll(db: *zom.Database) !void {
    try db.registerClass(Turn);
    try db.registerClass(Session);
    try db.registerClass(Root);
}

/// Message content as valid UTF-8, replacing invalid bytes with U+FFFD.
/// Content is emitted as a JSON string, and std.json stringifies a
/// []const u8 that is not valid UTF-8 as a *byte array* — every chat
/// API answers that with a 400 (z.ai: "content[0].type: cannot be
/// empty"), which bricks the session because the poisoned transcript
/// is replayed on every resume. Tool output is arbitrary bytes (macOS
/// `cat -v`, for one, passes 0xA0-0xFF through raw), so content is
/// sanitized at the tool boundary and again on the wire. Valid input
/// is returned as a copy.
pub fn sanitizeUtf8(alloc: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return alloc.dupe(u8, bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + n <= bytes.len) {
            if (std.unicode.utf8Decode(bytes[i .. i + n])) |_| {
                try out.appendSlice(alloc, bytes[i .. i + n]);
                i += n;
                continue;
            } else |_| {}
        }
        // Invalid or truncated sequence: one replacement per byte, so
        // a valid sequence starting inside is kept.
        try out.appendSlice(alloc, "\u{FFFD}");
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}
