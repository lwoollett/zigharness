//! The agent loop, UI-agnostic. One turn is one user prompt driven to a
//! final answer, emitting events to a Sink so a CLI, a TUI or a test can
//! render it however it likes. Run it on whichever thread suits the UI.
const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const store_mod = @import("store.zig");

pub const tool_defs: []const llm.Tool = &.{
    .{ .name = "read", .description = "Read a file from disk. Returns numbered lines.", .parameters_json = tools.read_schema },
    .{ .name = "bash", .description = "Run a shell command via bash -c and return stdout, stderr and the exit code.", .parameters_json = tools.bash_schema },
    .{ .name = "edit", .description = "Replace one exact occurrence of oldText with newText in a file.", .parameters_json = tools.edit_schema },
    .{ .name = "write", .description = "Create or overwrite a file with the given content.", .parameters_json = tools.write_schema },
};

/// Context files a project uses to tell the agent its conventions,
/// tried in order: one file per directory.
pub const convention_files = [_][]const u8{ "AGENTS.md", "agents.md", "CLAUDE.md", "claude.md" };
pub const max_conventions_bytes: usize = 48 * 1024;

pub const Conventions = struct {
    /// Sections headed by path, most general first; empty when none found.
    text: []const u8 = "",
    /// Paths that contributed, for a UI notice.
    names: []const []const u8 = &.{},
};

/// ~/.zigharness/AGENTS.md, then AGENTS.md (or CLAUDE.md) from each
/// directory on the way down from the filesystem root to `cwd` — so a
/// session started in a subdirectory still gets the repo's rules, with
/// the closest file read last. Read fresh every turn so edits apply
/// without a restart.
pub fn loadConventions(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8) !Conventions {
    var names: std.ArrayList([]const u8) = .empty;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    var budget: usize = max_conventions_bytes;

    if (home) |h| {
        const user_dir = try std.fmt.allocPrint(alloc, "{s}/.zigharness", .{h});
        try appendConventions(alloc, io, &aw, &names, user_dir, &budget);
    }
    // Collect leaf → root, then present root first.
    var dirs: std.ArrayList([]const u8) = .empty;
    var d = cwd;
    while (true) {
        try dirs.append(alloc, d);
        const parent = std.fs.path.dirname(d) orelse break;
        if (parent.len >= d.len) break; // reached "/"
        d = parent;
    }
    std.mem.reverse([]const u8, dirs.items);
    for (dirs.items) |dir_path| try appendConventions(alloc, io, &aw, &names, dir_path, &budget);

    if (names.items.len == 0) return .{};
    return .{ .text = try aw.toOwnedSlice(), .names = try names.toOwnedSlice(alloc) };
}

fn appendConventions(
    alloc: std.mem.Allocator,
    io: std.Io,
    aw: *std.Io.Writer.Allocating,
    names: *std.ArrayList([]const u8),
    dir_path: []const u8,
    budget: *usize,
) !void {
    if (budget.* == 0) return;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch return;
    defer dir.close(io);
    for (convention_files) |name| {
        const body = (readCapped(dir, io, alloc, name, budget.*) catch return) orelse continue;
        if (body.text.len == 0) continue;
        budget.* -= body.text.len;
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, name });
        try aw.writer.print("\n### {s}\n", .{path});
        try aw.writer.writeAll(body.text);
        if (body.truncated) try aw.writer.print("\n[truncated at {d} bytes]", .{body.text.len});
        try aw.writer.writeByte('\n');
        try names.append(alloc, path);
        return; // one file per directory
    }
}

const Capped = struct { text: []const u8, truncated: bool };

/// Up to `cap` bytes; null when the file is absent (or is a directory).
fn readCapped(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, name: []const u8, cap: usize) !?Capped {
    const f = dir.openFile(io, name, .{}) catch return null;
    defer f.close(io);
    var rbuf: [4096]u8 = undefined;
    var fr = f.reader(io, &rbuf);
    const r = &fr.interface;
    // Ask for one byte more than the cap: a full buffer means truncated.
    const data = try r.readAllocShort(alloc, cap + 1);
    if (data.len > cap) return .{ .text = data[0..cap], .truncated = true };
    return .{ .text = data, .truncated = false };
}

/// The system prompt: the harness's own rules, the session's directory,
/// and whatever AGENTS.md files apply there. Rebuilt per turn, never
/// persisted.
pub fn systemPrompt(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8) ![]u8 {
    const base = try std.fmt.allocPrint(alloc,
        \\You are zigharness, a coding agent working in the user's terminal.
        \\Working directory: {s}
        \\
        \\Tools: read (a file as numbered lines, with offset/limit), bash (runs via
        \\`bash -c` in the working directory and returns stdout, stderr and the
        \\exit code), edit (replaces one exact, unique occurrence of oldText with
        \\newText), write (creates or overwrites a file, making parent directories).
        \\
        \\Read a file before changing it. Make the smallest change that does the job
        \\and prefer edit over rewriting a file. Verify with bash when that is cheap.
        \\Relative paths are relative to the working directory. When done, answer in
        \\plain text: concisely and exactly.
        \\
    , .{cwd});
    const conv = try loadConventions(alloc, io, cwd, home);
    if (conv.text.len == 0) return base;
    return std.fmt.allocPrint(alloc, "{s}\n## Project conventions\n" ++
        "These are the project's own rules, read from AGENTS.md files in the working" ++
        " directory and its parents (most specific last) and from" ++
        " ~/.zigharness/AGENTS.md. Follow them where they apply.{s}\n", .{ base, conv.text });
}

pub const Event = union(enum) {
    /// The user's prompt, as accepted.
    prompt: []const u8,
    /// Assistant text delta, in order.
    text: []const u8,
    /// The assistant message is complete (final answer, or tool calls follow).
    text_end: void,
    tool_start: struct { name: []const u8, summary: []const u8 },
    tool_end: struct { name: []const u8, summary: []const u8, failed: bool },
    /// Progress for a busy indicator: "thinking…", "retry 2/8", "bash".
    status: []const u8,
    /// A turn was persisted; `turns` is the session's new turn count.
    persisted: struct { turns: i64 },
    /// Cut short by `Turn.interrupt` between steps; the session is resumable.
    interrupted: void,
    /// The turn ended in an error; the session is resumable.
    failed: []const u8,
};

pub const Sink = struct {
    ctx: *anyopaque,
    emit: *const fn (ctx: *anyopaque, ev: Event) anyerror!void,
};

pub const Turn = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: llm.Config,
    store: *store_mod.Store,
    session_serial: u64,
    transcript: *[]model.Message,
    prompt: []const u8,
    /// Sent as the first message each call; never persisted, so it can
    /// change without touching stored transcripts.
    system_prompt: []const u8 = "",
    tools_ctx: tools.Context,
    max_turns: usize = 25,
    /// Set by a UI between steps to cut the turn short.
    interrupt: ?*std.atomic.Value(bool) = null,
    sink: Sink,
};

/// Drive one user prompt to completion: append it, then loop LLM → tools
/// until a reply has no tool calls, `max_turns` is hit, or `interrupt` is
/// set between steps. Each round-trip is persisted before the next LLM
/// call, so a failure mid-loop leaves a session that resumes.
pub fn runTurn(t: Turn) !void {
    const alloc = t.alloc;
    try appendMessage(t.transcript, alloc, .{ .role = .user, .content = t.prompt });
    try t.sink.emit(t.sink.ctx, .{ .prompt = t.prompt });

    // The user prompt rides with the first round-trip's persisted turn.
    var turn_messages: std.ArrayList(model.Message) = .empty;
    defer turn_messages.deinit(alloc);
    try turn_messages.append(alloc, .{ .role = .user, .content = t.prompt });

    var round: usize = 0;
    while (round < t.max_turns) : (round += 1) {
        if (isInterrupted(&t)) {
            try persist(&t, turn_messages.items);
            try t.sink.emit(t.sink.ctx, .{ .interrupted = {} });
            return;
        }
        try t.sink.emit(t.sink.ctx, .{ .status = "thinking…" });
        var hs = HandlerState{ .t = &t };
        defer hs.partial.deinit(alloc);
        const reply = llm.stream(alloc, t.io, t.cfg, t.system_prompt, t.transcript.*, tool_defs, .{
            .ctx = @ptrCast(&hs),
            .on_text = HandlerState.onText,
            .on_status = HandlerState.onStatus,
            .tick = HandlerState.onTick,
        }) catch |e| {
            if (e != error.Interrupted) {
                try t.sink.emit(t.sink.ctx, .{ .failed = @errorName(e) });
                return e;
            }
            // Aborted mid-stream: keep whatever text arrived, so the
            // stored transcript matches what the user saw.
            if (hs.partial.items.len > 0) {
                const m = model.Message{ .role = .assistant, .content = try alloc.dupe(u8, hs.partial.items) };
                try appendMessage(t.transcript, alloc, m);
                try turn_messages.append(alloc, m);
            }
            try persist(&t, turn_messages.items);
            try t.sink.emit(t.sink.ctx, .{ .interrupted = {} });
            return;
        };
        try t.sink.emit(t.sink.ctx, .{ .text_end = {} });
        try appendMessage(t.transcript, alloc, .{
            .role = .assistant,
            .content = reply.content,
            .tool_calls_json = if (reply.tool_calls.len > 0) reply.tool_calls_json else null,
        });
        try turn_messages.append(alloc, t.transcript.*[t.transcript.*.len - 1]);

        if (reply.tool_calls.len == 0) {
            try persist(&t, turn_messages.items);
            return;
        }

        for (reply.tool_calls, 0..) |call, i| {
            if (isInterrupted(&t)) {
                // Answer the calls we never ran so the stored transcript
                // stays API-valid: every tool_call id needs a result.
                for (reply.tool_calls[i..]) |rest| {
                    const m = model.Message{
                        .role = .tool,
                        .content = "[interrupted by user]",
                        .tool_call_id = rest.id,
                        .tool_name = rest.name,
                    };
                    try appendMessage(t.transcript, alloc, m);
                    try turn_messages.append(alloc, m);
                }
                try persist(&t, turn_messages.items);
                try t.sink.emit(t.sink.ctx, .{ .interrupted = {} });
                return;
            }
            const name = try alloc.dupe(u8, call.name);
            try t.sink.emit(t.sink.ctx, .{ .tool_start = .{ .name = name, .summary = brief(call.arguments_json) } });
            const res = tools.dispatch(t.tools_ctx, name, resArgs(call.arguments_json));
            try t.sink.emit(t.sink.ctx, .{ .tool_end = .{ .name = name, .summary = firstLine(res.text), .failed = res.failed } });
            const m = model.Message{
                .role = .tool,
                .content = res.text,
                .tool_call_id = call.id,
                .tool_name = name,
            };
            try appendMessage(t.transcript, alloc, m);
            try turn_messages.append(alloc, m);
        }

        try persist(&t, turn_messages.items);
        turn_messages.clearRetainingCapacity();
    }
    try t.sink.emit(t.sink.ctx, .{ .failed = "MaxTurns" });
    return error.MaxTurns;
}

/// Bridges llm.Handler callbacks to the sink. Lives on the agent's thread.
const HandlerState = struct {
    t: *const Turn,
    partial: std.ArrayList(u8) = .empty,

    fn onText(ctx: *anyopaque, text: []const u8) void {
        const hs: *HandlerState = @ptrCast(@alignCast(ctx));
        hs.partial.appendSlice(hs.t.alloc, text) catch {};
        hs.t.sink.emit(hs.t.sink.ctx, .{ .text = text }) catch {};
    }

    fn onStatus(ctx: *anyopaque, msg: []const u8) void {
        const hs: *HandlerState = @ptrCast(@alignCast(ctx));
        hs.t.sink.emit(hs.t.sink.ctx, .{ .status = msg }) catch {};
    }

    fn onTick(ctx: *anyopaque) error{Interrupted}!void {
        const hs: *HandlerState = @ptrCast(@alignCast(ctx));
        if (isInterrupted(hs.t)) return error.Interrupted;
    }
};

fn isInterrupted(t: *const Turn) bool {
    const flag = t.interrupt orelse return false;
    return flag.load(.acquire);
}

fn persist(t: *const Turn, msgs: []const model.Message) !void {
    const json = try serializeMessages(t.alloc, msgs);
    defer t.alloc.free(json);
    const n = try t.store.appendTurn(t.session_serial, json, @intCast(zom.wallClockMillis()));
    try t.sink.emit(t.sink.ctx, .{ .persisted = .{ .turns = n } });
}

fn appendMessage(t: *[]model.Message, alloc: std.mem.Allocator, m: model.Message) !void {
    const old = t.*;
    const next = try alloc.alloc(model.Message, old.len + 1);
    @memcpy(next[0..old.len], old);
    next[old.len] = m;
    t.* = next;
}

fn serializeMessages(alloc: std.mem.Allocator, msgs: []const model.Message) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeByte('[');
    for (msgs, 0..) |m, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"role\":");
        try std.json.Stringify.value(m.role.name(), .{}, w);
        try w.writeAll(",\"content\":");
        try std.json.Stringify.value(m.content, .{}, w);
        if (m.tool_calls_json) |tc| {
            try w.writeAll(",\"tool_calls\":");
            try w.writeAll(tc);
        }
        if (m.tool_call_id) |id| {
            try w.writeAll(",\"tool_call_id\":");
            try std.json.Stringify.value(id, .{}, w);
        }
        if (m.tool_name) |n| {
            try w.writeAll(",\"name\":");
            try std.json.Stringify.value(n, .{}, w);
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');
    return aw.toOwnedSlice();
}

fn resArgs(arguments_json: []const u8) []const u8 {
    return if (arguments_json.len == 0) "{}" else arguments_json;
}

/// First line of a tool result, capped: what a busy indicator can show.
fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..@min(end, 160)];
}

/// Tool arguments, capped, for a one-line "about to run" display.
fn brief(arguments_json: []const u8) []const u8 {
    return arguments_json[0..@min(arguments_json.len, 120)];
}
