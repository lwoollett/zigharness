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
