//! zigharness — a minimal coding-agent harness on zom.
//!
//!   zigharness                     interactive session (same as `tui`)
//!   zigharness tui [N]           interactive session (N = resume)
//!   zigharness run "prompt"        new session, one turn, exit
//!   zigharness resume "prompt"     continue the last session (no prompt: the TUI)
//!   zigharness resume N "prompt"   continue session N
//!   zigharness improve [hint]      self-improvement cycle on this repo
//!   zigharness list                list sessions
//!   zigharness show N              print a session's transcript
//!
//! Config: ZIGHARNESS_BASE_URL, ZIGHARNESS_API_KEY (or OPENAI_API_KEY),
//! ZIGHARNESS_MODEL. State lives in ~/.zigharness/harness.db.
const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");
const llm = @import("llm.zig");
const providers = @import("providers.zig");
const tools = @import("tools.zig");
const store_mod = @import("store.zig");
const agent = @import("agent.zig");
const env_mod = @import("env.zig");
const term = @import("term.zig");
const tui = @import("tui.zig");
const card = @import("card.zig");
const mcp = @import("mcp.zig");
const ext = @import("ext.zig");

const writeOut = term.writeOut;
const markdown = @import("markdown.zig");

const usage =
    \\zigharness — minimal coding agent on zom
    \\
    \\  tui [N]               interactive session (N = resume a session)
    \\  (no command)          same as tui
    \\  run "prompt"          start a session and run one turn
    \\  run --json "prompt"   the same, one JSON line per event (for programs)
    \\      --system FILE       with this as its system prompt
    \\      --tools a,b         and only these tools (x__* for all of x's)
    \\  resume "prompt"       continue the last session (no prompt: the TUI)
    \\  resume N "prompt"     continue session N
    \\  improve [hint]        run a self-improvement cycle on this repo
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
    if (argv.len > 0 and (std.mem.eql(u8, argv[0], "-h") or std.mem.eql(u8, argv[0], "--help"))) {
        try writeOut(io, usage);
        return 0;
    }
    // No command: straight into the TUI, a new session.
    if (argv.len == 0) return launchTui(init, &env, null);

    const cmd = argv[0];
    if (std.mem.eql(u8, cmd, "tui") and argv.len <= 3) {
        return launchTui(init, &env, tuiResumeTarget(argv[1..]));
    }
    // `resume` with no text: back into the TUI on the latest session.
    if (std.mem.eql(u8, cmd, "resume") and argv.len == 1) {
        var st = try openStore(init);
        defer st.close();
        return launchTui(init, &env, try st.lastSession());
    }
    if (std.mem.eql(u8, cmd, "list")) {
        var st = try openStore(init);
        defer st.close();
        const list = try st.listSessions(arena_alloc);
        var w: std.Io.Writer.Allocating = .init(arena_alloc);
        for (list) |s| {
            try w.writer.print("{d}\t{d} turns\t{s}\t{s}\t{s}\t{s}\n", .{ s.serial, s.turn_count, s.model, isoTime(@divTrunc(s.created_ms, 1000)), s.cwd, try term.oneLine(arena_alloc, s.title) });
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
        // Tool output is stored as it was, escape codes and all: right
        // for a pipe, not for a terminal.
        const to_terminal = try std.Io.File.stdout().isTty(io);
        try writeOut(io, if (to_terminal) try std.fmt.allocPrint(arena_alloc, "{f}", .{term.visible(w.written())}) else w.written());
        return 0;
    }

    reportRefused(&env);
    const is_resume = std.mem.eql(u8, cmd, "resume");
    const is_improve = std.mem.eql(u8, cmd, "improve");
    var prompt: []const u8 = "";
    var resume_serial: ?u64 = null;
    var cwd_override: ?[]const u8 = null;
    // One JSON line per event on stdout, for a program that runs this one.
    var json = false;
    var persona: agent.Persona = .{};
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
    } else if (std.mem.eql(u8, cmd, "run") and argv.len >= 2) {
        var i: usize = 1;
        while (i + 1 < argv.len) : (i += 1) {
            if (std.mem.eql(u8, argv[i], "--json")) {
                json = true;
            } else if (std.mem.eql(u8, argv[i], "--system") and i + 2 < argv.len) {
                i += 1;
                persona.system = std.Io.Dir.cwd().readFileAlloc(io, argv[i], arena_alloc, .limited(1 << 20)) catch |e| {
                    try writeOut(io, try std.fmt.allocPrint(arena_alloc, "run: cannot read {s}: {s}\n", .{ argv[i], @errorName(e) }));
                    return 1;
                };
            } else if (std.mem.eql(u8, argv[i], "--tools") and i + 2 < argv.len) {
                i += 1;
                var names: std.ArrayList([]const u8) = .empty;
                var it = std.mem.tokenizeAny(u8, argv[i], ", ");
                while (it.next()) |n| try names.append(arena_alloc, n);
                persona.tools = names.items;
            } else {
                try writeOut(io, usage);
                return 1;
            }
        }
        prompt = argv[argv.len - 1];
    } else if (is_improve and argv.len <= 2) {
        // A self-improvement cycle: a normal session whose working
        // directory is the harness's own source tree and whose first
        // message is the cycle protocol. The optional argument is an
        // operator hint — steering, not an order.
        const repo = resolveSelfRepo(io, arena_alloc, &env) catch |e| {
            const msg: []const u8 = switch (e) {
                error.NotAZigharnessRepo => "improve: ZIGHARNESS_SELF_REPO does not point at a zigharness checkout (needs build.zig and src/main.zig)\n",
                error.NoRepoFound => "improve: no zigharness source tree — run improve from the repo, or set ZIGHARNESS_SELF_REPO\n",
                else => "improve: could not resolve the source repo\n",
            };
            try writeOut(io, msg);
            return 1;
        };
        cwd_override = repo;
        const date = isoTime(@divTrunc(@as(i64, @intCast(zom.wallClockMillis())), 1000))[0..10];
        prompt = try improvePrompt(arena_alloc, date, if (argv.len == 2) argv[1] else null);
    } else {
        try writeOut(io, usage);
        return 1;
    }

    const set = try loadModels(init, &env);
    if (set.trouble.len > 0) std.debug.print("{f}\n", .{term.visible(set.trouble)});
    var chosen = set.chosen;
    var st = try openStore(init);
    defer st.close();
    const now: i64 = @intCast(zom.wallClockMillis());

    var transcript: []model.Message = &.{};
    var session_serial: u64 = 0;
    var session_cwd: []const u8 = cwd_override orelse (try std.process.currentPathAlloc(io, arena_alloc));

    if (is_resume) {
        const target = resume_serial orelse (try st.lastSession()) orelse {
            try writeOut(io, "no previous session to resume\n");
            return 1;
        };
        const loaded = (try st.loadTranscript(arena_alloc, target)) orelse {
            try writeOut(io, "no such session\n");
            return 1;
        };
        transcript = agent.sinceHandoff(loaded.messages);
        session_serial = loaded.serial;
        session_cwd = loaded.cwd;
        // The session's model, unless the environment names another.
        if (processModel(init) == null) {
            var why: []const u8 = "";
            chosen = (try set.providers.resolve(arena_alloc, loaded.model, &why)) orelse {
                try writeOut(io, try std.fmt.allocPrint(arena_alloc, "the session's model cannot be used: {s}\n", .{why}));
                return 1;
            };
        }
    } else {
        session_serial = try st.createSession(session_cwd, if (chosen) |c| c.label else "", now);
    }

    const choice = chosen orelse return 1; // `trouble` said why
    var active: std.ArrayList([]const u8) = .empty;
    var budget = agent.ContextBudget{ .context_tokens = choice.context };
    var sink = CliSink{ .io = io, .alloc = arena_alloc, .session = session_serial, .show_reasoning = envSet(&env, "ZIGHARNESS_REASONING") };
    // The reply is rendered as markdown when stdout is a terminal, and
    // passes through as the model wrote it when it is piped.
    var md = markdown.Stream.init(init.gpa, .{});
    defer md.deinit();
    if (try std.Io.File.stdout().isTty(io)) sink.md = &md;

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
    if (!json) {
        for (mcp_notes.items) |note| try writeOut(io, try std.fmt.allocPrint(arena_alloc, "{f}", .{term.visible(note)}));
        if (mcp_notes.items.len > 0) try writeOut(io, "\n");
    }

    // Extensions, for this one turn as MCP servers are: found by the
    // env key or under ~/.zigharness/extensions, started here.
    var ext_notes: std.ArrayList([]const u8) = .empty;
    const ext_manifests = ext.discover(arena_alloc, io, init.environ_map.get("HOME"), env.get("ZIGHARNESS_EXTENSIONS"), null) catch &.{};
    var exts = ext.Extensions{};
    exts.list = startExtensions(arena_alloc, io, ext_manifests, &ext_notes);
    defer exts.closeAll();
    if (!json) {
        for (ext_notes.items) |note| try writeOut(io, try std.fmt.allocPrint(arena_alloc, "{f}\n", .{term.visible(note)}));
        if (ext_notes.items.len > 0) try writeOut(io, "\n");
    }

    if (is_improve) {
        var line: std.Io.Writer.Allocating = .init(arena_alloc);
        try line.writer.print("[improve] session {d} · repo {s}\n", .{ session_serial, session_cwd });
        try writeOut(io, line.written());
    }
    // ctrl+c during a one-shot run: set the turn's interrupt flag and
    // let the turn unwind (the session is persisted as resumable and the
    // bash tool kills its child process group) instead of the default
    // SIGINT death, which orphaned the child and saved nothing.
    var interrupt_flag = std.atomic.Value(bool).init(false);
    installSigInt(&interrupt_flag);

    var json_sink = JsonSink{ .io = io, .alloc = arena_alloc };
    const ran = agent.runTurn(.{
        .alloc = arena_alloc,
        .interrupt = &interrupt_flag,
        .io = io,
        .cfg = .{
            .base_url = choice.base_url,
            .api_key = choice.api_key,
            .model = choice.model,
            .debug = envSet(&env, "ZIGHARNESS_DEBUG"),
            .stall_timeout_ms = stallTimeout(&env),
        },
        .store = &st,
        .session_serial = session_serial,
        .transcript = &transcript,
        .prompt = prompt,
        .home = init.environ_map.get("HOME"),
        .active_conventions = &active,
        .persona = persona,
        .budget = &budget,
        .mcp_servers = &mcp_servers,
        .extensions = &exts,
        .tools_ctx = .{ .alloc = arena_alloc, .io = io, .cwd = session_cwd },
        .sink = if (json) .{ .ctx = &json_sink, .emit = JsonSink.emit } else .{ .ctx = &sink, .emit = CliSink.emit },
    });
    if (json) {
        if (ran) |_| {} else |e| if (json_sink.err == null) {
            json_sink.err = @errorName(e);
        }
        try json_sink.done(budget.totals);
        return if (json_sink.err == null) 0 else 1;
    }
    ran catch {
        // The sink already reported the failure; just fail the exit.
        return 1;
    };
    return 0;
}

/// `run --json`: what a program driving an agent needs. A `tool` line as
/// each call starts, and one `done` line last: the final message (what
/// came before a tool call was not it), or why there is none.
const JsonSink = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    calls: usize = 0,
    err: ?[]const u8 = null,

    fn emit(ctx: *anyopaque, ev: agent.Event) anyerror!void {
        const self: *JsonSink = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .text => |t| try self.text.appendSlice(self.alloc, t),
            .tool_start => |e| {
                self.text.clearRetainingCapacity();
                self.calls += 1;
                try self.write(.{ .type = "tool", .name = e.name, .what = try self.utf8(e.shown.what) });
            },
            .interrupted => self.err = "interrupted",
            .failed => |why| self.err = try self.utf8(why),
            else => {},
        }
    }

    fn done(self: *JsonSink, used: llm.Usage) !void {
        try self.write(.{
            .type = "done",
            .text = try self.utf8(self.text.items),
            .@"error" = self.err,
            .tool_calls = self.calls,
            .prompt_tokens = used.prompt_tokens,
            .completion_tokens = used.completion_tokens,
        });
    }

    /// A string that is not UTF-8 would be written as an array of bytes.
    fn utf8(self: *JsonSink, text: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, "{f}", .{std.unicode.fmtUtf8(text)});
    }

    fn write(self: *JsonSink, line: anytype) !void {
        var w: std.Io.Writer.Allocating = .init(self.alloc);
        try std.json.Stringify.value(line, .{}, &w.writer);
        try w.writer.writeByte('\n');
        try writeOut(self.io, w.written());
    }
};

/// Plain stdout rendering for the one-shot commands.
const CliSink = struct {
    io: std.Io,
    /// Arena for scratch output (tool blocks); lives for the process.
    alloc: std.mem.Allocator,
    session: u64,
    show_reasoning: bool = false,
    /// Markdown renderer for the reply in flight; null when the output is
    /// not a terminal. No colour here, so it only shapes blocks (fence
    /// bars, list markers).
    md: ?*markdown.Stream = null,
    /// The message in flight had text, whose last line may still be open.
    in_text: bool = false,
    /// A tool call was the last thing printed: a blank line goes before
    /// what follows it.
    after_card: bool = false,

    fn emit(ctx: *anyopaque, ev: agent.Event) anyerror!void {
        const self: *CliSink = @ptrCast(@alignCast(ctx));
        const prints = switch (ev) {
            .text, .interrupted, .conventions, .compacted, .not_compacted, .failed => true,
            .reasoning => self.show_reasoning,
            else => false,
        };
        if (prints and self.after_card) {
            self.after_card = false;
            try writeOut(self.io, "\n");
        }
        if (self.md) |md| switch (ev) {
            .text => |t| {
                const out = try md.feed(t);
                defer md.alloc.free(out);
                try writeOut(self.io, out);
                return;
            },
            .text_end => {
                const out = try md.finish();
                defer md.alloc.free(out);
                try writeOut(self.io, out);
                return;
            },
            .reasoning => |t| {
                if (self.show_reasoning) try writeOut(self.io, try std.fmt.allocPrint(self.alloc, "{f}", .{term.visible(t)}));
                return;
            },
            // The turn ends without `text_end` (interrupted, failed):
            // whatever the renderer holds still prints, then the event's
            // own line follows on a fresh line.
            .interrupted, .failed => {
                const out = try md.finish();
                defer md.alloc.free(out);
                try writeOut(self.io, out);
            },
            else => {},
        };
        switch (ev) {
            .prompt => |p| {
                try writeOut(self.io, "> ");
                try writeOut(self.io, p);
                try writeOut(self.io, "\n");
            },
            .text => |t| {
                self.in_text = true;
                try writeOut(self.io, t);
            },
            .text_end => {
                if (self.in_text) try writeOut(self.io, "\n");
                self.in_text = false;
            },
            .tool_start, .tool_end => {
                var scratch = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer scratch.deinit();
                // Wrapped for a terminal only: in a file a line is a line.
                const cols = if (self.md == null) null else if (term.size()) |sz| sz.cols else null;
                switch (ev) {
                    .tool_start => |e| {
                        try writeOut(self.io, "\n");
                        try writeOut(self.io, try card.call(scratch.allocator(), .{}, cols, .running, e.name, e.shown));
                    },
                    .tool_end => |e| try writeOut(self.io, try card.result(scratch.allocator(), .{}, cols, e)),
                    else => unreachable,
                }
                self.after_card = true;
            },
            .status => |s| std.debug.print("llm: {f}\n", .{term.visible(s)}),
            .persisted => {},
            .interrupted => try writeOut(self.io, "[interrupted]\n"),
            .steered => {}, // the one-shot commands have no /btw
            .conventions => |paths| {
                for (paths) |p| try self.print("[conventions] {f}\n", .{term.visible(p)});
            },
            .reasoning => |t| if (self.show_reasoning) try writeOut(self.io, t),
            .meter => {},
            // Only the TUI runs `!command`; the one-shot commands never
            // see one. Should it arrive anyway, print it and free the
            // arena it owns rather than leak it.
            .shell_end => |e| {
                try writeOut(self.io, e.stdout);
                try writeOut(self.io, e.stderr);
                try writeOut(self.io, e.exit_line);
                e.arena.deinit();
            },
            .compacted => |x| try self.print("[context] {d} tokens handed off as a note of {d}\n", .{ x.before, x.after }),
            .not_compacted => |why| try self.print("[context] no handoff: {f}\n", .{term.visible(why)}),
            .failed => |name| try self.print("[harness] turn failed: {f} — session {d} is resumable\n", .{ term.visible(name), self.session }),
        }
    }

    fn print(self: *CliSink, comptime fmt: []const u8, args: anytype) !void {
        try writeOut(self.io, try std.fmt.allocPrint(self.alloc, fmt, args));
    }
};

/// Args after `tui`: `N`, or `resume N`. A non-number (or anything
/// else) starts a new session, as before.
fn tuiResumeTarget(args: []const []const u8) ?u64 {
    if (args.len == 1) return std.fmt.parseInt(u64, args[0], 10) catch null;
    if (args.len == 2 and std.mem.eql(u8, args[0], "resume")) return std.fmt.parseInt(u64, args[1], 10) catch null;
    return null;
}

/// The interactive TUI on a new session, or on session `resume_target`.
fn launchTui(init: std.process.Init, env: *const env_mod.Overlay, resume_target: ?u64) !u8 {
    const arena_alloc = init.arena.allocator();
    const io = init.io;
    reportRefused(env);
    const set = try loadModels(init, env);
    var st = try openStore(init);
    defer st.close();
    var ui_arena = std.heap.ArenaAllocator.init(init.gpa);
    defer ui_arena.deinit();
    var ext_notes: std.ArrayList([]const u8) = .empty;
    // MCP servers: parsed once, connected inside tui.run.
    const mcp_cfgs: []mcp.ServerConfig = if (env.get("ZIGHARNESS_MCP")) |spec|
        env_mod.parseMcpServers(arena_alloc, spec) catch &.{}
    else
        &.{};
    // Extensions: discovered and started here, so their notes print
    // with the banner; the processes outlive every turn.
    const ext_manifests = ext.discover(arena_alloc, io, init.environ_map.get("HOME"), env.get("ZIGHARNESS_EXTENSIONS"), null) catch &.{};
    var exts = ext.Extensions{};
    exts.list = startExtensions(arena_alloc, io, ext_manifests, &ext_notes);
    return tui.run(.{
        .session_alloc = arena_alloc,
        .ui_alloc = ui_arena.allocator(),
        .io = io,
        .cfg = .{ .stall_timeout_ms = stallTimeout(env) },
        .providers = set.providers,
        .choice = set.chosen,
        .model_trouble = set.trouble,
        .store = &st,
        .environ = init.environ_map,
        .mcp_cfgs = mcp_cfgs,
        .extensions = exts,
        .ext_notes = ext_notes.items,
        // Only the process environment counts as deliberate: a model
        // that merely sits in a .env is a default, so a resumed session
        // keeps the model it was created with.
        .model_explicit = processModel(init) != null,
        .resume_session = resume_target,
    });
}

/// Start every manifest's extension; one that fails to start is
/// noted and skipped — a dead extension must not take the session down,
/// the rule an MCP server follows.
fn startExtensions(alloc: std.mem.Allocator, io: std.Io, manifests: []const ext.Manifest, notes: *std.ArrayList([]const u8)) []*ext.Extension {
    var list: std.ArrayList(*ext.Extension) = .empty;
    for (manifests) |m| {
        const e = ext.Extension.start(alloc, io, m) catch |err| {
            const dead = alloc.create(ext.Extension) catch continue;
            dead.* = ext.Extension.unavailable(alloc, io, m, @errorName(err));
            list.append(alloc, dead) catch {};
            const why = @errorName(err);
            notes.append(alloc, std.fmt.allocPrint(alloc, "extension {s}: unavailable ({s})", .{ m.id, why }) catch continue) catch {};
            continue;
        };
        const live = alloc.create(ext.Extension) catch continue;
        live.* = e;
        list.append(alloc, live) catch continue;
        const note = std.fmt.allocPrint(alloc, "extension {s}: {d} tool(s), {d} command(s){s}", .{
            m.id,
            live.tools.len,
            live.commands.len,
            if (live.chords.len > 0) ", listening for a key" else "",
        }) catch continue;
        notes.append(alloc, note) catch continue;
    }
    return list.toOwnedSlice(alloc) catch &.{};
}

/// The user's sessions, or the file ZIGHARNESS_DB names: a program that
/// runs agents keeps theirs out of the user's list, and off `resume`.
/// From the process environment only: no .env file moves a database.
fn openStore(init: std.process.Init) !store_mod.Store {
    if (init.environ_map.get("ZIGHARNESS_DB")) |p| if (p.len > 0)
        return store_mod.Store.open(init.gpa, try init.arena.allocator().dupeSentinel(u8, p, 0));
    const home = init.environ_map.get("HOME") orelse return error.NoHome;
    const dir = try std.fmt.allocPrint(init.arena.allocator(), "{s}/.zigharness", .{home});
    try std.Io.Dir.cwd().createDirPath(init.io, dir);
    // The dir holds the database and the .env key file: owner-only,
    // whatever the umask was. Best-effort — a failure here is not fatal.
    tightenDirPerms(init.io, dir) catch {};
    const path = try std.fmt.allocPrintSentinel(init.arena.allocator(), "{s}/harness.db", .{dir}, 0);
    return store_mod.Store.open(init.gpa, path);
}

/// chmod 700 on the data dir (the db and .env key live there). POSIX
/// only; on other platforms this is a no-op wrapper.
/// SIGINT during a one-shot turn flips the flag the turn polls between
/// steps; the handler itself does nothing else (no exit, no longjmp).
fn installSigInt(flag: *std.atomic.Value(bool)) void {
    if (@import("builtin").os.tag == .windows) return;
    const Handler = struct {
        var g_flag: ?*std.atomic.Value(bool) = null;
        fn handle(_: std.c.SIG) callconv(.c) void {
            if (g_flag) |f| f.store(true, .release);
        }
    };
    Handler.g_flag = flag;
    var mask: std.c.sigset_t = undefined;
    _ = std.c.sigemptyset(&mask);
    const act: std.c.Sigaction = .{
        .handler = .{ .handler = Handler.handle },
        .mask = mask,
        .flags = 0,
    };
    _ = std.c.sigaction(std.c.SIG.INT, &act, null);
}

fn tightenDirPerms(io: std.Io, path: []const u8) !void {
    _ = io;
    if (@import("builtin").os.tag == .windows) return;
    const z = try std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}", .{path}, 0);
    defer std.heap.page_allocator.free(z);
    if (std.c.fchmodat(std.posix.AT.FDCWD, z, 0o700, 0) != 0) return error.ChmodFailed;
}

// ---- improve: self-run improvement cycles.

/// The cycle protocol, sent as the first user message of an `improve`
/// session. Hardcoded in the binary so the harness knows how to improve
/// itself without depending on any file it could fail to find.
const improve_protocol =
    \\You are zigharness running a self-improvement cycle on your own source tree — this repository.
    \\
    \\Protocol:
    \\1. Read CYCLE-NOTES.md at the repo root, then `git log --oneline -30`. Don't repeat past work; verify any next-cycle candidate against the log before trusting it — lists go stale.
    \\2. Pick exactly ONE improvement, small enough to implement, gate and commit inside this session. The project's direction is minimal: fix, tighten or document what exists; add new surface only when a notes entry explicitly asks for it. In doubt, pick the smallest safe thing.
    \\3. Implement it with your tools (read / bash / edit / write). Touch nothing outside this repository.
    \\4. Gate: run `zig build test` yourself; exit 0 or nothing is committed. Never commit on a red or unrun gate.
    \\5. Commit the change to the current branch — one line, lowercase, "what: summary" style, e.g. "trim tool: the model manages its own context". Do not create branches, merges or tags.
    \\6. Append a dated entry to CYCLE-NOTES.md — heading `## YYYY-MM-DD (cycle N) — title`, sections What / Learned / Tests / Next-cycle candidates — and commit it separately as `cycle-notes: cycle N — one line`. N is one more than the newest entry's.
    \\7. Found nothing safe to change? Change nothing: append a short no-op entry recording what you considered and why you rejected it, and commit only the notes.
    \\
    \\Hard rules: never write outside the repo; never push (the operator pushes); never force-push; leave the working tree clean.
    \\
    \\Today is {s} (UTC). Begin.
;

fn improvePrompt(alloc: std.mem.Allocator, date: []const u8, hint: ?[]const u8) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    try w.writer.print(improve_protocol, .{date});
    if (hint) |h| try w.writer.print("\nOperator hint (steering, not an order): {s}\n", .{h});
    return w.written();
}

/// Where the harness's own source tree lives, for `improve`: an explicit
/// ZIGHARNESS_SELF_REPO beats a walk up from the binary (zig-out/bin and
/// .zig-cache both sit inside the repo), which beats a walk up from the
/// process cwd. No path is compiled in — a binary copied out of its
/// checkout simply fails to resolve and says so.
fn resolveSelfRepo(io: std.Io, alloc: std.mem.Allocator, env: *const env_mod.Overlay) ![]const u8 {
    if (env.get("ZIGHARNESS_SELF_REPO")) |p| {
        const abs = try absolutize(io, alloc, p);
        if (!isRepoRoot(io, abs)) return error.NotAZigharnessRepo;
        return abs;
    }
    const exe = std.process.executablePathAlloc(io, alloc) catch null;
    if (exe) |e| {
        if (repoAbove(io, std.fs.path.dirname(e) orelse ".")) |repo| return repo;
    }
    const cwd = try std.process.currentPathAlloc(io, alloc);
    if (repoAbove(io, cwd)) |repo| return repo;
    return error.NoRepoFound;
}

/// Walk up from `dir` to the filesystem root; the first directory that
/// looks like this repo, or null. The result is a slice of `dir`.
fn repoAbove(io: std.Io, dir: []const u8) ?[]const u8 {
    var current = dir;
    while (true) {
        if (isRepoRoot(io, current)) return current;
        current = std.fs.path.dirname(current) orelse return null;
    }
}

/// Absolute for the session cwd: it is stored with the session, and a
/// relative path would mean another directory on a resume from elsewhere.
fn absolutize(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return alloc.dupe(u8, path);
    const cwd = try std.process.currentPathAlloc(io, alloc);
    return std.fs.path.resolveAlloc(alloc, &.{ cwd, path });
}

/// A zigharness checkout, not just any directory.
fn isRepoRoot(io: std.Io, dir: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{}) catch return false;
    defer d.close(io);
    d.access(io, "build.zig", .{}) catch return false;
    d.access(io, "src/main.zig", .{}) catch return false;
    return true;
}

const testing = std.testing;

test "resolveSelfRepo: the binary sits inside this repo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var proc = std.process.Environ.Map{ .array_hash_map = .empty, .allocator = a };
    var ov = env_mod.Overlay{ .process = &proc };

    // The test binary runs from .zig-cache/o/<hash> inside the repo, so
    // the walk up from the executable must find it — that is also the
    // path `zig-out/bin/zigharness improve` takes.
    const repo = try resolveSelfRepo(io, a, &ov);
    try testing.expect(isRepoRoot(io, repo));
    const exe = try std.process.executablePathAlloc(io, a);
    try testing.expect(std.mem.startsWith(u8, exe, repo));
    // The test cwd is the repo root; the walk may stop exactly there.
    const cwd = try std.process.currentPathAlloc(io, a);
    try testing.expect(std.mem.startsWith(u8, cwd, repo));
}

test "resolveSelfRepo: ZIGHARNESS_SELF_REPO overrides; a bogus one is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var proc = std.process.Environ.Map{ .array_hash_map = .empty, .allocator = a };
    try proc.put("ZIGHARNESS_SELF_REPO", "/nonexistent-zigharness-checkout");
    var ov = env_mod.Overlay{ .process = &proc };
    try testing.expectError(error.NotAZigharnessRepo, resolveSelfRepo(io, a, &ov));

    // An explicit override pointing at the real repo resolves to it.
    var proc2 = std.process.Environ.Map{ .array_hash_map = .empty, .allocator = a };
    var ov2 = env_mod.Overlay{ .process = &proc2 };
    const repo = try resolveSelfRepo(io, a, &ov2);
    var proc3 = std.process.Environ.Map{ .array_hash_map = .empty, .allocator = a };
    try proc3.put("ZIGHARNESS_SELF_REPO", repo);
    var ov3 = env_mod.Overlay{ .process = &proc3 };
    const via_env = try resolveSelfRepo(io, a, &ov3);
    try testing.expect(isRepoRoot(io, via_env));
}

test "tuiResumeTarget: `tui N` and `tui resume N`; bare, junk and extra args start fresh" {
    try testing.expectEqual(@as(?u64, 7), tuiResumeTarget(&.{"7"}));
    try testing.expectEqual(@as(?u64, 7), tuiResumeTarget(&.{ "resume", "7" }));
    try testing.expectEqual(@as(?u64, null), tuiResumeTarget(&.{}));
    // Not a session number: never silently the wrong session.
    try testing.expectEqual(@as(?u64, null), tuiResumeTarget(&.{"soon"}));
    try testing.expectEqual(@as(?u64, null), tuiResumeTarget(&.{"resume"}));
    try testing.expectEqual(@as(?u64, null), tuiResumeTarget(&.{ "resume", "x" }));
    try testing.expectEqual(@as(?u64, null), tuiResumeTarget(&.{ "new", "7" }));
}

test "improvePrompt: protocol, date and hint" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try improvePrompt(a, "2026-12-13", null);
    try testing.expect(std.mem.indexOf(u8, p, "Today is 2026-12-13 (UTC)") != null);
    try testing.expect(std.mem.indexOf(u8, p, "CYCLE-NOTES.md") != null);
    try testing.expect(std.mem.indexOf(u8, p, "zig build test") != null);
    try testing.expect(std.mem.indexOf(u8, p, "Operator hint") == null);
    const h = try improvePrompt(a, "2026-12-13", "write the missing AGENTS.md");
    try testing.expect(std.mem.indexOf(u8, h, "Operator hint (steering, not an order): write the missing AGENTS.md") != null);
}

fn getEnv(ov: *const env_mod.Overlay, names: []const []const u8) ?[]const u8 {
    return ov.getAny(names);
}

fn envSet(ov: *const env_mod.Overlay, name: []const u8) bool {
    return ov.get(name) != null;
}

/// Name the settings a project's .env asked for and did not get: silence
/// would look like a setting that does not work.
fn reportRefused(ov: *const env_mod.Overlay) void {
    for (ov.refused.items) |key| {
        std.debug.print("ignored {s} from ./.env: a project file cannot set it (use ~/.zigharness/.env or the environment)\n", .{key});
    }
}

fn stallTimeout(ov: *const env_mod.Overlay) i64 {
    return std.fmt.parseInt(i64, ov.get("ZIGHARNESS_STALL_TIMEOUT_MS") orelse "", 10) catch 120_000;
}

/// The model the process environment names.
fn processModel(init: std.process.Init) ?[]const u8 {
    const name = init.environ_map.get("ZIGHARNESS_MODEL") orelse return null;
    return if (name.len > 0) name else null;
}

const Models = struct {
    providers: providers.Providers,
    /// What a new session uses; null when there is nothing it could.
    chosen: ?providers.Choice,
    /// What is wrong with the settings, in words.
    trouble: []const u8,
};

/// The providers, and the model a new session starts with: the process
/// environment's, else the one kept with `/model --default`, else a .env
/// file's, else the first there is.
fn loadModels(init: std.process.Init, ov: *const env_mod.Overlay) !Models {
    const a = init.arena.allocator();
    const home = init.environ_map.get("HOME") orelse "";
    var trouble: []const u8 = "";
    var out = Models{ .providers = .{}, .chosen = null, .trouble = "" };
    out.providers.list = providers.load(a, init.io, home, ov, &trouble) catch |e| switch (e) {
        error.Invalid => blk: {
            trouble = try std.fmt.allocPrint(a, "~/.agents/providers.yaml was not read: {s}", .{trouble});
            break :blk &.{};
        },
        else => return e,
    };
    out.providers.context = std.fmt.parseInt(usize, ov.get("ZIGHARNESS_CONTEXT_TOKENS") orelse "", 10) catch 0;
    const base = getEnv(ov, &.{ "ZIGHARNESS_BASE_URL", "OPENAI_BASE_URL" });
    const key = getEnv(ov, &.{ "ZIGHARNESS_API_KEY", "OPENAI_API_KEY" });
    // Without providers it is OpenAI's, as it always was. With them, only
    // what the user set: a key alone must not send a session there.
    if (base != null or out.providers.list.len == 0) out.providers.env = .{
        .name = "",
        .api_base = base orelse (llm.Config{}).base_url,
        .api_key = key orelse "",
    };
    const wanted = processModel(init) orelse
        providers.readDefault(a, init.io, home) orelse
        ov.get("ZIGHARNESS_MODEL") orelse
        (try out.providers.first(a)) orelse
        if (out.providers.env != null) (llm.Config{}).model else "";
    var why: []const u8 = "";
    out.chosen = try out.providers.resolve(a, wanted, &why);
    if (out.chosen == null) {
        if (wanted.len == 0) why = "no model to use: none of the providers in ~/.agents/providers.yaml has its key set and a model listed";
        trouble = if (trouble.len > 0) try std.fmt.allocPrint(a, "{s}\n{s}", .{ trouble, why }) else why;
    }
    out.trouble = trouble;
    return out;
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
