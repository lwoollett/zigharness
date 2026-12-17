//! Extensions: a subprocess the harness talks to over stdio, one JSON
//! line per frame. An extension is a directory with a
//! `zigharness-ext.json` manifest and an entry it runs; what it can do
//! for the harness is a CATALOG it announces when it starts: tools the
//! model may call (named `<id>__<tool>`, as MCP tools are), slash
//! commands (`/ext <id> <command> [args]`), key chords the terminal
//! hands it (press AND release, so one can be held), and hooks
//! (session_start, turn_end, tool_result). The harness owns the
//! terminal, the model and the session; an extension owns its own
//! process and sees only what a frame carries.
//!
//! No discovery: an extension runs because ZIGHARNESS_EXTENSIONS names
//! its directory (a user-only key, like ZIGHARNESS_MCP — a cloned
//! repo's .env cannot start a program) or ~/.zigharness/extensions/
//! holds it. Everything is explicit, and a fault in one extension
//! removes its contributions and leaves the rest of the session alone.
const std = @import("std");
const llm = @import("llm.zig");
const tools = @import("tools.zig");

pub const api_version: u8 = 1;
/// A frame longer than this is an extension run wild, not a reply.
pub const max_line_bytes: usize = 4 * 1024 * 1024;
/// How long an extension may take to announce its catalog.
const start_timeout_ms: i64 = 10_000;
/// How long a call may go without a word from the extension. Any frame
/// counts, so one that reports as it works may take as long as it needs.
const call_timeout_ms: i64 = 120_000;
/// How long an extension gets to exit on its own before it is killed.
const exit_grace_ms: i64 = 2_000;

pub const ExtError = error{
    SpawnFailed,
    ProtocolError,
    BadJson,
    OutOfMemory,
    Timeout,
    Interrupted,
    /// The extension answered `ok: false`; `last_error` has its words.
    Failed,
    ManifestInvalid,
};

// ---- manifest -------------------------------------------------------------

/// What the manifest file says. All strings live in the manifest arena.
pub const Manifest = struct {
    id: []const u8,
    version: []const u8 = "0.0.0",
    /// What to run: a path relative to the manifest's directory, or the
    /// name of a program on PATH when it has no separator.
    entry: []const u8,
    dir: []const u8,
    /// Extra arguments before anything the harness appends.
    args: []const []const u8 = &.{},
};

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 32) return false;
    for (id) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-';
        if (!ok) return false;
    }
    return id[0] >= 'a' and id[0] <= 'z';
}

/// Read and validate `dir/zigharness-ext.json`. The manifest is small
/// on purpose: id, version, entry, optional args. An `entry` with a
/// slash must stay inside `dir` (no `..`, no absolute path): the
/// manifest chose the directory, and the directory is what was trusted.
pub fn loadManifest(alloc: std.mem.Allocator, io: std.Io, dir: []const u8) ExtError!Manifest {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{}) catch return error.ManifestInvalid;
    defer d.close(io);
    const text = d.readFileAlloc(io, "zigharness-ext.json", alloc, .limited(64 * 1024)) catch return error.ManifestInvalid;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{}) catch return error.ManifestInvalid;
    if (parsed != .object) return error.ManifestInvalid;
    const o = parsed.object;
    const id_v = o.get("id") orelse return error.ManifestInvalid;
    const entry_v = o.get("entry") orelse return error.ManifestInvalid;
    if (id_v != .string or entry_v != .string) return error.ManifestInvalid;
    if (!validId(id_v.string)) return error.ManifestInvalid;
    if (entry_v.string.len == 0 or std.fs.path.isAbsolute(entry_v.string)) return error.ManifestInvalid;
    var it = std.mem.splitScalar(u8, entry_v.string, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return error.ManifestInvalid;
    if (o.get("api")) |api| {
        if (api != .integer or api.integer != api_version) return error.ManifestInvalid;
    }
    var m = Manifest{
        .id = id_v.string,
        .entry = entry_v.string,
        .dir = try alloc.dupe(u8, dir),
    };
    if (o.get("version")) |v| if (v == .string) {
        m.version = v.string;
    };
    if (o.get("args")) |a| {
        if (a != .array) return error.ManifestInvalid;
        var list: std.ArrayList([]const u8) = .empty;
        for (a.array.items) |x| {
            if (x != .string) return error.ManifestInvalid;
            try list.append(alloc, x.string);
        }
        m.args = try list.toOwnedSlice(alloc);
    }
    return m;
}

/// The directories ZIGHARNESS_EXTENSIONS names (`:`-separated, as
/// PATH is) plus every directory under ~/.zigharness/extensions that
/// holds a manifest. Order: the env list first, then the user's.
pub fn discover(alloc: std.mem.Allocator, io: std.Io, home: ?[]const u8, spec: ?[]const u8, notes: ?*std.ArrayList([]const u8)) ![]Manifest {
    var out: std.ArrayList(Manifest) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    if (spec) |s| {
        var it = std.mem.splitScalar(u8, s, ':');
        while (it.next()) |raw| {
            const dir = std.mem.trim(u8, raw, " \t");
            if (dir.len == 0) continue;
            addManifest(alloc, io, &out, &seen, dir, notes);
        }
    }
    if (home) |h| {
        const root = try std.fmt.allocPrint(alloc, "{s}/.zigharness/extensions", .{h});
        // Names first, the directory closed, then each manifest probed:
        // the Threaded Io backend reuses fd numbers, and a file open
        // nested inside a live readdir hands the directory's fd back.
        var names: std.ArrayList([]const u8) = .empty;
        if (std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true })) |root_dir| {
            var rd = root_dir;
            defer rd.close(io);
            var it = rd.iterateAssumeFirstIteration();
            while (it.next(io) catch null) |entry| {
                // A symlink to a checkout is how one installs from a
                // repo; whether it leads to a manifest is checked after.
                if (entry.kind != .directory and entry.kind != .sym_link) continue;
                try names.append(alloc, try alloc.dupe(u8, entry.name));
            }
        } else |_| {}
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        for (names.items) |name| addManifest(alloc, io, &out, &seen, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, name }), notes);
    }
    return out.toOwnedSlice(alloc);
}

fn addManifest(
    alloc: std.mem.Allocator,
    io: std.Io,
    out: *std.ArrayList(Manifest),
    seen: *std.ArrayList([]const u8),
    dir: []const u8,
    notes: ?*std.ArrayList([]const u8),
) void {
    const m = loadManifest(alloc, io, dir) catch |e| {
        if (notes) |n| n.append(alloc, std.fmt.allocPrint(alloc, "extension {s}: skipped ({s})", .{ dir, @errorName(e) }) catch return) catch {};
        return;
    };
    for (seen.items) |s| if (std.mem.eql(u8, s, m.id)) {
        if (notes) |n| n.append(alloc, std.fmt.allocPrint(alloc, "extension {s}: skipped (a second one with this id)", .{m.id}) catch return) catch {};
        return;
    };
    seen.append(alloc, m.id) catch return;
    out.append(alloc, m) catch {};
}

// ---- catalog --------------------------------------------------------------

pub const Command = struct { name: []const u8, description: []const u8 };

/// A key chord an extension wants to hear: `ctrl+alt+v`, `shift+f2`.
/// The harness tells it when the chord is pressed and when it is
/// released, so a chord can be held.
pub const Chord = struct {
    /// The key itself: a letter, digit, or `f1`..`f12`, `space`, `tab`,
    /// `enter`, lower-case.
    key: []const u8,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,

    pub fn parse(alloc: std.mem.Allocator, s: []const u8) ?Chord {
        var c = Chord{ .key = "" };
        var it = std.mem.splitScalar(u8, s, '+');
        var last: []const u8 = "";
        while (it.next()) |part_raw| {
            const part = std.mem.trim(u8, part_raw, " ");
            if (part.len == 0) return null;
            if (std.ascii.eqlIgnoreCase(part, "ctrl")) {
                if (c.ctrl) return null;
                c.ctrl = true;
            } else if (std.ascii.eqlIgnoreCase(part, "alt") or std.ascii.eqlIgnoreCase(part, "meta") or std.ascii.eqlIgnoreCase(part, "option")) {
                if (c.alt) return null;
                c.alt = true;
            } else if (std.ascii.eqlIgnoreCase(part, "shift")) {
                if (c.shift) return null;
                c.shift = true;
            } else {
                if (last.len > 0) return null;
                last = part;
            }
        }
        // The key is one character, or a name: f1..f12, enter, tab, space.
        const lower_hint = std.ascii.allocLowerString(alloc, last) catch return null;
        if (keyCode(lower_hint) == null) {
            alloc.free(lower_hint);
            return null;
        }
        c.key = lower_hint;
        return c;
    }

    pub fn format(self: Chord, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.ctrl) try w.writeAll("ctrl+");
        if (self.alt) try w.writeAll("alt+");
        if (self.shift) try w.writeAll("shift+");
        try w.writeAll(self.key);
    }
};

/// The edges of a session an extension may be told about. Key chords
/// are not hooks: `keys` alone has them forwarded, as notifications.
pub const Hook = enum {
    session_start,
    turn_end,
    tool_result,

    pub fn parse(s: []const u8) ?Hook {
        inline for (std.enums.values(Hook)) |h| {
            if (std.mem.eql(u8, s, @tagName(h))) return h;
        }
        return null;
    }
};

/// The chord name for a CSI-u code point: the letter, digit, `f<n>`,
/// or a special key's name; null for one no chord can name.
pub fn keyName(alloc: std.mem.Allocator, code: u21) ?[]const u8 {
    if (code == 13) return alloc.dupe(u8, "enter") catch null;
    if (code == 9) return alloc.dupe(u8, "tab") catch null;
    if (code == 32) return alloc.dupe(u8, "space") catch null;
    if (code >= 'a' and code <= 'z') return alloc.dupe(u8, &[1]u8{@intCast(code)}) catch null;
    if (code >= '0' and code <= '9') return alloc.dupe(u8, &[1]u8{@intCast(code)}) catch null;
    if (code >= 57344 and code <= 57355) return std.fmt.allocPrint(alloc, "f{d}", .{code - 57343}) catch null;
    return null;
}

/// The code point a chord's key names, as CSI u reports it.
pub fn keyCode(name: []const u8) ?u21 {
    if (name.len == 1) {
        const c = name[0];
        if (c >= 'a' and c <= 'z' or c >= '0' and c <= '9') return c;
        return null;
    }
    if (std.mem.eql(u8, name, "enter")) return 13;
    if (std.mem.eql(u8, name, "tab")) return 9;
    if (std.mem.eql(u8, name, "space")) return 32;
    if (name[0] == 'f') {
        const n = std.fmt.parseInt(u21, name[1..], 10) catch return null;
        if (n >= 1 and n <= 12) return 57343 + n;
    }
    return null;
}

// ---- one live extension ---------------------------------------------------

/// A running extension: its process, what it offers, and the line
/// reader's carry. Strings are duped into `alloc` as they arrive.
pub const Extension = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// Null once it was closed, or for one that never started.
    child: ?std.process.Child,
    manifest: Manifest,
    tools: []llm.Tool = &.{},
    /// The extension's own name for each entry of `tools`.
    tool_names: [][]const u8 = &.{},
    commands: []Command = &.{},
    chords: []Chord = &.{},
    hooks: []Hook = &.{},
    next_id: i64 = 1,
    closed: bool = false,
    faulted: bool = false,
    /// Why it was faulted, for the UI's one line.
    why: []const u8 = "",
    interrupt: ?*std.atomic.Value(bool) = null,
    timeout_ms: i64 = start_timeout_ms,
    /// The session's directory, told to a tool with each call: the
    /// process keeps the one the harness was started in.
    cwd: []const u8 = "",
    /// Over the fields below and the process's end. The agent's thread
    /// calls tools while the UI's polls and runs commands and hooks; what
    /// either reads may be the other's.
    lock: std.Io.Mutex = .init,
    /// One frame at a time on its stdin.
    send_lock: std.Io.Mutex = .init,
    /// Calls in flight, and their responses once read.
    waiting: std.AutoHashMapUnmanaged(i64, ?std.json.Value) = .empty,
    /// When the last frame came.
    heard_ms: i64 = 0,
    /// Events the extension pushed that nobody has read yet (JSON
    /// payloads, owned here). Taken with `takeEvents`.
    inbox: std.ArrayList([]const u8) = .empty,
    /// Read from the process and not yet used up.
    carry: std.ArrayList(u8) = .empty,
    /// The words of the last `ok:false`, for the caller's message.
    last_error: []const u8 = "",

    pub fn deinit(self: *Extension) void {
        if (self.closed) return;
        self.closed = true;
        const child = &(self.child orelse return);
        const id = child.id orelse return;
        const pid: std.posix.pid_t = @intCast(id);
        // EOF on stdin is how a well-behaved extension is told to go;
        // one already gone (hung up, crashed) is only reaped. A live
        // one gets the grace period, then KILL — and the one blocking
        // wait() that follows cannot hang on a live child.
        if (child.stdin) |f| {
            f.close(self.io);
            child.stdin = null;
        }
        const deadline = nowMs(self.io) + exit_grace_ms;
        while (deinit_reap(child) == null and nowMs(self.io) < deadline) {
            (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .boot } }).sleep(self.io) catch {};
        }
        if (child.id != null) {
            std.posix.kill(pid, .KILL) catch {};
            _ = child.wait(self.io) catch {};
        }
    }

    /// The child's exit if it has exited, without waiting; null if
    /// it is still running.
    fn deinit_reap(child: *std.process.Child) ?std.process.Child.Term {
        var status: c_int = 0;
        const pid = std.c.waitpid(child.id.?, &status, std.posix.W.NOHANG);
        if (pid == 0) return null;
        child.id = null;
        if (pid < 0) return .{ .unknown = 0 };
        return std.Io.Threaded.statusToTerm(@bitCast(status));
    }

    /// Take the extension out: its contributions go with it, and the
    /// caller learns the cause, not just that something went wrong.
    pub fn fault(self: *Extension, err: ExtError) ExtError {
        if (!self.faulted) {
            self.faulted = true;
            const why: []const u8 = switch (err) {
                error.ProtocolError => "hung up or broke the protocol",
                error.Timeout => "did not answer in time",
                error.BadJson => "sent a frame that is not JSON",
                else => @errorName(err),
            };
            self.why = self.alloc.dupe(u8, why) catch why;
        }
        self.deinit();
        return err;
    }

    /// The same, for a frame that is well-formed enough to read but
    /// says something the harness cannot accept: the reason is kept.
    fn refuse(self: *Extension, why: []const u8) ExtError {
        if (!self.faulted) {
            self.faulted = true;
            self.why = self.alloc.dupe(u8, why) catch why;
        }
        self.deinit();
        return error.ProtocolError;
    }

    /// A record of one that could not start: faulted from birth, so
    /// every method skips it and the UI can say why.
    pub fn unavailable(alloc: std.mem.Allocator, io: std.Io, m: Manifest, why: []const u8) Extension {
        return .{
            .alloc = alloc,
            .io = io,
            .child = null,
            .manifest = m,
            .closed = true,
            .faulted = true,
            .why = alloc.dupe(u8, why) catch why,
        };
    }

    /// Launch the entry and read the catalog. The process inherits the
    /// harness's environment and cwd; its stderr passes through, as an
    /// MCP server's does. On any error the child is gone when this
    /// returns.
    pub fn start(alloc: std.mem.Allocator, io: std.Io, m: Manifest) ExtError!Extension {
        var argv: std.ArrayList([]const u8) = .empty;
        argv.append(alloc, entryPath(alloc, m)) catch return error.OutOfMemory;
        argv.appendSlice(alloc, m.args) catch return error.OutOfMemory;
        const child = std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .pgid = 0,
        }) catch return error.SpawnFailed;
        var self = Extension{ .alloc = alloc, .io = io, .child = child, .manifest = m };
        errdefer self.deinit();
        try self.handshake();
        return self;
    }

    /// A relative entry resolves against the manifest directory; one
    /// without a separator is a program on PATH and runs as named.
    fn entryPath(alloc: std.mem.Allocator, m: Manifest) []const u8 {
        if (std.mem.indexOfScalar(u8, m.entry, '/') == null) return m.entry;
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ m.dir, std.mem.trimStart(u8, m.entry, "./") }) catch m.entry;
    }

    /// `{"type":"hello","api":1,...}` in; the catalog out.
    fn handshake(self: *Extension) ExtError!void {
        self.timeout_ms = start_timeout_ms;
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        w.writeAll("{\"type\":\"hello\",\"api\":1,\"id\":") catch return error.OutOfMemory;
        std.json.Stringify.value(self.manifest.id, .{}, w) catch return error.OutOfMemory;
        w.writeAll(",\"version\":") catch return error.OutOfMemory;
        std.json.Stringify.value(self.manifest.version, .{}, w) catch return error.OutOfMemory;
        // This program, for an extension that runs agents of its own.
        if (std.process.executablePathAlloc(self.io, self.alloc)) |exe| {
            w.writeAll(",\"exe\":") catch return error.OutOfMemory;
            std.json.Stringify.value(exe, .{}, w) catch return error.OutOfMemory;
        } else |_| {}
        w.writeAll("}\n") catch return error.OutOfMemory;
        self.send(aw.written(), null) catch |e| return self.fault(e);
        const deadline = nowMs(self.io) + start_timeout_ms;
        const line = self.nextLine(deadline) catch |e| return self.fault(e);
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, self.alloc, line, .{}) catch return self.fault(error.BadJson);
        if (parsed != .object) return self.refuse("catalog is not an object");
        const o = parsed.object;
        const kind = o.get("type") orelse return self.refuse("no type");
        if (kind != .string or !std.mem.eql(u8, kind.string, "catalog")) return self.refuse("expected a catalog");
        if (o.get("api")) |api| if (api != .integer or api.integer != api_version) return self.refuse("api version");
        try self.readCatalog(o);
        self.timeout_ms = call_timeout_ms;
    }

    fn readCatalog(self: *Extension, o: std.json.ObjectMap) ExtError!void {
        var ts: std.ArrayList(llm.Tool) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        if (o.get("tools")) |t| {
            if (t != .array) return self.refuse("tools is not an array");
            for (t.array.items) |item| {
                if (item != .object) return self.refuse("a tool is not an object");
                const ti = item.object;
                const name_v = ti.get("name") orelse return self.refuse("a tool has no name");
                if (name_v != .string or name_v.string.len == 0 or !validId(name_v.string)) return self.refuse("a tool's name");
                const desc = if (ti.get("description")) |d| (if (d == .string) d.string else "") else "";
                var schema: []const u8 = "{\"type\":\"object\",\"properties\":{}}";
                if (ti.get("parameters")) |p| {
                    var aw: std.Io.Writer.Allocating = .init(self.alloc);
                    std.json.Stringify.value(p, .{}, &aw.writer) catch return error.OutOfMemory;
                    schema = aw.toOwnedSlice() catch return error.OutOfMemory;
                }
                ts.append(self.alloc, .{
                    .name = std.fmt.allocPrint(self.alloc, "{s}__{s}", .{ self.manifest.id, name_v.string }) catch return error.OutOfMemory,
                    .description = self.alloc.dupe(u8, desc) catch return error.OutOfMemory,
                    .parameters_json = schema,
                }) catch return error.OutOfMemory;
                names.append(self.alloc, self.alloc.dupe(u8, name_v.string) catch return error.OutOfMemory) catch return error.OutOfMemory;
            }
        }
        self.tools = ts.toOwnedSlice(self.alloc) catch return error.OutOfMemory;
        self.tool_names = names.toOwnedSlice(self.alloc) catch return error.OutOfMemory;

        var cmds: std.ArrayList(Command) = .empty;
        if (o.get("commands")) |c| {
            if (c != .array) return self.refuse("commands is not an array");
            for (c.array.items) |item| {
                if (item != .object) return self.refuse("a command is not an object");
                const ci = item.object;
                const name_v = ci.get("name") orelse return self.refuse("a command has no name");
                if (name_v != .string or !validId(name_v.string)) return self.refuse("a command's name");
                const desc = if (ci.get("description")) |d| (if (d == .string) d.string else "") else "";
                cmds.append(self.alloc, .{
                    .name = self.alloc.dupe(u8, name_v.string) catch return error.OutOfMemory,
                    .description = self.alloc.dupe(u8, desc) catch return error.OutOfMemory,
                }) catch return error.OutOfMemory;
            }
        }
        self.commands = cmds.toOwnedSlice(self.alloc) catch return error.OutOfMemory;

        var chords: std.ArrayList(Chord) = .empty;
        if (o.get("keys")) |k| {
            if (k != .array) return self.refuse("keys is not an array");
            for (k.array.items) |item| {
                if (item != .string) return self.refuse("a key is not a chord string");
                const chord = Chord.parse(self.alloc, item.string) orelse return self.refuse("a key chord");
                chords.append(self.alloc, chord) catch return error.OutOfMemory;
            }
        }
        self.chords = chords.toOwnedSlice(self.alloc) catch return error.OutOfMemory;

        var hooks: std.ArrayList(Hook) = .empty;
        if (o.get("hooks")) |h| {
            if (h != .array) return self.refuse("hooks is not an array");
            for (h.array.items) |item| {
                if (item != .string) return self.refuse("a hook is not a name");
                const hook = Hook.parse(item.string) orelse return self.refuse("a hook's name");
                hooks.append(self.alloc, hook) catch return error.OutOfMemory;
            }
        }
        self.hooks = hooks.toOwnedSlice(self.alloc) catch return error.OutOfMemory;
    }

    pub fn hasHook(self: *const Extension, h: Hook) bool {
        for (self.hooks) |x| if (x == h) return true;
        return false;
    }

    /// The chord matching a key, if the extension listens for one.
    pub fn chordFor(self: *const Extension, c: Chord) ?Chord {
        for (self.chords) |x| {
            if (x.ctrl == c.ctrl and x.alt == c.alt and x.shift == c.shift and std.mem.eql(u8, x.key, c.key)) return x;
        }
        return null;
    }

    fn nextRequestId(self: *Extension) i64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn send(self: *Extension, message: []const u8, interrupt: ?*std.atomic.Value(bool)) ExtError!void {
        self.send_lock.lockUncancelable(self.io);
        defer self.send_lock.unlock(self.io);
        const stdin = (self.child orelse return error.ProtocolError).stdin orelse return error.ProtocolError;
        var rest = message;
        const deadline = nowMs(self.io) + 10_000;
        while (rest.len > 0) {
            try waitReady(self.io, stdin, std.posix.POLL.OUT, deadline, interrupt);
            const part = rest[0..@min(rest.len, 512)];
            stdin.writeStreamingAll(self.io, part) catch return error.ProtocolError;
            rest = rest[part.len..];
        }
    }

    fn waitReady(io: std.Io, file: std.Io.File, events: i16, deadline: i64, interrupt: ?*std.atomic.Value(bool)) ExtError!void {
        while (true) {
            if (interrupt) |flag| if (flag.load(.acquire)) return error.Interrupted;
            if (nowMs(io) >= deadline) return error.Timeout;
            var fds = [1]std.posix.pollfd{.{ .fd = file.handle, .events = events, .revents = 0 }};
            const ready = std.posix.poll(&fds, 100) catch return error.ProtocolError;
            if (ready > 0) return;
        }
    }

    /// The first whole line in `carry`, taken out of it; null when the
    /// rest of the frame has not arrived. Valid until the next call.
    fn takeLine(self: *Extension) ?[]const u8 {
        const end = std.mem.indexOfScalar(u8, self.carry.items, '\n') orelse return null;
        const line = self.alloc.dupe(u8, self.carry.items[0..end]) catch return null;
        self.carry.replaceRangeAssumeCapacity(0, end + 1, &.{});
        return line;
    }

    /// The next frame from the extension: for the handshake, before any
    /// other thread knows of it.
    fn nextLine(self: *Extension, deadline: i64) ExtError![]const u8 {
        const stdout = (self.child orelse return error.ProtocolError).stdout orelse return error.ProtocolError;
        while (true) {
            if (self.takeLine()) |line| return line;
            if (self.carry.items.len > max_line_bytes) return error.ProtocolError;
            try waitReady(self.io, stdout, std.posix.POLL.IN, deadline, self.interrupt);
            var buf: [16 * 1024]u8 = undefined;
            const n = std.posix.read(stdout.handle, &buf) catch return error.ProtocolError;
            if (n == 0) return error.ProtocolError; // it hung up
            try self.carry.appendSlice(self.alloc, buf[0..n]);
        }
    }

    /// Read whatever is waiting on its stdout, without blocking. Called
    /// every loop by the UI, so an extension can push text whenever it
    /// likes, not only while a call is open.
    pub fn pollEvents(self: *Extension) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.pump();
    }

    /// The events read so far, the caller's to free (`alloc` the slice,
    /// `self.alloc` each event).
    pub fn takeEvents(self: *Extension, alloc: std.mem.Allocator) []const []const u8 {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const out = alloc.dupe([]const u8, self.inbox.items) catch return &.{};
        self.inbox.clearRetainingCapacity();
        return out;
    }

    /// The only reader once the handshake is over: an event goes to the
    /// inbox, a response to the call it answers, whichever thread made
    /// it. One nobody waits for (it came too late) is dropped. A fault is
    /// left on `faulted`. With the lock held.
    fn pump(self: *Extension) void {
        if (self.closed or self.faulted) return;
        const stdout = (self.child orelse return).stdout orelse return;
        var fds = [1]std.posix.pollfd{.{ .fd = stdout.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, 0) catch return;
        if (ready == 0) return;
        var buf: [16 * 1024]u8 = undefined;
        const n = std.posix.read(stdout.handle, &buf) catch 0;
        if (n == 0 or self.carry.items.len > max_line_bytes) {
            // It hung up, or a frame has no end.
            self.fault(error.ProtocolError) catch {};
            return;
        }
        self.carry.appendSlice(self.alloc, buf[0..n]) catch return;
        // Every whole line is a frame; a partial one waits for the rest.
        while (self.takeLine()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\n\t");
            if (trimmed.len == 0) continue;
            self.heard_ms = nowMs(self.io);
            const frame = std.json.parseFromSliceLeaky(std.json.Value, self.alloc, trimmed, .{}) catch {
                // Between calls a stray print is only noise.
                if (self.waiting.count() == 0) continue;
                self.fault(error.BadJson) catch {};
                return;
            };
            if (frame != .object) continue;
            const o = frame.object;
            if (std.mem.eql(u8, stringField(o, "type"), "event")) {
                // Kept for the UI, as one JSON object of our own making.
                var ew: std.Io.Writer.Allocating = .init(self.alloc);
                std.json.Stringify.value(.{ .name = stringField(o, "name"), .event = o.get("event") orelse .null }, .{}, &ew.writer) catch continue;
                self.inbox.append(self.alloc, ew.written()) catch {};
                continue;
            }
            const id = o.get("id") orelse continue;
            if (id != .integer) continue;
            if (self.waiting.getPtr(id.integer)) |slot| slot.* = frame;
        }
    }

    fn stringField(o: std.json.ObjectMap, name: []const u8) []const u8 {
        const v = o.get(name) orelse return "";
        return if (v == .string) v.string else "";
    }

    /// One request and its response, as the `result` object. Calls from
    /// several threads may be open at once. When the user interrupts, the
    /// extension is told (`cancel`, with the call's id), so it can stop.
    pub fn request(self: *Extension, op: []const u8, payload_json: []const u8) ExtError!std.json.Value {
        const id, const stdout = begin: {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            if (self.closed or self.faulted) return error.SpawnFailed;
            const id = self.nextRequestId();
            self.waiting.put(self.alloc, id, null) catch return error.OutOfMemory;
            break :begin .{ id, self.child.?.stdout.? };
        };
        defer {
            self.lock.lockUncancelable(self.io);
            _ = self.waiting.remove(id);
            self.lock.unlock(self.io);
        }
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        w.print("{{\"type\":\"request\",\"id\":{d},\"op\":", .{id}) catch return error.OutOfMemory;
        std.json.Stringify.value(op, .{}, w) catch return error.OutOfMemory;
        w.writeAll(",\"payload\":") catch return error.OutOfMemory;
        w.writeAll(if (payload_json.len > 0) payload_json else "{}") catch return error.OutOfMemory;
        w.writeAll("}\n") catch return error.OutOfMemory;
        const started = nowMs(self.io);
        self.send(aw.written(), self.interrupt) catch |e| return self.giveUp(id, e);
        while (true) {
            const deadline = deadline: {
                self.lock.lockUncancelable(self.io);
                defer self.lock.unlock(self.io);
                self.pump();
                if (self.waiting.get(id).?) |response| return self.resultOf(response.object);
                if (self.closed or self.faulted) return error.ProtocolError;
                break :deadline @max(started, self.heard_ms) + self.timeout_ms;
            };
            // In short waits: another thread may read our answer, and then
            // there is nothing left here to wake us.
            const until = @min(deadline, nowMs(self.io) + 50);
            waitReady(self.io, stdout, std.posix.POLL.IN, until, self.interrupt) catch |e| {
                if (e == error.Timeout and nowMs(self.io) < deadline) continue;
                return self.giveUp(id, e);
            };
        }
    }

    fn resultOf(self: *Extension, o: std.json.ObjectMap) ExtError!std.json.Value {
        if (o.get("ok")) |ok| if (ok == .bool and !ok.bool) {
            self.last_error = stringField(o, "error");
            return error.Failed;
        };
        return o.get("result") orelse .null;
    }

    /// The user cut the call: the extension is still sound, and hears of
    /// it. Anything else takes it out.
    fn giveUp(self: *Extension, id: i64, e: ExtError) ExtError {
        if (e == error.Interrupted) {
            var buf: [96]u8 = undefined;
            const frame = std.fmt.bufPrint(&buf, "{{\"type\":\"notify\",\"op\":\"cancel\",\"payload\":{{\"id\":{d}}}}}\n", .{id}) catch unreachable;
            self.send(frame, null) catch {};
            return e;
        }
        return self.faultLocked(e);
    }

    fn refuseLocked(self: *Extension, why: []const u8) ExtError {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.refuse(why);
    }

    fn faultLocked(self: *Extension, e: ExtError) ExtError {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.fault(e);
    }

    /// Fire-and-forget: a notification needs no answer.
    pub fn notify(self: *Extension, op: []const u8, payload_json: []const u8) ExtError!void {
        if (self.closed or self.faulted) return error.SpawnFailed;
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        w.writeAll("{\"type\":\"notify\",\"op\":") catch return error.OutOfMemory;
        std.json.Stringify.value(op, .{}, w) catch return error.OutOfMemory;
        w.writeAll(",\"payload\":") catch return error.OutOfMemory;
        w.writeAll(if (payload_json.len > 0) payload_json else "{}") catch return error.OutOfMemory;
        w.writeAll("}\n") catch return error.OutOfMemory;
        // A key let go must arrive, interrupted or not.
        self.send(aw.written(), null) catch |e| return self.faultLocked(e);
    }

    /// Call one of its tools for the model. `tool` is the extension's
    /// own name (not the prefixed one the model sees).
    pub fn callTool(self: *Extension, tool: []const u8, args_json: []const u8) ExtError!tools.Result {
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        w.writeAll("{\"tool\":") catch return error.OutOfMemory;
        std.json.Stringify.value(tool, .{}, w) catch return error.OutOfMemory;
        w.writeAll(",\"arguments\":") catch return error.OutOfMemory;
        w.writeAll(if (args_json.len > 0) args_json else "{}") catch return error.OutOfMemory;
        if (self.cwd.len > 0) {
            w.writeAll(",\"cwd\":") catch return error.OutOfMemory;
            std.json.Stringify.value(self.cwd, .{}, w) catch return error.OutOfMemory;
        }
        w.writeAll("}") catch return error.OutOfMemory;
        const result = try self.request("tool_call", aw.written());
        if (result != .object) return self.refuseLocked("a tool result is not an object");
        const text = if (result.object.get("text")) |t| (if (t == .string) t.string else "") else "";
        const failed = if (result.object.get("isError")) |e| (e == .bool and e.bool) else false;
        return .{ .text = self.alloc.dupe(u8, text) catch return error.OutOfMemory, .failed = failed };
    }

    /// Run one of its commands for the user; the text prints.
    pub fn runCommand(self: *Extension, command: []const u8, args: []const u8) ExtError![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        w.writeAll("{\"command\":") catch return error.OutOfMemory;
        std.json.Stringify.value(command, .{}, w) catch return error.OutOfMemory;
        w.writeAll(",\"args\":") catch return error.OutOfMemory;
        std.json.Stringify.value(args, .{}, w) catch return error.OutOfMemory;
        w.writeAll("}") catch return error.OutOfMemory;
        const result = try self.request("command", aw.written());
        if (result != .object) return self.refuseLocked("a command result is not an object");
        const text = if (result.object.get("text")) |t| (if (t == .string) t.string else "") else "";
        return self.alloc.dupe(u8, text) catch return error.OutOfMemory;
    }

    /// Run a hook. Observer hooks may return `{"text":"..."}` the UI
    /// shows, or nothing.
    pub fn runHook(self: *Extension, hook: Hook, payload_json: []const u8) ExtError!?[]const u8 {
        const result = try self.request(@tagName(hook), payload_json);
        if (result != .object) return null;
        const text = if (result.object.get("text")) |t| (if (t == .string) t.string else "") else "";
        if (text.len == 0) return null;
        return self.alloc.dupe(u8, text) catch return error.OutOfMemory;
    }
};

// ---- all of them ------------------------------------------------------------

/// Every live extension, for a Turn to offer and dispatch through,
/// alongside `McpServers`. A faulted one is skipped by every method.
pub const Extensions = struct {
    list: []*Extension = &.{},

    /// The tool definitions the model sees, prefixed `<id>__<tool>`.
    pub fn defs(self: *const Extensions, alloc: std.mem.Allocator) ![]const llm.Tool {
        var total: usize = 0;
        for (self.list) |e| if (!e.faulted) {
            total += e.tools.len;
        };
        const out = try alloc.alloc(llm.Tool, total);
        var i: usize = 0;
        for (self.list) |e| {
            if (e.faulted) continue;
            @memcpy(out[i .. i + e.tools.len], e.tools);
            i += e.tools.len;
        }
        return out;
    }

    fn owner(self: *const Extensions, name: []const u8) ?*Extension {
        for (self.list) |e| {
            if (e.faulted) continue;
            if (!std.mem.startsWith(u8, name, e.manifest.id)) continue;
            const rest = name[e.manifest.id.len..];
            if (std.mem.startsWith(u8, rest, "__")) return e;
        }
        return null;
    }

    /// Dispatch a model call to the extension owning `name`; null when
    /// no extension does (the caller falls through to the built-ins).
    pub fn dispatch(self: *const Extensions, alloc: std.mem.Allocator, name: []const u8, args_json: []const u8) ?tools.Result {
        const e = self.owner(name) orelse return null;
        const tool = name[e.manifest.id.len + 2 ..];
        const res = e.callTool(tool, args_json) catch |err| {
            const why: []const u8 = if (err == error.Failed and e.last_error.len > 0)
                e.last_error
            else switch (err) {
                error.Timeout => "timed out waiting for the extension; it may still be working on the call",
                error.Interrupted => "interrupted by user; the extension may still be working on the call",
                else => @errorName(err),
            };
            const text = std.fmt.allocPrint(alloc, "extension {s} failed: {s}", .{ e.manifest.id, why }) catch "extension call failed.";
            if (err != error.Failed and err != error.Timeout and err != error.Interrupted) e.refuseLocked(why) catch {};
            return .{ .text = text, .failed = true };
        };
        const text = tools.clip(alloc, res.text, tools.max_output_bytes, "ask the tool for less at a time") catch res.text;
        return .{ .text = text, .failed = res.failed };
    }

    /// Whether any live extension asked for this hook, so a caller
    /// can skip building its payload.
    pub fn wants(self: *const Extensions, h: Hook) bool {
        for (self.list) |e| if (!e.faulted and e.hasHook(h)) return true;
        return false;
    }

    /// Tell every extension that subscribed to `h`. A fault in one is
    /// noted and the rest still run; returned texts print as notes.
    pub fn fire(self: *Extensions, alloc: std.mem.Allocator, h: Hook, payload_json: []const u8, notes: ?*std.ArrayList([]const u8)) void {
        for (self.list) |e| {
            if (e.faulted or !e.hasHook(h)) continue;
            const text = e.runHook(h, payload_json) catch |err| {
                if (notes) |n| n.append(alloc, std.fmt.allocPrint(alloc, "extension {s}: {s} ({s})", .{ e.manifest.id, @tagName(h), @errorName(err) }) catch continue) catch {};
                if (err != error.Failed and err != error.Timeout and err != error.Interrupted) e.faultLocked(err) catch {};
                continue;
            };
            if (text) |t| if (notes) |n| {
                n.append(alloc, std.fmt.allocPrint(alloc, "{s}: {s}", .{ e.manifest.id, t }) catch continue) catch {};
            };
        }
    }

    pub fn closeAll(self: *Extensions) void {
        for (self.list) |e| {
            e.lock.lockUncancelable(e.io);
            defer e.lock.unlock(e.io);
            e.deinit();
        }
    }
};

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

// ---- tests ----------------------------------------------------------------

const testing = std.testing;

/// A manifest directory holding the echo script (copied from src/).
pub fn echoDir(a: std.mem.Allocator, io: std.Io) ![]const u8 {
    const tmp = testing.tmpDir(.{});
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    // The test cwd is the repo root.
    const src = try std.Io.Dir.cwd().readFileAlloc(io, "src/ext_echo.py", a, .limited(1 << 20));
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    try d.writeFile(io, .{ .sub_path = "echo.py", .data = src });
    // An entry is run as it is: the file must be executable.
    {
        const z = try std.fmt.allocPrintSentinel(a, "{s}/echo.py", .{dir}, 0);
        try testing.expectEqual(@as(c_int, 0), std.c.fchmodat(std.posix.AT.FDCWD, z, 0o755, 0));
    }
    try d.writeFile(io, .{ .sub_path = "zigharness-ext.json", .data =
        \\{"id":"echo","version":"0.1.0","entry":"./echo.py","args":["ignored"]}
    });
    return dir;
}

test "manifest: id, entry and args; a bad id, a path out, or a wrong api is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const dir = try echoDir(a, io);
    const m = try loadManifest(a, io, dir);
    try testing.expectEqualStrings("echo", m.id);
    try testing.expectEqualStrings("./echo.py", m.entry);
    try testing.expectEqualStrings("ignored", m.args[0]);

    const tmp = testing.tmpDir(.{});
    const bad = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var d = try std.Io.Dir.cwd().openDir(io, bad, .{});
    defer d.close(io);
    const cases = [_][]const u8{
        \\{"id":"Echo","entry":"x"}
        ,
        \\{"id":"ok","entry":"../elsewhere/x"}
        ,
        \\{"id":"ok","entry":"/bin/sh"}
        ,
        \\{"id":"ok","entry":"x","api":2}
        ,
        \\{"id":"ok"}
        ,
        \\{"id":"ok","entry":"x","args":"nope"}
        ,
        "not json",
    };
    for (cases) |text| {
        try d.writeFile(io, .{ .sub_path = "zigharness-ext.json", .data = text });
        try testing.expectError(error.ManifestInvalid, loadManifest(a, io, bad));
    }
}

test "chord: parsed and printed; junk and doubles refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const c = Chord.parse(arena.allocator(), "Ctrl+Alt+V").?;
    try testing.expect(c.ctrl and c.alt and !c.shift);
    try testing.expectEqualStrings("v", c.key);
    const f = Chord.parse(arena.allocator(), "shift+f2").?;
    try testing.expect(f.shift and !f.ctrl);
    try testing.expectEqualStrings("f2", f.key);
    const ca = arena.allocator();
    try testing.expect(Chord.parse(ca, "v") != null);
    try testing.expect(Chord.parse(ca, "ctrl+ctrl+v") == null);
    try testing.expect(Chord.parse(ca, "a+b") == null);
    try testing.expect(Chord.parse(ca, "") == null);
    try testing.expect(Chord.parse(ca, "ctrl+") == null);
    try testing.expect(Chord.parse(ca, "ctrl+escape") == null);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try c.format(&w);
    try testing.expectEqualStrings("ctrl+alt+v", w.buffered());
}

test "extension: hello, catalog, a tool call, a failure, an event, a command, a hook" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var e = try Extension.start(a, io, try loadManifest(a, io, try echoDir(a, io)));
    defer e.deinit();
    try testing.expectEqual(@as(usize, 4), e.tools.len);
    try testing.expectEqualStrings("echo__echo", e.tools[0].name);
    try testing.expectEqualStrings("push", e.tool_names[1]);
    try testing.expectEqual(@as(usize, 1), e.commands.len);
    try testing.expectEqual(@as(usize, 1), e.chords.len);
    try testing.expect(e.hasHook(.session_start));

    // Through the set, as the agent would.
    var set = Extensions{ .list = try a.dupe(*Extension, &.{&e}) };
    const defs = try set.defs(a);
    try testing.expectEqual(@as(usize, 4), defs.len);
    try testing.expect(set.dispatch(a, "read", "{}") == null);
    try testing.expect(set.dispatch(a, "other__echo", "{}") == null);
    const r = set.dispatch(a, "echo__echo", "{\"text\":\"hi\"}").?;
    try testing.expect(!r.failed);
    try testing.expectEqualStrings("{\"text\": \"hi\"}", r.text);
    const f = set.dispatch(a, "echo__fail", "{}").?;
    try testing.expect(f.failed);
    try testing.expect(std.mem.indexOf(u8, f.text, "it refuses on principle") != null);
    // A failed tool is a failed result, not a fault: the next call works.
    _ = set.dispatch(a, "echo__echo", "{}").?;
    // An event pushed while a call was in flight is queued for the UI.
    _ = set.dispatch(a, "echo__push", "{\"text\":\"tap\"}").?;
    try testing.expectEqual(@as(usize, 1), e.inbox.items.len);
    try testing.expectEqualStrings("{\"name\":\"transcript\",\"event\":{\"text\":\"tap\"}}", e.inbox.items[0]);

    const said = try e.runCommand("hello", "there");
    try testing.expectEqualStrings("hello there", said);
    const note = try e.runHook(.turn_end, "{}");
    try testing.expect(note == null);
    const t = try e.runHook(.tool_result, "{}");
    try testing.expect(t == null);
}

test "extension: a slow call is cut by the timeout, and the extension is then faulted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var e = try Extension.start(a, io, try loadManifest(a, io, try echoDir(a, io)));
    defer e.deinit();
    e.timeout_ms = 300;
    try testing.expectError(error.Timeout, e.callTool("slow", "{\"ms\":5000}"));
    try testing.expect(e.faulted);
    try testing.expect(e.closed);
    var set = Extensions{ .list = try a.dupe(*Extension, &.{&e}) };
    try testing.expectEqual(@as(usize, 0), (try set.defs(a)).len);
}

/// What the UI's thread does all along.
const Poller = struct {
    e: *Extension,
    done: std.atomic.Value(bool) = .init(false),
    fn run(self: *Poller) void {
        while (!self.done.load(.acquire)) self.e.pollEvents();
    }
};

test "extension: a poll on another thread does not take a call's answer, and calls may overlap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const dir = try echoDir(a, io);
    var e = try Extension.start(a, io, try loadManifest(a, io, dir));
    defer e.deinit();
    e.timeout_ms = 3000;
    e.cwd = "/some/where";
    var poller = Poller{ .e = &e };
    const thread = try std.Thread.spawn(.{}, Poller.run, .{&poller});
    for (0..200) |i| {
        const r = e.callTool("echo", "{\"n\":1}") catch |err| {
            std.debug.print("call {d}: {s}\n", .{ i, @errorName(err) });
            poller.done.store(true, .release);
            thread.join();
            return err;
        };
        try testing.expectEqualStrings("{\"n\": 1}", r.text);
    }
    poller.done.store(true, .release);
    thread.join();
    try testing.expectEqualStrings("/some/where", (try e.callTool("where", "{}")).text);
}

test "extension: one that keeps talking outlasts the timeout; an interrupted call is cancelled by id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const dir = try echoDir(a, io);
    var e = try Extension.start(a, io, try loadManifest(a, io, dir));
    defer e.deinit();
    e.timeout_ms = 1000;
    try testing.expectEqualStrings("finally", (try e.callTool("working", "{\"ms\":2500}")).text);
    try testing.expect(!e.faulted);

    var flag = std.atomic.Value(bool).init(true);
    e.interrupt = &flag;
    try testing.expectError(error.Interrupted, e.callTool("echo", "{}"));
    e.interrupt = null;
    for (e.takeEvents(a)) |_| {}
    for (0..100) |_| {
        e.pollEvents();
        const got = e.takeEvents(a);
        if (got.len > 0) return testing.expectEqualStrings("{\"name\":\"cancelled\",\"event\":{\"id\":2}}", got[0]);
        (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .boot } }).sleep(io) catch {};
    }
    return error.TestNoCancel;
}

test "extension: an interrupt ends the call in flight, without a fault" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var e = try Extension.start(a, io, try loadManifest(a, io, try echoDir(a, io)));
    defer e.deinit();
    var flag = std.atomic.Value(bool).init(true);
    e.interrupt = &flag;
    try testing.expectError(error.Interrupted, e.callTool("slow", "{\"ms\":5000}"));
    try testing.expect(!e.faulted);
}

test "key names: every chord key has a code and back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "a", "z", "0", "9", "f1", "f12", "enter", "tab", "space" }) |n| {
        const code = keyCode(n).?;
        const back = keyName(a, code).?;
        try testing.expectEqualStrings(n, back);
    }
    try testing.expect(keyCode("f0") == null);
    try testing.expect(keyCode("f13") == null);
    try testing.expect(keyCode("escape") == null);
    try testing.expect(keyName(a, 57356) == null);
    // A chord may name enter and f-keys, not escape.
    try testing.expect(Chord.parse(a, "ctrl+enter") != null);
    try testing.expect(Chord.parse(a, "alt+f5") != null);
    try testing.expect(Chord.parse(a, "ctrl+escape") == null);
}

test "extension: an event pushed after a notify is read without a call open" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var e = try Extension.start(a, io, try loadManifest(a, io, try echoDir(a, io)));
    defer e.deinit();
    try testing.expectEqual(@as(usize, 0), e.inbox.items.len);
    try e.notify("key_down", "{}");
    // Nothing has arrived yet, or nothing is waiting: both are fine.
    e.pollEvents();
    const before = e.inbox.items.len;
    try testing.expectEqual(@as(usize, 0), before);
    try e.notify("key_up", "{}");
    // The echo pushes the transcript on key_up; it needs a moment.
    var waited: usize = 0;
    while (e.inbox.items.len == 0 and waited < 50) : (waited += 1) {
        (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .boot } }).sleep(io) catch {};
        e.pollEvents();
    }
    try testing.expectEqual(@as(usize, 1), e.inbox.items.len);
    try testing.expectEqualStrings("{\"name\":\"transcript\",\"event\":{\"text\":\"said while held\",\"action\":\"insert\"}}", e.inbox.items[0]);
    // The extension is sound, and the next call still works.
    try testing.expect(!e.faulted);
    const r = try e.callTool("echo", "{}");
    try testing.expectEqualStrings("{}", r.text);
}

test "extension: hanging up unannounced is a fault, found by the poll" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var e = try Extension.start(a, io, try loadManifest(a, io, try echoDir(a, io)));
    defer e.deinit();
    // Close its stdin: the echo's `for line in stdin` ends, it exits.
    if (e.child.?.stdin) |f| f.close(io);
    e.child.?.stdin = null;
    var waited: usize = 0;
    while (!e.faulted and waited < 100) : (waited += 1) {
        (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .boot } }).sleep(io) catch {};
        e.pollEvents();
    }
    try testing.expect(e.faulted);
    try testing.expectEqualStrings("hung up or broke the protocol", e.why);
}

test "discover: a manifest directory, and one reached through a symlink, are both found" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // discover() looks under <home>/.zigharness/extensions.
    try tmp.dir.createDir(io, ".zigharness", @fromBackingInt(@intCast(0o755)));
    var zh = try tmp.dir.openDir(io, ".zigharness", .{});
    defer zh.close(io);
    try zh.createDir(io, "extensions", @fromBackingInt(@intCast(0o755)));
    var exts = try zh.openDir(io, "extensions", .{});
    defer exts.close(io);
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try exts.createDir(io, "real", @fromBackingInt(@intCast(0o755)));
    var real = try exts.openDir(io, "real", .{});
    defer real.close(io);
    try real.writeFile(io, .{ .sub_path = "zigharness-ext.json", .data = "{\"id\":\"real\",\"entry\":\"x\"}" });
    // How one installs from a checkout: a link to the directory.
    exts.symLink(io, "real", "linked", .{}) catch |e| switch (e) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return e,
    };
    try exts.createDir(io, "plain", @fromBackingInt(@intCast(0o755)));
    var notes: std.ArrayList([]const u8) = .empty;
    const found = try discover(a, io, root, null, &notes);
    var ids: usize = 0;
    for (found) |m| if (std.mem.eql(u8, m.id, "real")) {
        ids += 1;
    };
    try testing.expectEqual(@as(usize, 1), ids);
    // The second one with the same id (through the link) was skipped.
    try testing.expect(notes.items.len >= 1);
}
