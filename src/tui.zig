//! Inline terminal UI. Text streams into the normal terminal, so
//! scrollback, selection and search keep working; only a few rows under
//! it are redrawn: what is going on, the prompt in its frame, the footer.
//! Printing and drawing meet in one place, `flush`: text collects in
//! `above`, the rows are composed afresh, and what differs is written.
//! The agent runs on a worker thread so the UI never blocks on an LLM
//! call. When stdin is not a tty the UI degrades to line-driven mode
//! (`printf 'hi\n/quit\n' | zigharness tui`), which is also the
//! end-to-end test path.
const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const store_mod = @import("store.zig");
const agent = @import("agent.zig");
const providers = @import("providers.zig");
const skills_mod = @import("skills.zig");
const term = @import("term.zig");
const mcp = @import("mcp.zig");
const ext = @import("ext.zig");
const markdown = @import("markdown.zig");
const card = @import("card.zig");

const Key = term.Key;
const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
/// How often what moves moves.
const tick_ms = 80;
/// How long a window has to keep its size before it is drawn in again.
/// Longer than 250 ms: tmux redraws at once, and says so that often.
const settle_ms = 300;

// ---- slash-command picker ------------------------------------------------

/// One entry of the menu: a command (without `/`), or something one takes,
/// and a hint.
pub const Slash = struct { name: []const u8, hint: []const u8, args: []const u8 = "" };

/// Every command `Ui.slash` accepts, in menu order. `/help` and `/quit`
/// are commands too; aliases (`/exit`, `/q`, `/agents`) are not listed
/// but still complete, since they are accepted.
pub const slash_commands = [_]Slash{
    .{ .name = "new", .hint = "start a new session" },
    .{ .name = "resume", .args = "N", .hint = "go on with a saved session" },
    .{ .name = "list", .hint = "the latest sessions" },
    .{ .name = "model", .args = "NAME [--default]", .hint = "switch the model; --default also for new sessions" },
    .{ .name = "compact", .args = "[FOCUS]", .hint = "replace the conversation by a handoff note" },
    .{ .name = "cost", .hint = "tokens used, and how full the context is" },
    .{ .name = "btw", .args = "NOTE", .hint = "tell the model something mid-turn, without stopping it" },
    .{ .name = "stop", .hint = "interrupt the running turn (same as esc)" },
    .{ .name = "skill", .args = "NAME", .hint = "keep a skill in the prompt, or no longer; the model finds them itself" },
    .{ .name = "skills", .hint = "list the skills" },
    .{ .name = "conventions", .hint = "the AGENTS.md files that apply here" },
    .{ .name = "ext", .args = "[ID COMMAND]", .hint = "run an extension's command; alone, list them" },
    .{ .name = "help", .hint = "commands and keys" },
    .{ .name = "quit", .hint = "leave" },
};

/// A single-line menu: over the commands, where the typed text (without
/// the `/`) filters by prefix, or over what a command takes, where it can
/// be anywhere in the name. ↑/↓ move the highlight, tab completes the
/// highlighted name, enter picks it. Pure state, no I/O, so the
/// behaviour is unit-tested without a pty.
pub const Picker = struct {
    /// What there is to pick from, and whether that is arguments.
    items: []const Slash = &slash_commands,
    of_args: bool = false,
    /// Entries still matching, as indices into `items`.
    matches: std.ArrayList(usize) = .empty,
    /// Index into `matches`, not into `items`.
    sel: usize = 0,
    open: bool = false,
    /// Highlighted while nothing is typed.
    start: usize = 0,
    /// The user closed the menu (esc, or ↓ off the end) while the text
    /// still names a prefix: stay closed until the text changes.
    dismissed: bool = false,
    /// The query `filter` last saw; a different one clears `dismissed`.
    query: [64]u8 = undefined,
    query_len: usize = 0,

    pub fn deinit(self: *Picker, alloc: std.mem.Allocator) void {
        self.matches.deinit(alloc);
    }

    /// Pick from `items` from now on, with the one at `at` highlighted.
    /// (The same ones again, if longer, keep the highlight.)
    pub fn offer(self: *Picker, items: []const Slash, of_args: bool, at: usize) void {
        if (self.items.ptr == items.ptr and self.items.len == items.len) return;
        self.items = items;
        self.of_args = of_args;
        self.close();
        self.start = at;
    }

    /// Recompute `matches` for `query` (the text after `/` up to the
    /// first space). Closes when nothing matches; keeps the highlight
    /// when the selected entry still matches, else selects the first.
    pub fn filter(self: *Picker, alloc: std.mem.Allocator, query: []const u8) !void {
        // A new query re-opens a dismissed menu; the same one leaves it.
        const same = query.len == self.query_len and std.mem.eql(u8, query, self.query[0..self.query_len]);
        if (same and self.dismissed) return;
        self.dismissed = false;
        self.query_len = @min(query.len, self.query.len);
        @memcpy(self.query[0..self.query_len], query[0..self.query_len]);
        var keep: ?usize = null;
        if (self.open and self.sel < self.matches.items.len) keep = self.matches.items[self.sel];
        self.matches.clearRetainingCapacity();
        var exact: ?usize = null;
        for (self.items, 0..) |c, i| {
            if (if (self.of_args) std.ascii.findIgnoreCase(c.name, query) == null else !std.ascii.startsWithIgnoreCase(c.name, query)) continue;
            // `12` is session 12 and not 120, `m` the model p/m and not p/m2.
            const tail = if (std.mem.indexOfScalar(u8, c.name, '/')) |slash| c.name[slash + 1 ..] else c.name;
            if (exact == null and (std.ascii.eqlIgnoreCase(c.name, query) or std.ascii.eqlIgnoreCase(tail, query))) exact = i;
            try self.matches.append(alloc, i);
        }
        self.sel = 0;
        if (self.of_args) keep = exact orelse keep orelse if (query.len == 0) self.start else null;
        if (keep) |k| {
            for (self.matches.items, 0..) |m, i| if (m == k) {
                self.sel = i;
                break;
            };
        }
        self.open = self.matches.items.len > 0;
    }

    /// True when `query` is a command on its own (so Enter should run
    /// it rather than open a menu): an exact name match, or an alias.
    pub fn isCommand(query: []const u8) bool {
        const aliases = [_][]const u8{ "exit", "q", "agents" };
        for (slash_commands) |c| if (std.ascii.eqlIgnoreCase(c.name, query)) return true;
        for (aliases) |x| if (std.ascii.eqlIgnoreCase(x, query)) return true;
        return false;
    }

    pub fn selected(self: *const Picker) ?Slash {
        if (!self.open or self.matches.items.len == 0) return null;
        return self.items[self.matches.items[self.sel]];
    }

    fn move(self: *Picker, delta: i32) void {
        if (!self.open or self.matches.items.len == 0) return;
        const n = self.matches.items.len;
        self.sel = @intCast(@mod(@as(i64, @intCast(self.sel)) + delta, @as(i64, @intCast(n))));
    }

    pub fn up(self: *Picker) void {
        self.move(-1);
    }

    pub fn down(self: *Picker) void {
        self.move(1);
    }

    /// Close by user action: stays closed for this query.
    pub fn dismiss(self: *Picker) void {
        self.close();
        self.dismissed = true;
    }

    /// Close because the text no longer asks for a menu; the next `/`
    /// does, also after a `dismiss`.
    pub fn close(self: *Picker) void {
        self.open = false;
        self.dismissed = false;
        self.matches.clearRetainingCapacity();
        self.sel = 0;
    }
};

// ---- footer ----------------------------------------------------------------

/// A compact count: 1234 → `1.2k`, 12000 → `12k`, 1234567 → `1.2M`.
/// Below 1000 the number is shown as it is.
pub fn shortCount(out: []u8, n: usize) []const u8 {
    if (n < 1000) return std.fmt.bufPrint(out, "{d}", .{n}) catch out[0..0];
    const unit: usize, const sign: u8 = if (n < 999_500) .{ 1000, 'k' } else .{ 1_000_000, 'M' };
    // One decimal below ten of them (3840 → 3.8k), whole ones above.
    const tenths = (n + unit / 20) / (unit / 10);
    if (tenths < 100) return std.fmt.bufPrint(out, "{d}.{d}{c}", .{ tenths / 10, tenths % 10, sign }) catch out[0..0];
    return std.fmt.bufPrint(out, "{d}{c}", .{ (n + unit / 2) / unit, sign }) catch out[0..0];
}

/// How full the context window is: `○ 2.4k/128k (1%)`, or only what is used
/// when the window is not known. Bold past 75%, red past 90%: the handoff
/// is close.
pub fn gauge(w: *std.Io.Writer, style: markdown.Style, used: usize, window: usize) !void {
    if (window == 0) {
        var n: [16]u8 = undefined;
        return w.print("{s}○ {s}{s}", .{ style.busy, shortCount(&n, used), style.reset });
    }
    const pct: usize = @min(100, used * 100 / window);
    const signs = [_][]const u8{ "○", "◔", "◑", "◕", "●" };
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    if (pct >= 75) try w.writeAll(style.bold);
    try w.writeAll(if (pct >= 90) style.failed else style.busy);
    try w.print("{s} {s}/{s} ({d}%){s}", .{ signs[(pct * 4 + 50) / 100], shortCount(&a, used), shortCount(&b, window), pct, style.reset });
}

/// The branch checked out where `cwd` is, or the start of the commit when
/// it is on none. Null outside a git repository.
pub fn gitBranch(io: std.Io, cwd: []const u8, out: []u8) ?[]const u8 {
    const files = std.Io.Dir.cwd();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var above: ?[]const u8 = cwd;
    while (above) |dir| : (above = std.fs.path.dirname(dir)) {
        const git = std.fmt.bufPrint(&buf, "{s}/.git/HEAD", .{dir}) catch return null;
        const head = files.readFile(io, git, out) catch blk: {
            // In a worktree or a submodule `.git` is a file, and says where
            // the directory is.
            const link = files.readFile(io, git[0 .. git.len - "/HEAD".len], out) catch continue;
            if (!std.mem.startsWith(u8, link, "gitdir: ")) return null;
            const target = std.mem.trimEnd(u8, link["gitdir: ".len..], "\r\n");
            const from = if (std.fs.path.isAbsolute(target)) "" else dir;
            const moved = std.fmt.bufPrint(&buf, "{s}{s}{s}/HEAD", .{ from, if (from.len > 0) "/" else "", target }) catch return null;
            break :blk files.readFile(io, moved, out) catch return null;
        };
        const ref = "ref: refs/heads/";
        const name = std.mem.trimEnd(u8, head, "\r\n");
        return if (std.mem.startsWith(u8, name, ref)) name[ref.len..] else name[0..@min(name.len, 7)];
    }
    return null;
}

pub const Options = struct {
    /// Arena the agent thread allocates from (transcript, tool results).
    session_alloc: std.mem.Allocator,
    /// Allocator for UI state; never touched by the agent thread.
    ui_alloc: std.mem.Allocator,
    io: std.Io,
    cfg: llm.Config,
    store: *store_mod.Store,
    environ: *std.process.Environ.Map,
    /// ZIGHARNESS_MODEL was set explicitly; otherwise a resumed session
    /// keeps the model it was created with.
    model_explicit: bool = false,
    /// Session to continue; null starts a new one. (`resume` is a keyword.)
    resume_session: ?u64 = null,
    /// Where models are served, and the one to start with: null when there
    /// is none, and then `model_trouble` says why.
    providers: providers.Providers = .{},
    choice: ?providers.Choice = null,
    model_trouble: []const u8 = "",
    /// Parsed ZIGHARNESS_MCP server configs; connected inside `run`.
    mcp_cfgs: []mcp.ServerConfig = &.{},
    /// Extensions started by main, outliving every turn; closed here.
    extensions: ext.Extensions = .{},
    /// One line per extension, printed with the banner.
    ext_notes: []const []const u8 = &.{},
    /// Thread-safe backing for the `!command` job's own arena (the
    /// process GPA). Never used for UI state.
    gpa: std.mem.Allocator = std.heap.smp_allocator,
};

/// A chord an extension listens for, while it is down: which extension,
/// and which of its chords.
pub const Held = struct { ext_i: usize, chord_i: usize };

/// The agent thread's view of the UI: an event queue plus the interrupt
/// flag it polls between steps. Public so the harness test can pin the
/// status-slice ownership contract (see the test in harness_test.zig).
pub const Shared = struct {
    alloc: std.mem.Allocator,
    mutex: zom.Mutex = .{},
    queue: std.ArrayList(agent.Event) = .empty,
    interrupt: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Queue an event for the UI thread; allocation failure drops it
    /// (the job still ends, and the UI still joins it).
    pub fn push(self: *Shared, ev_in: agent.Event) void {
        var ev = ev_in;
        if (ev == .status) ev.status = self.ownStatus(ev.status);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.queue.append(self.alloc, ev) catch {};
    }

    pub fn emit(ctx: *anyopaque, ev_in: agent.Event) anyerror!void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        var ev = ev_in;
        if (ev == .status) ev.status = self.ownStatus(ev.status);
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.queue.append(self.alloc, ev);
    }

    /// Copy a `.status` payload into the session arena. llm.zig formats
    /// these into STACK buffers (the retry message, the HTTP-error
    /// snippet); the TUI stores the slice and rewrites it on every
    /// spinner tick — long after the emitting frame returned — so
    /// queueing the bare slice printed garbage (NUL bytes observed
    /// live). The copies are never freed individually: freeing the
    /// previous one at queue time could yank the slice the UI thread is
    /// still displaying between ticks (it replaces `self.status` only
    /// when it renders the next status event, after the free). These
    /// strings are ~30 bytes, bounded per turn by the retry cap, and
    /// the session arena reclaims them all at session end.
    fn ownStatus(self: *Shared, msg: []const u8) []const u8 {
        return self.alloc.dupe(u8, msg) catch msg;
    }
};

const Worker = struct {
    turn: agent.Turn,
    /// `/compact` rather than a turn, and what to mind in it.
    compact: ?[]const u8 = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn main(w: *Worker) void {
        if (w.compact) |focus| agent.compact(w.turn, focus) catch {} else agent.runTurn(w.turn) catch {};
        w.done.store(true, .release);
    }
};

/// Asks the servers that were given no list of models for theirs. On a
/// thread, for they may take their time, and nobody waits for it: it has
/// memory of its own, which is never freed, so that leaving does not have
/// to wait either.
const ModelFetch = struct {
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    list: []providers.Provider,
    env: ?providers.Provider,
    trouble: []const u8 = "",
    done: std.atomic.Value(bool) = .init(false),

    fn start(io: std.Io, ps: providers.Providers) ?*ModelFetch {
        const f = std.heap.smp_allocator.create(ModelFetch) catch return null;
        f.* = .{ .io = io, .arena = .init(std.heap.smp_allocator), .list = &.{}, .env = ps.env };
        const a = f.arena.allocator();
        f.list = a.dupe(providers.Provider, ps.list) catch return null;
        // The same server again needs no second list.
        if (f.env) |e| for (f.list) |p| if (std.mem.eql(u8, p.api_base, e.api_base)) {
            f.env = null;
        };
        var wanted = f.env != null;
        for (f.list) |p| wanted = wanted or p.models.len == 0;
        if (!wanted) return null;
        const t = std.Thread.spawn(.{}, main, .{f}) catch return null;
        t.detach();
        return f;
    }

    fn main(f: *ModelFetch) void {
        for (f.list) |*p| if (p.models.len == 0) f.ask(p);
        if (f.env) |*p| f.ask(p);
        f.done.store(true, .release);
    }

    fn ask(f: *ModelFetch, p: *providers.Provider) void {
        const a = f.arena.allocator();
        if (p.unusable(a) catch null) |_| return;
        p.models = providers.fetchModels(a, f.io, p.*) catch |e| {
            f.trouble = std.fmt.allocPrint(a, "{s}{s}{s} did not say which models it has ({s})", .{ f.trouble, if (f.trouble.len > 0) "; " else "", if (p.name.len > 0) p.name else p.api_base, @errorName(e) }) catch "";
            return;
        };
    }
};

/// The `!command` job: the `bash` tool's executor on a thread, for the
/// screen only (the model never sees the result). It allocates from its
/// OWN arena — `session_alloc` is a plain arena the turn's worker
/// already allocates from concurrently, and a third user would be a
/// third racer — and the result event carries that arena, so the
/// renderer frees everything at one site. The result goes through the
/// event queue: the one path events take to the UI thread.
const ShellWorker = struct {
    io: std.Io,
    cwd: []const u8,
    interrupt: *std.atomic.Value(bool),
    gpa: std.mem.Allocator,
    /// Owned: the command line, freed here when the job ends.
    command: []u8,
    shared: *Shared,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn main(w: *ShellWorker) void {
        const arena = w.gpa.create(std.heap.ArenaAllocator) catch {
            w.gpa.free(w.command);
            w.done.store(true, .release);
            return;
        };
        arena.* = std.heap.ArenaAllocator.init(w.gpa);
        const a = arena.allocator();
        const res = tools.runShell(.{
            .alloc = a,
            .io = w.io,
            .cwd = w.cwd,
            .interrupt = w.interrupt,
            .max_output_bytes = shell_max_output_bytes,
        }, w.command) catch |e| tools.ShellRun{
            .stdout = "",
            .stderr = "",
            .stopped = "failed to start",
            .term_text = std.fmt.allocPrint(a, "cannot start bash: {s}", .{@errorName(e)}) catch "cannot start bash",
            .failed = true,
        };
        w.gpa.free(w.command);
        // After the output, the status line — only when there is more to
        // say than a clean exit.
        const exit_line: []const u8 = if (res.failed) blk: {
            var aw: std.Io.Writer.Allocating = .init(a);
            var it = std.mem.splitScalar(u8, res.term_text, '\n');
            while (it.next()) |ln| aw.writer.print("{s}\n", .{ln}) catch {};
            break :blk aw.toOwnedSlice() catch "";
        } else if (res.background) "left running in the background; its further output is not shown\n" else "";
        w.shared.push(.{ .shell_end = .{ .stdout = res.stdout, .stderr = res.stderr, .exit_line = exit_line, .arena = arena } });
        w.done.store(true, .release);
    }
};

/// What a `!command` may print before it is stopped. The screen shows
/// everything, so it does not get the tool's 64 KB of start and end but a
/// display-sized cap: unbounded output would buffer for the whole run
/// (the 60 s timeout is an *inactivity* one and never fires while output
/// flows).
pub const shell_max_output_bytes: usize = 4 * 1024 * 1024;

/// What was printed last. Two different things get a blank line between
/// them, and so do two calls or two prompts.
const Printed = enum { nothing, note, prompt, shell, reasoning, card, reply };

const Ui = struct {
    io: std.Io,
    session_alloc: std.mem.Allocator,
    ui_alloc: std.mem.Allocator,
    gpa: std.mem.Allocator,
    cfg: llm.Config,
    store: *store_mod.Store,
    environ: *std.process.Environ.Map,
    /// stdin is a tty: raw keys and a prompt line.
    raw_in: bool,
    /// stdout is a tty: spinner and colours.
    tty_out: bool,
    colors: bool,
    model_explicit: bool = false,
    providers: providers.Providers = .{},
    /// The model's name here; empty when there is none to use.
    label: []const u8 = "",
    /// The window of a model switched to, for the budget: that is the
    /// agent's while a turn runs, so it is told at the next one.
    window_next: ?usize = null,
    label_unsaved: bool = false,
    /// The models the servers have, once the menu asked for them.
    fetch: ?*ModelFetch = null,
    fetch_asked: bool = false,
    /// What the menu offers for `/model`, `/resume` and `/skill`, each made
    /// when it opens.
    choices: []const Slash = &.{},
    choices_of: []const u8 = "",
    shared: Shared,
    worker: ?std.Thread = null,
    worker_state: Worker = undefined,
    /// The `!command` job, when one runs: at most one, because it
    /// shares the turn's interrupt flag and two jobs on one flag could
    /// not be stopped apart.
    shell_thread: ?std.Thread = null,
    shell_state: ShellWorker = undefined,
    shell_running: bool = false,
    session_serial: u64 = 0,
    /// The agent's while a turn runs, and so is `budget`: what the UI says
    /// about them it takes from `meter`.
    transcript: []model.Message = &.{},
    cwd: []const u8 = "",
    turns: i64 = 0,
    busy: bool = false,
    /// What a turn is doing while it runs no tool.
    status: []const u8 = "",
    /// The tool call in progress. Its dot changes when it is done, so until
    /// then it is one of the rows under the output, unless it was too tall
    /// for that and is printed already.
    call: ?@FieldType(agent.Event, "tool_start") = null,
    call_printed: bool = false,
    /// When the step in progress began (a model call, a tool), and the
    /// `!command`. By `tools.nowMs`.
    started_ms: i64 = 0,
    shell_started_ms: i64 = 0,

    /// Printed since the last `flush`; whole lines.
    above: std.Io.Writer.Allocating,
    printed: Printed = .nothing,
    /// The rows on screen under the output, what they are made in, and the
    /// same for the next ones.
    block: term.Block = .{},
    frames: [2]std.heap.ArenaAllocator,
    /// Something those rows show may have changed.
    dirty: bool = true,
    /// The size of the window when last looked at, and when it changed.
    window: ?term.Size = null,
    resized_ms: i64 = 0,
    quit: bool = false,

    /// The slash menu; its rows are under the footer while it is open.
    picker: Picker = .{},
    input: term.Input = .{},
    decoder: term.KeyDecoder = .{},
    /// Nested AGENTS.md files activated by tool calls (see Turn).
    active: std.ArrayList([]const u8) = .empty,
    /// Token accounting for the context window.
    budget: agent.ContextBudget = .{},
    /// The same for /cost and the footer, as last heard.
    meter: agent.Meter = .{},
    /// The git branch, for the footer.
    branch: []const u8 = "",
    branch_buf: [256]u8 = undefined,
    /// MCP connections, owned by run() and outliving every turn.
    servers: agent.McpServers = .{},
    /// Extensions, the same; their key chords and events are handled here.
    extensions: ext.Extensions = .{},
    /// True once the terminal answered the keyboard-protocol query, so
    /// a chord's release is real; otherwise a chord toggles on press.
    /// Only told to the extension: `onChord` handles either.
    key_releases: bool = false,
    /// Chords held down: the extension's chord, by index into its list.
    held: std.ArrayList(Held) = .empty,
    show_reasoning: bool = false,
    /// Reasoning not printed yet: the start of a row, and whether an empty
    /// line goes before it.
    thought: std.ArrayList(u8) = .empty,
    thought_gap: bool = false,
    /// Bytes of reasoning that came in while it was hidden.
    unseen: usize = 0,
    /// Markdown renderer for the assistant message in flight; a line is
    /// held until complete so a heading is styled before it prints.
    md: markdown.Stream,
    /// Notes queued for the running turn (/btw); handed to each Turn.
    steer: agent.SteerQueue = .{},

    fn now(self: *Ui) i64 {
        _ = self;
        return @intCast(zom.wallClockMillis());
    }

    fn paint(self: *Ui, code: []const u8) []const u8 {
        return if (self.colors) code else "";
    }

    /// The width to wrap at; null when no terminal shows the output.
    fn cardWidth(self: *Ui) ?usize {
        return if (self.tty_out) (term.size() orelse term.Size{}).cols else null;
    }

    /// Something is running: a turn, a `!command` job, or both. `busy`
    /// alone stays "a turn runs" (the type-ahead rules, the exit defer and
    /// `/new` & co. key off it).
    fn running(self: *const Ui) bool {
        return self.busy or self.shell_running;
    }

    /// What the footer shows that a turn or a command may have changed.
    fn refresh(self: *Ui) void {
        if (!self.busy) self.meter = self.budget.meter(self.transcript);
        self.branch = gitBranch(self.io, self.cwd, &self.branch_buf) orelse "";
        self.dirty = true;
    }

    // ---- output

    /// Where to print the next thing, after the blank line it is due.
    /// (Errors spelled out: `reason` calls this, and the other way round.)
    fn begin(self: *Ui, what: Printed) error{ WriteFailed, OutOfMemory }!*std.Io.Writer {
        if (what != .reasoning) try self.endReasoning();
        const more = self.printed == what and what != .prompt and what != .card;
        if (self.printed != .nothing and !more) try self.above.writer.writeByte('\n');
        self.printed = what;
        return &self.above.writer;
    }

    /// A note of the UI's own.
    fn line(self: *Ui, comptime fmt: []const u8, args: anytype) !void {
        try (try self.begin(.note)).print(fmt, args);
    }

    /// Print what the renderer is holding and reset it: at the end of a
    /// message, or where one is cut short, so that the next neither inherits
    /// a partial line nor opens inside a stale fence.
    fn releaseHeld(self: *Ui) !void {
        const out = try self.md.finish();
        defer self.gpa.free(out);
        if (out.len > 0) try (try self.begin(.reply)).writeAll(out);
        try self.endReasoning();
    }

    /// Reasoning goes out a row at a time, as each fills: what is printed
    /// stays as it is, so half a row has to wait for the rest.
    fn reason(self: *Ui, delta: []const u8) !void {
        const text = try term.clean(self.gpa, delta);
        defer self.gpa.free(text);
        try self.thought.appendSlice(self.gpa, text);
        var rest: []const u8 = self.thought.items;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            _ = try self.reasonRows(rest[0..nl], true);
            rest = rest[nl + 1 ..];
        }
        rest = try self.reasonRows(rest, false);
        std.mem.copyForwards(u8, self.thought.items[0..rest.len], rest);
        self.thought.shrinkRetainingCapacity(rest.len);
    }

    /// Returns the row that is not full yet, unless the line is `whole`.
    fn reasonRows(self: *Ui, text: []const u8, whole: bool) ![]const u8 {
        var wrap = term.Wrap.init(text);
        while (wrap.next((self.cardWidth() orelse std.math.maxInt(usize)) -| 1)) |row| {
            if (!whole and wrap.rest == null) return row;
            // An empty line is for between two others: after the last one
            // there would be two.
            if (row.len == 0) {
                self.thought_gap = true;
                continue;
            }
            const gap = self.thought_gap and self.printed == .reasoning;
            self.thought_gap = false;
            const w = try self.begin(.reasoning);
            try w.print("{s}{s}{s}{s}\n", .{ if (gap) "\n" else "", self.paint(term.ansi.dim), row, self.paint(term.ansi.reset) });
        }
        return "";
    }

    fn endReasoning(self: *Ui) !void {
        if (self.thought.items.len > 0) try self.reason("\n");
    }

    /// Hidden reasoning leaves a line that says how much there was.
    fn endThought(self: *Ui) !void {
        if (self.unseen == 0) return;
        const style = self.md.style;
        var buf: [16]u8 = undefined;
        const tokens = shortCount(&buf, @max(self.unseen / 4, 1));
        self.unseen = 0;
        try (try self.begin(.reasoning)).print("{s}{s}▸ Thought (~{s} tokens){s}\n", .{ style.italic, style.muted, tokens, style.reset });
    }

    /// Echo a line that is not a prompt, as it looked when it was typed.
    fn echo(self: *Ui, what: Printed, text: []const u8, remark: []const u8) !void {
        const style = self.md.style;
        const seen = try term.clean(self.gpa, text);
        defer self.gpa.free(seen);
        const rows = try std.mem.replaceOwned(u8, self.gpa, seen, "\n", "\n  ");
        defer self.gpa.free(rows);
        try (try self.begin(what)).print("{s}❯{s} {s}{s}{s}{s}{s}{s}\n", .{ style.busy, style.reset, style.bold, rows, style.reset, style.muted, remark, style.reset });
    }

    /// Bring the screen up to date: what was printed since the last time,
    /// and under it the rows as they are now. It is one write, so half of
    /// it never shows, and none when nothing changed.
    fn flush(self: *Ui) !void {
        const text = self.above.written();
        if (!self.tty_out) {
            if (text.len > 0) try term.writeOut(self.io, text);
            return self.drop();
        }
        const size = term.size() orelse term.Size{};
        // In a window being resized the terminal moves the rows about, so
        // what is written meanwhile lands on others. Hold still until the
        // size has settled; leaving does not wait.
        if (self.window) |was| if (!std.meta.eql(was, size)) {
            self.resized_ms = tools.nowMs(self.io);
        };
        self.window = size;
        if (!self.quit and tools.nowMs(self.io) - self.resized_ms < settle_ms) return;
        if (text.len == 0 and !self.dirty and std.meta.eql(size, self.block.size)) return;
        _ = self.frames[1].reset(.{ .retain_with_limit = 64 * 1024 });
        const a = self.frames[1].allocator();
        const shown = !self.quit and (self.raw_in or self.running());
        const next: term.Block = if (shown) try self.compose(a, size) else .{ .size = size };

        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.writeAll(term.ansi.frame_begin);
        const empty = out.written().len;
        var old = self.block;
        if (text.len > 0) {
            try old.erase(w, size.cols);
            try w.writeAll(text);
            old = .{ .size = size };
        }
        try old.update(w, next);
        if (out.written().len > empty) {
            try w.writeAll(term.ansi.frame_end);
            try term.writeOut(self.io, out.written());
        }
        self.block = next;
        std.mem.swap(std.heap.ArenaAllocator, &self.frames[0], &self.frames[1]);
        self.dirty = false;
        self.drop();
    }

    /// What was printed is on screen. It can be megabytes: let go of it.
    fn drop(self: *Ui) void {
        self.above.deinit();
        self.above = .init(self.gpa);
    }

    /// Take the rows down, whatever ended the loop, or the shell's prompt
    /// would be drawn into them.
    fn close(self: *Ui) void {
        self.quit = true;
        self.dirty = true;
        self.flush() catch {};
    }

    // ---- the rows under the output

    /// In a low window the prompt has no frame, and the footer is one row.
    fn framed(size: term.Size) bool {
        return size.rows >= 12;
    }

    /// The rows there is room for besides our own, for a call and the menu.
    fn spareRows(size: term.Size) usize {
        return size.rows -| @as(usize, if (framed(size)) 8 else 5);
    }

    /// From the top: the call in progress, what is going on, the prompt in
    /// its frame, the footer, the menu. Never more rows than the screen
    /// has, or the first ones could not be reached to be redrawn.
    fn compose(self: *Ui, a: std.mem.Allocator, size: term.Size) !term.Block {
        const style = self.md.style;
        const cols = size.cols -| 1; // a full row can wrap
        const seen = term.view(self.input.buf.items, self.input.cursor, cols -| 2);
        const prompt = try std.fmt.allocPrint(a, "{s}❯{s} {f}", .{ style.busy, style.reset, term.OneRow{ .text = seen.text } });
        var block = term.Block{ .col = 3 + seen.col, .size = size };
        if (size.rows < 5 or size.cols < 20) {
            block.rows = try a.dupe([]const u8, &.{prompt});
            return block;
        }

        const spare = spareRows(size);
        const menu = if (self.picker.open) @min(self.picker.matches.items.len, spare) else 0;
        const doing = try self.activity(a);
        var rows: std.ArrayList([]const u8) = .empty;
        if (self.printed != .nothing) try rows.append(a, "");
        if (self.call) |c| if (!self.call_printed and menu < spare) {
            const text = try card.call(a, style, size.cols, .running, c.name, c.shown);
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
            for (menu..spare) |_| try rows.append(a, it.next() orelse break);
            try rows.append(a, "");
        };
        if (doing) |d| {
            const clock = try std.fmt.allocPrint(a, " ({f})", .{card.Elapsed{ .ms = @max(d.ms, 100) }});
            const text = try term.fit(a, d.text, cols -| (2 + term.columns(clock)));
            try rows.append(a, try std.fmt.allocPrint(a, "{s}{s}{s} {s}{s}{s}", .{ style.busy, spinner[d.tick() % spinner.len], style.muted, text, clock, style.reset }));
        }
        if (framed(size)) try rows.append(a, try self.edge(a, cols, null));
        block.at = rows.items.len;
        try rows.append(a, prompt);
        if (framed(size)) {
            try rows.append(a, try self.edge(a, cols, doing));
            try rows.append(a, try self.whereRow(a, cols));
        }
        try rows.append(a, try self.tokensRow(a, cols));
        for (try self.menuRows(a, cols, menu)) |row| try rows.append(a, row);
        block.rows = rows.items;
        return block;
    }

    /// What is going on: in words, for how long, and whether it is a tool
    /// that runs or the model.
    const Activity = struct {
        text: []const u8,
        ms: i64,
        tool: bool,

        fn tick(self: Activity) usize {
            return @intCast(@divTrunc(@max(self.ms, 0), tick_ms));
        }
    };

    /// Null when nothing is.
    fn activity(self: *Ui, a: std.mem.Allocator) !?Activity {
        if (!self.running()) return null;
        // Both can run: the turn is what the user waits for.
        const tool: ?[]const u8 = if (!self.busy) "bash" else if (self.call) |c| c.name else null;
        const text = try term.oneLine(a, if (self.shared.interrupt.load(.acquire))
            "interrupting…"
        else if (tool) |name|
            try std.fmt.allocPrint(a, "running {s}…", .{name})
        else
            self.status);
        if (text.len > 0) text[0] = std.ascii.toUpper(text[0]);
        const since = if (self.busy) self.started_ms else self.shell_started_ms;
        return .{ .text = text, .ms = tools.nowMs(self.io) - since, .tool = tool != null };
    }

    /// A line of the prompt's frame. While something runs, a highlight goes
    /// back and forth along the lower one.
    fn edge(self: *Ui, a: std.mem.Allocator, cols: usize, doing: ?Activity) ![]const u8 {
        const style = self.md.style;
        var aw: std.Io.Writer.Allocating = .init(a);
        const w = &aw.writer;
        const span = if (doing != null) @max(cols / 8, 1) else 0;
        var at: usize = 0;
        if (doing) |d| {
            const travel = cols - span;
            const step = d.tick() * 3 % (2 * travel);
            at = @min(step, 2 * travel - step);
        }
        try w.writeAll(style.rule);
        try w.splatBytesAll("─", at);
        if (doing) |d| {
            try w.writeAll(if (d.tool) style.ok else style.busy);
            try w.splatBytesAll("━", span);
            try w.writeAll(style.rule);
        }
        try w.splatBytesAll("─", cols - span - at);
        try w.writeAll(style.reset);
        return aw.written();
    }

    /// Where this is, and who answers.
    fn whereRow(self: *Ui, a: std.mem.Allocator, cols: usize) ![]const u8 {
        const style = self.md.style;
        const name = try term.fit(a, try term.oneLine(a, if (self.label.len > 0) self.label else "no model"), cols / 2);
        const dir = std.fs.path.basename(self.cwd);
        const here = try std.mem.concat(a, u8, &.{
            if (dir.len > 0) dir else self.cwd,
            if (self.branch.len > 0) " (" else "",
            self.branch,
            if (self.branch.len > 0) ")" else "",
        });
        const left = try term.fit(a, try term.oneLine(a, here), cols - term.columns(name) - 2);
        var aw: std.Io.Writer.Allocating = .init(a);
        const w = &aw.writer;
        try w.print("{s}{s}", .{ style.muted, left });
        try w.splatByteAll(' ', cols - term.columns(left) - term.columns(name));
        try w.print("{s}{s}", .{ name, style.reset });
        return aw.written();
    }

    /// How full the context window is, and what the session has used.
    fn tokensRow(self: *Ui, a: std.mem.Allocator, cols: usize) ![]const u8 {
        const style = self.md.style;
        var aw: std.Io.Writer.Allocating = .init(a);
        try gauge(&aw.writer, style, self.meter.context, self.window_next orelse self.meter.window);
        const context = try a.dupe(u8, aw.written());
        const used = self.meter.totals;
        if (used.prompt_tokens > 0) {
            var in: [16]u8 = undefined;
            var out: [16]u8 = undefined;
            try aw.writer.print("{s} · {s}↑{s} ↓{s}{s}", .{
                style.muted,                                   style.busy,
                shortCount(&in, @intCast(used.prompt_tokens)), shortCount(&out, @intCast(@max(used.completion_tokens, 0))),
                style.reset,
            });
        }
        return if (term.columns(aw.written()) <= cols) aw.written() else context;
    }

    /// `n` entries of the slash menu, the highlighted one among them.
    fn menuRows(self: *Ui, a: std.mem.Allocator, cols: usize, n: usize) ![]const []const u8 {
        const style = self.md.style;
        const rows = try a.alloc([]const u8, n);
        const first = (self.picker.sel + 1) -| n;
        // The names line up in one column, the hints in the next.
        var col: usize = 0;
        for (self.picker.items) |c| col = @max(col, term.columns(c.name));
        col = @min(col, cols / 2);
        for (rows, first..) |*row, i| {
            const c = self.picker.items[self.picker.matches.items[i]];
            const on = i == self.picker.sel;
            const name = try term.fit(a, c.name, col);
            const pad = try a.alloc(u8, col - term.columns(name));
            @memset(pad, ' ');
            row.* = try std.fmt.allocPrint(a, "  {s}{s}{s}{s}{s}  {s}{s}", .{
                if (on) style.busy else style.muted,
                if (on) "● " else "  ",
                name,
                pad,
                style.muted,
                try term.fit(a, c.hint, cols -| (6 + col)),
                style.reset,
            });
        }
        return rows;
    }

    /// Bring the menu in line with the input after a key: open on `/`,
    /// filtered on `/prefix`, closed otherwise. A `/command` that ↑ brought
    /// back opens none, or the menu would take the next ↑ and history
    /// would end there.
    fn syncPicker(self: *Ui) !void {
        const text = self.input.buf.items;
        if (text.len == 0 or text[0] != '/' or self.input.recalled()) {
            self.picker.close();
        } else if (std.mem.indexOfScalar(u8, text, ' ')) |space| {
            // What comes after the command, if it takes one of a list.
            const cmd = text[1..space];
            const arg = text[space + 1 ..];
            if (std.mem.indexOfScalar(u8, arg, ' ') == null and try self.offerArgs(cmd)) {
                try self.picker.filter(self.ui_alloc, arg);
            } else self.picker.close();
        } else {
            self.choices_of = "";
            self.picker.offer(&slash_commands, false, 0);
            try self.picker.filter(self.ui_alloc, text[1..]);
        }
        self.dirty = true;
    }

    /// Have the menu offer what `cmd` takes; false when that is nothing a
    /// list can give. Made once, when it opens.
    fn offerArgs(self: *Ui, cmd: []const u8) !bool {
        const eql = std.mem.eql;
        if (eql(u8, cmd, self.choices_of)) return true;
        var list: std.ArrayList(Slash) = .empty;
        var at: usize = 0;
        if (eql(u8, cmd, "model")) {
            if (!self.fetch_asked) {
                self.fetch_asked = true;
                self.fetch = ModelFetch.start(self.io, self.providers);
            }
            try self.modelItems(&list, &at);
        } else if (eql(u8, cmd, "resume") and !self.busy) {
            for (try self.store.listSessions(self.ui_alloc)) |s| {
                if (s.serial == self.session_serial or s.turn_count == 0) continue;
                try list.append(self.ui_alloc, .{ .name = try std.fmt.allocPrint(self.ui_alloc, "{d}", .{s.serial}), .hint = try self.sessionLine(s) });
                if (list.items.len == 100) break;
            }
        } else if (eql(u8, cmd, "skill")) {
            for (try skills_mod.list(self.ui_alloc, self.io, self.cwd, self.environ.get("HOME"))) |sk| {
                const on = for (self.active.items) |p| {
                    if (eql(u8, p, sk.path)) break true;
                } else false;
                try list.append(self.ui_alloc, .{ .name = sk.name, .hint = if (on) try std.fmt.allocPrint(self.ui_alloc, "on · {s}", .{sk.description}) else sk.description });
            }
        } else return false;
        self.choices = list.items;
        self.choices_of = for (slash_commands) |c| {
            if (eql(u8, c.name, cmd)) break c.name;
        } else "";
        self.picker.offer(self.choices, true, at);
        return true;
    }

    /// Every model that can be used, the one in use at `at`.
    fn modelItems(self: *Ui, list: *std.ArrayList(Slash), at: *usize) !void {
        const a = self.ui_alloc;
        const loading = if (self.fetch) |f| !f.done.load(.acquire) else false;
        var seen = false;
        const env: []const providers.Provider = if (self.providers.env) |e| &.{e} else &.{};
        for ([_][]const providers.Provider{ self.providers.list, env }) |some| for (some) |p| {
            if (try p.unusable(a) != null) continue;
            for (p.models) |m| {
                const name = if (p.name.len > 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ p.name, m.name }) else m.name;
                const now_used = std.mem.eql(u8, name, self.label);
                if (now_used) {
                    seen = true;
                    at.* = list.items.len;
                }
                var n: [16]u8 = undefined;
                try list.append(a, .{ .name = name, .hint = try std.fmt.allocPrint(a, "{s}{s}{s}", .{
                    if (m.context > 0) try std.fmt.allocPrint(a, "{s} context", .{shortCount(&n, m.context)}) else "",
                    if (m.context > 0 and now_used) " · " else "",
                    if (now_used) "in use" else "",
                }) });
            }
        };
        if (!seen and self.label.len > 0) {
            try list.insert(a, 0, .{ .name = self.label, .hint = if (loading) "in use · asking for the others…" else "in use" });
            at.* = 0;
        }
    }

    /// The servers have said what they have.
    fn takeModels(self: *Ui) !void {
        const f = self.fetch orelse return;
        if (!f.done.load(.acquire)) return;
        self.fetch = null;
        self.providers.list = f.list;
        if (f.env) |e| self.providers.env = e;
        if (f.trouble.len > 0) try self.complain(try std.fmt.allocPrint(self.ui_alloc, "{f}", .{term.visible(f.trouble)}));
        if (std.mem.eql(u8, self.choices_of, "model")) {
            self.choices_of = "";
            if (self.picker.open and self.picker.of_args) try self.syncPicker();
        }
        self.dirty = true;
    }

    /// When, how long, and how it began.
    fn sessionLine(self: *Ui, s: store_mod.Store.SessionInfo) ![]const u8 {
        const min = @divTrunc(@max(self.now() - s.created_ms, 0), 60_000);
        const n, const unit = if (min < 60) .{ min, "min" } else if (min < 48 * 60) .{ @divTrunc(min, 60), "h" } else .{ @divTrunc(min, 24 * 60), "days" };
        return std.fmt.allocPrint(self.ui_alloc, "{d} {s} ago · {d} turn{s} · {s} · {s}", .{
            n,                           unit,
            s.turn_count,                if (s.turn_count == 1) "" else "s",
            std.fs.path.basename(s.cwd), try term.fit(self.ui_alloc, try term.oneLine(self.ui_alloc, s.title), 80),
        });
    }

    /// Accept the highlighted entry: the name is completed into the
    /// buffer. For a command that takes an argument a space follows and
    /// editing goes on; for one that does not, tab stops there and
    /// enter returns false so the caller submits the completed line
    /// (`/li` + enter runs `/list`, not an unknown `/li`). Tab never
    /// runs anything.
    fn acceptPicker(self: *Ui, tab: bool) !bool {
        const c = self.picker.selected() orelse return false;
        if (self.picker.of_args) {
            const line_now = try std.fmt.allocPrint(self.ui_alloc, "/{s} {s}", .{ self.choices_of, c.name });
            self.input.clear();
            try self.input.insert(self.ui_alloc, line_now);
            self.picker.dismiss();
            self.dirty = true;
            return tab;
        }
        const takes_arg = c.args.len > 0 and c.args[0] != '[';
        self.input.clear();
        try self.input.insert(self.ui_alloc, "/");
        try self.input.insert(self.ui_alloc, c.name);
        if (takes_arg) try self.input.insert(self.ui_alloc, " ");
        self.picker.close();
        // What it takes may be in a list too.
        if (takes_arg) try self.syncPicker();
        self.dirty = true;
        return tab or takes_arg; // else the caller submits the completed line
    }

    // ---- events from the agent thread

    fn render(self: *Ui, ev: agent.Event) !void {
        const style = self.md.style;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        switch (ev) {
            .prompt => {}, // echoed on submit
            .text => |t| {
                try self.endReasoning();
                try self.endThought();
                // Rendered line by line: a delta that ends inside a line
                // gives nothing, and that line is held until the rest of it
                // arrives or the message ends.
                const out = try self.md.feed(t);
                defer self.gpa.free(out);
                if (out.len > 0) try (try self.begin(.reply)).writeAll(out);
            },
            .text_end => {
                try self.releaseHeld();
                try self.endThought();
                self.started_ms = tools.nowMs(self.io);
            },
            .reasoning => |t| if (self.show_reasoning) try self.reason(t) else {
                self.unseen += t.len;
            },
            .meter => |m| self.meter = m,
            .compacted => |x| {
                var before: [16]u8 = undefined;
                var after: [16]u8 = undefined;
                try self.line("{s}↻ context handed off: {s} → {s} tokens{s}\n", .{ self.paint(term.ansi.dim), shortCount(&before, x.before), shortCount(&after, x.after), self.paint(term.ansi.reset) });
            },
            .not_compacted => |why| try self.line("{s}the context could not be handed off: {f}{s}\n", .{ self.paint(term.ansi.dim), term.visible(why), self.paint(term.ansi.reset) }),
            .tool_start => |e| {
                self.call = e;
                self.started_ms = tools.nowMs(self.io);
                const text = try card.call(a, style, self.cardWidth(), .running, e.name, e.shown);
                self.call_printed = !self.tty_out or std.mem.countScalar(u8, text, '\n') > spareRows(term.size() orelse .{});
                if (self.call_printed) try (try self.begin(.card)).writeAll(text);
            },
            .tool_end => |e| {
                // The call goes with its result, unless it was printed and
                // nothing has been since. If something has, its first line
                // is enough to say whose result this is.
                if (!self.call_printed or self.printed != .card) {
                    var shown = e.shown;
                    if (self.call_printed) if (std.mem.indexOfScalar(u8, shown.what, '\n')) |nl| {
                        shown = .{ .what = try std.mem.concat(a, u8, &.{ shown.what[0..nl], " …" }) };
                    };
                    try (try self.begin(.card)).writeAll(try card.call(a, style, self.cardWidth(), if (e.failed) .failed else .ok, e.name, shown));
                }
                try self.above.writer.writeAll(try card.result(a, style, self.cardWidth(), e));
                self.call = null;
                self.started_ms = tools.nowMs(self.io);
                if (self.extensions.wants(.tool_result)) {
                    var aw: std.Io.Writer.Allocating = .init(a);
                    const w = &aw.writer;
                    w.writeAll("{\"name\":") catch {};
                    std.json.Stringify.value(e.name, .{}, w) catch {};
                    w.print(",\"failed\":{},\"ms\":{d},\"text\":", .{ e.failed, e.ms }) catch {};
                    std.json.Stringify.value(tools.clip(a, e.text, 8 * 1024, "") catch e.text, .{}, w) catch {};
                    w.writeAll("}") catch {};
                    try self.extHook(.tool_result, aw.written());
                }
            },
            .status => |s| self.status = s,
            .persisted => |p| self.turns = p.turns,
            .interrupted => {
                try self.releaseHeld();
                try self.endThought();
                try self.line("{s}⨯ interrupted{s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
            },
            .steered => try self.line("{s}↳ note delivered{s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) }),
            .failed => |name| {
                try self.releaseHeld();
                try self.endThought();
                try self.line("{s}error: {f} — session {d} is resumable{s}\n", .{ self.paint(term.ansi.red), term.visible(name), self.session_serial, self.paint(term.ansi.reset) });
            },
            .conventions => |paths| {
                const w = try self.begin(.note);
                try w.print("{s}conventions: +", .{self.paint(term.ansi.dim)});
                for (paths, 0..) |p, i| try w.print("{s}{f}", .{ if (i > 0) ", " else "", term.visible(p) });
                try w.print("{s}\n", .{self.paint(term.ansi.reset)});
            },
            .shell_end => |e| {
                // The job's output, verbatim and dim, stdout then stderr,
                // then the status line when the exit was not clean. The
                // event owns its arena: one free site, here.
                defer e.arena.deinit();
                if (e.stdout.len + e.stderr.len + e.exit_line.len == 0) return;
                try self.releaseHeld();
                const w = try self.begin(.shell);
                for ([_][]const u8{ e.stdout, e.stderr, e.exit_line }) |text| {
                    if (text.len == 0) continue;
                    try w.print("{s}{s}{s}{s}", .{ self.paint(term.ansi.dim), text, if (text[text.len - 1] != '\n') "\n" else "", self.paint(term.ansi.reset) });
                }
            },
        }
    }

    /// Take in what the threads have sent, and join one that is done.
    fn pump(self: *Ui) !void {
        // Looked at before the queue: what it had to say is in there.
        const turn_over = self.busy and self.worker_state.done.load(.acquire);
        const shell_over = self.shell_running and self.shell_state.done.load(.acquire);
        var events: std.ArrayList(agent.Event) = .empty;
        defer events.deinit(self.session_alloc);
        self.shared.mutex.lock();
        std.mem.swap(std.ArrayList(agent.Event), &events, &self.shared.queue);
        self.shared.mutex.unlock();
        for (events.items) |ev| try self.render(ev);
        if (events.items.len > 0) self.dirty = true;
        if (turn_over) {
            self.worker.?.join();
            self.worker = null;
            self.busy = false;
            self.call = null;
            try self.saveLabel();
            if (self.extensions.wants(.turn_end)) {
                try self.extHook(.turn_end, try std.fmt.allocPrint(self.session_alloc, "{{\"turns\":{d}}}", .{self.turns}));
            }
        }
        // The interrupt flag it shared with the turn may be stale now; the
        // next submit or shell() clears it (a running turn keeps it: that
        // turn is being interrupted).
        if (shell_over) {
            self.shell_thread.?.join();
            self.shell_thread = null;
            self.shell_running = false;
        }
        if (turn_over or shell_over) self.refresh();
        try self.takeModels();
    }

    // ---- input

    fn insertChar(self: *Ui, c: u21) !void {
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &b) catch return;
        try self.input.insert(self.ui_alloc, b[0..n]);
    }

    fn interrupt(self: *Ui) void {
        self.shared.interrupt.store(true, .release);
    }

    /// A line that runs at once on enter. `!command` always (idle or
    /// while something runs): take the line, echo it like a prompt and
    /// start the job. A `/` line too, but only while something runs
    /// (`also_slash`): idle, submit is the way in (an idle
    /// `/btw` is the next prompt). False when the line is neither, and
    /// the caller goes on to the submit path. The `!` must be the
    /// line's first character — `  !ls` is a model prompt (leading
    /// whitespace should not surprise) — while a `/` is taken after a
    /// trim, as the busy path always did.
    fn runNow(self: *Ui, also_slash: bool) !bool {
        const raw = self.input.buf.items;
        const is_bang = raw.len > 0 and raw[0] == '!';
        const is_slash = also_slash and std.mem.trim(u8, raw, " ").len > 0 and std.mem.trim(u8, raw, " ")[0] == '/';
        if (!is_bang and !is_slash) return false;
        const owned = try self.input.take(self.ui_alloc);
        defer self.ui_alloc.free(owned);
        self.picker.close();
        self.dirty = true;
        if (is_slash) {
            // Sliced from the taken line: the buffer's storage moved
            // in `take`, so a slice taken before it dangles (seen live
            // as `/quit` arriving as freed 0xAA bytes and matching no
            // command, so the UI never quit).
            const trimmed = std.mem.trim(u8, owned, " ");
            try self.slash(trimmed);
            return true;
        }
        if (owned.len == 1) {
            try self.complain("usage: !<command>  — runs it in bash here; the output prints and is not sent to the model");
            return true;
        }
        // The text after `!` goes to bash verbatim (no history
        // expansion: bash -c does not expand `!`).
        try self.shell(owned[1..]);
        return true;
    }

    fn toggleReasoning(self: *Ui) !void {
        try self.endThought();
        self.show_reasoning = !self.show_reasoning;
        try self.line("{s}reasoning {s}{s}\n", .{ self.paint(term.ansi.dim), if (self.show_reasoning) "shown" else "hidden", self.paint(term.ansi.reset) });
    }

    fn cost(self: *Ui) !void {
        const m = self.meter;
        try self.line("{s}calls {d} · prompt {d} · completion {d} · total {d} tokens{s}\n", .{ self.paint(term.ansi.dim), m.calls, m.totals.prompt_tokens, m.totals.completion_tokens, m.totals.total_tokens, self.paint(term.ansi.reset) });
        const window = self.window_next orelse m.window;
        const of = if (window > 0) try std.fmt.allocPrint(self.ui_alloc, " of {d}", .{window}) else "";
        try self.line("{s}context ≈ {d}{s} tokens · handed off {d} time{s}{s}\n", .{ self.paint(term.ansi.dim), m.context, of, m.compactions, if (m.compactions == 1) "" else "s", self.paint(term.ansi.reset) });
    }

    /// Explicit `anyerror`: an extension's chord falls through to the
    /// key it would have been (`plainChord` calls back in here).
    fn onKey(self: *Ui, k: Key) anyerror!void {
        const alloc = self.ui_alloc;
        // An extension's chord is its business whether or not a turn
        // runs: held down or let go, the extension hears of it.
        if (k == .chord) {
            try self.onChord(k.chord);
            return;
        }
        switch (k) {
            // Settled above; here only so the switch is complete.
            .chord => {},
            .char => |c| try self.insertChar(c),
            .paste => |p| {
                defer alloc.free(p);
                try self.input.insert(alloc, p);
            },
            .enter => {
                // With the menu open, enter takes the highlighted entry: a
                // command that needs an argument is completed in place,
                // anything else runs now.
                if (self.picker.open and try self.acceptPicker(false)) return;
                // A `!command` runs at once, and while something runs a
                // slash command does too (/btw, /stop, …). Any other text
                // is then for the next prompt, and stays where it is.
                // (Idle `/btw` is a prompt — see slash.)
                if (try self.runNow(self.running())) return;
                if (self.running()) {
                    self.dirty = true;
                    return;
                }
                const text = try self.input.take(alloc);
                defer alloc.free(text);
                self.picker.close();
                if (text.len > 0) try self.submit(text);
            },
            .alt_enter => try self.input.insert(alloc, "\n"),
            .tab => {
                if (self.picker.open) {
                    _ = try self.acceptPicker(true);
                    return;
                }
            },
            .backspace => self.input.backspace(),
            .delete => self.input.delete(),
            .left => self.input.left(),
            .right => self.input.right(),
            .home => self.input.cursor = 0,
            .end => self.input.cursor = self.input.buf.items.len,
            // ↑/↓ drive the menu while it is open; otherwise history.
            .up => {
                if (self.picker.open) {
                    self.picker.up();
                } else if (self.picker.dismissed) {
                    // A dismissed menu reopens on an explicit ↑.
                    self.picker.dismissed = false;
                } else try self.input.historyUp(alloc);
            },
            .down => {
                if (self.picker.open) {
                    if (self.picker.sel + 1 == self.picker.matches.items.len and self.input.buf.items.len <= 1) {
                        self.picker.dismiss(); // off the end: close, leaving the `/`
                    } else self.picker.down();
                } else self.input.historyDown();
            },
            // esc closes the menu first; the input stays.
            .esc => {
                // While something runs it interrupts that (both, if both
                // run: there is one flag).
                if (self.picker.open) self.picker.dismiss() else if (self.running()) self.interrupt() else self.input.clear();
            },
            .ctrl => |c| switch (c) {
                'a' => self.input.cursor = 0,
                'e' => self.input.cursor = self.input.buf.items.len,
                'u' => self.input.clear(),
                'k' => self.input.killToEnd(),
                'w' => self.input.killWordBefore(),
                'j' => try self.input.insert(alloc, "\n"),
                'd' => if (self.input.buf.items.len == 0) {
                    if (self.running()) return;
                    self.quit = true;
                } else {
                    self.input.delete();
                },
                // The first one only drops what is typed: quitting with
                // a prompt half written would lose it.
                'c' => if (self.running()) {
                    self.interrupt();
                } else if (self.input.buf.items.len > 0) {
                    self.input.clear();
                } else {
                    try self.line("^C\n", .{});
                    self.quit = true;
                },
                'l' => {
                    try self.above.writer.writeAll("\x1b[2J\x1b[H");
                    self.printed = .nothing;
                },
                'r' => try self.toggleReasoning(),
                else => {},
            },
            .pgup, .pgdn, .unknown => {},
        }
        try self.syncPicker();
    }

    // ---- turns and sessions

    /// Any prompt: a slash command runs now, anything else starts a turn.
    /// Explicit `anyerror`: `slash` calls back into this for `/btw` when
    /// nothing is running, and two inferred error sets that reference
    /// each other are a dependency loop.
    fn submit(self: *Ui, text: []const u8) anyerror!void {
        if (text[0] == '/') return self.slash(text);
        // `!command`: a shell line for the screen, never a prompt. The
        // line is the caller's (the input buffer's or the pipe's); the
        // job gets its own copy.
        if (text[0] == '!') {
            if (text.len == 1) return self.complain("usage: !<command>  — runs it in bash here; the output prints and is not sent to the model");
            return self.shell(text[1..]);
        }
        if (self.label.len == 0) return self.complain("there is no model to ask: pick one with /model");
        const block = try markdown.userBlock(self.gpa, self.md.style, self.cardWidth(), text);
        defer self.gpa.free(block);
        try (try self.begin(.prompt)).writeAll(block);
        try self.start(try self.session_alloc.dupe(u8, text), null);
    }

    /// Run a turn on its thread, or with `focus` a `/compact`.
    fn start(self: *Ui, prompt: []const u8, focus: ?[]const u8) !void {
        if (self.window_next) |w| {
            self.budget.context_tokens = w;
            self.meter.window = w;
        }
        self.window_next = null;
        // The flag is shared with a running `!command` job: a submit
        // while one runs must not un-interrupt what esc just stopped.
        if (!self.shell_running) self.shared.interrupt.store(false, .release);
        self.worker_state = .{ .compact = focus, .turn = .{
            .alloc = self.session_alloc,
            .io = self.io,
            .cfg = self.cfg,
            .store = self.store,
            .session_serial = self.session_serial,
            .transcript = &self.transcript,
            .prompt = prompt,
            .home = self.environ.get("HOME"),
            .active_conventions = &self.active,
            .budget = &self.budget,
            .mcp_servers = &self.servers,
            .extensions = &self.extensions,
            .tools_ctx = .{ .alloc = self.session_alloc, .io = self.io, .cwd = self.cwd },
            .interrupt = &self.shared.interrupt,
            .steer = &self.steer,
            .sink = .{ .ctx = &self.shared, .emit = Shared.emit },
        } };
        self.busy = true;
        self.status = "thinking…";
        self.started_ms = tools.nowMs(self.io);
        self.worker = std.Thread.spawn(.{}, Worker.main, .{&self.worker_state}) catch |e| {
            self.busy = false;
            try self.line("{s}error: cannot start agent thread: {s}{s}\n", .{ self.paint(term.ansi.red), @errorName(e), self.paint(term.ansi.reset) });
            return;
        };
    }

    /// Run `command` in bash here (the session cwd, the `bash` tool's
    /// executor): the line is echoed like a prompt, the job runs on a
    /// thread while the UI stays live, and its output prints when it
    /// ends (`.shell_end`). Nothing is persisted and the model never
    /// sees it. One at a time: a second is refused, because the job
    /// shares the turn's interrupt flag.
    fn shell(self: *Ui, command: []const u8) !void {
        if (self.shell_running) return self.complain("a ! command is already running (esc interrupts)");
        const echoed = try std.fmt.allocPrint(self.ui_alloc, "!{s}", .{command});
        defer self.ui_alloc.free(echoed);
        // Mid-stream, the renderer holds a partial line: flush it, so
        // the output lands below the text that came before it and the
        // paragraph continues on a new line after.
        try self.releaseHeld();
        try self.echo(.prompt, echoed, "");
        self.printed = .shell; // its output goes right under it
        const owned = try self.gpa.dupe(u8, command);
        self.shell_state = .{
            .io = self.io,
            .cwd = self.cwd,
            .interrupt = &self.shared.interrupt,
            .gpa = self.gpa,
            .command = owned,
            .shared = &self.shared,
        };
        self.shell_thread = std.Thread.spawn(.{}, ShellWorker.main, .{&self.shell_state}) catch |e| {
            self.gpa.free(owned);
            return self.line("{s}error: cannot start shell thread: {s}{s}\n", .{ self.paint(term.ansi.red), @errorName(e), self.paint(term.ansi.reset) });
        };
        // The flag may be stale from the last interrupt (esc on a turn
        // or a job that has since ended): a fresh job must not read it
        // and stop at once. While a turn runs the flag is the turn's —
        // and if it is set, that turn is already being interrupted.
        if (!self.busy) self.shared.interrupt.store(false, .release);
        self.shell_running = true;
        self.shell_started_ms = tools.nowMs(self.io);
    }

    fn newSession(self: *Ui) !void {
        const cwd = try std.process.currentPathAlloc(self.io, self.session_alloc);
        self.session_serial = try self.store.createSession(cwd, self.label, self.now());
        self.transcript = &.{};
        self.cwd = cwd;
    }

    fn resumeSession(self: *Ui, serial: u64) !bool {
        const loaded = (try self.store.loadTranscript(self.session_alloc, serial)) orelse return false;
        self.session_serial = loaded.serial;
        self.transcript = agent.sinceHandoff(loaded.messages);
        self.cwd = loaded.cwd;
        if (!self.model_explicit and !std.mem.eql(u8, loaded.model, self.label)) {
            var why: []const u8 = "";
            if (try self.providers.resolve(self.ui_alloc, loaded.model, &why)) |c| self.use(c) else if (self.label.len > 0) {
                try self.complain(try std.fmt.allocPrint(self.ui_alloc, "its model cannot be used ({s}); going on with {s}", .{ why, self.label }));
            }
        }
        return true;
    }

    /// The model from the next turn on; one that runs has its own copy of
    /// the settings.
    fn use(self: *Ui, c: providers.Choice) void {
        self.cfg.base_url = c.base_url;
        self.cfg.api_key = c.api_key;
        self.cfg.model = c.model;
        self.label = c.label;
        self.window_next = c.context;
        self.choices_of = "";
        self.dirty = true;
    }

    /// Not while a turn runs: the store is then its thread's.
    fn saveLabel(self: *Ui) !void {
        if (!self.label_unsaved) return;
        self.label_unsaved = false;
        try self.store.setSessionModel(self.session_serial, self.label);
    }

    fn switchModel(self: *Ui, arg: ?[]const u8, rest: ?[]const u8) !void {
        const a = self.ui_alloc;
        const eql = std.mem.eql;
        const keep = eql(u8, arg orelse "", "--default") or eql(u8, rest orelse "", "--default");
        if (rest != null and !eql(u8, rest.?, "--default")) return self.complain("usage: /model NAME [--default]");
        const name: ?[]const u8 = if (arg) |x| (if (eql(u8, x, "--default")) null else x) else null;
        if (name == null and !keep) {
            // In a pipe there is no menu.
            var list: std.ArrayList(Slash) = .empty;
            var at: usize = 0;
            try self.modelItems(&list, &at);
            for (list.items) |m| try self.line("{f}  {s}{s}{s}\n", .{ term.visible(m.name), self.paint(term.ansi.dim), m.hint, self.paint(term.ansi.reset) });
            if (list.items.len == 0) try self.complain("no model can be used: see ~/.agents/providers.yaml");
            return;
        }
        if (name) |n| {
            var why: []const u8 = "";
            const c = (try self.providers.resolve(a, n, &why)) orelse return self.complain(try std.fmt.allocPrint(a, "{f}", .{term.visible(why)}));
            if (!eql(u8, c.label, self.label)) {
                self.use(c);
                self.label_unsaved = true;
                if (!self.busy) try self.saveLabel();
            }
        } else if (self.label.len == 0) return self.complain("there is no model to keep");
        if (keep) providers.writeDefault(a, self.io, self.environ.get("HOME") orelse "", self.label) catch |e|
            return self.complain(try std.fmt.allocPrint(a, "the default could not be written: {s}", .{@errorName(e)}));
        try self.line("{s}model {f}{s}{s}{s}{s}{s}\n", .{
            self.paint(term.ansi.bold),
            term.visible(self.label),
            self.paint(term.ansi.reset),
            self.paint(term.ansi.dim),
            if (keep) ", also for new sessions" else if (self.busy) ", from the next turn on" else "",
            if (self.providers.unlisted(self.label)) " (not one its provider lists)" else "",
            self.paint(term.ansi.reset),
        });
    }

    fn slash(self: *Ui, text: []const u8) !void {
        var it = std.mem.tokenizeScalar(u8, text[1..], ' ');
        const cmd = it.next() orelse "";
        const eql = std.mem.eql;
        if (eql(u8, cmd, "stop")) {
            // Same as esc; a word is easier to find than a key when the
            // screen is moving. Harmless when idle.
            if (self.running()) self.interrupt() else try self.line("{s}nothing running{s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
        } else if (eql(u8, cmd, "btw")) {
            const note = std.mem.trim(u8, it.rest(), " ");
            if (note.len == 0) return self.complain("usage: /btw <note>  — reaches the model on its next call, without stopping the turn");
            // Nothing to steer: the note is the next prompt, sent now.
            // (It used to be refused with "nothing running", which
            // dropped it on the floor at exactly the moment the user
            // had finished typing it.)
            if (!self.busy) return self.submit(note);
            // Echoed, so that it shows where the note landed; the string
            // outlives the input buffer (session arena).
            const owned = try self.session_alloc.dupe(u8, note);
            try self.steer.push(self.session_alloc, owned);
            try self.echo(.note, note, "  (queued for this turn)");
        } else if (eql(u8, cmd, "quit") or eql(u8, cmd, "exit") or eql(u8, cmd, "q")) {
            self.quit = true;
        } else if (eql(u8, cmd, "help")) {
            try self.help();
        } else if (eql(u8, cmd, "new")) {
            if (self.busy) return self.complain("wait for the current turn (esc interrupts)");
            try self.newSession();
            self.active.clearRetainingCapacity();
            self.budget = .{ .context_tokens = self.window_next orelse self.budget.context_tokens };
            self.refresh();
            try self.line("{s}session {d} created{s}\n", .{ self.paint(term.ansi.dim), self.session_serial, self.paint(term.ansi.reset) });
            try self.noticeConventions();
        } else if (eql(u8, cmd, "list")) {
            const list = try self.store.listSessions(self.session_alloc);
            for (list[0..@min(list.len, 20)]) |s| try self.line("{d:>6}  {s}{f}{s}\n", .{ s.serial, self.paint(term.ansi.dim), term.visible(try term.fit(self.ui_alloc, try self.sessionLine(s), (term.size() orelse term.Size{}).cols -| 9)), self.paint(term.ansi.reset) });
            if (list.len > 20) try self.line("{s}and {d} older ones: zigharness list{s}\n", .{ self.paint(term.ansi.dim), list.len - 20, self.paint(term.ansi.reset) });
        } else if (eql(u8, cmd, "resume")) {
            if (self.busy) return self.complain("wait for the current turn (esc interrupts)");
            const arg = it.next() orelse return self.complain("usage: /resume N  (see /list)");
            const n = std.fmt.parseInt(u64, arg, 10) catch return self.complain("usage: /resume N  (see /list)");
            if (!(try self.resumeSession(n))) return self.complain("no such session");
            self.active.clearRetainingCapacity();
            self.budget = .{ .context_tokens = self.window_next orelse self.budget.context_tokens };
            self.refresh();
            try self.line("{s}resumed session {d} ({d} messages){s}\n", .{ self.paint(term.ansi.dim), self.session_serial, self.transcript.len, self.paint(term.ansi.reset) });
            try self.noticeConventions();
        } else if (eql(u8, cmd, "conventions") or eql(u8, cmd, "agents")) {
            try self.noticeConventions();
        } else if (eql(u8, cmd, "ext")) {
            try self.extCommand(it.next(), it.next(), std.mem.trim(u8, it.rest(), " "));
        } else if (eql(u8, cmd, "skills")) {
            try self.listSkills();
        } else if (eql(u8, cmd, "skill")) {
            try self.toggleSkill(it.next() orelse return self.complain("usage: /skill <name>  (/skills lists them)"));
        } else if (eql(u8, cmd, "cost")) {
            try self.cost();
        } else if (eql(u8, cmd, "model")) {
            try self.switchModel(it.next(), it.next());
        } else if (eql(u8, cmd, "compact")) {
            if (self.busy) return self.complain("wait for the current turn (esc interrupts)");
            if (self.transcript.len < 2) return self.complain("nothing to compact yet");
            try self.start("", try self.session_alloc.dupe(u8, std.mem.trim(u8, it.rest(), " ")));
        } else {
            try self.complain("unknown command; /help lists them");
        }
    }

    // ---- extensions

    /// A key frame from the kitty protocol. Only a chord some extension
    /// listens for is acted on; everything else falls through to the
    /// usual keys so the decoder's extra detail costs nothing. Letting go
    /// of the KEY ends the hold, whichever modifiers are still down: they
    /// are often let go first, and the release then names fewer. A press
    /// while it is already held is the release: the toggle of a terminal
    /// that reports none, and the way out when one got lost (the window
    /// changed while the key was down).
    fn onChord(self: *Ui, c: term.Chord) !void {
        const key_name = ext.keyName(self.ui_alloc, c.code) orelse return self.plainChord(c);
        defer self.ui_alloc.free(key_name);
        var found = false;
        for (self.extensions.list, 0..) |e, ei| {
            if (e.faulted) continue;
            for (e.chords, 0..) |ch, ci| {
                if (!std.mem.eql(u8, ch.key, key_name)) continue;
                const held_i = self.heldIndex(ei, ci);
                const same_mods = ch.ctrl == c.ctrl and ch.alt == c.alt and ch.shift == c.shift;
                if (!c.release and !same_mods) continue;
                found = true;
                if (held_i) |h| {
                    _ = self.held.orderedRemove(h);
                    e.notify("key_up", "{}") catch {};
                } else if (!c.release) {
                    try self.held.append(self.ui_alloc, .{ .ext_i = ei, .chord_i = ci });
                    // So it can say how the hold ends: let go, or press again.
                    e.notify("key_down", if (self.key_releases) "{\"releases\":true}" else "{\"releases\":false}") catch {};
                }
            }
        }
        if (!found) {
            // Not an extension's: let the key be what it would have been
            // (ctrl+c, plain letters, …) when that is unambiguous.
            try self.plainChord(c);
        }
    }

    fn heldIndex(self: *Ui, ei: usize, ci: usize) ?usize {
        for (self.held.items, 0..) |h, i| if (h.ext_i == ei and h.chord_i == ci) return i;
        return null;
    }

    /// A CSI-u frame nobody claimed is the key it stands for: under the
    /// protocol ctrl+c arrives in no other form.
    fn plainChord(self: *Ui, c: term.Chord) !void {
        if (c.plain()) |k| try self.onKey(k);
    }

    /// `/ext`: with nothing, what is loaded; with an id and a command,
    /// run it; with only an id, its commands.
    fn extCommand(self: *Ui, id_in: ?[]const u8, cmd_in: ?[]const u8, args: []const u8) !void {
        const alloc = self.ui_alloc;
        if (id_in == null) {
            var any = false;
            for (self.extensions.list) |e| {
                any = true;
                const state = if (e.faulted) self.paint(term.ansi.red) else self.paint(term.ansi.bold);
                if (e.faulted) {
                    try self.line("{s}extension {s}{s} — unavailable ({f}){s}\n", .{ state, e.manifest.id, self.paint(term.ansi.reset), term.visible(e.why), self.paint(term.ansi.reset) });
                    continue;
                }
                try self.line("{s}extension {s}{s} v{s}: {d} tool(s){s}\n", .{ state, e.manifest.id, self.paint(term.ansi.reset), e.manifest.version, e.tools.len, if (e.chords.len > 0) ", a key chord" else "" });
                for (e.commands) |c| try self.line("    {s} {s}  {s}{s}\n", .{ self.paint(term.ansi.bold), c.name, c.description, self.paint(term.ansi.reset) });
                for (e.chords) |ch| {
                    var buf: [64]u8 = undefined;
                    var w: std.Io.Writer = .fixed(&buf);
                    ch.format(&w) catch {};
                    try self.line("    key {s}{s}{s}\n", .{ self.paint(term.ansi.bold), w.buffered(), self.paint(term.ansi.reset) });
                }
            }
            if (!any) try self.line("{s}no extensions loaded (ZIGHARNESS_EXTENSIONS, or ~/.zigharness/extensions/){s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
            return;
        }
        const id = id_in.?;
        for (self.extensions.list) |e| {
            if (!std.mem.eql(u8, e.manifest.id, id)) continue;
            if (e.faulted) return self.complain(try std.fmt.allocPrint(alloc, "extension {s} is unavailable: {f}", .{ id, term.visible(e.why) }));
            const cmd = cmd_in orelse {
                for (e.commands) |c| try self.line("    {s} {s}  {s}{s}\n", .{ self.paint(term.ansi.bold), c.name, c.description, self.paint(term.ansi.reset) });
                return;
            };
            const text = e.runCommand(cmd, args) catch |err| {
                var why: []const u8 = switch (err) {
                    error.Failed => e.last_error,
                    error.Timeout => "did not answer in time",
                    error.Interrupted => "interrupted",
                    else => @errorName(err),
                };
                if (err != error.Failed and err != error.Timeout and err != error.Interrupted) {
                    _ = e.fault(err) catch {};
                    why = e.why;
                }
                return self.complain(try std.fmt.allocPrint(alloc, "extension {s} {s} failed: {f}", .{ id, cmd, term.visible(why) }));
            };
            if (text.len > 0) try self.line("{s}{f}{s}\n", .{ self.paint(term.ansi.dim), term.visible(text), self.paint(term.ansi.reset) });
            return;
        }
        try self.complain(try std.fmt.allocPrint(alloc, "no extension named {s}; /ext lists them", .{id}));
    }

    /// What extensions pushed since last time: a `transcript` is put in
    /// the prompt or sent, as the extension asked; anything else is a
    /// line. Called once per loop, idle or not.
    fn drainExtEvents(self: *Ui) !void {
        for (self.extensions.list) |e| {
            e.pollEvents();
            const items = e.takeEvents(self.ui_alloc);
            defer self.ui_alloc.free(items);
            for (items) |frame| {
                defer e.alloc.free(frame);
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, self.ui_alloc, frame, .{}) catch continue;
                if (parsed != .object) continue;
                const name = if (parsed.object.get("name")) |n| (if (n == .string) n.string else "") else "";
                const text = if (parsed.object.get("event")) |ev| (if (ev == .object) (if (ev.object.get("text")) |t| (if (t == .string) t.string else "") else "") else "") else "";
                if (std.mem.eql(u8, name, "transcript") and text.len > 0) {
                    // The model should see what was said, so a stale
                    // typed line waits rather than being lost.
                    const action = if (parsed.object.get("event")) |ev| (if (ev == .object) (if (ev.object.get("action")) |a| (if (a == .string) a.string else "insert") else "insert") else "insert") else "insert";
                    // Words join a typed line as words, not onto its last one.
                    if (self.input.cursor > 0 and !std.ascii.isWhitespace(self.input.buf.items[self.input.cursor - 1]) and !std.ascii.isWhitespace(text[0]))
                        try self.input.insert(self.ui_alloc, " ");
                    try self.input.insert(self.ui_alloc, text);
                    // While something runs it is type-ahead, as typing is:
                    // a second turn cannot start beside the first.
                    if (std.mem.eql(u8, action, "submit") and !self.running()) {
                        const typed = try self.input.take(self.ui_alloc);
                        defer self.ui_alloc.free(typed);
                        if (typed.len > 0) try self.submit(typed);
                    } else {
                        self.dirty = true;
                    }
                    continue;
                }
                if (text.len > 0) {
                    try self.line("{s}{s}: {f}{s}\n", .{ self.paint(term.ansi.dim), e.manifest.id, term.visible(text), self.paint(term.ansi.reset) });
                }
            }
        }
    }

    /// The hooks a turn's edges mean: `session_start` once the session
    /// exists, `turn_end` after each, `tool_result` as results come in.
    fn extHook(self: *Ui, h: ext.Hook, payload_json: []const u8) !void {
        var notes: std.ArrayList([]const u8) = .empty;
        defer notes.deinit(self.ui_alloc);
        self.extensions.fire(self.ui_alloc, h, payload_json, &notes);
        for (notes.items) |n| try self.line("{s}{f}{s}\n", .{ self.paint(term.ansi.dim), term.visible(n), self.paint(term.ansi.reset) });
    }

    fn complain(self: *Ui, msg: []const u8) !void {
        try self.line("{s}{s}{s}\n", .{ self.paint(term.ansi.red), msg, self.paint(term.ansi.reset) });
    }

    /// Which AGENTS.md files apply to this session (re-read on demand).
    fn noticeConventions(self: *Ui) !void {
        const conv = try agent.loadConventions(self.session_alloc, self.io, self.cwd, self.environ.get("HOME"));
        if (conv.names.len == 0 and self.active.items.len == 0) {
            try self.line("{s}no AGENTS.md found above {s}{s}\n", .{ self.paint(term.ansi.dim), self.cwd, self.paint(term.ansi.reset) });
            return;
        }
        const w = try self.begin(.note);
        try w.print("{s}conventions:", .{self.paint(term.ansi.dim)});
        for (conv.names) |n| try w.print(" {f}", .{term.visible(n)});
        for (self.active.items) |n| try w.print(" {f}", .{term.visible(n)});
        try w.print("{s}\n", .{self.paint(term.ansi.reset)});
    }

    /// Every skill visible from the session directory.
    fn listSkills(self: *Ui) !void {
        const skills = try skills_mod.list(self.ui_alloc, self.io, self.cwd, self.environ.get("HOME"));
        if (skills.len == 0) {
            try self.line("{s}no skills (dirs with SKILL.md under ./skills, ./.agents/skills, ~/.zigharness/skills, ~/.agents/skills){s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
            return;
        }
        const w = try self.begin(.note);
        var col: usize = 0;
        for (skills) |sk| col = @max(col, @min(40, term.columns(sk.name)));
        for (skills) |sk| {
            const pad = try self.ui_alloc.alloc(u8, col -| term.columns(sk.name));
            @memset(pad, ' ');
            var on = false;
            for (self.active.items) |n| if (std.mem.eql(u8, n, sk.path)) {
                on = true;
                break;
            };
            const what = try std.fmt.allocPrint(self.ui_alloc, "{s}{s}", .{ if (on) "(active) " else if (sk.manual) "(only with /skill) " else "", sk.description });
            try w.print("{s}{f}{s}{s}  {s}{f}{s}\n", .{
                self.paint(if (on) term.ansi.bold else ""),
                term.visible(sk.name),
                self.paint(term.ansi.reset),
                pad,
                self.paint(term.ansi.dim),
                term.visible(try term.fit(self.ui_alloc, what, (term.size() orelse term.Size{}).cols -| (@max(col, term.columns(sk.name)) + 3))),
                self.paint(term.ansi.reset),
            });
        }
    }

    /// Toggle a skill on or off. Active skills' SKILL.md content is
    /// appended to the system prompt every turn (same channel as the
    /// on-touch conventions, so edits apply from the next call).
    fn toggleSkill(self: *Ui, name: []const u8) !void {
        const sk = (try skills_mod.find(self.ui_alloc, self.io, self.cwd, self.environ.get("HOME"), name)) orelse
            return self.complain("no such skill; /skills lists them");
        for (self.active.items, 0..) |n, i| {
            if (std.mem.eql(u8, n, sk.path)) {
                _ = self.active.orderedRemove(i);
                try self.line("{s}skill {f} off{s}\n", .{ self.paint(term.ansi.dim), term.visible(sk.name), self.paint(term.ansi.reset) });
                return;
            }
        }
        try self.active.append(self.ui_alloc, sk.path);
        try self.line("{s}skill {f} on{s}\n", .{ self.paint(term.ansi.bold), term.visible(sk.name), self.paint(term.ansi.reset) });
    }

    fn help(self: *Ui) !void {
        for (slash_commands) |c| {
            const usage = try std.fmt.allocPrint(self.ui_alloc, "/{s}{s}{s}", .{ c.name, if (c.args.len > 0) " " else "", c.args });
            try self.line("  {s: <24}  {s}{s}{s}\n", .{ usage, self.paint(term.ansi.dim), c.hint, self.paint(term.ansi.reset) });
        }
        try self.line("  {s: <24}  {s}{s}{s}\n", .{ "!COMMAND", self.paint(term.ansi.dim), "run it in bash here; the model does not see it", self.paint(term.ansi.reset) });
        try self.line(
            \\
            \\  enter send · alt+enter or ctrl+j new line · ↑/↓ history · tab complete
            \\  ctrl+a/e start/end · ctrl+u clear · ctrl+k/w delete to the end/a word
            \\  esc or ctrl+c interrupt, else clear the line · ctrl+r show reasoning
            \\  ctrl+d, or ctrl+c on an empty line, quit
            \\
        , .{});
    }
};

/// Line reader for pipe mode. A single `read` can deliver several
/// lines at once, so the remainder after the first newline is carried
/// over to the next call. Null at end of input.
const LineReader = struct {
    carry: std.ArrayList(u8) = .empty,
    eof: bool = false,

    fn next(self: *LineReader, alloc: std.mem.Allocator) !?[]u8 {
        var tmp: [4096]u8 = undefined;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.carry.items, '\n')) |nl| {
                const line = try alloc.dupe(u8, self.carry.items[0..nl]);
                const rest = self.carry.items.len - nl - 1;
                std.mem.copyForwards(u8, self.carry.items[0..rest], self.carry.items[nl + 1 ..]);
                self.carry.shrinkRetainingCapacity(rest);
                var end = line.len;
                while (end > 0 and line[end - 1] == '\r') : (end -= 1) {}
                return line[0..end];
            }
            if (self.eof) {
                if (self.carry.items.len == 0) return null;
                return try self.carry.toOwnedSlice(alloc);
            }
            const n = try std.posix.read(0, &tmp);
            if (n == 0) {
                self.eof = true;
                continue;
            }
            try self.carry.appendSlice(alloc, tmp[0..n]);
        }
    }
};

/// Whether the terminal speaks the kitty keyboard protocol: push the
/// flags, ask, and wait briefly for `CSI ? flags u`. The decoder hands
/// the reply back as `unknown` keys, which is how it is recognised.
fn keysSupported(io: std.Io, decoder: *term.KeyDecoder, alloc: std.mem.Allocator) bool {
    term.writeOut(io, term.ansi.keys_push) catch return false;
    term.writeOut(io, term.ansi.keys_query) catch return false;
    const deadline = tools.nowMs(io) + 150;
    var keys: std.ArrayList(Key) = .empty;
    defer keys.deinit(alloc);
    while (tools.nowMs(io) < deadline) {
        if (!term.waitStdinReadable(50)) continue;
        var buf: [256]u8 = undefined;
        const n = std.posix.read(0, &buf) catch return false;
        if (n == 0) return false;
        const before = keys.items.len;
        decoder.feed(alloc, buf[0..n], &keys) catch return false;
        // The reply, not a key typed meanwhile.
        for (keys.items[before..]) |k| if (k == .unknown) return true;
    }
    return false;
}

pub fn run(o: Options) !u8 {
    // Connect MCP servers before the loop: notes print with the banner,
    // and the connections outlive every turn.
    var mcp_notes: std.ArrayList([]const u8) = .empty;
    var mcp_conns: []*mcp.Connection = &.{};
    if (o.mcp_cfgs.len > 0) {
        if (mcp.connectAll(o.session_alloc, o.io, o.mcp_cfgs, &mcp_notes)) |conns| {
            mcp_conns = conns;
        } else |_| {}
    }
    const servers = agent.McpServers{ .conns = mcp_conns };
    defer mcp.closeAll(mcp_conns);
    // Extensions were started by main; they end with the UI.
    var extensions = o.extensions;
    defer extensions.closeAll();

    var ui = Ui{
        .io = o.io,
        .session_alloc = o.session_alloc,
        .ui_alloc = o.ui_alloc,
        .gpa = o.gpa,
        .cfg = o.cfg,
        .store = o.store,
        .environ = o.environ,
        .raw_in = try std.Io.File.stdin().isTty(o.io),
        .tty_out = try std.Io.File.stdout().isTty(o.io),
        .colors = false,
        .model_explicit = o.model_explicit,
        .providers = o.providers,
        .servers = servers,
        .extensions = extensions,
        .shared = .{ .alloc = o.session_alloc },
        .above = .init(o.gpa),
        .frames = .{ .init(o.gpa), .init(o.gpa) },
        .md = markdown.Stream.init(o.gpa, .{}),
    };
    if (o.choice) |c| ui.use(c);
    ui.colors = ui.tty_out and o.environ.get("NO_COLOR") == null;
    if (ui.colors) ui.md.style = .{
        .heading = term.ansi.bold ++ term.ansi.magenta,
        .bold = term.ansi.bold,
        .italic = "\x1b[3m",
        .quote = "\x1b[2;37m",
        .dim = term.ansi.dim,
        .reset = term.ansi.reset,
        // 256-colour codes, for a dark background; on a light one they are
        // pale.
        .user = "\x1b[1;38;5;221m",
        .code = "\x1b[38;5;180m",
        .tool = "\x1b[1;38;5;180m",
        .busy = "\x1b[38;5;214m",
        .ok = "\x1b[38;5;114m",
        .failed = "\x1b[38;5;203m",
        .rule = "\x1b[38;5;240m",
        .muted = "\x1b[38;5;245m",
        .added = "\x1b[38;5;157;48;5;22m",
        .removed = "\x1b[38;5;217;48;5;52m",
    };
    defer ui.input.deinit(o.ui_alloc);
    defer ui.decoder.deinit(o.ui_alloc);
    defer ui.md.deinit();
    defer ui.thought.deinit(o.gpa);
    defer ui.above.deinit();
    defer for (ui.frames) |f| f.deinit();

    // Never leave the agent running past the UI — on ANY exit, not
    // just a quit key. A render error (a closed terminal, a failed
    // write) used to unwind this frame with the worker thread still
    // live, still writing events into `ui.shared` and round-trips into
    // the store while they were being torn down: the cycle-26
    // segfault. Interrupt first (tools and model calls look at the flag
    // every 100 ms or sooner), then join before the frame is invalid.
    defer if (ui.busy) {
        ui.shared.interrupt.store(true, .release);
        ui.worker.?.join();
    };
    // The `!command` job too: the flag stops its command (the executor
    // polls it every 100 ms), then join before the frame is invalid.
    defer if (ui.shell_running) {
        ui.shared.interrupt.store(true, .release);
        ui.shell_thread.?.join();
    };

    // Declared after the joins, so it runs before them: should one have to
    // wait (a name lookup cannot be cut short), the terminal is already
    // out of raw mode and ctrl+c works.
    var raw = term.RawMode{};
    var keys_pushed = false;
    if (ui.raw_in) {
        try raw.enter();
        try term.writeOut(o.io, term.ansi.paste_on);
        // The keyboard protocol only when an extension has a chord to
        // hear; a terminal that does not know it ignores the push, and
        // the query's silence says so (chords then toggle on press).
        var chords = false;
        for (extensions.list) |e| if (!e.faulted and e.chords.len > 0) {
            chords = true;
        };
        if (chords) {
            keys_pushed = true;
            ui.key_releases = keysSupported(o.io, &ui.decoder, o.ui_alloc);
        }
    }
    defer {
        ui.close();
        if (ui.raw_in) {
            // Pushed means popped, even when the reply came too late to
            // be seen: the shell must not inherit the mode.
            if (keys_pushed) term.writeOut(o.io, term.ansi.keys_pop) catch {};
            term.writeOut(o.io, term.ansi.paste_off) catch {};
            raw.exit();
        }
        extensions.closeAll();
    }

    if (o.resume_session) |target| {
        if (!(try ui.resumeSession(target))) {
            try ui.line("no such session {d}\n", .{target});
            return 1;
        }
    } else {
        try ui.newSession();
    }
    try ui.line("{s}zigharness · session {d} · {s} · /help{s}\n", .{ ui.paint(term.ansi.dim), ui.session_serial, if (ui.label.len > 0) ui.label else "no model", ui.paint(term.ansi.reset) });
    if (o.model_trouble.len > 0) try ui.complain(try std.fmt.allocPrint(o.ui_alloc, "{f}", .{term.visible(o.model_trouble)}));
    for (mcp_notes.items) |note| try ui.line("{s}{f}{s}\n", .{ ui.paint(term.ansi.dim), term.visible(note), ui.paint(term.ansi.reset) });
    for (o.ext_notes) |note| try ui.line("{s}{f}{s}\n", .{ ui.paint(term.ansi.dim), term.visible(note), ui.paint(term.ansi.reset) });
    try ui.noticeConventions();
    ui.refresh();
    // Extensions that asked for it hear the session is open.
    try ui.extHook(.session_start, try std.fmt.allocPrint(o.session_alloc, "{{\"session\":{d}}}", .{ui.session_serial}));

    var keys: std.ArrayList(Key) = .empty;
    defer keys.deinit(o.ui_alloc);
    var lines = LineReader{};
    var ticked: i64 = 0;
    while (!ui.quit) {
        try ui.pump();
        try ui.drainExtEvents();
        if (ui.running() and tools.nowMs(o.io) - ticked >= tick_ms) {
            ticked = tools.nowMs(o.io);
            ui.dirty = true;
        }
        try ui.flush();

        if (ui.raw_in) {
            // Poll before reading: keys arrive when they arrive, and
            // the wait doubles as the loop's pacing sleep. `poll` (the
            // lone-ESC settle) still runs only when no bytes arrived,
            // or a split escape sequence would settle early.
            var buf: [4096]u8 = undefined;
            keys.clearRetainingCapacity();
            if (term.waitStdinReadable(15)) {
                const n = std.posix.read(0, &buf) catch |e| switch (e) {
                    error.WouldBlock => 0,
                    else => return e,
                };
                if (n > 0) try ui.decoder.feed(o.ui_alloc, buf[0..n], &keys) else try ui.decoder.poll(o.ui_alloc, &keys);
            } else try ui.decoder.poll(o.ui_alloc, &keys);
            for (keys.items) |k| try ui.onKey(k);
        } else if (ui.running() or ui.above.written().len > 0) {
            // Pipe mode has no poll to pace the loop while something runs,
            // or what was printed waits for the window to settle.
            (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(15), .clock = .boot } }).sleep(o.io) catch {};
        } else {
            const text = (try lines.next(o.ui_alloc)) orelse break;
            defer o.ui_alloc.free(text);
            if (text.len > 0) try ui.submit(text);
        }
    }
    ui.quit = true;
    try ui.flush();

    return 0;
}
