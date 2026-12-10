//! zigharness — a minimal coding-agent harness on zom.
//!
//!   zigharness tui [N]           interactive session (N = resume)
//!   zigharness run "prompt"        new session, one turn, exit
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
const agent = @import("agent.zig");
const env_mod = @import("env.zig");
const term = @import("term.zig");
const tui = @import("tui.zig");
const mcp = @import("mcp.zig");

const writeOut = term.writeOut;

const usage =
    \\zigharness — minimal coding agent on zom
    \\
    \\  tui [N]               interactive session (N = resume a session)
    \\  run "prompt"          start a session and run one turn
    \\  resume "prompt"       continue the last session
    \\  resume N "prompt"     continue session N
    \\  list                  list sessions
    \\  show N                print a session's transcript
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena_alloc = init.arena.allocator();
    const io = init.io;
    // Process env wins, then ./.env, then ~/.zigharness/.env.
    var env = env_mod.load(arena_alloc, io, init.environ_map);

    const argv = (try init.minimal.args.toSlice(arena_alloc))[1..];
    if (argv.len == 0 or std.mem.eql(u8, argv[0], "-h") or std.mem.eql(u8, argv[0], "--help")) {
        try writeOut(io, usage);
        return 0;
    }

    const cmd = argv[0];
    if (std.mem.eql(u8, cmd, "tui") and argv.len <= 3) {
        var resume_target: ?u64 = null;
        if (argv.len == 2) {
            resume_target = std.fmt.parseInt(u64, argv[1], 10) catch null;
        } else if (argv.len == 3 and std.mem.eql(u8, argv[1], "resume")) {
            resume_target = std.fmt.parseInt(u64, argv[2], 10) catch null;
        }
        const cfg = loadConfig(&env);
        var st = try openStore(init);
        defer st.close();
        var ui_arena = std.heap.ArenaAllocator.init(init.gpa);
        defer ui_arena.deinit();
        // MCP servers: parsed once, connected inside tui.run.
        const mcp_cfgs: []mcp.ServerConfig = if (env.get("ZIGHARNESS_MCP")) |spec|
            env_mod.parseMcpServers(arena_alloc, spec) catch &.{}
        else
            &.{};
        return tui.run(.{
            .session_alloc = arena_alloc,
            .ui_alloc = ui_arena.allocator(),
            .io = io,
            .cfg = .{ .base_url = cfg.base_url, .api_key = cfg.api_key, .model = cfg.model, .stall_timeout_ms = cfg.stall_timeout_ms },
            .store = &st,
            .environ = init.environ_map,
            .context_tokens = cfg.context_tokens,
            .trim_mode = if (cfg.compact) .threshold else .last_resort,
            .mcp_cfgs = mcp_cfgs,
            // Only the process environment counts as deliberate: a model
            // that merely sits in a .env is a default, so a resumed session
            // keeps the model it was created with.
            .model_explicit = init.environ_map.get("ZIGHARNESS_MODEL") != null,
            .resume_session = resume_target,
        });
    }
    if (std.mem.eql(u8, cmd, "list")) {
        var st = try openStore(init);
        defer st.close();
        const list = try st.listSessions(arena_alloc);
        var w: std.Io.Writer.Allocating = .init(arena_alloc);
        for (list) |s| {
            try w.writer.print("{d}\t{d} turns\t{s}\t{s}\n", .{ s.serial, s.turn_count, isoTime(@divTrunc(s.created_ms, 1000)), s.cwd });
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

    const is_resume = std.mem.eql(u8, cmd, "resume");
    var prompt: []const u8 = "";
    var resume_serial: ?u64 = null;
    if (is_resume) {
        if (argv.len == 2) {
            prompt = argv[1];
        } else if (argv.len == 3) {
            resume_serial = std.fmt.parseInt(u64, argv[1], 10) catch null;
            prompt = argv[2];
        } else {
            try writeOut(io, usage);
            return 1;
        }
    } else if (std.mem.eql(u8, cmd, "run") and argv.len == 2) {
        prompt = argv[1];
    } else {
        try writeOut(io, usage);
        return 1;
    }

    const cfg = loadConfig(&env);
    var st = try openStore(init);
    defer st.close();
    const now: i64 = @intCast(zom.wallClockMillis());

    var transcript: []model.Message = &.{};
    var session_serial: u64 = 0;
    var session_cwd: []const u8 = try std.process.currentPathAlloc(io, arena_alloc);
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
    } else {
        session_serial = try st.createSession(session_cwd, cfg.model, now);
    }

    // The session's model wins on resume unless the env overrides it.
    var active: std.ArrayList([]const u8) = .empty;
    var budget = agent.ContextBudget{ .context_tokens = cfg.context_tokens, .trim_mode = if (cfg.compact) .threshold else .last_resort };
    var sink = CliSink{ .io = io, .session = session_serial, .show_reasoning = envSet(&env, "ZIGHARNESS_REASONING") };

    // MCP: connect for this turn, report notes through the sink, close at exit.
    var mcp_notes: std.ArrayList([]const u8) = .empty;
    var mcp_conns: []*mcp.Connection = &.{};
    var mcp_servers = agent.McpServers{};
    if (env.get("ZIGHARNESS_MCP")) |spec| {
        const cfgs = env_mod.parseMcpServers(arena_alloc, spec) catch &.{};
        if (cfgs.len > 0) {
            if (mcp.connectAll(arena_alloc, io, cfgs, &mcp_notes)) |conns| {
                mcp_conns = conns;
                mcp_servers = .{ .conns = conns };
            } else |_| {}
        }
    }
    defer mcp.closeAll(mcp_conns);
    for (mcp_notes.items) |note| try writeOut(io, note);
    if (mcp_notes.items.len > 0) try writeOut(io, "\n");

    agent.runTurn(.{
        .alloc = arena_alloc,
        .io = io,
        .cfg = .{
            .base_url = cfg.base_url,
            .api_key = cfg.api_key,
            .model = if (init.environ_map.get("ZIGHARNESS_MODEL") != null) cfg.model else session_model,
            .debug = envSet(&env, "ZIGHARNESS_DEBUG"),
            .stall_timeout_ms = cfg.stall_timeout_ms,
        },
        .store = &st,
        .session_serial = session_serial,
        .transcript = &transcript,
        .prompt = prompt,
        .home = init.environ_map.get("HOME"),
        .active_conventions = &active,
        .budget = &budget,
        .mcp_servers = &mcp_servers,
        .tools_ctx = .{ .alloc = arena_alloc, .io = io, .cwd = session_cwd },
        .sink = .{ .ctx = &sink, .emit = CliSink.emit },
    }) catch {
        // The sink already reported the failure; just fail the exit.
        return 1;
    };
    return 0;
}

/// Plain stdout rendering for the one-shot commands.
const CliSink = struct {
    io: std.Io,
    session: u64,
    show_reasoning: bool = false,

    fn emit(ctx: *anyopaque, ev: agent.Event) anyerror!void {
        const self: *CliSink = @ptrCast(@alignCast(ctx));
        var buf: [512]u8 = undefined;
        switch (ev) {
            .prompt => |p| {
                try writeOut(self.io, "> ");
                try writeOut(self.io, p);
                try writeOut(self.io, "\n");
            },
            .text => |t| try writeOut(self.io, t),
            .text_end => try writeOut(self.io, "\n"),
            .tool_start => |e| try writeOut(self.io, fmtLine(&buf, "[tool {s}] {s}\n", .{ e.name, e.summary })),
            .tool_end => |e| {
                if (e.failed) try writeOut(self.io, fmtLine(&buf, "[tool {s}] failed: {s}", .{ e.name, e.summary }));
            },
            .status => |s| std.debug.print("llm: {s}\n", .{s}),
            .persisted => {},
            .interrupted => try writeOut(self.io, "[interrupted]\n"),
            .conventions => |paths| {
                for (paths) |p| try writeOut(self.io, fmtLine(&buf, "[conventions] {s}\n", .{p}));
            },
            .reasoning => |t| if (self.show_reasoning) try writeOut(self.io, t),
            .usage => {},
            .trimmed => |x| try writeOut(self.io, fmtLine(&buf, "[context] omitted {d} earlier turn(s) (~{d} tokens)\n", .{ x.omitted, x.est_tokens })),
            .failed => |name| try writeOut(self.io, fmtLine(&buf, "[harness] turn failed: {s} — session {d} is resumable\n", .{ name, self.session })),
        }
    }

    fn fmtLine(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(buf, fmt, args) catch "[output too long]\n";
    }
};

fn openStore(init: std.process.Init) !store_mod.Store {
    const home = init.environ_map.get("HOME") orelse return error.NoHome;
    const dir = try std.fmt.allocPrint(init.arena.allocator(), "{s}/.zigharness", .{home});
    try std.Io.Dir.cwd().createDirPath(init.io, dir);
    const path = try std.fmt.allocPrintSentinel(init.arena.allocator(), "{s}/harness.db", .{dir}, 0);
    return store_mod.Store.open(init.gpa, path);
}

const Config = struct {
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    context_tokens: usize = agent.default_context_tokens,
    compact: bool = false,
    stall_timeout_ms: i64 = 120_000,
};

fn getEnv(ov: *const env_mod.Overlay, names: []const []const u8) ?[]const u8 {
    return ov.getAny(names);
}

fn envSet(ov: *const env_mod.Overlay, name: []const u8) bool {
    return ov.get(name) != null;
}

fn loadConfig(ov: *const env_mod.Overlay) Config {
    const defaults = llm.Config{};
    return .{
        .base_url = getEnv(ov, &.{ "ZIGHARNESS_BASE_URL", "OPENAI_BASE_URL" }) orelse defaults.base_url,
        .api_key = getEnv(ov, &.{ "ZIGHARNESS_API_KEY", "OPENAI_API_KEY" }) orelse "",
        .model = getEnv(ov, &.{"ZIGHARNESS_MODEL"}) orelse defaults.model,
        .context_tokens = if (getEnv(ov, &.{"ZIGHARNESS_CONTEXT_TOKENS"})) |v| std.fmt.parseInt(usize, v, 10) catch agent.default_context_tokens else agent.default_context_tokens,
        .compact = if (getEnv(ov, &.{"ZIGHARNESS_COMPACT"})) |v| std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true") else false,
        .stall_timeout_ms = if (getEnv(ov, &.{"ZIGHARNESS_STALL_TIMEOUT_MS"})) |v| std.fmt.parseInt(i64, v, 10) catch 120_000 else 120_000,
    };
}

fn isoTime(secs: i64) [19]u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const yd = epoch.getEpochDay().calculateYearDay();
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
