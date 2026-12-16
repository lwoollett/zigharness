//! Terminal primitives for the inline UI: a process-wide streaming stdout
//! writer, raw mode, polled stdin, a key decoder (UTF-8, CSI/SS3
//! sequences, bracketed paste) and a single-line editor. No rendering
//! policy lives here.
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
    pub const yellow = "\x1b[33m";
    pub const magenta = "\x1b[35m";
    /// Erase from the cursor to the end of the line, then return to column 0.
    pub const clear_line = "\r\x1b[K";
    pub const paste_on = "\x1b[?2004h";
    pub const paste_off = "\x1b[?2004l";
    pub fn column(n: usize, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[{d}G", .{n}) catch "";
    }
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
    unknown,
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
                        const key: ?Key = csiKey(b[2..i], b[i]);
                        if (key) |k| try out.append(alloc, k) else if (std.mem.eql(u8, b[2..i], "200")) self.in_paste = true else try out.append(alloc, .unknown);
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

    fn csiKey(params: []const u8, final: u8) ?Key {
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

/// Display columns of `buf[0..byte_idx]`: one per code point. Embedded
/// newlines render as the one-column "⏎".
pub fn columnsBefore(buf: []const u8, byte_idx: usize) usize {
    var n: usize = 0;
    for (buf[0..byte_idx]) |c| {
        if (c & 0xC0 != 0x80) n += 1;
    }
    return n;
}

/// Copy up to `max_cols` code points of `buf` starting at code point
/// `start_col` to `w`, rendering newlines as "⏎". Returns columns written.
pub fn writeWindowed(w: *std.Io.Writer, buf: []const u8, start_col: usize, max_cols: usize) !usize {
    var col: usize = 0;
    var written: usize = 0;
    var i: usize = 0;
    while (i < buf.len and written < max_cols) {
        const start = i;
        i = nextStart(buf, i);
        if (col < start_col) {
            col += 1;
            continue;
        }
        if (buf[start] == '\n') {
            try w.writeAll("⏎");
        } else {
            try w.writeAll(buf[start..i]);
        }
        written += 1;
        col += 1;
    }
    return written;
}

/// The first `max_cols` code points of `buf` (a prefix that fits a
/// column budget without splitting a code point).
pub fn cutColumns(buf: []const u8, max_cols: usize) []const u8 {
    var i: usize = 0;
    var col: usize = 0;
    while (i < buf.len and col < max_cols) {
        i = nextStart(buf, i);
        col += 1;
    }
    return buf[0..i];
}

// ---- terminal mode ------------------------------------------------------

extern "c" fn ioctl(fd: std.posix.fd_t, request: c_ulong, ...) c_int;

pub fn terminalWidth() ?usize {
    var ws: std.posix.winsize = undefined;
    if (ioctl(1, @intCast(std.posix.T.IOCGWINSZ), &ws) != 0) return null;
    return if (ws.col == 0) null else ws.col;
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
