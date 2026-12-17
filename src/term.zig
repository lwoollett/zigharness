//! Terminal primitives for the inline UI: a process-wide streaming stdout
//! writer, raw mode, polled stdin, a key decoder (UTF-8, CSI/SS3
//! sequences, bracketed paste), a single-line editor, column widths and a
//! block of rows redrawn in place. No rendering policy lives here.
const std = @import("std");

// ---- stdout -------------------------------------------------------------

var stdout_fw: ?std.Io.File.Writer = null;
var stdout_buf: [8192]u8 = undefined;

/// Streaming stdout for the whole process. `File.writer()` is POSITIONAL
/// (each fresh writer starts at offset 0 and overwrites redirected
/// output), so one streaming writer serves the process lifetime.
pub fn writeOut(io: std.Io, bytes: []const u8) !void {
    if (stdout_fw == null) stdout_fw = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    const w = &stdout_fw.?.interface;
    try w.writeAll(bytes);
    try w.flush();
}

pub const ansi = struct {
    pub const reset = "\x1b[0m";
    pub const bold = "\x1b[1m";
    pub const dim = "\x1b[2m";
    pub const red = "\x1b[31m";
    pub const magenta = "\x1b[35m";
    /// Erase from the cursor to the end of the line, then return to column 0.
    pub const clear_line = "\r\x1b[K";
    pub const paste_on = "\x1b[?2004h";
    pub const paste_off = "\x1b[?2004l";
    /// Around a frame: the terminal shows it when it is complete. One that
    /// does not know these ignores them.
    pub const frame_begin = "\x1b[?2026h";
    pub const frame_end = "\x1b[?2026l";
    /// The kitty keyboard protocol: push "disambiguate | report event
    /// types" so a key with modifiers arrives as one CSI-u frame carrying
    /// press or release, pop it on exit. A terminal without it ignores
    /// both (it may print a stray `=` or `<`; see `keysSupported`).
    pub const keys_push = "\x1b[>3u";
    pub const keys_pop = "\x1b[<u";
    /// Ask which flags the terminal has set; the reply is `CSI ? flags u`.
    pub const keys_query = "\x1b[?u";
    /// The reply's shape, as the decoder sees it after `CSI`.
    pub const keys_reply = "?";
};

/// Text from outside (the model, a tool, a server) on its way to the
/// terminal: see `visible`.
pub const Visible = struct {
    text: []const u8,

    pub fn format(self: Visible, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const t = self.text;
        var written: usize = 0;
        var i: usize = 0;
        while (i < t.len) {
            const n = controlLen(t[i..]);
            if (n == 0) {
                i += 1;
                continue;
            }
            try w.writeAll(t[written..i]);
            if (n > 1) {
                try w.print("<U+{X:0>4}>", .{std.unicode.utf8Decode(t[i..][0..n]) catch 0xFFFD});
            } else if (t[i] != '\r' or i + 1 == t.len or t[i + 1] != '\n') {
                try w.writeAll(&.{ '^', t[i] ^ 0x40 });
            } // else a CRLF line end: the newline says it all
            i += n;
            written = i;
        }
        try w.writeAll(t[written..]);
    }

    /// Length of the character at the start of `t` when it is one that
    /// acts on the terminal, else 0.
    fn controlLen(t: []const u8) usize {
        return switch (t[0]) {
            '\n', '\t' => 0,
            0...8, 11...31, 0x7f => 1,
            // U+0080..9F: CSI and its kin as one character.
            0xC2 => if (t.len > 1 and t[1] >= 0x80 and t[1] <= 0x9F) 2 else 0,
            // U+202A..2E and U+2066..69: overrides of the text direction.
            0xE2 => if (t.len > 2 and (t[1] == 0x80 and t[2] >= 0xAA and t[2] <= 0xAE or
                t[1] == 0x81 and t[2] >= 0xA6 and t[2] <= 0xA9)) 3 else 0,
            else => 0,
        };
    }
};

/// For `{f}`: `text` with every control character but newline and tab
/// spelled out (`^[` for ESC), so that all of it can be read and none of
/// it acts. Printed raw, a command could erase or reorder the part of
/// itself that matters before anyone sees it.
pub fn visible(text: []const u8) Visible {
    return .{ .text = text };
}

/// `text` as it may be printed and measured: control characters spelled
/// out, tabs as spaces.
pub fn clean(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const seen = try std.fmt.allocPrint(alloc, "{f}", .{visible(text)});
    defer alloc.free(seen);
    return std.mem.replaceOwned(u8, alloc, seen, "\t", "    ");
}

/// `clean`, for text that has one row to itself.
pub fn oneLine(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try clean(alloc, text);
    std.mem.replaceScalar(u8, out, '\n', ' ');
    return out;
}

// ---- keys ---------------------------------------------------------------

pub const Key = union(enum) {
    char: u21,
    enter,
    /// alt+enter: a newline inside the prompt rather than submit.
    alt_enter,
    backspace,
    delete,
    /// Tab: the slash menu's complete key.
    tab,
    left,
    right,
    home,
    end,
    up,
    down,
    pgup,
    pgdn,
    esc,
    /// Ctrl plus the given letter ('a'..'z').
    ctrl: u8,
    /// Bracketed-paste payload; owned by the receiver.
    paste: []u8,
    /// A key with its modifiers, press or release, as the kitty
    /// keyboard protocol reports it (`CSI code ; mods [:event] u`):
    /// the only way a terminal can say a chord was let go.
    chord: Chord,
    unknown,
};

/// One key event as CSI u reports it. `code` is the key's code point
/// (a letter's lower-case one, `13` enter, `9` tab, `32` space, `27`
/// escape, `57344 + n` for `f<n>`), not a name, so comparing is cheap.
pub const Chord = struct {
    code: u21,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    release: bool = false,

    /// The key this frame would have been without the protocol. Under it
    /// the terminal sends ctrl+c and the like ONLY as CSI u, so a chord
    /// nobody claims must still be that key. Null for a release, and for
    /// one the legacy encoding gave no meaning here.
    pub fn plain(c: Chord) ?Key {
        if (c.release) return null;
        switch (c.code) {
            13 => return if (c.alt or c.shift) .alt_enter else .enter,
            9 => return if (c.ctrl or c.alt or c.shift) null else .tab,
            27 => return .esc,
            8, 127 => return if (c.alt) null else .backspace,
            else => {},
        }
        if (c.alt) return null;
        if (c.ctrl) return switch (c.code) {
            // These share a byte with another key in the legacy encoding.
            'h' => .backspace,
            'i' => .tab,
            'm' => .enter,
            '[' => .esc,
            'a'...'g', 'j'...'l', 'n'...'z' => .{ .ctrl = @intCast(c.code) },
            else => null,
        };
        // Private use: the protocol's numbers for keys without a character.
        if (c.code >= 57344 and c.code <= 63743) return null;
        if (c.code < 0x20 or (c.code >= 0x80 and c.code <= 0x9f)) return null;
        if (c.shift and c.code != ' ') return null;
        return .{ .char = c.code };
    }
};

/// Incremental decoder for raw-mode stdin. ESC also prefixes every
/// sequence, so a lone ESC is only settled by `poll` once no further
/// bytes arrived in the same read.
pub const KeyDecoder = struct {
    pending: std.ArrayList(u8) = .empty,
    paste: std.ArrayList(u8) = .empty,
    in_paste: bool = false,

    pub fn deinit(self: *KeyDecoder, alloc: std.mem.Allocator) void {
        self.pending.deinit(alloc);
        self.paste.deinit(alloc);
    }

    /// Feed raw bytes; each complete key is appended to `out`.
    pub fn feed(self: *KeyDecoder, alloc: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(Key)) !void {
        try self.pending.appendSlice(alloc, bytes);
        const p = self.pending.items;
        var used: usize = 0;
        while (used < p.len) {
            const n = try self.decode(alloc, p[used..], out);
            if (n == 0) break; // incomplete sequence: wait for more bytes
            used += n;
        }
        if (used > 0) {
            std.mem.copyForwards(u8, p[0 .. p.len - used], p[used..]);
            self.pending.shrinkRetainingCapacity(p.len - used);
        }
    }

    /// Settle a pending lone ESC. Call when a poll read returned no bytes.
    pub fn poll(self: *KeyDecoder, alloc: std.mem.Allocator, out: *std.ArrayList(Key)) !void {
        if (self.in_paste or self.pending.items.len != 1 or self.pending.items[0] != 0x1b) return;
        self.pending.clearRetainingCapacity();
        try out.append(alloc, .esc);
    }

    /// Bytes consumed; 0 means incomplete. Appends at most one key.
    fn decode(self: *KeyDecoder, alloc: std.mem.Allocator, b: []const u8, out: *std.ArrayList(Key)) !usize {
        if (self.in_paste) {
            const marker = "\x1b[201~";
            if (std.mem.indexOf(u8, b, marker)) |end| {
                try self.paste.appendSlice(alloc, b[0..end]);
                self.paste.shrinkRetainingCapacity(unifyLineEnds(self.paste.items));
                self.in_paste = false;
                try out.append(alloc, .{ .paste = try self.paste.toOwnedSlice(alloc) });
                return end + marker.len;
            }
            // Missing the marker would swallow every later key, so hold
            // back what may be the first part of it until the rest comes.
            var keep = @min(b.len, marker.len - 1);
            while (!std.mem.startsWith(u8, marker, b[b.len - keep ..])) keep -= 1;
            try self.paste.appendSlice(alloc, b[0 .. b.len - keep]);
            return b.len - keep;
        }
        switch (b[0]) {
            0x1b => {
                if (b.len == 1) return 0;
                switch (b[1]) {
                    '[' => {
                        if (b.len == 2) return 0;
                        var i: usize = 2;
                        while (i < b.len and !(b[i] >= 0x40 and b[i] <= 0x7e)) : (i += 1) {}
                        if (i >= b.len) return 0;
                        const params = b[2..i];
                        const key: ?Key = csiKey(params, b[i]);
                        if (key) |k| {
                            try out.append(alloc, k);
                        } else if (std.mem.eql(u8, params, "200")) {
                            self.in_paste = true;
                        } else if (b[i] == 'u' and params.len > 0 and std.ascii.isDigit(params[0])) {
                            // A CSI-u key frame: code, then modifiers,
                            // then the event type after a colon.
                            try out.append(alloc, csiU(params) orelse .unknown);
                        } else {
                            try out.append(alloc, .unknown);
                        }
                        return i + 1;
                    },
                    'O' => {
                        if (b.len == 2) return 0;
                        const key: ?Key = switch (b[2]) {
                            'A' => .up,
                            'B' => .down,
                            'C' => .right,
                            'D' => .left,
                            'H' => .home,
                            'F' => .end,
                            else => null,
                        };
                        try out.append(alloc, key orelse .unknown);
                        return 3;
                    },
                    '\r', '\n' => {
                        try out.append(alloc, .alt_enter);
                        return 2;
                    },
                    // ctrl+alt+letter where the protocol is not spoken:
                    // ESC, then the control byte.
                    0x01...0x07, 0x0b...0x0c, 0x0e...0x1a => {
                        try out.append(alloc, .{ .chord = .{ .code = b[1] + 'a' - 1, .ctrl = true, .alt = true } });
                        return 2;
                    },
                    else => {
                        try out.append(alloc, .unknown);
                        return 2;
                    },
                }
            },
            '\r' => {
                try out.append(alloc, .enter);
                return 1;
            },
            '\n' => {
                try out.append(alloc, .{ .ctrl = 'j' });
                return 1;
            },
            0x7f, 0x08 => {
                try out.append(alloc, .backspace);
                return 1;
            },
            '\t' => {
                try out.append(alloc, .tab);
                return 1;
            },
            0x01...0x07, 0x0b...0x0c, 0x0e...0x1a => {
                try out.append(alloc, .{ .ctrl = b[0] + 'a' - 1 });
                return 1;
            },
            else => {
                const len = std.unicode.utf8ByteSequenceLength(b[0]) catch {
                    try out.append(alloc, .unknown);
                    return 1;
                };
                if (b.len < len) return 0;
                const cp = std.unicode.utf8Decode(b[0..len]) catch {
                    try out.append(alloc, .unknown);
                    return 1;
                };
                try out.append(alloc, .{ .char = cp });
                return len;
            },
        }
    }

    /// `CSI <params> u`: the kitty keyboard protocol's key frame. The
    /// reply to a flags query (`CSI ? flags u`) is not a key: the
    /// decoder drops it by returning `unknown`, which the UI ignores.
    fn csiU(params: []const u8) ?Key {
        var it = std.mem.splitScalar(u8, params, ';');
        const code_str = it.next() orelse return null;
        const code = std.fmt.parseInt(u21, code_str, 10) catch return null;
        var c = Chord{ .code = code };
        if (it.next()) |mods_str| {
            var mit = std.mem.splitScalar(u8, mods_str, ':');
            // Up to 1+255: caps and num lock are bits here too.
            const bits = std.fmt.parseInt(u16, mit.next() orelse "1", 10) catch return null;
            const m = bits -| 1;
            c.shift = m & 1 != 0;
            c.alt = m & 2 != 0;
            c.ctrl = m & 4 != 0;
            if (mit.next()) |ev| {
                const kind = std.fmt.parseInt(u8, ev, 10) catch 1;
                c.release = kind == 3;
                if (kind == 2) return .unknown; // a repeat: the press stands
            }
        }
        return .{ .chord = c };
    }

    /// Many terminals paste a line end as CR, the key that enters one.
    /// Returns the new length.
    fn unifyLineEnds(text: []u8) usize {
        var n: usize = 0;
        var after_cr = false;
        for (text) |c| {
            if (c != '\n' or !after_cr) {
                text[n] = if (c == '\r') '\n' else c;
                n += 1;
            }
            after_cr = c == '\r';
        }
        return n;
    }

    /// `params` may carry modifiers and an event type (`1;1:3`): a release
    /// is not a second press, and a repeat is one.
    fn csiKey(all_params: []const u8, final: u8) ?Key {
        var fields = std.mem.splitScalar(u8, all_params, ';');
        const params = fields.first();
        const mods = fields.next() orelse "";
        const key = csiKeyName(params, final) orelse return null;
        if (std.mem.endsWith(u8, mods, ":3")) return .unknown;
        return key;
    }

    fn csiKeyName(params: []const u8, final: u8) ?Key {
        return switch (final) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            '~' => if (std.mem.eql(u8, params, "3")) .delete else if (std.mem.eql(u8, params, "5")) .pgup else if (std.mem.eql(u8, params, "6")) .pgdn else if (std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7") or std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8")) @as(?Key, if (params[0] == '1' or params[0] == '7') .home else .end) else null,
            else => null,
        };
    }
};

// ---- input line ---------------------------------------------------------

/// One editable line with history. Offsets are byte positions into `buf`;
/// motion is by UTF-8 code point.
pub const Input = struct {
    buf: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    history: std.ArrayList([]u8) = .empty,
    /// Position while browsing; `history.items.len` means "a new line".
    hist: usize = 0,
    draft: ?[]u8 = null,

    pub fn deinit(self: *Input, alloc: std.mem.Allocator) void {
        self.buf.deinit(alloc);
        for (self.history.items) |h| alloc.free(h);
        self.history.deinit(alloc);
        if (self.draft) |d| alloc.free(d);
    }

    pub fn insert(self: *Input, alloc: std.mem.Allocator, text: []const u8) !void {
        try self.buf.insertSlice(alloc, self.cursor, text);
        self.cursor += text.len;
        self.hist = self.history.items.len;
    }

    pub fn backspace(self: *Input) void {
        if (self.cursor == 0) return;
        const start = prevStart(self.buf.items, self.cursor);
        self.remove(start, self.cursor);
    }

    pub fn delete(self: *Input) void {
        if (self.cursor >= self.buf.items.len) return;
        self.remove(self.cursor, nextStart(self.buf.items, self.cursor));
    }

    pub fn left(self: *Input) void {
        if (self.cursor > 0) self.cursor = prevStart(self.buf.items, self.cursor);
    }

    pub fn right(self: *Input) void {
        if (self.cursor < self.buf.items.len) self.cursor = nextStart(self.buf.items, self.cursor);
    }

    pub fn killToEnd(self: *Input) void {
        self.buf.shrinkRetainingCapacity(self.cursor);
    }

    /// Delete the word before the cursor (whitespace-delimited).
    pub fn killWordBefore(self: *Input) void {
        var i = self.cursor;
        while (i > 0 and std.ascii.isWhitespace(self.buf.items[i - 1])) : (i -= 1) {}
        while (i > 0 and !std.ascii.isWhitespace(self.buf.items[i - 1])) : (i -= 1) {}
        self.remove(i, self.cursor);
    }

    /// An empty line; ↑ starts again from the newest entry.
    pub fn clear(self: *Input) void {
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
        self.hist = self.history.items.len;
    }

    /// Submit: the line (owned by the caller) is pushed to history.
    pub fn take(self: *Input, alloc: std.mem.Allocator) ![]u8 {
        const line = try alloc.dupe(u8, self.buf.items);
        if (line.len > 0) try self.history.append(alloc, try alloc.dupe(u8, line));
        self.clear();
        if (self.draft) |d| alloc.free(d);
        self.draft = null;
        return line;
    }

    pub fn historyUp(self: *Input, alloc: std.mem.Allocator) !void {
        if (self.hist == 0 or self.history.items.len == 0) return;
        if (self.hist == self.history.items.len) {
            if (self.draft) |d| alloc.free(d);
            self.draft = try alloc.dupe(u8, self.buf.items);
        }
        self.hist -= 1;
        self.setLine(self.history.items[self.hist]);
    }

    pub fn historyDown(self: *Input) void {
        if (self.hist >= self.history.items.len) return;
        self.hist += 1;
        if (self.hist == self.history.items.len) {
            self.setLine(self.draft orelse "");
        } else {
            self.setLine(self.history.items[self.hist]);
        }
    }

    /// The line is a history entry as ↑/↓ brought it back, not edited.
    pub fn recalled(self: *const Input) bool {
        return self.hist < self.history.items.len and std.mem.eql(u8, self.buf.items, self.history.items[self.hist]);
    }

    fn setLine(self: *Input, text: []const u8) void {
        self.buf.clearRetainingCapacity();
        self.buf.appendSliceAssumeCapacity(text);
        self.cursor = self.buf.items.len;
    }

    fn remove(self: *Input, start: usize, end: usize) void {
        const n = end - start;
        std.mem.copyForwards(u8, self.buf.items[start..], self.buf.items[end..]);
        self.buf.shrinkRetainingCapacity(self.buf.items.len - n);
        self.cursor = start;
    }
};

fn prevStart(buf: []const u8, cursor: usize) usize {
    var i = cursor - 1;
    while (i > 0 and buf[i] & 0xC0 == 0x80) : (i -= 1) {}
    return i;
}

fn nextStart(buf: []const u8, cursor: usize) usize {
    var i = cursor + 1;
    while (i < buf.len and buf[i] & 0xC0 == 0x80) : (i += 1) {}
    return i;
}

/// The part of a line being edited that a row of `room` columns shows: the
/// cursor is always in it. `col` is the cursor's column there, from 0.
pub const View = struct { text: []const u8, col: usize };

pub fn view(buf: []const u8, cursor: usize, room: usize) View {
    // Back from the cursor as far as fits, with a column left for it.
    var from = cursor;
    var col: usize = 0;
    while (from > 0) {
        const start = prevStart(buf, from);
        const n = charColumns(buf[start..from]);
        if (col + n >= room) break;
        col += n;
        from = start;
    }
    return .{ .text = buf[from .. cursor + cutColumns(buf[cursor..], room -| col).len], .col = col };
}

/// For `{f}`: text being edited, on one row. A line end, a tab and any
/// other control character are one sign each, a column wide.
pub const OneRow = struct {
    text: []const u8,

    pub fn format(self: OneRow, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var i: usize = 0;
        while (i < self.text.len) {
            const char = self.text[i..nextStart(self.text, i)];
            try w.writeAll(switch (char[0]) {
                '\n' => "⏎",
                '\t' => "⇥",
                else => if (Visible.controlLen(char) > 0) "\u{FFFD}" else char,
            });
            i += char.len;
        }
    }
};

/// The start of `buf` that fits in `max_cols` columns, whole characters
/// only.
pub fn cutColumns(buf: []const u8, max_cols: usize) []const u8 {
    var i: usize = 0;
    var col: usize = 0;
    while (i < buf.len) {
        const end = nextStart(buf, i);
        col += charColumns(buf[i..end]);
        if (col > max_cols) break;
        i = end;
    }
    return buf[0..i];
}

// ---- columns and rows ---------------------------------------------------

/// Characters two columns wide: East Asian scripts, and the emoji that are
/// drawn as pictures without being asked to.
const wide = [_][2]u21{
    .{ 0x1100, 0x115F },   .{ 0x231A, 0x231B },   .{ 0x2329, 0x232A },   .{ 0x23E9, 0x23EC },   .{ 0x23F0, 0x23F0 },   .{ 0x23F3, 0x23F3 },
    .{ 0x25FD, 0x25FE },   .{ 0x2614, 0x2615 },   .{ 0x2648, 0x2653 },   .{ 0x267F, 0x267F },   .{ 0x2693, 0x2693 },   .{ 0x26A1, 0x26A1 },
    .{ 0x26AA, 0x26AB },   .{ 0x26BD, 0x26BE },   .{ 0x26C4, 0x26C5 },   .{ 0x26CE, 0x26CE },   .{ 0x26D4, 0x26D4 },   .{ 0x26EA, 0x26EA },
    .{ 0x26F2, 0x26F3 },   .{ 0x26F5, 0x26F5 },   .{ 0x26FA, 0x26FA },   .{ 0x26FD, 0x26FD },   .{ 0x2705, 0x2705 },   .{ 0x270A, 0x270B },
    .{ 0x2728, 0x2728 },   .{ 0x274C, 0x274C },   .{ 0x274E, 0x274E },   .{ 0x2753, 0x2755 },   .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },
    .{ 0x27B0, 0x27B0 },   .{ 0x27BF, 0x27BF },   .{ 0x2B1B, 0x2B1C },   .{ 0x2B50, 0x2B50 },   .{ 0x2B55, 0x2B55 },   .{ 0x2E80, 0x303E },
    .{ 0x3041, 0xA4CF },   .{ 0xA960, 0xA97F },   .{ 0xAC00, 0xD7A3 },   .{ 0xF900, 0xFAFF },   .{ 0xFE10, 0xFE19 },   .{ 0xFE30, 0xFE6F },
    .{ 0xFF00, 0xFF60 },   .{ 0xFFE0, 0xFFE6 },   .{ 0x1F004, 0x1F004 }, .{ 0x1F0CF, 0x1F0CF }, .{ 0x1F18E, 0x1F18E }, .{ 0x1F191, 0x1F19A },
    .{ 0x1F200, 0x1FAFF }, .{ 0x20000, 0x3FFFD },
};

/// Marks drawn over the character before them, joiners and skin tones: no
/// column.
const zero = [_][2]u21{
    .{ 0x0300, 0x036F },   .{ 0x1AB0, 0x1AFF }, .{ 0x1DC0, 0x1DFF }, .{ 0x200B, 0x200F },
    .{ 0x20D0, 0x20FF },   .{ 0xFE00, 0xFE0E }, .{ 0xFE20, 0xFE2F }, .{ 0x1F3FB, 0x1F3FF },
    .{ 0xE0100, 0xE01EF },
};

/// Columns one character takes on the terminal. An emoji made of several
/// can come out too wide: terminals differ there, and a row cut a little
/// early does no harm.
fn charColumns(char: []const u8) usize {
    if (char.len == 1) return 1;
    if (!std.unicode.utf8ValidateSlice(char)) return char.len;
    const c = std.unicode.utf8Decode(char) catch unreachable;
    for (zero) |r| if (c >= r[0] and c <= r[1]) return 0;
    for (wide) |r| if (c >= r[0] and c <= r[1]) return 2;
    return 1;
}

/// Columns `text` takes on one row. Colour codes take none.
pub fn columns(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = (std.mem.indexOfScalarPos(u8, text, i, 'm') orelse text.len - 1) + 1;
            continue;
        }
        const end = nextStart(text, i);
        n += charColumns(text[i..end]);
        i = end;
    }
    return n;
}

/// `text` in at most `room` columns: as it is, or cut short with a `…`.
pub fn fit(alloc: std.mem.Allocator, text: []const u8, room: usize) ![]const u8 {
    if (columns(text) <= room) return text;
    return std.mem.concat(alloc, u8, &.{ cutColumns(text, room -| 1), if (room > 0) "…" else "" });
}

/// A line cut into rows, at a space where there is one in the row's second
/// half and anywhere otherwise. The space itself is left out.
pub const Wrap = struct {
    rest: ?[]const u8,

    pub fn init(line: []const u8) Wrap {
        return .{ .rest = line };
    }

    /// The next row, at most `cols` columns of it. An empty line is one
    /// empty row.
    pub fn next(self: *Wrap, cols: usize) ?[]const u8 {
        const line = self.rest orelse return null;
        var i: usize = 0;
        var col: usize = 0;
        var space: ?usize = null;
        while (i < line.len) {
            const end = nextStart(line, i);
            const n = charColumns(line[i..end]);
            // At least one character a row, however narrow: it has to end.
            if (i > 0 and col + n > cols) {
                const cut = if (line[i] == ' ') i else space orelse i;
                self.rest = line[if (line[cut] == ' ') cut + 1 else cut..];
                return line[0..cut];
            }
            if (line[i] == ' ' and col >= cols / 2) space = i;
            col += n;
            i = end;
        }
        self.rest = null;
        return line;
    }
};

// ---- rows redrawn in place ----------------------------------------------

/// Rows under the output that are redrawn in place, the cursor resting on
/// one of them. Everything above is the terminal's own scrollback. Each is
/// meant to be narrower than the window. One may turn out not to be: the
/// window was made narrower a moment ago, or the terminal has its own idea
/// of how wide a character is.
pub const Block = struct {
    rows: []const []const u8 = &.{},
    /// The cursor: its row, from the top of the block, and its column
    /// there, from 1.
    at: usize = 0,
    col: usize = 1,
    /// The window the rows are for.
    size: Size = .{},

    /// Turn what is on screen into `next`. Only the rows that differ are
    /// written, unless there are more of them or fewer.
    pub fn update(self: Block, w: *std.Io.Writer, next: Block) !void {
        var y = self.at;
        var moved = self.at != next.at or self.col != next.col;
        if (self.rows.len != next.rows.len or !std.meta.eql(self.size, next.size)) {
            try self.erase(w, next.size.cols);
            if (next.rows.len == 0) return;
            // One that is too wide wraps, as it does when the window is made
            // narrower later: `erase` counts on either.
            for (next.rows, 0..) |row, i| try w.print("{s}{s}", .{ if (i > 0) "\n" else "", row });
            y = next.rows.len - 1;
            moved = true;
        } else for (self.rows, next.rows, 0..) |old, new, i| {
            if (std.mem.eql(u8, old, new)) continue;
            try step(w, y, i);
            // Here it is cut off at the edge: if it wrapped, the rows under
            // it would no longer be where this says.
            try w.print(ansi.clear_line ++ "\x1b[?7l{s}\x1b[?7h", .{new});
            y = i;
            moved = true;
        }
        if (!moved) return;
        try step(w, y, next.at);
        try w.print("\x1b[{d}G", .{next.col});
    }

    /// Take the rows off the screen. The cursor is left where the first
    /// one began. `cols` is the width now: in a window made narrower, the
    /// terminal has wrapped the rows that no longer fit, and there are
    /// more of them to climb.
    pub fn erase(self: Block, w: *std.Io.Writer, cols: usize) !void {
        if (self.rows.len == 0) return;
        // Behind the end of a row the cursor stays with its last character.
        var up = (@min(self.col, columns(self.rows[self.at])) -| 1) / cols;
        for (self.rows[0..self.at]) |row| up += @max(1, (columns(row) + cols - 1) / cols);
        try w.writeAll("\r");
        try step(w, up, 0);
        // The first row by itself: erased together with the rest from the
        // corner of the screen, it makes tmux file a copy of the screen in
        // its history.
        try w.writeAll("\x1b[K\n\x1b[J\x1b[1A");
    }

    /// From one row to another. Down is by newline: `CUD` does nothing on
    /// the last row of the screen, where a newline makes room.
    fn step(w: *std.Io.Writer, from: usize, to: usize) !void {
        if (to < from) return w.print("\x1b[{d}A", .{from - to});
        for (from..to) |_| try w.writeAll("\n");
    }
};

// ---- terminal mode ------------------------------------------------------

extern "c" fn ioctl(fd: std.posix.fd_t, request: c_ulong, ...) c_int;

pub const Size = struct { rows: usize = 24, cols: usize = 80 };

/// Null when stdout is not a terminal, or one that does not say.
pub fn size() ?Size {
    var ws: std.posix.winsize = undefined;
    if (ioctl(1, @intCast(std.posix.T.IOCGWINSZ), &ws) != 0 or ws.col == 0) return null;
    return .{ .rows = if (ws.row == 0) 24 else ws.row, .cols = ws.col };
}

/// Raw input with output processing left intact ("\n" still renders as
/// CRLF): no echo, no canonical buffering, no signal characters (Ctrl-C
/// arrives as a key we handle), so a crash cannot leave a half-cooked line.
pub const RawMode = struct {
    saved: std.posix.termios = undefined,
    active: bool = false,

    pub fn enter(self: *RawMode) !void {
        self.saved = try std.posix.tcgetattr(0);
        var t = self.saved;
        t.lflag.ECHO = false;
        t.lflag.ICANON = false;
        t.lflag.ISIG = false;
        t.lflag.IEXTEN = false;
        t.iflag.IXON = false;
        t.iflag.ICRNL = false; // Enter is \r; Ctrl-J (\n) stays distinct
        t.iflag.BRKINT = false;
        t.cc[@backingInt(std.posix.V.MIN)] = 1;
        t.cc[@backingInt(std.posix.V.TIME)] = 0;
        try std.posix.tcsetattr(0, .FLUSH, t);
        self.active = true;
    }

    pub fn exit(self: *RawMode) void {
        if (!self.active) return;
        std.posix.tcsetattr(0, .FLUSH, self.saved) catch {};
        self.active = false;
    }
};

/// Wait up to `timeout_ms` for stdin to be readable. The tty is never
/// made non-blocking: O_NONBLOCK is a flag of the open file description
/// that a shell's 0/1/2 all share, so setting it on stdin silently made
/// stdout non-blocking too — and a large render that filled the pty
/// buffer then failed with EAGAIN (WriteFailed) instead of blocking
/// until the terminal caught up. That was the live cycle-26 crash.
pub fn waitStdinReadable(timeout_ms: i32) bool {
    var fds = [1]std.posix.pollfd{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
    _ = std.posix.poll(&fds, timeout_ms) catch return false;
    return fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0;
}

test "CSI u frames decode to chords: press, release, modifiers, repeats dropped" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var d = KeyDecoder{};
    defer d.deinit(alloc);
    var out: std.ArrayList(Key) = .empty;
    defer out.deinit(alloc);
    const feed = struct {
        fn go(dd: *KeyDecoder, a: std.mem.Allocator, o: *std.ArrayList(Key), bytes: []const u8) !void {
            o.clearRetainingCapacity();
            try dd.feed(a, bytes, o);
        }
    }.go;
    // ctrl+alt+v pressed: 118 ; 1+shift+alt+ctrl = 7 ; event 1
    try feed(&d, alloc, &out, "\x1b[118;7:1u");
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqual(Key{ .chord = .{ .code = 'v', .ctrl = true, .alt = true } }, out.items[0]);
    // released: event type 3
    try feed(&d, alloc, &out, "\x1b[118;7:3u");
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(out.items[0].chord.release);
    try testing.expect(out.items[0].chord.ctrl and out.items[0].chord.alt);
    // a repeat (2) is dropped: the press stands
    try feed(&d, alloc, &out, "\x1b[118;7:2u");
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(out.items[0] == .unknown);
    // plain enter under disambiguate mode: 13 ; no modifiers
    try feed(&d, alloc, &out, "\x1b[13u");
    try testing.expectEqual(Key{ .chord = .{ .code = 13 } }, out.items[0]);
    // shift+f2 (58+1=59... f2 = 57346), modifiers 1+shift = 2
    try feed(&d, alloc, &out, "\x1b[57346;2u");
    try testing.expectEqual(Key{ .chord = .{ .code = 57346, .shift = true } }, out.items[0]);
    // split across reads: an incomplete frame waits
    try feed(&d, alloc, &out, "\x1b[118;7");
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try feed(&d, alloc, &out, ":3u");
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(out.items[0].chord.release);
    // the flags-query reply `CSI ? flags u` is not a key
    try feed(&d, alloc, &out, "\x1b[?3u");
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(out.items[0] == .unknown);
    // caps and num lock are modifier bits too: 1 + ctrl + both = 197
    try feed(&d, alloc, &out, "\x1b[99;197u");
    try testing.expectEqual(Key{ .ctrl = 'c' }, out.items[0].chord.plain().?);
    // ctrl+alt+v where the protocol is not spoken
    try feed(&d, alloc, &out, "\x1b\x16");
    try testing.expectEqual(Key{ .chord = .{ .code = 'v', .ctrl = true, .alt = true } }, out.items[0]);
    // an arrow let go is not a second press; a repeat is one
    try feed(&d, alloc, &out, "\x1b[1;1:3A\x1b[3;1:3~\x1b[1;1:2B\x1b[3;1:2~");
    try testing.expectEqualSlices(Key, &.{ .unknown, .unknown, .down, .delete }, out.items);
    // legacy sequences still decode beside them
    try feed(&d, alloc, &out, "\x1b[A\x1b[B\x7f");
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqual(Key.up, out.items[0]);
    try testing.expectEqual(Key.down, out.items[1]);
    try testing.expectEqual(Key.backspace, out.items[2]);
}

test "a chord nobody claims is the key it would have been" {
    const testing = std.testing;
    try testing.expectEqual(Key{ .ctrl = 'c' }, (Chord{ .code = 'c', .ctrl = true }).plain().?);
    try testing.expectEqual(Key{ .ctrl = 'd' }, (Chord{ .code = 'd', .ctrl = true }).plain().?);
    try testing.expectEqual(Key.alt_enter, (Chord{ .code = 13, .alt = true }).plain().?);
    try testing.expectEqual(Key.esc, (Chord{ .code = 27 }).plain().?);
    try testing.expectEqual(Key.backspace, (Chord{ .code = 'h', .ctrl = true }).plain().?);
    try testing.expectEqual(Key{ .char = 'a' }, (Chord{ .code = 'a' }).plain().?);
    try testing.expectEqual(null, (Chord{ .code = 'c', .ctrl = true, .release = true }).plain());
    try testing.expectEqual(null, (Chord{ .code = 'v', .ctrl = true, .alt = true }).plain());
    try testing.expectEqual(null, (Chord{ .code = 57376 }).plain());
}
