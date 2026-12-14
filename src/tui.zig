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

const Key = term.Key;
const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// The user's colour: bright cyan, deliberately NOT the magenta of a
/// heading, so a prompt never reads as a title. Used by the echoed
/// prompt, the live input chevron and the /btw echo alike.
const user_color = term.ansi.bold ++ "\x1b[96m";

/// The tool-call label colour, apart from both user and heading.
const tool_color = term.ansi.bold ++ "\x1b[33m";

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
};

/// The agent thread's view of the UI: an event queue plus the interrupt
/// flag it polls between steps.
const Shared = struct {
    alloc: std.mem.Allocator,
    mutex: zom.Mutex = .{},
    queue: std.ArrayList(agent.Event) = .empty,
    interrupt: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn emit(ctx: *anyopaque, ev: agent.Event) anyerror!void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.queue.append(self.alloc, ev);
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

const Ui = struct {
    io: std.Io,
    session_alloc: std.mem.Allocator,
    ui_alloc: std.mem.Allocator,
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
    session_serial: u64 = 0,
    transcript: []model.Message = &.{},
    cwd: []const u8 = "",
    turns: i64 = 0,
    busy: bool = false,
    /// Assistant text is flowing; the live line stays out of its way.
    streaming: bool = false,
    /// Live rows currently on screen (0 = none): the status line while
    /// busy, plus the prompt line — kept visible while busy so type-ahead
    /// and /btw can be seen — and the prompt alone when idle.
    live: usize = 0,
    status: []const u8 = "thinking…",
    /// The status row as last drawn; a tick that changes neither the
    /// spinner frame nor the elapsed second rewrites nothing.
    frame: usize = 0,
    drawn_frame: usize = 0,
    drawn_sec: i64 = -1,
    /// The terminal column (1-based) the prompt row was last drawn to:
    /// where the cursor belongs when it is put back after the status row
    /// above it is rewritten. 3 is the position after `❯ `.
    cursor_col: usize = 3,
    turn_started_ms: i64 = 0,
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

    // ---- output

    fn clearLive(self: *Ui) !void {
        if (self.live == 0) return;
        // Cursor is on the last live row; erase upward so the rows above
        // (the status line) go too, then return to the top of the block.
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        try aw.writer.writeAll(term.ansi.clear_line);
        var n = self.live - 1;
        while (n > 0) : (n -= 1) {
            try aw.writer.writeAll("\x1b[1A" ++ term.ansi.clear_line);
        }
        try term.writeOut(self.io, aw.written());
        self.live = 0;
    }

    /// A turn that ends without `text_end` (interrupted, failed): print
    /// whatever the renderer is holding and reset it, so the next message
    /// neither inherits a partial line nor opens inside a stale fence.
    fn releaseHeld(self: *Ui) !void {
        const out = try self.md.finish();
        defer self.ui_alloc.free(out);
        if (out.len > 0) try term.writeOut(self.io, out);
        self.streaming = false;
        self.reasoning_shown = false;
    }

    /// A fixed line that scrolls into the transcript.
    fn line(self: *Ui, comptime fmt: []const u8, args: anytype) !void {
        try self.clearLive();
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        try aw.writer.print(fmt, args);
        try term.writeOut(self.io, aw.written());
    }

    /// The busy block: a status row with the prompt row beneath it (the
    /// chevron stays so the user can see what they type while the model
    /// works). Invariant: with the block on screen the cursor rests on
    /// the prompt row, its bottom line, so the two rows can be rewritten
    /// independently — the spinner tick never touches the prompt row,
    /// and a keystroke never touches the status row. (A whole-block
    /// repaint on every tick was the flicker that made typing feel
    /// janky.) A full repaint happens only when the block itself moves:
    /// a submit, a tool call, text arriving, the turn ending.
    fn drawStatus(self: *Ui) !void {
        if (!self.tty_out) return;
        if (self.live > 0) try self.clearLive();
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        const w = &aw.writer;
        const sec = @divTrunc(self.now() - self.turn_started_ms, 1000);
        try w.print("{s}{s}{s} {s} ({d}s){s}\n", .{
            term.ansi.clear_line,
            self.paint(term.ansi.dim),
            spinner[self.frame % spinner.len],
            self.status,
            sec,
            self.paint(term.ansi.reset),
        });
        self.drawn_frame = self.frame % spinner.len;
        self.drawn_sec = sec;
        try self.writePrompt(w);
        self.live = 2;
        try term.writeOut(self.io, aw.written());
    }

    /// The spinner tick: rewrite the status row alone, and only when its
    /// content would change (a new frame, or the seconds counter moved).
    fn tickStatus(self: *Ui) !void {
        if (!self.tty_out or self.live != 2) return;
        const sec = @divTrunc(self.now() - self.turn_started_ms, 1000);
        const frame = self.frame % spinner.len;
        if (frame == self.drawn_frame and sec == self.drawn_sec) return;
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        const w = &aw.writer;
        // Up to the status row, rewrite it, back down to the prompt row
        // (the newline lands at column 1, on the chevron), and put the
        // cursor back where the user is typing.
        try w.writeAll("\x1b[1A");
        try w.print("{s}{s}{s} {s} ({d}s){s}\n", .{
            term.ansi.clear_line,
            self.paint(term.ansi.dim),
            spinner[frame],
            self.status,
            sec,
            self.paint(term.ansi.reset),
        });
        self.drawn_frame = frame;
        self.drawn_sec = sec;
        try self.parkCursor(w);
        try term.writeOut(self.io, aw.written());
    }

    /// Rewrite the prompt row alone, where the cursor already rests:
    /// a keystroke while the model works.
    fn drawPromptInPlace(self: *Ui) !void {
        if (!self.tty_out or self.live != 2) return;
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        try self.writePrompt(&aw.writer);
        try term.writeOut(self.io, aw.written());
    }

    fn drawPrompt(self: *Ui) !void {
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        try self.writePrompt(&aw.writer);
        self.live = 1;
        try term.writeOut(self.io, aw.written());
    }

    /// The `❯` row with the input and cursor; no trailing newline. The
    /// cursor is left at the input position, and that column is
    /// remembered in `cursor_col` so `parkCursor` can put it back after
    /// the status row above is rewritten.
    fn writePrompt(self: *Ui, w: *std.Io.Writer) !void {
        try w.print("{s}{s}❯ {s}", .{ term.ansi.clear_line, self.paint(user_color), self.paint(term.ansi.reset) });
        const width = term.terminalWidth() orelse 80;
        const avail = if (width > 3) width - 3 else 1;
        const buf = self.input.buf.items;
        const cur_col = term.columnsBefore(buf, self.input.cursor);
        const start = if (cur_col >= avail) cur_col - avail + 1 else 0;
        _ = try term.writeWindowed(w, buf, start, avail);
        self.cursor_col = 3 + cur_col - start;
        var cbuf: [16]u8 = undefined;
        try w.writeAll(term.ansi.column(self.cursor_col, &cbuf));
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
                // A delta that ended inside a line renders nothing (it is
                // held): leave the block as it is rather than clear and
                // redraw it for no visible change.
                if (out.len > 0) {
                    try term.writeOut(self.io, out);
                    if (self.tty_out) try self.drawStatus();
                }
            },
            .text_end => {
                // Every rendered line ends in its own newline; release
                // the held partial line rather than adding a blank one.
                const out = try self.md.finish();
                defer self.ui_alloc.free(out);
                if (out.len > 0) {
                    try term.writeOut(self.io, out);
                } else if (self.reasoning_shown) {
                    try term.writeOut(self.io, "\n");
                }
                self.streaming = false;
                self.reasoning_shown = false;
            },
            .reasoning => |t| {
                if (!self.show_reasoning) return;
                try self.clearLive();
                self.streaming = true;
                self.reasoning_shown = true;
                try term.writeOut(self.io, self.paint(term.ansi.dim));
                try term.writeOut(self.io, t);
                try term.writeOut(self.io, self.paint(term.ansi.reset));
            },
            .usage => {}, // /cost reports
            .trimmed => |x| {
                try self.clearLive();
                self.streaming = false;
                try self.line("{s}[context] omitted {d} earlier turn(s) to fit (~{d} tokens){s}\n", .{ self.paint(term.ansi.dim), x.omitted, x.est_tokens, self.paint(term.ansi.reset) });
            },
            .tool_start => |e| {
                if (self.streaming) try term.writeOut(self.io, "\n");
                self.streaming = false;
                // The call as a code block: the label on its own line, then
                // exactly as many lines as the content needs — a one-line
                // command is one line, a heredoc is all of it.
                try self.clearLive();
                try self.line("{s}[tool {s}]{s}\n", .{ self.paint(tool_color), e.name, self.paint(term.ansi.reset) });
                const block = try markdown.codeBlock(self.ui_alloc, self.md.style, e.display);
                defer self.ui_alloc.free(block);
                if (block.len > 0) try term.writeOut(self.io, block);
            },
            .tool_end => |e| {
                if (e.failed) try self.line("{s}  ↳ failed: {s}{s}\n", .{ self.paint(term.ansi.red), e.summary, self.paint(term.ansi.reset) });
            },
            .status => |s| {
                self.status = s;
                // The status row alone, while the block is on screen; the
                // text changed, so the tick's "nothing new" check must
                // not swallow it.
                self.drawn_sec = -1;
                if (self.live == 2) try self.tickStatus();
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
                try self.line("{s}error: {s} — session {d} is resumable{s}\n", .{ self.paint(term.ansi.red), name, self.session_serial, self.paint(term.ansi.reset) });
            },
            .conventions => |paths| {
                try self.clearLive();
                var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
                defer aw.deinit();
                try aw.writer.print("{s}conventions: +", .{self.paint(term.ansi.dim)});
                for (paths, 0..) |p, i| try aw.writer.print("{s}{s}", .{ if (i > 0) ", " else "", p });
                try aw.writer.print("{s}\n", .{self.paint(term.ansi.reset)});
                try term.writeOut(self.io, aw.written());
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
        if (self.busy and self.worker_state.done.load(.acquire)) {
            self.worker.?.join();
            self.worker = null;
            self.busy = false;
            self.streaming = false;
            try self.clearLive();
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
        if (self.busy) {
            switch (k) {
                .esc => try self.interrupt(),
                .ctrl => |c| {
                    if (c == 'c') try self.interrupt();
                    if (c == 'r') try self.toggleReasoning();
                },
                .enter => {
                    // A slash command runs now (/btw, /stop, /help…); any
                    // other text is type-ahead for the next prompt and
                    // Enter on it does nothing until the turn ends.
                    const text = std.mem.trim(u8, self.input.buf.items, " ");
                    if (text.len > 0 and text[0] == '/') {
                        const owned = try self.input.take(alloc);
                        defer alloc.free(owned);
                        try self.clearLive();
                        try self.slash(owned);
                        try self.drawStatus();
                        self.dirty = true;
                        return;
                    }
                    self.dirty = true;
                },
                // Editing keys apply to the type-ahead buffer.
                .backspace => self.input.backspace(),
                .delete => self.input.delete(),
                .left => self.input.left(),
                .right => self.input.right(),
                .home => self.input.cursor = 0,
                .end => self.input.cursor = self.input.buf.items.len,
                .char => |c| try self.insertChar(c), // type-ahead for the next prompt
                .paste => |p| {
                    defer alloc.free(p);
                    try self.input.insert(alloc, p);
                },
                else => {},
            }
            self.dirty = true;
            return;
        }
        switch (k) {
            .char => |c| try self.insertChar(c),
            .paste => |p| {
                defer alloc.free(p);
                try self.input.insert(alloc, p);
            },
            .enter => {
                const text = try self.input.take(alloc);
                defer alloc.free(text);
                try self.clearLive();
                if (text.len > 0) try self.submit(text);
            },
            .alt_enter => try self.input.insert(alloc, "\n"),
            .backspace => self.input.backspace(),
            .delete => self.input.delete(),
            .left => self.input.left(),
            .right => self.input.right(),
            .home => self.input.cursor = 0,
            .end => self.input.cursor = self.input.buf.items.len,
            .up => try self.input.historyUp(alloc),
            .down => self.input.historyDown(),
            .esc => self.input.clear(),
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
                'c' => {
                    try self.line("^C\n", .{});
                    self.quit = true;
                },
                'l' => try term.writeOut(self.io, "\x1b[2J\x1b[H"),
                'r' => try self.toggleReasoning(),
                else => {},
            },
            .pgup, .pgdn, .unknown => {},
        }
        self.dirty = true;
    }

    // ---- turns and sessions

    /// Any prompt: a slash command runs now, anything else starts a turn.
    /// Explicit `anyerror`: `slash` calls back into this for `/btw` when
    /// nothing is running, and two inferred error sets that reference
    /// each other are a dependency loop.
    fn submit(self: *Ui, text: []const u8) anyerror!void {
        if (text[0] == '/') return self.slash(text);
        // A block of its own, in its own colour: bold cyan, chevron,
        // continuation lines aligned beneath the text. A heading is
        // magenta with a `▌` — the two can no longer be confused.
        try self.clearLive();
        const block = try markdown.userBlock(self.ui_alloc, self.md.style, text);
        defer self.ui_alloc.free(block);
        try term.writeOut(self.io, block);
        const prompt = try self.session_alloc.dupe(u8, text);
        self.shared.interrupt.store(false, .release);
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
        self.turn_started_ms = self.now();
        if (self.tty_out) try self.drawStatus();
        self.worker = std.Thread.spawn(.{}, Worker.main, .{&self.worker_state}) catch |e| {
            self.busy = false;
            try self.line("{s}error: cannot start agent thread: {s}{s}\n", .{ self.paint(term.ansi.red), @errorName(e), self.paint(term.ansi.reset) });
            return;
        };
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
            if (self.busy) try self.interrupt() else try self.line("{s}nothing running{s}\n", .{ self.paint(term.ansi.dim), self.paint(term.ansi.reset) });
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
        try self.clearLive();
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        try aw.writer.print("{s}conventions:", .{self.paint(term.ansi.dim)});
        for (conv.names) |n| try aw.writer.print(" {s}", .{n});
        for (self.active.items) |n| try aw.writer.print(" {s}", .{n});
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
        try self.clearLive();
        var aw: std.Io.Writer.Allocating = .init(self.ui_alloc);
        defer aw.deinit();
        for (skills) |sk| {
            var on = false;
            for (self.active.items) |n| if (std.mem.eql(u8, n, sk.path)) {
                on = true;
                break;
            };
            try aw.writer.print("{s}{s}{s}{s}\n", .{
                if (on) self.paint(term.ansi.bold) else self.paint(term.ansi.dim),
                sk.name,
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
                try self.line("{s}skill {s} off{s}\n", .{ self.paint(term.ansi.dim), sk.name, self.paint(term.ansi.reset) });
                return;
            }
        }
        try self.active.append(self.ui_alloc, sk.path);
        try self.line("{s}skill {s} on{s}\n", .{ self.paint(term.ansi.bold), sk.name, self.paint(term.ansi.reset) });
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
            \\
            \\  enter submit · alt+enter or ctrl+j newline · ↑/↓ history
            \\  ctrl+a/e start/end · ctrl+u clear · ctrl+k/w kill line/word
            \\  esc or ctrl+c interrupts a running turn · ctrl+d quits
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
        .tool = tool_color,
    };
    defer ui.input.deinit(o.ui_alloc);
    defer ui.decoder.deinit(o.ui_alloc);
    defer ui.md.deinit();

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
    for (mcp_notes.items) |note| try ui.line("{s}{s}{s}\n", .{ ui.paint(term.ansi.dim), note, ui.paint(term.ansi.reset) });
    try ui.noticeConventions();
    if (ui.raw_in) try ui.drawPrompt();

    // Never leave the agent running past the UI — on ANY exit, not
    // just a quit key. A render error (a closed terminal, a failed
    // write) used to unwind this frame with the worker thread still
    // live, still writing events into `ui.shared` and round-trips into
    // the store while they were being torn down: the cycle-26
    // segfault. Interrupt first (tools poll the flag, the stream loop
    // checks between chunks), then join before the frame is invalid.
    defer if (ui.busy) {
        ui.shared.interrupt.store(true, .release);
        ui.worker.?.join();
    };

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
            // Idle: the prompt row. Busy with the block on screen: the
            // prompt row alone, in place — the status row above it is
            // left alone, so a keystroke costs one short write and the
            // spinner never fights it. Busy with no block on screen (a
            // tool just ended, say): the whole block, here.
            if (ui.busy) {
                if (ui.live == 2) try ui.drawPromptInPlace() else if (ui.tty_out) try ui.drawStatus();
            } else try ui.drawPrompt();
            ui.dirty = false;
        }
        // The spinner: a tick that changes nothing (same frame, same
        // second) writes nothing at all.
        if (ui.busy and ui.live > 0 and ui.tty_out) {
            const now_ms = ui.now();
            if (now_ms - last_frame_ms >= 80) {
                ui.frame += 1;
                try ui.tickStatus();
                last_frame_ms = now_ms;
            }
        }
        if (ui.busy and !ui.raw_in) {
            // Pipe mode has no poll to pace the loop while a turn runs;
            // raw mode is paced by the stdin poll above.
            (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(15), .clock = .boot } }).sleep(o.io) catch {};
        }
    }

    return 0;
}
