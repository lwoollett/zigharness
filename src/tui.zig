//! Inline terminal UI. Text streams into the normal terminal, so
//! scrollback, selection and search keep working; only the live line —
//! the input prompt when idle, a status/spinner when busy — is redrawn.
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
const term = @import("term.zig");
const mcp = @import("mcp.zig");
const markdown = @import("markdown.zig");
const card = @import("card.zig");

const Key = term.Key;
const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// The user's colour: bright cyan, deliberately NOT the magenta of a
/// heading, so a prompt never reads as a title. Used by the echoed
/// prompt, the live input chevron and the /btw echo alike.
const user_color = term.ansi.bold ++ "\x1b[96m";

// ---- slash-command picker ------------------------------------------------

/// One entry of the slash menu: the name (without `/`) and a hint.
pub const Slash = struct { name: []const u8, hint: []const u8 };

/// Width of the menu's name column: the longest command name.
const name_col = blk: {
    var n: usize = 0;
    for (slash_commands) |c| n = @max(n, c.name.len);
    break :blk n;
};
/// Right-padding for a name: `spaces[name_col - name.len]`.
const spaces: [name_col + 1]u8 = @splat(' ');

/// Every command `Ui.slash` accepts, in menu order. `/help` and `/quit`
/// are commands too; aliases (`/exit`, `/q`, `/agents`) are not listed
/// but still complete, since they are accepted.
pub const slash_commands = [_]Slash{
    .{ .name = "new", .hint = "start a new session" },
    .{ .name = "resume", .hint = "switch to session N  (/list shows them)" },
    .{ .name = "list", .hint = "list saved sessions" },
    .{ .name = "model", .hint = "show or switch the model" },
    .{ .name = "cost", .hint = "tokens used, context estimate" },
    .{ .name = "btw", .hint = "note to the model mid-turn, without stopping it" },
    .{ .name = "stop", .hint = "interrupt the running turn (same as esc)" },
    .{ .name = "skills", .hint = "list skills  ·  /skill <name> toggles one" },
    .{ .name = "skill", .hint = "toggle a skill on/off  (/skills lists them)" },
    .{ .name = "conventions", .hint = "the AGENTS.md files that apply here" },
    .{ .name = "help", .hint = "commands and keys" },
    .{ .name = "quit", .hint = "leave" },
};

/// A single-line menu over `slash_commands`: the typed text (without
/// the `/`) filters by prefix, ↑/↓ move the highlight, tab completes
/// the highlighted name, enter picks it. Pure state, no I/O, so the
/// behaviour is unit-tested without a pty.
pub const Picker = struct {
    /// Entries still matching, as indices into `slash_commands`.
    matches: std.ArrayList(usize) = .empty,
    /// Index into `matches`, not into `slash_commands`.
    sel: usize = 0,
    open: bool = false,
    /// The user closed the menu (esc, or ↓ off the end) while the text
    /// still names a prefix: stay closed until the text changes.
    dismissed: bool = false,
    /// The query `filter` last saw; a different one clears `dismissed`.
    query: [32]u8 = undefined,
    query_len: usize = 0,

    pub fn deinit(self: *Picker, alloc: std.mem.Allocator) void {
        self.matches.deinit(alloc);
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
        for (slash_commands, 0..) |c, i| {
            if (std.ascii.startsWithIgnoreCase(c.name, query)) try self.matches.append(alloc, i);
        }
        self.sel = 0;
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
        return slash_commands[self.matches.items[self.sel]];
    }

    /// Index into `slash_commands` of the highlighted entry, if any.
    pub fn selectedIndex(self: *const Picker) ?usize {
        if (!self.open or self.matches.items.len == 0) return null;
        return self.matches.items[self.sel];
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

// ---- info bar --------------------------------------------------------------

/// A compact count: 1234 → `1.2k`, 12000 → `12k`, 123456 → `123k`,
/// 128000 → `128k`. Below 1000 the number is shown as it is.
pub fn shortCount(out: []u8, n: usize) []const u8 {
    if (n < 1000) return std.fmt.bufPrint(out, "{d}", .{n}) catch out[0..0];
    // One decimal below 10k (3840 → 3.8k), plain thousands above.
    const tenths = (n + 50) / 100;
    if (tenths < 100) return std.fmt.bufPrint(out, "{d}.{d}k", .{ tenths / 10, tenths % 10 }) catch out[0..0];
    const k = (n + 500) / 1000;
    return std.fmt.bufPrint(out, "{d}k", .{k}) catch out[0..0];
}

const bar_cells = [_][]const u8{ "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█" };

/// The context-usage segment of the info bar: a 10-cell gauge plus
/// `used/window` and the percentage. At 128k the bar turns yellow (the
/// window is the budget: the last-resort trim is close) and at 90% red.
/// Colour codes are passed in so the caller decides (NO_COLOR → "").
pub const BarColors = struct { dim: []const u8 = "", warn: []const u8 = "", hot: []const u8 = "", reset: []const u8 = "" };

pub fn contextBar(w: *std.Io.Writer, used: usize, window: usize, c: BarColors) !void {
    const pct: usize = if (window == 0) 0 else @min(100, used * 100 / window);
    const fill_f: f64 = if (window == 0) 0 else @min(1.0, @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(window)));
    const cells = fill_f * 10.0;
    const full: usize = @intFromFloat(cells);
    // The cell after the full ones is a partial block when there is a
    // remainder, the empty `▏` when the bar is empty, else blank.
    const partial: usize = if (cells == 0) 0 else if (full == 10 or cells == @floor(cells)) 255 else @intFromFloat((cells - @floor(cells)) * 7.99);
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    const color = if (pct >= 90) c.hot else if (pct >= 75) c.warn else c.dim;
    try w.print("{s}ctx ", .{color});
    for (0..10) |i| {
        if (i < full) {
            try w.writeAll(bar_cells[7]);
        } else if (i == full and partial != 255) {
            try w.writeAll(bar_cells[partial]);
        } else try w.writeAll(" ");
    }
    try w.print(" {s}/{s} {d}%{s}", .{ shortCount(&a, used), shortCount(&b, window), pct, c.reset });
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
    /// The model's context window, for trimming.
    context_tokens: usize = agent.default_context_tokens,
    /// Threshold compaction on = true (ZIGHARNESS_COMPACT); default is
    /// last-resort-only trimming.
    trim_mode: agent.TrimMode = .last_resort,
    /// Parsed ZIGHARNESS_MCP server configs; connected inside `run`.
    mcp_cfgs: []mcp.ServerConfig = &.{},
    /// Thread-safe backing for the `!command` job's own arena (the
    /// process GPA). Never used for UI state.
    gpa: std.mem.Allocator = std.heap.smp_allocator,
};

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
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn main(w: *Worker) void {
        agent.runTurn(w.turn) catch {};
        w.done.store(true, .release);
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
    transcript: []model.Message = &.{},
    cwd: []const u8 = "",
    turns: i64 = 0,
    busy: bool = false,
    /// Assistant text is flowing; the live line stays out of its way.
    streaming: bool = false,
    /// Live rows currently on screen (0 = none): the status line while
    /// busy, the prompt line — kept visible while busy so type-ahead
    /// and /btw can be seen — and the info bar at the bottom; idle it
    /// is the prompt plus the info bar. Order top to bottom: status,
    /// prompt, bar; the cursor rests on the prompt row.
    live: usize = 0,
    status: []const u8 = "thinking…",
    printed: Printed = .nothing,
    /// The status row as last drawn; a tick that changes neither the
    /// spinner frame nor the elapsed second rewrites nothing.
    frame: usize = 0,
    drawn_frame: usize = 0,
    drawn_sec: i64 = -1,
    /// The terminal column (1-based) the prompt row was last drawn to:
    /// where the cursor belongs when it is put back after the status row
    /// above it is rewritten. 3 is the position after `❯ `.
    cursor_col: usize = 3,
    /// Menu rows on screen below the bar (0 = the menu is closed).
    menu_rows: usize = 0,
    /// The highlighted entry as last drawn (an index into
    /// `slash_commands`); a move that lands on it rewrites nothing.
    drawn_sel: usize = 0,
    /// The slash menu; its rows print under the info bar while open.
    picker: Picker = .{},
    /// When the running activity (turn, shell job) started: the
    /// spinner's elapsed seconds.
    started_ms: i64 = 0,
    input: term.Input = .{},
    decoder: term.KeyDecoder = .{},
    /// Nested AGENTS.md files activated by tool calls (see Turn).
    active: std.ArrayList([]const u8) = .empty,
    /// Token accounting for /cost and the context window.
    budget: agent.ContextBudget = .{},
    /// MCP connections, owned by run() and outliving every turn.
    servers: agent.McpServers = .{},
    show_reasoning: bool = false,
    /// Reasoning text was printed on the current line; the answer needs a newline first.
    reasoning_shown: bool = false,
    /// Markdown renderer for the assistant message in flight; a line is
    /// held until complete so a heading is styled before it prints.
    md: markdown.Stream,
    /// Notes queued for the running turn (/btw); handed to each Turn.
    steer: agent.SteerQueue = .{},
    quit: bool = false,
    dirty: bool = false,

    fn now(self: *Ui) i64 {
        _ = self;
        return @intCast(zom.wallClockMillis());
    }

    fn paint(self: *Ui, code: []const u8) []const u8 {
        return if (self.colors) code else "";
    }

    /// The width to wrap at; null when no terminal shows the output.
    fn cardWidth(self: *Ui) ?usize {
        return if (self.tty_out) term.terminalWidth() orelse 80 else null;
    }

    // ---- output

    /// Erase the whole live block. The cursor rests on the prompt row
    /// (row `prompt_row` of the block, counting from the top); step down
    /// to the last row, then erase upward so the rows above go too.
    ///
    /// The steps down are newlines, not `CUD`: on the terminal's last row
    /// `CUD` is a no-op (the cursor does not move and nothing scrolls),
    /// so when the prompt row happened to be the bottom row the erase
    /// landed on the prompt row itself, the bar below was never cleared,
    /// and the next draw wrote the block one row off — over the reply's
    /// last line. A newline descends exactly one row whether it scrolls
    /// or not, and the rows climbed back with `CUU` match it.
    fn clearLive(self: *Ui) !void {
        if (self.live == 0) return;
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        var below = self.live - 1 - self.promptRow();
        while (below > 0) : (below -= 1) try aw.writer.writeAll("\n");
        try aw.writer.writeAll(term.ansi.clear_line);
        var n = self.live - 1;
        while (n > 0) : (n -= 1) {
            try aw.writer.writeAll("\x1b[1A" ++ term.ansi.clear_line);
        }
        try term.writeOut(self.io, aw.written());
        self.live = 0;
        self.menu_rows = 0;
    }

    /// Something is running: a turn, a `!command` job, or both. The
    /// status row, the spinner and the in-place prompt edits follow
    /// this; `busy` alone stays "a turn runs" (the type-ahead rules,
    /// the exit defer and `/new` & co. key off it).
    fn running(self: *const Ui) bool {
        return self.busy or self.shell_running;
    }

    /// Index of the prompt row within the live block: under the status
    /// row while something runs, the top row when idle.
    fn promptRow(self: *const Ui) usize {
        return @intFromBool(self.running());
    }

    /// A turn that ends without `text_end` (interrupted, failed): print
    /// whatever the renderer is holding and reset it, so the next message
    /// neither inherits a partial line nor opens inside a stale fence.
    fn releaseHeld(self: *Ui) !void {
        const out = try self.md.finish();
        defer self.ui_alloc.free(out);
        if (out.len > 0) {
            try self.begin(.reply);
            try term.writeOut(self.io, out);
        }
        self.streaming = false;
        self.reasoning_shown = false;
    }

    /// Before printing: the live block out of the way, and a blank line
    /// where one is due.
    fn begin(self: *Ui, what: Printed) !void {
        try self.clearLive();
        const more = self.printed == what and what != .prompt and what != .card;
        if (self.printed != .nothing and !more) try term.writeOut(self.io, "\n");
        self.printed = what;
    }

    /// A fixed line that scrolls into the transcript.
    fn line(self: *Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.begin(.note);
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        try aw.writer.print(fmt, args);
        try term.writeOut(self.io, aw.written());
    }

    /// The busy block: a status row with the prompt row beneath it (the
    /// chevron stays so the user can see what they type while the model
    /// works), and the info bar under that. Invariant: with the block on
    /// screen the cursor rests on the prompt row, at the input column,
    /// so the three rows can be rewritten independently — the spinner
    /// tick never touches the prompt row or the bar, a keystroke never
    /// touches the status row or the bar, and a bar refresh touches
    /// neither. (A whole-block repaint on every tick was the flicker
    /// that made typing feel janky.) A full repaint happens only when
    /// the block itself moves: a submit, a tool call, text arriving, the
    /// turn ending.
    fn drawStatus(self: *Ui) !void {
        try self.drawBlock();
    }

    /// The spinner tick: rewrite the status row alone, and only when its
    /// content would change (a new frame, or the seconds counter moved).
    /// The block below it (prompt row, bar) is left alone; the cursor
    /// comes back to the input.
    fn tickStatus(self: *Ui) !void {
        if (!self.tty_out or !self.running() or self.live < 2) return;
        const sec = @divTrunc(self.now() - self.started_ms, 1000);
        const frame = self.frame % spinner.len;
        if (frame == self.drawn_frame and sec == self.drawn_sec) return;
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        const w = &aw.writer;
        // Up to the status row, rewrite it, back down to the prompt row
        // (the newline lands at column 1, on the chevron), and put the
        // cursor back where the user is typing.
        try w.writeAll("\x1b[1A");
        try self.writeStatus(w, frame, sec);
        try self.parkCursor(w);
        try term.writeOut(self.io, aw.written());
    }

    /// The status row. One row, however much an API had to say: the rest
    /// of the block is found by counting rows.
    fn writeStatus(self: *Ui, w: *std.Io.Writer, frame: usize, sec: i64) !void {
        var tail_buf: [32]u8 = undefined;
        const tail = std.fmt.bufPrint(&tail_buf, " ({d}s)", .{sec}) catch "";
        const text = try std.fmt.allocPrint(self.ui_alloc, "{f}", .{term.visible(self.status)});
        defer self.ui_alloc.free(text);
        // The spinner, a space, and the last column left free.
        const room = (term.terminalWidth() orelse 80) -| (3 + tail.len);
        const fits = term.cutColumns(text, room).len == text.len;
        try w.print("{s}{s}{s} {s}{s}{s}{s}\n", .{
            term.ansi.clear_line,
            self.paint(term.ansi.dim),
            spinner[frame],
            if (fits) text else term.cutColumns(text, room -| 1),
            if (fits) "" else "…",
            tail,
            self.paint(term.ansi.reset),
        });
        self.drawn_frame = frame;
        self.drawn_sec = sec;
    }

    /// Rewrite the prompt row alone, where the cursor already rests:
    /// a keystroke while something runs. The bar below is untouched.
    fn drawPromptInPlace(self: *Ui) !void {
        if (!self.tty_out or !self.running() or self.live < 2) return;
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        try self.writePrompt(&aw.writer);
        try term.writeOut(self.io, aw.written());
    }

    /// The idle block: the prompt row and the bar (plus the menu when
    /// open). The busy block is `drawStatus`.
    fn drawPrompt(self: *Ui) !void {
        if (self.live > 0) try self.clearLive();
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        try self.writePrompt(&aw.writer);
        self.live = 1;
        try self.writeBar(&aw.writer);
        if (self.picker.open) try self.writePicker(&aw.writer);
        try term.writeOut(self.io, aw.written());
    }

    /// The `❯` row with the input and cursor; no trailing newline. The
    /// cursor is left at the input position, and that column is
    /// remembered in `cursor_col` so `parkCursor` can put it back after
    /// a row above is rewritten.
    fn writePrompt(self: *Ui, w: *std.Io.Writer) !void {
        try w.print("{s}{s}❯ {s}", .{ term.ansi.clear_line, self.paint(user_color), self.paint(term.ansi.reset) });
        const width = term.terminalWidth() orelse 80;
        const avail = if (width > 3) width - 3 else 1;
        const buf = self.input.buf.items;
        const cur_col = term.columnsBefore(buf, self.input.cursor);
        const start = if (cur_col >= avail) cur_col - avail + 1 else 0;
        _ = try term.writeWindowed(w, buf, start, avail);
        self.cursor_col = 3 + cur_col - start;
        try self.parkCursor(w);
    }

    /// The info bar text, right-aligned in the terminal: context usage
    /// now (the `/cost` estimate), dim, ending in a newline.
    fn barText(self: *Ui, out: *std.ArrayList(u8)) !void {
        out.clearRetainingCapacity();
        var bw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer bw.deinit();
        const est = self.budget.estimate(self.transcript);
        try contextBar(&bw.writer, est, self.budget.context_tokens, .{
            .dim = self.paint(term.ansi.dim),
            .warn = self.paint(term.ansi.yellow),
            .hot = self.paint(term.ansi.red),
            .reset = self.paint(term.ansi.reset),
        });
        const width = term.terminalWidth() orelse 80;
        const text = bw.written();
        // Columns, not bytes: the gauge cells and colour codes do not
        // count. Everything printable here is one column wide.
        var cols: usize = 0;
        var visible = false;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == 0x1b) {
                while (i < text.len and text[i] != 'm') : (i += 1) {}
                if (i < text.len) i += 1;
                continue;
            }
            if (text[i] == ' ' and !visible) {
                i += 1;
                continue;
            }
            visible = true;
            // One column per code point (block elements are narrow).
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            cols += 1;
            i += len;
        }
        var pad = if (cols < width) width - cols else 0;
        if (pad > 0) pad -= 1; // a one-column margin from the right edge
        try out.appendNTimes(self.ui_alloc, ' ', pad);
        try out.appendSlice(self.ui_alloc, text);
        try out.append(self.ui_alloc, '\n');
    }

    /// Write the bar row (a full line ending in newline), then return
    /// the cursor to the prompt row's input column: the bar sits below
    /// the prompt, and the cursor must rest on the prompt.
    ///
    /// The cursor arrives on the prompt row, at the input column
    /// (`parkCursor` is column-absolute and keeps the row). Step down
    /// BEFORE clearing: `clear_line` on arrival erased the prompt row
    /// itself, so the bar was painted over the chevron and the typed
    /// text, and nothing the user typed was ever visible. The bar's own
    /// newline then leaves the cursor one row under the block, so the
    /// way back to the prompt row is two rows up.
    ///
    /// The step down is a newline, not `CUD`: when the prompt row is the
    /// terminal's last row, `CUD` stays put (nothing scrolls), the bar
    /// was erased over the prompt, its newline scrolled the screen, and
    /// from then on every keystroke and tick landed one row off — the
    /// prompt wrote over the reply's last line. A newline below the
    /// block scrolls first and lands on a real row; the bar is then on
    /// the new last row and the cursor, two up, is on the prompt.
    fn writeBar(self: *Ui, w: *std.Io.Writer) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.ui_alloc);
        try self.barText(&text);
        try w.writeAll("\n");
        try w.writeAll(term.ansi.clear_line);
        try w.writeAll(text.items);
        self.live += 1;
        try w.writeAll("\x1b[1A\x1b[1A");
        try self.parkCursor(w);
    }

    /// Put the cursor back at the input position on the row it is on.
    /// After a status-row rewrite (the spinner tick) the cursor is at
    /// column 1 of the prompt row — on the chevron — and it used to stay
    /// there until the next keystroke: the cursor "returned to the
    /// starting chevron" while the model worked.
    fn parkCursor(self: *Ui, w: *std.Io.Writer) !void {
        var cbuf: [16]u8 = undefined;
        try w.writeAll(term.ansi.column(self.cursor_col, &cbuf));
    }

    /// The slash menu, one row per match, the highlighted one bright
    /// and marked. Rows are appended to the live block under the bar;
    /// `live` is advanced here and the cursor is put back on the prompt
    /// row.
    ///
    /// The cursor arrives on the prompt row; the rows start one below
    /// the bar, so step down two before the first `clear_line`. Each
    /// row ends in a newline, so the last leaves the cursor on the row
    /// under the block: `menu_rows + 2` rows below the prompt row.
    ///
    /// The steps down are newlines for the same reason as in `writeBar`
    /// (`CUD` is a no-op on the terminal's last row); the bar row they
    /// pass over is rewritten by the block redraw that got here, and
    /// the rows climbed back match the steps taken.
    fn writePicker(self: *Ui, w: *std.Io.Writer) !void {
        const width = term.terminalWidth() orelse 80;
        try w.writeAll("\n\n"); // prompt row → bar → first menu row
        for (self.picker.matches.items, 0..) |idx, i| {
            const c = slash_commands[idx];
            const on = i == self.picker.sel;
            // `  ● resume     switch to session N` — the names line up
            // in one column; the hint is cut (with `…`) if the row
            // would run past the terminal, on a code point boundary.
            const lead = 2 + 2 + name_col + 2;
            const cut = term.cutColumns(c.hint, if (width > lead + 1) width - lead - 1 else 0);
            try w.writeAll(term.ansi.clear_line);
            try w.print("  {s}{s}{s}{s}{s}{s}{s}  {s}{s}\n", .{
                self.paint(term.ansi.dim),
                if (on) "● " else "  ",
                if (on) self.paint(term.ansi.bold) else self.paint(term.ansi.dim),
                c.name,
                if (on) self.paint(term.ansi.reset) else "",
                self.paint(term.ansi.dim),
                spaces[0 .. name_col - c.name.len],
                cut,
                if (cut.len < c.hint.len) "…" else "",
            });
            try w.writeAll(self.paint(term.ansi.reset));
        }
        self.menu_rows = self.picker.matches.items.len;
        self.drawn_sel = self.picker.selectedIndex() orelse 0;
        self.live += self.menu_rows;
        var k: usize = 0;
        while (k < self.menu_rows + 2) : (k += 1) try w.writeAll("\x1b[1A");
        try self.parkCursor(w);
    }

    /// The whole live block, from the top: status row (busy only),
    /// prompt row, bar, menu. Used when the block's shape changes (the
    /// menu opens, closes, gains or loses rows; a submit; text arriving).
    fn drawBlock(self: *Ui) !void {
        if (!self.tty_out) return;
        if (self.live > 0) try self.clearLive();
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        const w = &aw.writer;
        self.menu_rows = 0;
        if (self.running()) {
            try self.writeStatus(w, self.frame % spinner.len, @divTrunc(self.now() - self.started_ms, 1000));
            self.live = 1;
        }
        try self.writePrompt(w);
        self.live += 1;
        try self.writeBar(w);
        if (self.picker.open) try self.writePicker(w);
        try term.writeOut(self.io, aw.written());
    }

    /// Rewrite only the menu rows: the selection moved and the rows are
    /// the same. The cursor is on the prompt row; `writePicker` steps
    /// down to the first menu row (two down: the bar, then the menu),
    /// rewrites the rows from there and brings the cursor back up.
    fn drawPickerInPlace(self: *Ui) !void {
        if (!self.tty_out or !self.picker.open or self.menu_rows == 0) return;
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        self.live -= self.menu_rows;
        try self.writePicker(&aw.writer);
        try term.writeOut(self.io, aw.written());
    }

    /// Bring the menu in line with the input after a key: open on `/`,
    /// filter on `/prefix`, close otherwise. A `/command` that ↑ brought
    /// back opens none, or the menu would take the next ↑ and history
    /// would end there. Returns true when the
    /// screen was already updated — the text is unchanged (↑/↓), so the
    /// rows are too, and only the highlight is rewritten in place
    /// (compared with `drawn_sel`, the highlight as last painted) — and
    /// no block redraw is needed; any other change (open, close, more
    /// or fewer rows) marks the block dirty for the loop's repaint.
    fn syncPicker(self: *Ui) !bool {
        const text = self.input.buf.items;
        const want = text.len > 0 and text[0] == '/' and std.mem.indexOfScalar(u8, text, ' ') == null and !self.input.recalled();
        const q = if (want) text[1..] else "";
        const was_open = self.picker.open;
        // Same text as last time (↑/↓): the rows cannot have changed.
        const same_query = was_open and std.mem.eql(u8, q, self.picker.query[0..self.picker.query_len]);
        if (want) try self.picker.filter(self.ui_alloc, q) else self.picker.close();
        if (!self.picker.open) {
            if (was_open) self.dirty = true;
            return false;
        }
        if (same_query) {
            const now_sel = self.picker.selectedIndex() orelse 0;
            if (now_sel != self.drawn_sel) try self.drawPickerInPlace();
            return true;
        }
        self.dirty = true;
        return false;
    }

    /// Accept the highlighted entry: the name is completed into the
    /// buffer. For a command that takes an argument a space follows and
    /// editing goes on; for one that does not, tab stops there and
    /// enter returns false so the caller submits the completed line
    /// (`/li` + enter runs `/list`, not an unknown `/li`). Tab never
    /// runs anything.
    fn acceptPicker(self: *Ui, tab: bool) !bool {
        const c = self.picker.selected() orelse return false;
        const takes_arg = std.mem.eql(u8, c.name, "resume") or std.mem.eql(u8, c.name, "model") or
            std.mem.eql(u8, c.name, "skill") or std.mem.eql(u8, c.name, "btw");
        const text = self.input.buf.items;
        if (std.mem.indexOfScalar(u8, text, ' ') != null) return false; // already has an argument
        self.input.clear();
        try self.input.insert(self.ui_alloc, "/");
        try self.input.insert(self.ui_alloc, c.name);
        if (takes_arg) try self.input.insert(self.ui_alloc, " ");
        self.picker.close();
        self.dirty = true;
        return tab or takes_arg; // else the caller submits the completed line
    }

    // ---- events from the agent thread

    fn render(self: *Ui, ev: agent.Event) !void {
        switch (ev) {
            .prompt => {}, // echoed on submit
            .text => |t| {
                try self.clearLive();
                if (self.reasoning_shown) {
                    try term.writeOut(self.io, "\n");
                    self.reasoning_shown = false;
                }
                self.streaming = true;
                // Rendered line by line; an empty result means the
                // delta ended inside a line, which is held until more
                // arrives or the message ends.
                const out = try self.md.feed(t);
                defer self.ui_alloc.free(out);
                // A delta that ended inside a line renders nothing (it
                // is held). The block was cleared above, so it goes back
                // up as it was: left down, the prompt and the bar were
                // missing (a bare blank row where they were) until the
                // next event, and that draw landed one row too low.
                if (out.len > 0) {
                    try self.begin(.reply);
                    try term.writeOut(self.io, out);
                }
                if (self.tty_out) try self.drawStatus();
            },
            .text_end => {
                // Every rendered line ends in its own newline; release
                // the held partial line rather than adding a blank one.
                // The block goes first: the cursor is parked on the
                // prompt row, so a released line (the real model ends
                // its content without a newline) was written over the
                // prompt, and the clear that followed erased three rows
                // from one row too low — the status row stayed on
                // screen as a stale `thinking (Ns)` above the reply, the
                // reply's last line sat under it, and the next prompt
                // was drawn a row off (a one-line reply vanished).
                try self.clearLive();
                const out = try self.md.finish();
                defer self.ui_alloc.free(out);
                if (out.len > 0) {
                    try self.begin(.reply);
                    try term.writeOut(self.io, out);
                } else if (self.reasoning_shown) {
                    try term.writeOut(self.io, "\n");
                }
                self.streaming = false;
                self.reasoning_shown = false;
            },
            .reasoning => |t| {
                if (!self.show_reasoning) return;
                self.streaming = true;
                self.reasoning_shown = true;
                try self.line("{s}{f}{s}", .{ self.paint(term.ansi.dim), term.visible(t), self.paint(term.ansi.reset) });
            },
            .usage => {}, // /cost reports
            .trimmed => |x| {
                try self.clearLive();
                self.streaming = false;
                try self.line("{s}[context] omitted {d} earlier turn(s) to fit (~{d} tokens){s}\n", .{ self.paint(term.ansi.dim), x.omitted, x.est_tokens, self.paint(term.ansi.reset) });
            },
            .tool_start => |e| {
                self.streaming = false;
                var scratch = std.heap.ArenaAllocator.init(self.gpa);
                defer scratch.deinit();
                const text = try card.call(scratch.allocator(), self.md.style, self.cardWidth(), .running, e.name, e.shown);
                try self.begin(.card);
                try term.writeOut(self.io, text);
                // The turn goes on after the call, so the block comes back
                // under it. Left down, the screen sat frozen on the tool's
                // output while the model worked, and that reads as a hang.
                if (self.running() and self.tty_out and self.menu_rows == 0) try self.drawStatus();
            },
            .tool_end => |e| {
                var scratch = std.heap.ArenaAllocator.init(self.gpa);
                defer scratch.deinit();
                const a = scratch.allocator();
                // Something else was printed since (a `!command`, say): say
                // again whose result this is.
                if (self.printed != .card) {
                    try self.begin(.card);
                    try term.writeOut(self.io, try card.call(a, self.md.style, self.cardWidth(), if (e.failed) .failed else .ok, e.name, e.shown));
                } else try self.clearLive();
                try term.writeOut(self.io, try card.result(a, self.md.style, self.cardWidth(), e));
                if (self.running() and self.tty_out and self.menu_rows == 0) try self.drawStatus();
            },
            .status => |s| {
                self.status = s;
                // The status row alone, while the block is on screen; the
                // text changed, so the tick's "nothing new" check must
                // not swallow it.
                self.drawn_sec = -1;
                // With the menu open the status row is still row 0, so
                // the tick's rewrite is safe there too (the old `== 2`
                // held a status change back until the menu closed).
                if (self.live >= 2) {
                    try self.tickStatus();
                } else if (self.running() and self.tty_out and self.menu_rows == 0) {
                    // The block is off-screen (an event printed since the
                    // last draw, or the tick never started): a status row
                    // is the signal that the model is working — without
                    // this the "thinking…" before a call or a retry lands
                    // nowhere and the turn looks dead.
                    try self.drawStatus();
                }
            },
            .persisted => |p| self.turns = p.turns,
            .interrupted => {
                try self.clearLive();
                try self.releaseHeld();
                try self.line("{s}⨯ interrupted{s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
            },
            .steered => {
                try self.clearLive();
                self.streaming = false;
                try self.line("{s}↳ note delivered{s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
            },
            .failed => |name| {
                try self.clearLive();
                try self.releaseHeld();
                try self.line("{s}error: {f} — session {d} is resumable{s}\n", .{ self.paint(term.ansi.red), term.visible(name), self.session_serial, self.paint(term.ansi.reset) });
            },
            .conventions => |paths| {
                try self.begin(.note);
                var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
                defer aw.deinit();
                try aw.writer.print("{s}conventions: +", .{self.paint(term.ansi.dim)});
                for (paths, 0..) |p, i| try aw.writer.print("{s}{f}", .{ if (i > 0) ", " else "", term.visible(p) });
                try aw.writer.print("{s}\n", .{self.paint(term.ansi.reset)});
                try term.writeOut(self.io, aw.written());
            },
            .shell_end => |e| {
                // The job's output, verbatim and dim, stdout then stderr,
                // then the status line when the exit was not clean. The
                // event owns its arena: one free site, here.
                defer e.arena.deinit();
                if (self.streaming) try self.releaseHeld();
                try self.begin(.shell);
                const dim = self.paint(term.ansi.dim);
                const reset = self.paint(term.ansi.reset);
                var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
                defer aw.deinit();
                const w = &aw.writer;
                for ([2][]const u8{ e.stdout, e.stderr }) |stream| {
                    if (stream.len == 0) continue;
                    try w.writeAll(dim);
                    try w.writeAll(stream);
                    if (stream[stream.len - 1] != '\n') try w.writeByte('\n');
                    try w.writeAll(reset);
                }
                if (e.exit_line.len > 0) {
                    try w.writeAll(dim);
                    try w.writeAll(e.exit_line);
                    try w.writeAll(reset);
                }
                try term.writeOut(self.io, aw.written());
                // The loop repaints the block (status row if a turn
                // still runs, else the prompt).
                self.dirty = true;
            },
        }
    }

    /// Drain the event queue; once the worker is done, join it.
    fn pump(self: *Ui, scratch: *std.ArrayList(agent.Event)) !void {
        self.shared.mutex.lock();
        std.mem.swap(std.ArrayList(agent.Event), scratch, &self.shared.queue);
        self.shared.mutex.unlock();
        for (scratch.items) |ev| try self.render(ev);
        scratch.deinit(self.session_alloc);
        scratch.* = .empty;
        // Erase the block BEFORE the flag that describes it flips: the
        // busy block has the status row on top and the prompt under it,
        // so with `busy` already false `promptRow` said the prompt was
        // the top row, the erase climbed from the wrong row — over the
        // reply's last line — and stopped one short, leaving the stale
        // `⠴ thinking… (2s)` on screen above the new prompt.
        if (self.busy and self.worker_state.done.load(.acquire)) {
            self.worker.?.join();
            self.worker = null;
            self.streaming = false;
            try self.clearLive();
            self.busy = false;
            self.dirty = true;
        }
        // The shell job has its own flag: its `done` must not read as
        // the turn's. The event before it already printed the output.
        // Clear before the flag flips, as above: with the job gone and
        // no turn running, the block still has its `bash` status row on
        // top while `promptRow` would already say the prompt is.
        if (self.shell_running and self.shell_state.done.load(.acquire)) {
            self.shell_thread.?.join();
            self.shell_thread = null;
            try self.clearLive();
            self.shell_running = false;
            // The interrupt flag it shared with the turn is now stale;
            // the next submit/shell() clears it (a running turn keeps
            // it: that turn is being interrupted).
            self.dirty = true;
        }
    }

    // ---- input

    fn insertChar(self: *Ui, c: u21) !void {
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &b) catch return;
        try self.input.insert(self.ui_alloc, b[0..n]);
    }

    fn interrupt(self: *Ui) !void {
        self.shared.interrupt.store(true, .release);
        self.status = "interrupting…";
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
        try self.clearLive();
        if (is_slash) {
            // Sliced from the taken line: the buffer's storage moved
            // in `take`, so a slice taken before it dangles (seen live
            // as `/quit` arriving as freed 0xAA bytes and matching no
            // command, so the UI never quit).
            const trimmed = std.mem.trim(u8, owned, " ");
            try self.slash(trimmed);
            if (self.running()) try self.drawStatus();
            self.dirty = true;
            return true;
        }
        if (owned.len == 1) {
            try self.complain("usage: !<command>  — runs it in bash here; the output prints and is not sent to the model");
            return true;
        }
        // The text after `!` goes to bash verbatim (no history
        // expansion: bash -c does not expand `!`).
        try self.shell(owned[1..]);
        try self.drawStatus();
        self.dirty = true;
        return true;
    }

    fn toggleReasoning(self: *Ui) !void {
        self.show_reasoning = !self.show_reasoning;
        try self.line("{s}reasoning {s}{s}\n", .{ self.paint(term.ansi.dim), if (self.show_reasoning) "shown" else "hidden", self.paint(term.ansi.reset) });
    }

    fn cost(self: *Ui) !void {
        const b = &self.budget;
        const est = b.estimate(self.transcript);
        try self.line("{s}calls {d} · prompt {d} · completion {d} · total {d} tokens{s}\n", .{ self.paint(term.ansi.dim), b.calls, b.totals.prompt_tokens, b.totals.completion_tokens, b.totals.total_tokens, self.paint(term.ansi.reset) });
        try self.line("{s}context ≈ {d} of {d} tokens · {d} turns omitted{s}\n", .{ self.paint(term.ansi.dim), est, b.context_tokens, b.omitted, self.paint(term.ansi.reset) });
    }

    fn onKey(self: *Ui, k: Key) !void {
        const alloc = self.ui_alloc;
        // While something runs: esc interrupts it (both, if both run —
        // there is one flag), a slash command or a `!command` runs at
        // once, and anything else is type-ahead.
        if (self.running()) {
            switch (k) {
                .esc => if (self.picker.open) self.picker.dismiss() else try self.interrupt(),
                .ctrl => |c| {
                    if (c == 'c') try self.interrupt();
                    if (c == 'r') try self.toggleReasoning();
                },
                .enter => {
                    // A slash command or a `!command` runs now (/btw,
                    // /stop, /help, !ls…); any other text is type-ahead
                    // for the next prompt and Enter on it does nothing
                    // until the activity ends. With the menu open, enter
                    // takes the highlighted entry (an argument-taking
                    // command is completed in place).
                    if (self.picker.open and std.mem.indexOfScalar(u8, self.input.buf.items, ' ') == null) {
                        if (try self.acceptPicker(false)) return;
                    }
                    if (try self.runNow(true)) return;
                    self.dirty = true;
                },
                // Editing keys apply to the type-ahead buffer; the menu
                // works the same as when idle.
                .backspace => self.input.backspace(),
                .delete => self.input.delete(),
                .left => self.input.left(),
                .right => self.input.right(),
                .home => self.input.cursor = 0,
                .end => self.input.cursor = self.input.buf.items.len,
                .up => if (self.picker.open) self.picker.up() else if (self.input.buf.items.len > 0 and self.input.buf.items[0] == '/') {
                    self.picker.dismissed = false;
                },
                .down => if (self.picker.open) {
                    if (self.picker.sel + 1 == self.picker.matches.items.len and self.input.buf.items.len <= 1) self.picker.dismiss() else self.picker.down();
                },
                .tab => if (self.picker.open) {
                    _ = try self.acceptPicker(true);
                    return;
                },
                .char => |c| try self.insertChar(c), // type-ahead for the next prompt
                .paste => |p| {
                    defer alloc.free(p);
                    try self.input.insert(alloc, p);
                },
                else => {},
            }
            if (!(try self.syncPicker())) self.dirty = true;
            return;
        }
        switch (k) {
            .char => |c| try self.insertChar(c),
            .paste => |p| {
                defer alloc.free(p);
                try self.input.insert(alloc, p);
            },
            .enter => {
                // With the menu open, enter takes the highlighted entry:
                // a command that needs an argument is completed in place
                // (resume, model, skill, btw), anything else runs now.
                if (self.picker.open and std.mem.indexOfScalar(u8, self.input.buf.items, ' ') == null) {
                    if (try self.acceptPicker(false)) {
                        self.dirty = true;
                        return;
                    }
                }
                // A `!command` runs at once; a `/` line and the rest go
                // to submit (idle `/btw` is a prompt — see slash).
                if (try self.runNow(false)) return;
                const text = try self.input.take(alloc);
                defer alloc.free(text);
                self.picker.close();
                try self.clearLive();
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
                if (self.picker.open) self.picker.dismiss() else self.input.clear();
            },
            .ctrl => |c| switch (c) {
                'a' => self.input.cursor = 0,
                'e' => self.input.cursor = self.input.buf.items.len,
                'u' => self.input.clear(),
                'k' => self.input.killToEnd(),
                'w' => self.input.killWordBefore(),
                'j' => try self.input.insert(alloc, "\n"),
                'd' => if (self.input.buf.items.len == 0) {
                    self.quit = true;
                } else {
                    self.input.delete();
                },
                // The first one only drops what is typed: quitting with
                // a prompt half written would lose it.
                'c' => if (self.input.buf.items.len > 0) {
                    self.input.clear();
                } else {
                    try self.line("^C\n", .{});
                    self.quit = true;
                },
                'l' => try term.writeOut(self.io, "\x1b[2J\x1b[H"),
                'r' => try self.toggleReasoning(),
                else => {},
            },
            .pgup, .pgdn, .unknown => {},
        }
        if (!(try self.syncPicker())) self.dirty = true;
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
        // A block of its own, in its own colour: bold cyan, chevron,
        // continuation lines aligned beneath the text. A heading is
        // magenta with a `▌` — the two can no longer be confused.
        try self.begin(.prompt);
        const block = try markdown.userBlock(self.ui_alloc, self.md.style, text);
        defer self.ui_alloc.free(block);
        try term.writeOut(self.io, block);
        const prompt = try self.session_alloc.dupe(u8, text);
        // The flag is shared with a running `!command` job: a submit
        // while one runs must not un-interrupt what esc just stopped.
        if (!self.shell_running) self.shared.interrupt.store(false, .release);
        self.worker_state = .{ .turn = .{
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
            .tools_ctx = .{ .alloc = self.session_alloc, .io = self.io, .cwd = self.cwd },
            .interrupt = &self.shared.interrupt,
            .steer = &self.steer,
            .sink = .{ .ctx = &self.shared, .emit = Shared.emit },
        } };
        self.busy = true;
        self.streaming = false;
        self.status = "thinking…";
        self.frame = 0;
        self.started_ms = self.now();
        if (self.tty_out) try self.drawStatus();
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
        if (self.streaming) try self.releaseHeld();
        try self.begin(.prompt);
        const block = try markdown.userBlock(self.ui_alloc, self.md.style, echoed);
        defer self.ui_alloc.free(block);
        try term.writeOut(self.io, block);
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
        // While a turn runs, its status keeps the row; else the job is
        // what the spinner is about.
        if (!self.busy) {
            self.status = "bash";
            self.frame = 0;
            self.started_ms = self.now();
            if (self.tty_out) try self.drawStatus();
        }
    }

    fn newSession(self: *Ui) !void {
        const cwd = try std.process.currentPathAlloc(self.io, self.session_alloc);
        self.session_serial = try self.store.createSession(cwd, self.cfg.model, self.now());
        self.transcript = &.{};
        self.cwd = cwd;
    }

    fn resumeSession(self: *Ui, serial: u64) !bool {
        const loaded = (try self.store.loadTranscript(self.session_alloc, serial)) orelse return false;
        self.session_serial = loaded.serial;
        self.transcript = loaded.messages;
        self.cwd = loaded.cwd;
        if (!self.model_explicit) self.cfg.model = loaded.model;
        return true;
    }

    fn slash(self: *Ui, text: []const u8) !void {
        var it = std.mem.tokenizeScalar(u8, text[1..], ' ');
        const cmd = it.next() orelse "";
        const eql = std.mem.eql;
        if (eql(u8, cmd, "stop")) {
            // Same as esc; a word is easier to find than a key when the
            // screen is moving. Harmless when idle.
            if (self.running()) try self.interrupt() else try self.line("{s}nothing running{s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
        } else if (eql(u8, cmd, "btw")) {
            const note = std.mem.trim(u8, it.rest(), " ");
            if (note.len == 0) return self.complain("usage: /btw <note>  — reaches the model on its next call, without stopping the turn");
            // Nothing to steer: the note is the next prompt, sent now.
            // (It used to be refused with "nothing running", which
            // dropped it on the floor at exactly the moment the user
            // had finished typing it.)
            if (!self.busy) return self.submit(note);
            // Echoed like a prompt so the transcript shows where it landed;
            // the string outlives the input buffer (session arena).
            const owned = try self.session_alloc.dupe(u8, note);
            try self.steer.push(self.session_alloc, owned);
            try self.clearLive();
            try self.line("{s}❯ {s}{s}  {s}(queued for this turn){s}\n", .{ self.paint(user_color), note, self.paint(term.ansi.reset), self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
            if (self.tty_out) try self.drawStatus();
        } else if (eql(u8, cmd, "quit") or eql(u8, cmd, "exit") or eql(u8, cmd, "q")) {
            self.quit = true;
        } else if (eql(u8, cmd, "help")) {
            try self.help();
        } else if (eql(u8, cmd, "new")) {
            if (self.busy) return self.complain("wait for the current turn (esc interrupts)");
            try self.newSession();
            self.active.clearRetainingCapacity();
            self.budget = .{ .context_tokens = self.budget.context_tokens, .trim_mode = self.budget.trim_mode };
            try self.line("{s}session {d} created{s}\n", .{ self.paint(term.ansi.dim), self.session_serial, self.paint(term.ansi.reset) });
            try self.noticeConventions();
        } else if (eql(u8, cmd, "list")) {
            const list = try self.store.listSessions(self.session_alloc);
            for (list) |s| try self.line("{d:>6}  {d:>3} turns  {s}  {s}\n", .{ s.serial, s.turn_count, s.model, s.cwd });
        } else if (eql(u8, cmd, "resume")) {
            if (self.busy) return self.complain("wait for the current turn (esc interrupts)");
            const arg = it.next() orelse return self.complain("usage: /resume N  (see /list)");
            const n = std.fmt.parseInt(u64, arg, 10) catch return self.complain("usage: /resume N  (see /list)");
            if (!(try self.resumeSession(n))) return self.complain("no such session");
            self.active.clearRetainingCapacity();
            self.budget = .{ .context_tokens = self.budget.context_tokens, .trim_mode = self.budget.trim_mode };
            try self.line("{s}resumed session {d} ({d} messages){s}\n", .{ self.paint(term.ansi.dim), self.session_serial, self.transcript.len, self.paint(term.ansi.reset) });
            try self.noticeConventions();
        } else if (eql(u8, cmd, "conventions") or eql(u8, cmd, "agents")) {
            try self.noticeConventions();
        } else if (eql(u8, cmd, "skills")) {
            try self.listSkills();
        } else if (eql(u8, cmd, "skill")) {
            try self.toggleSkill(it.next() orelse return self.complain("usage: /skill <name>  (/skills lists them)"));
        } else if (eql(u8, cmd, "cost")) {
            try self.cost();
        } else if (eql(u8, cmd, "model")) {
            const arg = it.next() orelse return self.line("{s}\n", .{self.cfg.model});
            if (self.busy) return self.complain("wait for the current turn (esc interrupts)");
            if (eql(u8, arg, self.cfg.model)) {
                try self.line("{s}model {s} (unchanged){s}\n", .{ self.paint(term.ansi.dim), arg, self.paint(term.ansi.reset) });
                return;
            }
            // Outlives this call: the agent thread reads cfg.model from
            // the next Turn onward, so it cannot live in the input buffer.
            const name = try self.ui_alloc.dupe(u8, arg);
            self.cfg.model = name;
            try self.store.setSessionModel(self.session_serial, name);
            try self.line("{s}model {s}{s}\n", .{ self.paint(term.ansi.bold), name, self.paint(term.ansi.reset) });
        } else {
            try self.complain("unknown command; /help lists them");
        }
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
        try self.begin(.note);
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        try aw.writer.print("{s}conventions:", .{self.paint(term.ansi.dim)});
        for (conv.names) |n| try aw.writer.print(" {f}", .{term.visible(n)});
        for (self.active.items) |n| try aw.writer.print(" {f}", .{term.visible(n)});
        try aw.writer.print("{s}\n", .{self.paint(term.ansi.reset)});
        try term.writeOut(self.io, aw.written());
    }

    /// Every skill visible from the session directory.
    fn listSkills(self: *Ui) !void {
        const skills = try agent.listSkills(self.ui_alloc, self.io, self.cwd, self.environ.get("HOME"));
        if (skills.len == 0) {
            try self.line("{s}no skills (dirs with SKILL.md under ./skills, ~/.zigharness/skills, ~/.agents/skills){s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
            return;
        }
        try self.begin(.note);
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        for (skills) |sk| {
            var on = false;
            for (self.active.items) |n| if (std.mem.eql(u8, n, sk.path)) {
                on = true;
                break;
            };
            try aw.writer.print("{s}{f}{s}{s}\n", .{
                if (on) self.paint(term.ansi.bold) else self.paint(term.ansi.dim),
                term.visible(sk.name),
                if (on) "  (active)" else "",
                self.paint(term.ansi.reset),
            });
        }
        try term.writeOut(self.io, aw.written());
    }

    /// Toggle a skill on or off. Active skills' SKILL.md content is
    /// appended to the system prompt every turn (same channel as the
    /// on-touch conventions, so edits apply from the next call).
    fn toggleSkill(self: *Ui, name: []const u8) !void {
        const sk = (try agent.findSkill(self.ui_alloc, self.io, self.cwd, self.environ.get("HOME"), name)) orelse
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
        try self.line(
            \\  /new         start a new session
            \\  /resume N    switch to session N   /list to see them
            \\  /model [name]  show or switch the model
            \\  /stop        interrupt the running turn (same as esc)
            \\  /btw <note>  reach the model on its next call, without stopping
            \\  /quit        leave
            \\  /conventions  the AGENTS.md files that apply here
            \\  /skills       list skills  ·  /skill <name> toggles one on/off
            \\  /cost         tokens used; ctrl+r shows or hides reasoning
            \\  !<command>   run it in bash here; the output prints and is not
            \\               sent to the model; esc interrupts
            \\
            \\  enter submit · alt+enter or ctrl+j newline · ↑/↓ history
            \\  ctrl+a/e start/end · ctrl+u clear · ctrl+k/w kill line/word
            \\  esc or ctrl+c interrupts a running turn, else clears the line
            \\  ctrl+d, or ctrl+c on an empty line, quits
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
        .budget = .{ .context_tokens = o.context_tokens, .trim_mode = o.trim_mode },
        .servers = servers,
        .shared = .{ .alloc = o.session_alloc },
        .md = markdown.Stream.init(o.ui_alloc, .{}),
    };
    ui.colors = ui.tty_out and o.environ.get("NO_COLOR") == null;
    // Markdown palette: only when the rest of the UI is coloured.
    // Headings keep magenta; the user's prompt takes bright cyan so it
    // never reads as a title, and tools take yellow to sit apart from
    // both.
    if (ui.colors) ui.md.style = .{
        .heading = term.ansi.bold ++ term.ansi.magenta,
        .bold = term.ansi.bold,
        .italic = "\x1b[3m",
        .code = "\x1b[36m",
        .quote = "\x1b[2;37m",
        .dim = term.ansi.dim,
        .reset = term.ansi.reset,
        .user = user_color,
        // 256-colour codes, picked to read on dark and light backgrounds.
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
    if (ui.raw_in) {
        try raw.enter();
        try term.writeOut(o.io, term.ansi.paste_on);
    }
    defer if (ui.raw_in) {
        term.writeOut(o.io, term.ansi.clear_line ++ term.ansi.paste_off) catch {};
        raw.exit();
    };

    if (o.resume_session) |target| {
        if (!(try ui.resumeSession(target))) {
            try ui.line("no such session {d}\n", .{target});
            return 1;
        }
    } else {
        try ui.newSession();
    }
    try ui.line("{s}zigharness · session {d} · {s} · /help{s}\n", .{ ui.paint(term.ansi.dim), ui.session_serial, ui.cfg.model, ui.paint(term.ansi.reset) });
    for (mcp_notes.items) |note| try ui.line("{s}{f}{s}\n", .{ ui.paint(term.ansi.dim), term.visible(note), ui.paint(term.ansi.reset) });
    try ui.noticeConventions();
    if (ui.raw_in) try ui.drawPrompt();

    var events: std.ArrayList(agent.Event) = .empty;
    var keys: std.ArrayList(Key) = .empty;
    defer keys.deinit(o.ui_alloc);
    var lines = LineReader{};
    var last_frame_ms: i64 = 0;
    while (!ui.quit) {
        try ui.pump(&events);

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
        } else if (!ui.busy) {
            const text = (try lines.next(o.ui_alloc)) orelse break;
            defer o.ui_alloc.free(text);
            if (text.len > 0) try ui.submit(text);
        }

        if (ui.raw_in and ui.dirty) {
            // Idle: the block (prompt, bar, menu). Busy with the block on
            // screen and no menu: the prompt row alone, in place — the
            // status row and bar are left alone, so a keystroke costs
            // one short write and the spinner never fights it. Busy with
            // no block on screen (a tool just ended) or with the menu
            // open: the whole block, here.
            if (ui.running()) {
                if (ui.live >= 2 and ui.menu_rows == 0) try ui.drawPromptInPlace() else if (ui.tty_out) try ui.drawStatus();
            } else try ui.drawPrompt();
            ui.dirty = false;
        }
        // The spinner: a tick that changes nothing (same frame, same
        // second) writes nothing at all.
        if (ui.running() and ui.live > 0 and ui.tty_out) {
            const now_ms = ui.now();
            if (now_ms - last_frame_ms >= 80) {
                ui.frame += 1;
                try ui.tickStatus();
                last_frame_ms = now_ms;
            }
        }
        if (ui.running() and !ui.raw_in) {
            // Pipe mode has no poll to pace the loop while something
            // runs; raw mode is paced by the stdin poll above.
            (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(15), .clock = .boot } }).sleep(o.io) catch {};
        }
    }

    return 0;
}
