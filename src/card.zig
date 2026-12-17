//! A tool call as the terminal shows it: a dot, the tool and what it was
//! asked to do, then what came of it behind a bar, and a closing row with
//! the outcome and the time it took.
//!
//!     ● Edit cli.py
//!     │ -     print(f"{args.name}: ready")
//!     │ +     print(render(args))
//!     ╰─ ✓ +1 −1 · 1ms
//!
//! The TUI and the one-shot commands draw the same card; the palette and
//! the width are theirs. Everything in it comes from a model, a tool or a
//! server, so all of it goes through `term.visible`.
const std = @import("std");
const agent = @import("agent.zig");
const markdown = @import("markdown.zig");
const skills = @import("skills.zig");
const term = @import("term.zig");

const Style = markdown.Style;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Dot = enum { running, ok, failed };

/// What came of a call: the payload of the agent's `tool_end`.
pub const Result = @FieldType(agent.Event, "tool_end");

// How much of a result a card shows. The model always gets all of it.
const output_rows = 3;
const failure_rows = 10;
const diff_rows = 20;
const content_rows = 10;
/// Unchanged lines shown around a change.
const context_rows = 3;

/// The call. All of it, however long: it is what is being done to the
/// user's machine. What does not fit on the first row goes on under it,
/// indented. `cols` is the terminal's width, null to leave long lines be.
pub fn call(alloc: Allocator, style: Style, cols: ?usize, dot: Dot, name: []const u8, asked: agent.Shown) ![]const u8 {
    var aw: Writer.Allocating = .init(alloc);
    const w = &aw.writer;
    const colour = switch (dot) {
        .running => style.busy,
        .ok => style.ok,
        .failed => style.failed,
    };
    const width = cols orelse std.math.maxInt(usize);
    var shown = asked;
    // A skill being read is one being used: that is what to say of it.
    const skill = if (std.mem.eql(u8, name, "read")) skills.nameOf(asked.what) else null;
    if (skill) |n| shown = .{ .what = n, .note = if (asked.note.len > 0) try std.fmt.allocPrint(alloc, "{s}, {s}", .{ asked.what, asked.note }) else asked.what };
    const label = try term.fit(alloc, try term.oneLine(alloc, if (skill != null) "Skill" else title(name)), width -| 6);
    try w.print("{s}●{s} {s}{s}{s}", .{ colour, style.reset, style.tool, label, style.reset });

    var room = width -| (term.columns(label) + 4);
    var left = room;
    var rows: usize = 0;
    var lines = std.mem.splitScalar(u8, try term.clean(alloc, std.mem.trimEnd(u8, shown.what, "\r\n")), '\n');
    while (lines.next()) |line| {
        var wrap = term.Wrap.init(line);
        while (wrap.next(room)) |row| : (rows += 1) {
            try w.print("{s}{s}", .{ if (rows > 0) "\n  " else if (row.len > 0) " " else "", row });
            left = room -| term.columns(row);
            room = width -| 3;
        }
    }
    if (shown.note.len > 0) {
        // Beside a call of one row. Under a longer one, where it would
        // read as the end of the last line.
        const beside = rows == 1 and term.columns(shown.note) + 3 <= left;
        try w.print("{s}{s}({s}){s}", .{ if (beside) " " else "\n  ", style.muted, try term.clean(alloc, shown.note), style.reset });
    }
    try w.writeAll("\n");
    return aw.toOwnedSlice();
}

/// What came of it, to go under the call.
pub fn result(alloc: Allocator, style: Style, cols: ?usize, res: Result) ![]const u8 {
    var card = Card{ .alloc = alloc, .out = .init(alloc), .style = style, .width = cols orelse std.math.maxInt(usize) };
    const exit = "exit: ";
    const summary = if (std.mem.eql(u8, res.name, "bash") and std.mem.startsWith(u8, res.text, exit)) blk: {
        const lines = try output(alloc, res.text);
        try card.end(lines, if (res.failed) failure_rows else output_rows);
        if (res.failed) break :blk firstLine(res.text[exit.len..]);
        if (lines.len == 0) break :blk "no output";
        const all = std.mem.indexOf(u8, res.text, " bytes omitted here; ") == null;
        break :blk try std.fmt.allocPrint(alloc, "{s}{s}", .{ if (all) "" else "over ", try count(alloc, lines.len) });
    } else if (res.failed)
        firstLine(res.text)
    else if (std.mem.eql(u8, res.name, "edit"))
        try card.diff(try split(alloc, res.shown.old), try split(alloc, res.shown.new))
    else if (std.mem.eql(u8, res.name, "write")) blk: {
        const lines = try split(alloc, res.shown.new);
        try card.start(lines, content_rows);
        break :blk try count(alloc, lines.len);
    } else if (std.mem.eql(u8, res.name, "read")) blk: {
        // Its own remarks, at the end, are not lines of the file.
        var lines = try split(alloc, res.text);
        while (lines.len > 0 and std.mem.startsWith(u8, lines[lines.len - 1], "... [")) lines.len -= 1;
        break :blk try count(alloc, lines.len);
    } else blk: {
        const lines = try split(alloc, res.text);
        break :blk switch (lines.len) {
            0 => "no output",
            1 => firstLine(res.text),
            else => try count(alloc, lines.len),
        };
    };
    try card.foot(res.failed, summary, res.ms);
    return card.out.toOwnedSlice();
}

const Card = struct {
    alloc: Allocator,
    out: Writer.Allocating,
    style: Style,
    width: usize,

    /// The first `max` lines, or the last, and how many more there are.
    /// (One more takes no more room than saying so.)
    fn start(self: *Card, lines: []const []const u8, max: usize) !void {
        const n = if (lines.len == max + 1) lines.len else @min(lines.len, max);
        for (lines[0..n]) |line| try self.row(line);
        if (n < lines.len) try self.aside("… {d} more lines", .{lines.len - n});
    }

    fn end(self: *Card, lines: []const []const u8, max: usize) !void {
        const from = if (lines.len == max + 1) 0 else lines.len -| max;
        if (from > 0) try self.aside("… {d} more lines", .{from});
        for (lines[from..]) |line| try self.row(line);
    }

    /// One line of output or of a file, on one row: cut where it is longer.
    fn row(self: *Card, line: []const u8) !void {
        const text = try term.fit(self.alloc, try term.clean(self.alloc, line), self.width -| 3);
        try self.out.writer.print("{s}│ {s}{s}{s}\n", .{ self.style.rule, self.style.muted, text, self.style.reset });
    }

    /// A remark of the card's own.
    fn aside(self: *Card, comptime fmt: []const u8, args: anytype) !void {
        try self.out.writer.print("{s}│ {s}" ++ fmt ++ "{s}\n", .{ self.style.rule, self.style.muted } ++ args ++ .{self.style.reset});
    }

    fn foot(self: *Card, failed: bool, summary: []const u8, ms: i64) !void {
        const w = &self.out.writer;
        const style = self.style;
        try w.print("{s}╰─ {s}{s}", .{ style.rule, if (failed) style.failed else style.ok, if (failed) "✗" else "✓" });
        if (!failed) try w.writeAll(style.muted);
        // The reason a call failed is there whole; a server's answer gets
        // one row. The time goes after either.
        const room = @max(self.width -| 16, 10);
        const text = try term.clean(self.alloc, summary);
        var wrap = term.Wrap.init(if (failed) text else try term.fit(self.alloc, text, room));
        var first = true;
        while (wrap.next(room)) |part| : (first = false) try w.print("{s}{s}", .{ if (first) " " else "\n     ", part });
        try w.print("{s} · {f}{s}\n", .{ style.muted, Elapsed{ .ms = ms }, style.reset });
    }

    /// The lines an edit took out and put in, with a little of what is
    /// around them. Returns how many of each.
    fn diff(self: *Card, old: []const []const u8, new: []const []const u8) ![]const u8 {
        const lines = try compare(self.alloc, old, new);
        var added: usize = 0;
        var removed: usize = 0;
        // What is worth showing: the changes and the lines next to them.
        const near = try self.alloc.alloc(bool, lines.len);
        @memset(near, false);
        for (lines, 0..) |l, i| {
            if (l.op == .same) continue;
            if (l.op == .add) added += 1 else removed += 1;
            @memset(near[i -| context_rows..@min(i + context_rows + 1, lines.len)], true);
        }
        if (added + removed == 0) return "no change";
        const wanted = std.mem.countScalar(bool, near, true);
        var shown: usize = 0;
        for (lines, near, 0..) |l, want, i| {
            if (!want) continue;
            if (shown == diff_rows and wanted > diff_rows + 1) {
                try self.aside("… {d} more lines", .{wanted - shown});
                break;
            }
            if (shown > 0 and !near[i - 1]) try self.aside("…", .{});
            try self.change(l);
            shown += 1;
        }
        return std.fmt.allocPrint(self.alloc, "+{d} −{d}", .{ added, removed });
    }

    /// One line of a diff, on as many rows as it needs: cut short, the
    /// line taken out and the one put in could look the same.
    fn change(self: *Card, line: Line) !void {
        const style = self.style;
        const colour, const mark = switch (line.op) {
            .same => .{ style.muted, " " },
            .add => .{ style.added, "+" },
            .remove => .{ style.removed, "-" },
        };
        const room = self.width -| 6;
        var wrap = term.Wrap.init(try term.clean(self.alloc, line.text));
        var first = true;
        while (wrap.next(room)) |part| : (first = false) {
            const w = &self.out.writer;
            try w.print("{s}│ {s}{s}{s} {s}", .{ style.rule, style.reset, colour, if (first) mark else " ", part });
            // The background goes on to the edge, where there is one.
            if (line.op != .same and colour.len > 0 and self.width != std.math.maxInt(usize))
                try w.splatByteAll(' ', room -| term.columns(part));
            try w.print("{s}\n", .{style.reset});
        }
    }
};

const Line = struct { op: enum { same, add, remove }, text: []const u8 };

/// `old` against `new`, line by line: the longest run of lines they share
/// stays, the rest was taken out or put in.
fn compare(alloc: Allocator, old: []const []const u8, new: []const []const u8) ![]const Line {
    const same = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    var head: usize = 0;
    while (head < @min(old.len, new.len) and same(old[head], new[head])) head += 1;
    var tail: usize = 0;
    while (tail < @min(old.len, new.len) - head and same(old[old.len - 1 - tail], new[new.len - 1 - tail])) tail += 1;
    const a = old[head .. old.len - tail];
    const b = new[head .. new.len - tail];

    var out: std.ArrayList(Line) = .empty;
    for (old[0..head]) |text| try out.append(alloc, .{ .op = .same, .text = text });
    var i: usize = 0;
    var j: usize = 0;
    // shared[i][j]: how many lines a[i..] and b[j..] have in common. Two
    // very long texts are not worth the table: all out, then all in.
    if (a.len * b.len <= 250_000) {
        const stride = b.len + 1;
        const shared = try alloc.alloc(u16, (a.len + 1) * stride);
        @memset(shared, 0);
        var y = a.len;
        while (y > 0) {
            y -= 1;
            var x = b.len;
            while (x > 0) {
                x -= 1;
                shared[y * stride + x] = if (same(a[y], b[x]))
                    shared[(y + 1) * stride + x + 1] + 1
                else
                    @max(shared[(y + 1) * stride + x], shared[y * stride + x + 1]);
            }
        }
        while (i < a.len and j < b.len) {
            if (same(a[i], b[j])) {
                try out.append(alloc, .{ .op = .same, .text = a[i] });
                i += 1;
                j += 1;
            } else if (shared[(i + 1) * stride + j] >= shared[i * stride + j + 1]) {
                try out.append(alloc, .{ .op = .remove, .text = a[i] });
                i += 1;
            } else {
                try out.append(alloc, .{ .op = .add, .text = b[j] });
                j += 1;
            }
        }
    }
    for (a[i..]) |text| try out.append(alloc, .{ .op = .remove, .text = text });
    for (b[j..]) |text| try out.append(alloc, .{ .op = .add, .text = text });
    for (old[old.len - tail ..]) |text| try out.append(alloc, .{ .op = .same, .text = text });
    return out.toOwnedSlice(alloc);
}

/// A duration as a person would say it: `3ms`, `0.9s`, `1m 05s`.
pub const Elapsed = struct {
    ms: i64,

    pub fn format(self: Elapsed, w: *Writer) Writer.Error!void {
        const ms: u64 = @intCast(@max(self.ms, 0));
        if (ms < 100) return w.print("{d}ms", .{ms});
        if (ms < 60_000) return w.print("{d}.{d}s", .{ ms / 1000, ms % 1000 / 100 });
        return w.print("{d}m {d:0>2}s", .{ ms / 60_000, ms % 60_000 / 1000 });
    }
};

/// The built-in tools by name, as a title. A server's tools keep theirs.
fn title(name: []const u8) []const u8 {
    for ([_][2][]const u8{ .{ "bash", "Bash" }, .{ "read", "Read" }, .{ "edit", "Edit" }, .{ "write", "Write" } }) |t| {
        if (std.mem.eql(u8, name, t[0])) return t[1];
    }
    return name;
}

/// The lines of `text`. The last line end closes a line, it does not open
/// an empty one.
fn split(alloc: Allocator, text: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    if (text.len == 0) return &.{};
    var it = std.mem.splitScalar(u8, if (text[text.len - 1] == '\n') text[0 .. text.len - 1] else text, '\n');
    while (it.next()) |line| try lines.append(alloc, std.mem.trimEnd(u8, line, "\r"));
    return lines.toOwnedSlice(alloc);
}

/// What a command printed, out of the text `bash` makes of it: without the
/// lines that tell the model how it ended and which stream is which. A
/// line drawn over itself (a progress bar) is left as it last looked.
fn output(alloc: Allocator, text: []const u8) ![]const []const u8 {
    const lines = try split(alloc, text);
    var out: std.ArrayList([]const u8) = .empty;
    for (lines[1..], 0..) |line, i| {
        if (i == 0 and std.mem.startsWith(u8, line, "note: ")) continue;
        if (std.mem.eql(u8, line, "--- stdout ---") or std.mem.eql(u8, line, "--- stderr ---")) continue;
        try out.append(alloc, if (std.mem.lastIndexOfScalar(u8, line, '\r')) |cr| line[cr + 1 ..] else line);
    }
    return out.toOwnedSlice(alloc);
}

fn count(alloc: Allocator, n: usize) ![]const u8 {
    return if (n == 1) "1 line" else std.fmt.allocPrint(alloc, "{d} lines", .{n});
}

/// Capped: a tool can answer with a whole document on one line.
fn firstLine(text: []const u8) []const u8 {
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    return if (line.len > 400) term.cutColumns(line, 400) else line;
}

// ---- tests -------------------------------------------------------------

const testing = std.testing;

fn expectCall(want: []const u8, cols: ?usize, name: []const u8, shown: agent.Shown) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(want, try call(arena.allocator(), .{}, cols, .running, name, shown));
}

fn expectResult(want: []const u8, cols: ?usize, res: Result) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(want, try result(arena.allocator(), .{}, cols, res));
}

/// A `tool_end`, with only what a case is about.
fn ended(name: []const u8, text: []const u8, shown: agent.Shown) Result {
    return .{ .name = name, .shown = shown, .text = text, .failed = false, .ms = 1 };
}

fn endedBadly(name: []const u8, text: []const u8, ms: i64) Result {
    return .{ .name = name, .shown = .{ .what = "" }, .text = text, .failed = true, .ms = ms };
}

test "call: the whole command, further rows under the tool's name" {
    try expectCall("● Read cli.py\n", 80, "read", .{ .what = "cli.py" });
    try expectCall("● Read cli.py (lines 10–14)\n", 80, "read", .{ .what = "cli.py", .note = "lines 10–14" });
    // A server's tool keeps its name, and may take nothing.
    try expectCall("● srv__now\n", 80, "srv__now", .{ .what = "" });
    // A heredoc keeps its lines and their indentation. The note goes on a
    // row of its own: after `EOF` it would read as part of it.
    try expectCall("● Bash cat <<'EOF'\n  if x:\n      y\n  EOF\n  (timeout 30s)\n", 80, "bash", .{ .what = "cat <<'EOF'\nif x:\n\ty\nEOF\n", .note = "timeout 30s" });
    // Long ones break at a space; with no terminal to fit, not at all.
    const long = agent.Shown{ .what = "zig build test --summary all 2>&1 | tail -20", .note = "timeout 30s" };
    try expectCall("● Bash zig build test --summary\n  all 2>&1 | tail -20\n  (timeout 30s)\n", 34, "bash", long);
    try expectCall("● Bash zig build test --summary all 2>&1 | tail -20 (timeout 30s)\n", null, "bash", long);
    // However narrow, it ends.
    try expectCall("●  l\n  s\n", 0, "bash", .{ .what = "ls" });
    // A name never takes the row to itself: what follows it has to fit.
    try expectCall("● srv__a_long_n… ru\n  nning\n", 20, "srv__a_long_name_indeed", .{ .what = "running" });
    // Nothing in it acts on the terminal or starts a row of its own.
    try expectCall("● a ● Read b: ^[[2Jx\n", 80, "a\n● Read b:", .{ .what = "\x1b[2Jx" });
}

test "result: the end of what a command printed, more of it when it failed" {
    try expectResult("╰─ ✓ no output · 1ms\n", 80, ended("bash", "exit: exited with code 0\n", .{ .what = "" }));
    try expectResult("│ a\n│ b\n╰─ ✓ 2 lines · 1ms\n", 80, ended("bash", "exit: exited with code 0\n--- stdout ---\na\n--- stderr ---\nb\n", .{ .what = "" }));
    // Four lines are shown whole: the fourth takes no more room than
    // saying that there is one more.
    const ok = "exit: exited with code 0\n--- stdout ---\n";
    try expectResult("│ 1\n│ 2\n│ 3\n│ 4\n╰─ ✓ 4 lines · 1ms\n", 80, ended("bash", ok ++ "1\n2\n3\n4\n", .{ .what = "" }));
    try expectResult("│ … 2 more lines\n│ 3\n│ 4\n│ 5\n╰─ ✓ 5 lines · 1ms\n", 80, ended("bash", ok ++ "1\n2\n3\n4\n5\n", .{ .what = "" }));
    // One row a line: cut, control characters spelled out, and a progress
    // bar as it last looked.
    try expectResult("│ 0123456789ab…\n│ ^[[31mred\n│ 100%\n╰─ ✓ 3 lines · 1ms\n", 16, ended("bash", ok ++ "0123456789abcdef\n\x1b[31mred\n 10%\r 50%\r100%\n", .{ .what = "" }));
    // More than the tool keeps: how many there were isn't known.
    try expectResult("│ a\n│ ... [99 bytes omitted here; to see it all]\n│ b\n╰─ ✓ over 3 lines · 1ms\n", 80, ended("bash", ok ++ "a\n... [99 bytes omitted here; to see it all]\nb\n", .{ .what = "" }));

    try expectResult("│ … 2 more lines\n│ 3\n│ 4\n│ 5\n│ 6\n│ 7\n│ 8\n│ 9\n│ 10\n│ 11\n│ 12\n╰─ ✗ exited with code 2 · 0.9s\n", 80, endedBadly("bash", "exit: exited with code 2\n--- stderr ---\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n", 940));
    try expectResult("╰─ ✗ timed out · 1m 05s\n", 80, endedBadly("bash", "exit: timed out\nnote: a background process\n", 65_400));
    // It never ran: the tool's own words.
    try expectResult("╰─ ✗ bash failed to start: no such directory · 0ms\n", 80, endedBadly("bash", "bash failed to start: no such directory", 0));
}

test "result: a read counts lines, a write shows the start of the file, a server's answer is quoted if short" {
    try expectResult("╰─ ✓ 2 lines · 1ms\n", 80, ended("read", "1  a\n2  b\n... [truncated at 50000 bytes]\n", .{ .what = "a" }));
    try expectResult("╰─ ✓ 1 line · 1ms\n", 80, ended("read", "1  a\n", .{ .what = "a" }));
    try expectResult("│ a\n│ b\n╰─ ✓ 2 lines · 1ms\n", 80, ended("write", "Wrote 4 bytes to x.", .{ .what = "x", .new = "a\r\nb\r\n" }));
    try expectResult("│ 1\n│ 2\n│ 3\n│ 4\n│ 5\n│ 6\n│ 7\n│ 8\n│ 9\n│ 10\n│ … 2 more lines\n╰─ ✓ 12 lines · 1ms\n", 80, ended("write", "", .{ .what = "x", .new = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12" }));
    try expectResult("╰─ ✓ found it · 1ms\n", 80, ended("srv__find", "found it", .{ .what = "" }));
    try expectResult("╰─ ✓ {\"id\":1,\"name… · 1ms\n", 30, ended("srv__find", "{\"id\":1,\"name\":\"one\",\"tags\":[\"a\",\"b\"]}", .{ .what = "" }));
    try expectResult("╰─ ✓ 3 lines · 1ms\n", 80, ended("srv__find", "{\n}\n\n", .{ .what = "" }));
    try expectResult("╰─ ✓ no output · 1ms\n", 80, ended("srv__find", "", .{ .what = "" }));
    // Why a call failed is never cut, and the time still follows it.
    try expectResult("╰─ ✗ oldText matches more than\n     once in a.zig; include more\n     surrounding context. · 1ms\n", 44, endedBadly("edit", "oldText matches more than once in a.zig; include more surrounding context.", 1));
}

test "result: an edit is one diff, the lines it keeps shown once" {
    const edit = struct {
        fn f(old: []const u8, new: []const u8) Result {
            return ended("edit", "Edited a.", .{ .what = "a", .old = old, .new = new });
        }
    }.f;
    try expectResult("│   a\n│ - b\n│ + x\n│   c\n│ + d\n╰─ ✓ +2 −1 · 1ms\n", 80, edit("a\nb\nc\n", "a\nx\nc\nd\n"));
    // All of it out, and a line end that comes or goes is no line.
    try expectResult("│ - a\n│ - b\n╰─ ✓ +0 −2 · 1ms\n", 80, edit("a\nb\n", ""));
    try expectResult("╰─ ✓ no change · 1ms\n", 80, edit("a\n", "a"));
    // Three lines around a change, and a mark where some are left out.
    try expectResult("│ - 0\n│ + x\n│   1\n│   2\n│   3\n│ …\n│   5\n│   6\n│   7\n│ - 8\n│ + y\n╰─ ✓ +2 −2 · 1ms\n", 80, edit("0\n1\n2\n3\n4\n5\n6\n7\n8", "x\n1\n2\n3\n4\n5\n6\n7\ny"));
    // A line too long for one row goes on: cut, the two looked the same.
    try expectResult("│ - 0123456789\n│   old\n│ + 0123456789\n│   new\n╰─ ✓ +1 −1 · 1ms\n", 16, edit("0123456789old", "0123456789new"));
    // Long diffs are cut short, and say by how much.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const many = try result(arena.allocator(), .{}, 80, edit("a\n", comptime times("n\n", 600) ++ "a\n"));
    try testing.expectEqual(@as(usize, diff_rows + 2), std.mem.count(u8, many, "\n"));
    try testing.expect(std.mem.endsWith(u8, many, "│ + n\n│ … 581 more lines\n╰─ ✓ +600 −0 · 1ms\n"));
    // Too long to compare: all out, then all in.
    const huge = try compare(arena.allocator(), &@as([600][]const u8, @splat("a")), &@as([600][]const u8, @splat("b")));
    try testing.expectEqual(@as(usize, 1200), huge.len);
    try testing.expectEqualStrings("a", huge[599].text);
    try testing.expectEqualStrings("b", huge[600].text);
}

fn times(comptime s: []const u8, comptime n: usize) []const u8 {
    @setEvalBranchQuota(10_000);
    var out: []const u8 = "";
    for (0..n) |_| out = out ++ s;
    return out;
}

test "card: every row sets its own colours and puts them back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const style = Style{ .tool = "<t>", .busy = "<b>", .ok = "<o>", .failed = "<f>", .rule = "<|>", .muted = "<m>", .added = "<+>", .removed = "<->", .reset = "<r>" };
    try testing.expectEqualStrings("<b>●<r> <t>Read<r> a <m>(line 1)<r>\n", try call(a, style, 80, .running, "read", .{ .what = "a", .note = "line 1" }));
    try testing.expectEqualStrings("<o>●<r> <t>Read<r> a\n", try call(a, style, 80, .ok, "read", .{ .what = "a" }));
    try testing.expectEqualStrings("<f>●<r> <t>Read<r> a\n", try call(a, style, 80, .failed, "read", .{ .what = "a" }));
    // The background of a changed line reaches the edge of the card.
    try testing.expectEqualStrings(
        "<|>│ <r><m>  a<r>\n<|>│ <r><->- b   <r>\n<|>│ <r><+>+ cc  <r>\n<|>╰─ <o>✓<m> +1 −1<m> · 1ms<r>\n",
        try result(a, style, 10, ended("edit", "", .{ .what = "x", .old = "a\nb", .new = "a\ncc" })),
    );
    try testing.expectEqualStrings("<|>│ <m>x<r>\n<|>╰─ <f>✗ exited with code 1<m> · 2ms<r>\n", try result(a, style, 80, endedBadly("bash", "exit: exited with code 1\n--- stdout ---\nx\n", 2)));
}
