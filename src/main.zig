//! zigharness — a minimal coding-agent harness on zom.
//!
//!   zigharness run "prompt"        new session, run the agent loop
//!   zigharness resume "prompt"     continue the last session
//!   zigharness resume N "prompt"   continue session N
//!   zigharness list                list sessions
//!   zigharness show N              print a session's transcript
//!
//! Config: ZIGHARNESS_BASE_URL, ZIGHARNESS_API_KEY (or OPENAI_API_KEY),
//! ZIGHARNESS_MODEL. State lives in ~/.zigharness/harness.db.
const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const store_mod = @import("store.zig");

const usage =
    \\zigharness — minimal coding agent on zom
    \\
    \\  run "prompt"          start a session and run the agent loop
    \\  resume "prompt"       continue the last session
    \\  resume N "prompt"     continue session N
    \\  list                  list sessions
    \\  show N                print a session's transcript
    \\
;

const Tool = llm.Tool;

pub fn main(init: std.process.Init) !u8 {
    const arena_alloc = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena_alloc);
    const argv = args[1..];

    if (argv.len == 0 or std.mem.eql(u8, argv[0], "-h") or std.mem.eql(u8, argv[0], "--help")) {
        try writeOut(io, usage);
        return 0;
    }

    const cmd = argv[0];
    if (std.mem.eql(u8, cmd, "list")) {
        var st = try openStore(init);
        defer st.close();
        const list = try st.listSessions(arena_alloc);
        var w: std.Io.Writer.Allocating = .init(arena_alloc);
        for (list) |s| {
            const secs = @divTrunc(s.created_ms, 1000);
            try w.writer.print("{d}\t{d} turns\t{s}\t{s}\n", .{ s.serial, s.turn_count, isoTime(secs), s.cwd });
        }
        try writeOut(io, w.written());
        return 0;
    }
    if (std.mem.eql(u8, cmd, "show") and argv.len == 2) {
        var st = try openStore(init);
        defer st.close();
        const serial = std.fmt.parseInt(u64, argv[1], 10) catch {
            try writeOut(io, "show: expected a session number\n");
            return 1;
        };
        const loaded = (try st.loadTranscript(arena_alloc, serial)) orelse {
            try writeOut(io, "no such session\n");
            return 1;
        };
        var w: std.Io.Writer.Allocating = .init(arena_alloc);
        for (loaded.messages) |m| {
            try w.writer.print("── {s} ──\n{s}\n\n", .{ m.role.name(), m.content });
            if (m.tool_calls_json) |tc| try w.writer.print("[tool_calls] {s}\n", .{tc});
        }
        try writeOut(io, w.written());
        return 0;
    }

    // run / resume
    const is_resume = std.mem.eql(u8, argv[0], "resume");
    var prompt: []const u8 = "";
    var resume_serial: ?u64 = null;
    if (is_resume) {
        if (argv.len == 2) {
            prompt = argv[1];
        } else if (argv.len == 3) {
            resume_serial = std.fmt.parseInt(u64, argv[1], 10) catch null;
            prompt = argv[2];
        }
    } else if (std.mem.eql(u8, argv[0], "run") and argv.len == 2) {
        prompt = argv[1];
    } else {
        try writeOut(io, usage);
        return 1;
    }

    const cfg = loadConfig(init.environ_map);
    var st = try openStore(init);
    defer st.close();
    const cwd = try std.process.currentPathAlloc(io, arena_alloc);
    const now = zom.wallClockMillis();

    var transcript: []model.Message = &.{};
    var session_serial: u64 = 0;
    var session_cwd: []const u8 = cwd;
    var session_model: []const u8 = cfg.model;

    if (is_resume) {
        const target = resume_serial orelse (try st.lastSession()) orelse {
            try writeOut(io, "no previous session to resume\n");
            return 1;
        };
        const loaded = (try st.loadTranscript(arena_alloc, target)) orelse {
            try writeOut(io, "no such session\n");
            return 1;
        };
        transcript = loaded.messages;
        session_serial = loaded.serial;
        session_cwd = loaded.cwd;
        session_model = loaded.model;
        std.debug.print("resuming session {d} ({d} messages)\n", .{ target, loaded.messages.len });
    } else {
        session_serial = try st.createSession(cwd, cfg.model, @intCast(now));
        std.debug.print("session {d} created\n", .{session_serial});
    }

    var run_cfg = llm.Config{
        .base_url = cfg.base_url,
        .api_key = cfg.api_key,
        .model = if (hasEnvOverride(init.environ_map)) cfg.model else session_model,
    };
    _ = &run_cfg;

    const tctx = tools.Context{ .alloc = arena_alloc, .io = io, .cwd = session_cwd };
    runAgentLoop(.{
        .alloc = arena_alloc,
        .io = io,
        .cfg = run_cfg,
        .store = &st,
        .session_serial = session_serial,
        .transcript = &transcript,
        .prompt = prompt,
        .tools_ctx = tctx,
        .max_turns = 25,
    }) catch |e| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "\n[harness] turn failed: {s} — session {d} is resumable\n", .{ @errorName(e), session_serial }) catch "\n[harness] turn failed\n";
        try writeOut(io, msg);
        return 1;
    };

    return 0;
}

/// Process-wide streaming stdout writer. `File.writer()` is POSITIONAL:
/// every fresh writer starts at offset 0, so when stdout is a regular
/// file each call overwrote the previous output. Streaming mode writes
/// through one shared writer for the process lifetime.
var stdout_fw: ?std.Io.File.Writer = null;
var stdout_buf: [4096]u8 = undefined;

fn writeOut(io: std.Io, bytes: []const u8) !void {
    if (stdout_fw == null) stdout_fw = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    const w = &stdout_fw.?.interface;
    try w.writeAll(bytes);
    try w.flush();
}

fn openStore(init: std.process.Init) !store_mod.Store {
    const home = init.environ_map.get("HOME") orelse return error.NoHome;
    const path = try std.fmt.allocPrintSentinel(init.arena.allocator(), "{s}/.zigharness/harness.db", .{home}, 0);
    try std.Io.Dir.cwd().createDirPath(init.io, try std.fmt.allocPrint(init.arena.allocator(), "{s}/.zigharness", .{home}));
    return store_mod.Store.open(init.gpa, path);
}

const Config = struct {
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
};

fn getEnv(map: *std.process.Environ.Map, names: []const []const u8) ?[]const u8 {
    for (names) |n| {
        if (map.get(n)) |v| if (v.len > 0) return v;
    }
    return null;
}

fn hasEnvOverride(map: *std.process.Environ.Map) bool {
    return getEnv(map, &.{"ZIGHARNESS_MODEL"}) != null;
}

fn isoTime(secs: i64) [19]u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const day = epoch.getEpochDay();
    const yd = day.calculateYearDay();
    const d = yd.calculateMonthDay();
    const t = epoch.getDaySeconds();
    var buf: [19]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u32, yd.year),
        d.month.numeric(),
        d.day_index + 1,
        t.getHoursIntoDay(),
        t.getMinutesIntoHour(),
        t.getSecondsIntoMinute(),
    }) catch unreachable;
    return buf;
}

fn loadConfig(map: *std.process.Environ.Map) Config {
    const defaults = llm.Config{};
    return .{
        .base_url = getEnv(map, &.{ "ZIGHARNESS_BASE_URL", "OPENAI_BASE_URL" }) orelse defaults.base_url,
        .api_key = getEnv(map, &.{ "ZIGHARNESS_API_KEY", "OPENAI_API_KEY" }) orelse "",
        .model = getEnv(map, &.{"ZIGHARNESS_MODEL"}) orelse defaults.model,
    };
}

// ---- Agent loop.

const Loop = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: llm.Config,
    store: *store_mod.Store,
    session_serial: u64,
    transcript: *[]model.Message,
    prompt: []const u8,
    tools_ctx: tools.Context,
    max_turns: usize,
};

pub const tool_defs: []const Tool = &.{
    .{ .name = "read", .description = "Read a file from disk. Returns numbered lines.", .parameters_json = tools.read_schema },
    .{ .name = "bash", .description = "Run a shell command via bash -c and return stdout, stderr and the exit code.", .parameters_json = tools.bash_schema },
    .{ .name = "edit", .description = "Replace one exact occurrence of oldText with newText in a file.", .parameters_json = tools.edit_schema },
    .{ .name = "write", .description = "Create or overwrite a file with the given content.", .parameters_json = tools.write_schema },
};

fn appendMessage(t: *[]model.Message, alloc: std.mem.Allocator, m: model.Message) !void {
    const old = t.*;
    const next = try alloc.alloc(model.Message, old.len + 1);
    @memcpy(next[0..old.len], old);
    next[old.len] = m;
    t.* = next;
}

fn runAgentLoop(lp: Loop) !void {
    const alloc = lp.alloc;
    const io = lp.io;

    try appendMessage(lp.transcript, alloc, .{ .role = .user, .content = lp.prompt });
    // The user prompt rides with the first round-trip's persisted turn.
    var turn_messages = std.ArrayList(model.Message).empty;
    try turn_messages.append(alloc, .{ .role = .user, .content = lp.prompt });

    var turn: usize = 0;
    while (turn < lp.max_turns) : (turn += 1) {
        const reply = try llm.complete(alloc, io, lp.cfg, lp.transcript.*, tool_defs);
        try appendMessage(lp.transcript, alloc, .{
            .role = .assistant,
            .content = reply.content,
            .tool_calls_json = if (reply.tool_calls.len > 0) reply.tool_calls_json else null,
        });
        try turn_messages.append(alloc, lp.transcript.*[lp.transcript.*.len - 1]);
        if (reply.content.len > 0) {
            try writeOut(io, reply.content);
            try writeOut(io, "\n");
        }

        if (reply.tool_calls.len == 0) {
            try persistTurn(lp, turn_messages.items);
            return;
        }

        for (reply.tool_calls) |call| {
            const name = try alloc.dupe(u8, call.name);
            const res = tools.dispatch(lp.tools_ctx, name, resArgs(call.arguments_json));
            try writeOut(io, try std.fmt.allocPrint(alloc, "[tool {s}] {s}\n", .{ name, summary(res.text) }));
            const m = model.Message{
                .role = .tool,
                .content = res.text,
                .tool_call_id = call.id,
                .tool_name = name,
            };
            try appendMessage(lp.transcript, alloc, m);
            try turn_messages.append(alloc, m);
        }

        // Persist before the next LLM call: a failure mid-loop leaves a
        // resumable session with the tool results already recorded.
        try persistTurn(lp, turn_messages.items);
        turn_messages.clearRetainingCapacity();
    }
    try writeOut(io, "[max turns reached]\n");
}

fn persistTurn(lp: Loop, msgs: []const model.Message) !void {
    const persisted = try serializeMessages(lp.alloc, msgs);
    _ = try lp.store.appendTurn(lp.session_serial, persisted, @intCast(zom.wallClockMillis()));
}

fn resArgs(arguments_json: []const u8) []const u8 {
    return if (arguments_json.len == 0) "{}" else arguments_json;
}

fn summary(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..@min(end, 200)];
}

fn serializeMessages(alloc: std.mem.Allocator, msgs: []const model.Message) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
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
