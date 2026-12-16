//! Markdown → ANSI for the terminal surfaces. Block-aware enough to be
//! worth having: headings, fenced and indented code, lists, block quotes,
//! rules and paragraphs; inline code, bold and italic. It is a renderer
//! for chat text, not a CommonMark parser — whatever it does not know
//! passes through as text, never as garbage.
//!
//! Text arrives as stream deltas, so `Stream` works line by line: a
//! partial line is held until its newline arrives (so a heading is
//! recognised before it is printed), and `finish` releases whatever is
//! held when the message ends. The caller prints what `feed` returns.
//! The only escape codes in there are `Style`'s: those in the text are
//! spelled out (`term.visible`).
const std = @import("std");
const term = @import("term.zig");

/// Escape codes for one surface. The TUI passes real ANSI; a piped run
/// passes all-empty strings, so the output stays clean text.
pub const Style = struct {
    heading: []const u8 = "",
    bold: []const u8 = "",
    italic: []const u8 = "",
    code: []const u8 = "",
    quote: []const u8 = "",
    dim: []const u8 = "",
    reset: []const u8 = "",
    /// The user's prompt: its own block with a bar, so it never reads
    /// as a heading however it is coloured.
    user: []const u8 = "",
    /// A tool call's name label, on the line above its code block.
    tool: []const u8 = "",
};

pub const default_style: Style = .{};

/// One document line, classified.
const Block = union(enum) {
    blank,
    /// A fence line; whether it opens or closes is decided by `in_fence`.
    fence,
    heading: usize,
    rule,
    quote,
    /// `marker` is the whole marker text ("- ", "1. ", "* ").
    list: []const u8,
    indented_code,
    para,
};

fn classify(line: []const u8) Block {
    if (line.len == 0) return .blank;
    if (isFence(line)) return .fence;
    if (headingLevel(line)) |n| return .{ .heading = n };
    if (isRule(line)) return .rule;
    if (line[0] == '>') return .quote;
    if (listMarker(line)) |m| return .{ .list = m };
    if (std.mem.startsWith(u8, line, "    ") or line[0] == '\t') return .indented_code;
    return .para;
}

/// Leading bytes from `set` removed.
fn trimLeft(s: []const u8, set: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and std.mem.indexOfScalar(u8, set, s[i]) != null) : (i += 1) {}
    return s[i..];
}

/// A line that opens or closes a fenced code block (``` or ~~~).
fn isFence(line: []const u8) bool {
    if (line.len < 3) return false;
    const c = line[0];
    if (c != '`' and c != '~') return false;
    var n: usize = 0;
    while (n < line.len and line[n] == c) : (n += 1) {}
    if (n < 3) return false;
    // Anything after the fence must be a language word, not text.
    return std.mem.indexOfAny(u8, line[n..], " `~") == null;
}

fn headingLevel(line: []const u8) ?usize {
    var n: usize = 0;
    while (n < line.len and line[n] == '#' and n < 6) : (n += 1) {}
    if (n == 0 or n > 6) return null;
    if (n == line.len) return n; // bare "#"
    return if (line[n] == ' ' or line[n] == '\t') n else null;
}

fn isRule(line: []const u8) bool {
    const c = line[0];
    if (c != '-' and c != '*' and c != '_') return false;
    var count: usize = 0;
    for (line) |ch| {
        if (ch == c) {
            count += 1;
        } else if (ch != ' ' and ch != '\t') {
            return false;
        }
    }
    return count >= 3;
}

/// The list marker at the start of `line`, or null. "- ", "* ", "+ ",
/// "1. ", "23) ". A marker must be followed by a space.
fn listMarker(line: []const u8) ?[]const u8 {
    if (line.len >= 2 and (line[0] == '-' or line[0] == '*' or line[0] == '+') and line[1] == ' ') return line[0..2];
    var i: usize = 0;
    while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
    if (i == 0 or i >= line.len or i > 9) return null;
    if (line[i] != '.' and line[i] != ')') return null;
    if (i + 1 >= line.len or line[i + 1] != ' ') return null;
    return line[0 .. i + 2];
}

/// Render a complete markdown document to ANSI text. Caller owns the
/// result; errors are allocation failures only.
pub fn render(alloc: std.mem.Allocator, style: Style, doc: []const u8) ![]u8 {
    var s = Stream.init(alloc, style);
    defer s.deinit();
    const body = try s.feed(doc);
    defer alloc.free(body);
    const tail = try s.finish();
    defer alloc.free(tail);
    return std.mem.concat(alloc, u8, &.{ body, tail });
}

/// A complete code block, drawn exactly like a markdown fence: a dim
/// bar down the left, the body verbatim (indentation kept), a bar to
/// close. As tall as the body needs — one line, or a hundred. An empty
/// body is a closed bar with nothing between.
pub fn codeBlock(alloc: std.mem.Allocator, style: Style, body: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try bar(w, style);
    // One trailing newline is "how the text ends", not an extra line.
    const text = if (std.mem.endsWith(u8, body, "\n")) body[0 .. body.len - 1] else body;
    if (text.len > 0) {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            try w.writeAll(style.dim);
            try w.writeAll("│ ");
            try w.writeAll(style.code);
            try term.visible(std.mem.trimEnd(u8, line, "\r")).format(w);
            try w.writeAll(style.reset);
            try w.writeAll("\n");
        }
    }
    try bar(w, style);
    return aw.toOwnedSlice();
}

fn bar(w: *std.Io.Writer, style: Style) !void {
    try w.writeAll(style.dim);
    try w.writeAll("│");
    try w.writeAll(style.reset);
    try w.writeAll("\n");
}

/// The user's prompt as a block that cannot be mistaken for a heading
/// or an assistant paragraph: its own colour, a bar, the text
/// verbatim across as many lines as it takes.
pub fn userBlock(alloc: std.mem.Allocator, style: Style, text: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll(style.user);
    try w.writeAll("❯ ");
    const body = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    var it = std.mem.splitScalar(u8, body, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) {
            // Continuation lines line up under the text, not the chevron.
            try w.writeAll("\n");
            try w.writeAll("  ");
        }
        try w.writeAll(std.mem.trimEnd(u8, line, "\r"));
        first = false;
    }
    try w.writeAll(style.reset);
    try w.writeAll("\n");
    return aw.toOwnedSlice();
}

/// Incremental renderer for streamed text. A line is held until its
/// newline arrives, then emitted; `finish` flushes the held partial line.
pub const Stream = struct {
    alloc: std.mem.Allocator,
    style: Style,
    pending: std.ArrayList(u8) = .empty,
    in_fence: bool = false,
    /// Kind of the last emitted line: consecutive lines of one kind
    /// (paragraph lines, list items) are printed without a gap, while a
    /// change of kind gets one blank line between blocks.
    prev: enum { none, blank, para, list, quote, other } = .none,

    pub fn init(alloc: std.mem.Allocator, style: Style) Stream {
        return .{ .alloc = alloc, .style = style };
    }

    pub fn deinit(self: *Stream) void {
        self.pending.deinit(self.alloc);
    }

    /// One stream delta. Returns text to print now; caller owns it.
    pub fn feed(self: *Stream, delta: []const u8) ![]u8 {
        try self.pending.appendSlice(self.alloc, delta);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        errdefer out.deinit();
        while (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |nl| {
            const line = self.pending.items[0..nl];
            try self.emit(&out.writer, line);
            const rest = self.pending.items.len - (nl + 1);
            std.mem.copyForwards(u8, self.pending.items[0..rest], self.pending.items[nl + 1 ..]);
            self.pending.shrinkRetainingCapacity(rest);
        }
        return out.toOwnedSlice();
    }

    /// End of message: emit the held partial line, close any open fence
    /// and forget the block state so the next message starts fresh (no
    /// blank line is owed to whatever came before it). Returns text to
    /// print now; caller owns it.
    pub fn finish(self: *Stream) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        errdefer out.deinit();
        if (self.pending.items.len > 0) {
            const line = self.pending.items;
            const copy = try self.alloc.dupe(u8, line);
            defer self.alloc.free(copy);
            self.pending.clearRetainingCapacity();
            try self.emit(&out.writer, copy);
        }
        // A fence still open at the cut gets its closing bar, so an
        // interrupted code block does not look like it runs on.
        if (self.in_fence) {
            self.in_fence = false;
            try out.writer.writeAll(self.style.dim);
            try out.writer.writeAll("│");
            try out.writer.writeAll(self.style.reset);
            try out.writer.writeAll("\n");
        }
        self.prev = .none;
        return out.toOwnedSlice();
    }

    fn emit(self: *Stream, w: *std.Io.Writer, source: []const u8) !void {
        const style = self.style;
        // The CR of a CRLF source is not content.
        const raw = try std.fmt.allocPrint(self.alloc, "{f}", .{term.visible(std.mem.trimEnd(u8, source, "\r"))});
        defer self.alloc.free(raw);
        const line = std.mem.trim(u8, raw, " \t");

        // Inside a fence only a closing fence is special; everything
        // else is verbatim body.
        if (self.in_fence) {
            if (isFence(line)) {
                self.in_fence = false;
                self.prev = .other;
                try w.writeAll(style.dim);
                try w.writeAll("│");
                try w.writeAll(style.reset);
                try w.writeAll("\n");
            } else {
                // A code body keeps its indentation.
                try w.writeAll(style.dim);
                try w.writeAll("│ ");
                try w.writeAll(style.code);
                try w.writeAll(raw);
                try w.writeAll(style.reset);
                try w.writeAll("\n");
            }
            return;
        }

        const block = classify(line);
        const kind: @TypeOf(self.prev) = switch (block) {
            .blank => .blank,
            .para => .para,
            .list => .list,
            .quote => .quote,
            else => .other,
        };
        // Separation: a source blank line always separates; a change of
        // block kind also gets a gap unless the last line was blank
        // already. Consecutive list items, paragraph lines and quote
        // lines stay tight.
        // A source blank line prints as itself (eagerly, so trailing
        // blanks before end-of-message are simply never reached).
        if (kind == .blank) {
            if (self.prev != .blank and self.prev != .none) try w.writeAll("\n");
            self.prev = .blank;
            return;
        }
        if (self.prev != .none and self.prev != .blank and kind != self.prev) {
            try w.writeAll("\n");
        }

        switch (block) {
            .blank => unreachable,
            .fence => {
                self.in_fence = true;
                try w.writeAll(style.dim);
                try w.writeAll("│");
                try w.writeAll(style.reset);
                try w.writeAll("\n");
            },
            .heading => |n| {
                try w.writeAll(style.heading);
                try w.writeAll(style.bold);
                var i: usize = 0;
                while (i < n) : (i += 1) try w.writeAll("▌");
                try w.writeAll(" ");
                try inlineText(w, style, std.mem.trim(u8, line[n..], " \t"));
                try w.writeAll(style.reset);
                try w.writeAll("\n");
            },
            .rule => {
                try w.writeAll(style.dim);
                try w.writeAll("────────");
                try w.writeAll(style.reset);
                try w.writeAll("\n");
            },
            .quote => {
                try w.writeAll(style.quote);
                try w.writeAll("┃ ");
                try inlineText(w, style, trimLeft(line[1..], "> "));
                try w.writeAll(style.reset);
                try w.writeAll("\n");
            },
            .list => |m| {
                try w.writeAll(style.dim);
                try w.writeAll(m);
                try w.writeAll(style.reset);
                try inlineText(w, style, line[m.len..]);
                try w.writeAll("\n");
            },
            .indented_code => {
                try w.writeAll(style.dim);
                try w.writeAll("│ ");
                try w.writeAll(style.code);
                try w.writeAll(line);
                try w.writeAll(style.reset);
                try w.writeAll("\n");
            },
            .para => {
                try inlineText(w, style, line);
                try w.writeAll("\n");
            },
        }
        self.prev = kind;
    }
};

/// Text with inline spans: `code`, **bold**, *italic*, __bold__, _italic_.
fn inlineText(w: *std.Io.Writer, style: Style, s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len and isPunct(s[i + 1])) {
            try w.writeAll(s[i + 1 .. i + 2]);
            i += 2;
            continue;
        }
        if (c == '`') {
            var run: usize = 0;
            while (i + run < s.len and s[i + run] == '`') : (run += 1) {}
            if (findRun(s, i + run, run)) |close| {
                try w.writeAll(style.code);
                try w.writeAll(std.mem.trim(u8, s[i + run .. close], " "));
                try w.writeAll(style.reset);
                i = close + run;
            } else {
                try w.writeAll(s[i .. i + run]);
                i += run;
            }
            continue;
        }
        if ((c == '*' or c == '_') and canOpenEmphasis(s, i)) {
            var n: usize = 1;
            while (i + n < s.len and s[i + n] == c) : (n += 1) {}
            n = @min(n, 2);
            if (findEmphasisClose(s, i + n, c, n)) |close| {
                const inner = s[i + n .. close];
                try w.writeAll(if (n == 2) style.bold else style.italic);
                try inlineText(w, style, inner);
                try w.writeAll(style.reset);
                i = close + n;
                continue;
            }
        }
        // Plain text: copy to the next interesting byte.
        const start = i;
        while (i < s.len and s[i] != '`' and s[i] != '*' and s[i] != '_' and s[i] != '\\') : (i += 1) {}
        if (i == start) i += 1; // an unmatched delimiter is literal
        try w.writeAll(s[start..i]);
    }
}

fn isPunct(c: u8) bool {
    return std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ';
}

/// Find a run of exactly `run` backticks starting at or after `from`.
fn findRun(s: []const u8, from: usize, run: usize) ?usize {
    var i = from;
    while (i < s.len) {
        if (s[i] != '`') {
            i += 1;
            continue;
        }
        var k: usize = 0;
        while (i + k < s.len and s[i + k] == '`') : (k += 1) {}
        if (k == run) return i;
        i += k;
    }
    return null;
}

/// A `*`/`_` can open emphasis: not followed by whitespace, and `_` must
/// not sit inside a word (snake_case stays literal).
fn canOpenEmphasis(s: []const u8, i: usize) bool {
    if (i + 1 >= s.len or std.ascii.isWhitespace(s[i + 1])) return false;
    if (s[i] == '_' and i > 0 and std.ascii.isAlphanumeric(s[i - 1])) return false;
    return true;
}

/// The closing delimiter: `n` of `c`, preceded by non-whitespace, and
/// for `_` not inside a word.
fn findEmphasisClose(s: []const u8, from: usize, c: u8, n: usize) ?usize {
    var i = from;
    while (i + n <= s.len) : (i += 1) {
        if (s[i] != c) continue;
        if (i > 0 and std.ascii.isWhitespace(s[i - 1])) continue;
        var k: usize = 0;
        while (i + k < s.len and s[i + k] == c) : (k += 1) {}
        if (k < n) {
            i += k - 1;
            continue;
        }
        if (c == '_' and i + k < s.len and std.ascii.isAlphanumeric(s[i + k])) continue;
        return i;
    }
    return null;
}

// ---- tests -------------------------------------------------------------

const testing = std.testing;

fn expectRender(expected: []const u8, doc: []const u8) !void {
    const got = try render(testing.allocator, default_style, doc);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "render: headings, rules, quotes and paragraphs keep their shape as plain text" {
    try expectRender(
        "▌ Title\n" ++
            "\n" ++
            "Body line one\n" ++
            "Body line two\n" ++
            "\n" ++
            "────────\n" ++
            "\n" ++
            "┃ quoted\n",
        "# Title\n\nBody line one\nBody line two\n\n---\n\n> quoted\n",
    );
}

test "render: a fenced block is verbatim — no inline parsing, markers dim, closed by finish" {
    try expectRender(
        "│\n" ++
            "│ **not bold** `x`\n" ++
            "│\n" ++
            "\n" ++
            "after\n",
        "```zig\n**not bold** `x`\n```\n\nafter\n",
    );
    // A fence left open at the end of a message does not swallow text;
    // it is closed so the block visibly ends with the message.
    try expectRender("│\n│ code\n│\n", "```\ncode\n");
}

test "render: lists carry their marker and are separated from surrounding text" {
    try expectRender(
        "intro\n" ++
            "\n" ++
            "- one\n" ++
            "- two\n" ++
            "\n" ++
            "outro\n",
        "intro\n- one\n- two\noutro\n",
    );
    try expectRender(
        "1. first\n" ++
            "2. second\n",
        "1. first\n2. second\n",
    );
    // "* " is a list, "*word*" is emphasis in a paragraph.
    try expectRender("* a\n\nb c\n", "* a\n\nb *c*\n");
}

test "render: inline code, bold and italic; unmatched delimiters stay literal" {
    const st = Style{ .code = "\x1b[36m", .bold = "\x1b[1m", .italic = "\x1b[3m", .reset = "\x1b[0m" };
    const got = try render(testing.allocator, st, "a `b` **c** *d* e * f _g_ snake_case `x\n");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        "a \x1b[36mb\x1b[0m \x1b[1mc\x1b[0m \x1b[3md\x1b[0m e * f \x1b[3mg\x1b[0m snake_case `x\n",
        got,
    );
    // Double backticks wrap a span containing a backtick.
    try expectRender("a `b` c\n", "a `` `b` `` c\n");
}

test "Stream: a partial line is held until its newline, then released" {
    var s = Stream.init(testing.allocator, default_style);
    defer s.deinit();
    const a = try s.feed("# Hea");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("", a);
    const b = try s.feed("ding\nbo");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("▌ Heading\n", b);
    const c = try s.finish();
    defer testing.allocator.free(c);
    // A heading and the paragraph after it are separate blocks.
    try testing.expectEqualStrings("\nbo\n", c);
}

test "Stream: finish forgets the previous message — no gap before the next" {
    var s = Stream.init(testing.allocator, default_style);
    defer s.deinit();
    const a = try s.feed("para one\n");
    defer testing.allocator.free(a);
    const a_end = try s.finish();
    defer testing.allocator.free(a_end);
    const b = try s.feed("# next\n");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("para one\n", a);
    try testing.expectEqualStrings("", a_end);
    try testing.expectEqualStrings("▌ next\n", b);
}

test "Stream: fence state survives deltas split anywhere" {
    var s = Stream.init(testing.allocator, default_style);
    defer s.deinit();
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(testing.allocator);
    const doc = "```\n*a*\n```\n*b*\n";
    // One byte at a time: the worst case for any line-based splitter.
    for (doc) |ch| {
        const piece = try s.feed(&.{ch});
        defer testing.allocator.free(piece);
        try all.appendSlice(testing.allocator, piece);
    }
    const tail = try s.finish();
    defer testing.allocator.free(tail);
    try all.appendSlice(testing.allocator, tail);
    try testing.expectEqualStrings("│\n│ *a*\n│\n\nb\n", all.items);
}

test "render: a fenced body keeps its indentation — only a closing fence is trimmed" {
    try expectRender(
        "│\n" ++
            "│ if (x) {\n" ++
            "│     f();\n" ++
            "│ }\n" ++
            "│\n",
        "```\nif (x) {\n    f();\n}\n```\n",
    );
    // A fence closed after trailing spaces still closes.
    try expectRender("│\n│ x\n│\n", "```\nx\n```   \n");
}

test "Stream: finish releases an interrupted partial line and resets block state" {
    var s = Stream.init(testing.allocator, default_style);
    defer s.deinit();
    // Interrupted mid-line, inside a fence: what arrived must print, the
    // fence must close, and the next message must start clean.
    const a = try s.feed("```\nfn a");
    defer testing.allocator.free(a);
    const cut = try s.finish();
    defer testing.allocator.free(cut);
    const b = try s.feed("# next\n");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("│\n", a);
    try testing.expectEqualStrings("│ fn a\n│\n", cut);
    try testing.expectEqualStrings("▌ next\n", b);
}

test "Stream: an empty message between two paragraphs adds no gap and keeps them one block" {
    var s = Stream.init(testing.allocator, default_style);
    defer s.deinit();
    const a = try s.feed("step one\n");
    defer testing.allocator.free(a);
    const gap = try s.finish();
    defer testing.allocator.free(gap);
    const b = try s.feed("step two\n");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("", gap);
    try testing.expectEqualStrings("step two\n", b);
}

test "render: a CRLF source is two tight paragraph lines, no stray CR" {
    try expectRender("one\ntwo\n", "one\r\ntwo\r\n");
}

test "codeBlock: a fence-shaped block exactly as tall as its body; indentation verbatim" {
    const one = try codeBlock(testing.allocator, default_style, "ls -la\n");
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("│\n│ ls -la\n│\n", one);

    const many = try codeBlock(testing.allocator, default_style, "cd x && {\n    run;\n}\n");
    defer testing.allocator.free(many);
    try testing.expectEqualStrings("│\n│ cd x && {\n│     run;\n│ }\n│\n", many);

    // Empty: a closed bar with nothing between.
    const none = try codeBlock(testing.allocator, default_style, "");
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("│\n│\n", none);

    // Styled: the bar is dim, the body is code, each line resets.
    const st = Style{ .dim = "\x1b[2m", .code = "\x1b[36m", .reset = "\x1b[0m" };
    const styled = try codeBlock(testing.allocator, st, "a\nb\n");
    defer testing.allocator.free(styled);
    try testing.expectEqualStrings("\x1b[2m│\x1b[0m\n\x1b[2m│ \x1b[36ma\x1b[0m\n\x1b[2m│ \x1b[36mb\x1b[0m\n\x1b[2m│\x1b[0m\n", styled);
}

test "userBlock: chevron, continuation lines aligned, own colour" {
    const one = try userBlock(testing.allocator, default_style, "fix the bug");
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("❯ fix the bug\n", one);

    const multi = try userBlock(testing.allocator, default_style, "line one\nline two\n");
    defer testing.allocator.free(multi);
    try testing.expectEqualStrings("❯ line one\n  line two\n", multi);

    const st = Style{ .user = "\x1b[1;96m", .reset = "\x1b[0m" };
    const styled = try userBlock(testing.allocator, st, "go");
    defer testing.allocator.free(styled);
    try testing.expectEqualStrings("\x1b[1;96m❯ go\x1b[0m\n", styled);
}
