//! The four tools. Each handler takes its raw JSON arguments string
//! (as the model produced it), runs against the real filesystem or
//! shell, and returns the text fed back to the model as the tool
//! message. Errors are returned as text too — the model should see
//! "No such file" and recover, not crash the loop.
const std = @import("std");
const model = @import("model.zig");

/// How much of a file `read` will load before paging. Large enough that
/// source files and logs are read whole (the output cap below is what
/// keeps a single result small); the edit/write cap follows it so a file
/// `read` can show is one `edit` can touch.
pub const max_read_bytes: usize = 16 * 1024 * 1024;
/// Ceiling on one tool result fed back to the model; `read` pages within
/// it and `bash` keeps the start and the end of what a command printed.
pub const max_output_bytes: usize = 64 * 1024;
/// A command that has printed this much is not going to stop by itself.
pub const max_flood_bytes: usize = 64 * 1024 * 1024;
/// Cap on what `edit` may load and what `write` will accept: the read
/// cap. A model emitting an endless write otherwise gets an unbounded
/// allocation on a path where failure is invisible to it.
pub const max_edit_bytes: usize = max_read_bytes;
/// A command with no `timeout` of its own is stopped after this long
/// without output: a hang is caught, a long build that keeps printing
/// is not.
pub const default_bash_quiet_ms: i64 = 60_000;
/// The most a `timeout` may ask for, and where a command without one is
/// stopped however much it prints.
pub const max_bash_timeout_ms: i64 = 600_000;

pub const Result = struct {
    /// Text for the tool-result message.
    text: []const u8,
    /// True when the tool reported a failure (still text, not an error).
    failed: bool = false,
};

pub const Context = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    /// Polled while a command runs; set to cut it short.
    interrupt: ?*std.atomic.Value(bool) = null,
    /// How much of a command's output to return. For the model's `bash`
    /// that is both streams together, start and end, while the command
    /// runs on. For `runShell` (the TUI's `!command`, which raises it:
    /// that output only goes to the screen) it is what either stream may
    /// produce before the command is stopped ("output limit exceeded").
    max_output_bytes: usize = max_output_bytes,
};

// ---- Tool schemas (JSON Schema for the arguments object).

pub const read_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"File path, absolute or relative to the working directory."},"offset":{"type":"integer","description":"1-based line number to start from.","default":1},"limit":{"type":"integer","description":"Maximum number of lines to return. Default: all that fit."}},"required":["path"]}
++ "";

pub const bash_schema =
    \\{"type":"object","properties":{"command":{"type":"string","description":"The shell command to run via bash -c."},"timeout":{"type":"integer","description":"Total time limit in milliseconds (max 600000). Without it the command is stopped after 60000 ms with no output, or 600000 ms in all."}},"required":["command"]}
++ "";

pub const edit_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"File to edit."},"oldText":{"type":"string","description":"The text to replace, exactly as it is in the file, without line numbers. Must occur once."},"newText":{"type":"string","description":"What to put in its place. Empty deletes it."}},"required":["path","oldText","newText"]}
++ "";

pub const trim_schema =
    \\{"type":"object","properties":{"keep_last":{"type":"integer","description":"Keep only the last N turns of conversation in context (a turn is a user message and all the work on it; 1 keeps only the current one); everything older is dropped from view (the full history stays on disk and resumes)."},"note":{"type":"string","description":"Short summary of what the dropped turns established — shown as a note so the facts survive the cut."}},"required":["keep_last"]}
++ "";

/// For the agent loop, which runs `trim` itself.
pub const TrimArgs = struct {
    keep_last: i64,
    note: []const u8 = "",
};

pub const write_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"File to create or overwrite."},"content":{"type":"string","description":"Full file content."}},"required":["path","content"]}
++ "";

// ---- Dispatch.

pub fn dispatch(ctx: Context, name: []const u8, args_json: []const u8) Result {
    const res = dispatchTool(ctx, name, args_json);
    // Tool output is arbitrary bytes, and message content that is not
    // valid UTF-8 cannot be sent as a JSON string (see
    // model.sanitizeUtf8). Failure texts are ours (ASCII); the risk is
    // shell and file bytes.
    const clean = model.sanitizeUtf8(ctx.alloc, res.text) catch return res;
    return .{ .text = clean, .failed = res.failed };
}

fn dispatchTool(ctx: Context, name: []const u8, args_json: []const u8) Result {
    if (std.mem.eql(u8, name, "read")) return read(ctx, args_json);
    if (std.mem.eql(u8, name, "bash")) return bash(ctx, args_json);
    if (std.mem.eql(u8, name, "edit")) return edit(ctx, args_json);
    if (std.mem.eql(u8, name, "write")) return write(ctx, args_json);
    return .{ .text = "Unknown tool.", .failed = true };
}

/// Relative paths resolve against the SESSION directory, not wherever
/// the process happened to be started from (bash already ran there). A
/// session directory that is gone is an error, never a fallback to the
/// process cwd: that edited whatever project the session was resumed
/// from. An absolute path does not need the session directory at all.
fn workDir(ctx: Context, path: []const u8) !std.Io.Dir {
    const base = if (std.fs.path.isAbsolute(path)) "/" else ctx.cwd;
    return std.Io.Dir.cwd().openDir(ctx.io, base, .{});
}

fn noWorkDir(ctx: Context, e: anyerror) Result {
    return fail(ctx, "The session directory {s} cannot be opened ({s}), so relative paths have nowhere to resolve; use an absolute path.", .{ ctx.cwd, @errorName(e) });
}

/// An error name in words the model can act on. Zig's identifier is
/// kept (it is what the logs and tests say) with the usual cause here.
pub fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "FileNotFound — no such file (relative paths resolve against the session directory)",
        error.AccessDenied => "AccessDenied — permission denied",
        error.IsDir => "IsDir — the path is a directory",
        error.NotDir => "NotDir — a parent component is not a directory",
        error.NameTooLong => "NameTooLong — the path or a component exceeds the filesystem limit",
        error.NoSpaceLeft => "NoSpaceLeft — the disk is full",
        error.ReadOnlyFileSystem => "ReadOnlyFileSystem — the filesystem is mounted read-only",
        error.PathAlreadyExists => "PathAlreadyExists — it already exists",
        error.SymLinkLoop => "SymLinkLoop — a symbolic link cycle",
        error.FileBusy => "FileBusy — the file is locked or in use",
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => "fd quota exceeded — too many open files",
        error.OutOfMemory => "OutOfMemory",
        else => @errorName(e),
    };
}

fn fail(ctx: Context, comptime fmt: []const u8, args: anytype) Result {
    const text = std.fmt.allocPrint(ctx.alloc, fmt, args) catch return .{ .text = "Out of memory.", .failed = true };
    return .{ .text = text, .failed = true };
}

/// Argument parsing for every tool. A failure carries a reason the model
/// can act on — WHERE the JSON broke and WHAT is usually wrong there — so
/// one retry fixes it. (`catch null` here used to collapse every parse
/// failure, whatever its cause, into "Invalid arguments", which reads as
/// the model's own mistake and invites blind retries.)
pub fn ParsedArgs(comptime T: type) type {
    return union(enum) {
        ok: T,
        bad: []const u8,
        oom: void,
    };
}

pub fn Args(comptime T: type) type {
    return struct {
        pub fn parse(ctx: Context, json: []const u8) ParsedArgs(T) {
            var diag = std.json.Diagnostics{};
            var scanner = std.json.Scanner.initCompleteInput(ctx.alloc, json);
            defer scanner.deinit();
            scanner.enableDiagnostics(&diag);
            const parsed = std.json.parseFromTokenSourceLeaky(T, ctx.alloc, &scanner, .{
                .ignore_unknown_fields = true,
            }) catch |e| {
                if (e == error.OutOfMemory) return .oom;
                return .{ .bad = describeParseError(T, ctx.alloc, @errorName(e), json, diag.getByteOffset()) };
            };
            return .{ .ok = parsed };
        }

        /// `bad` as a failed Result; `oom` as the generic message.
        pub fn failResult(ctx: Context, tool: []const u8, p: ParsedArgs(T)) Result {
            return switch (p) {
                .bad => |why| fail(ctx, "Invalid arguments for {s}: {s}", .{ tool, why }),
                .oom => .{ .text = "Out of memory.", .failed = true },
                .ok => unreachable,
            };
        }
    };
}

/// A parse failure in words: the error, the byte it stopped at, the text
/// around it, and the usual suspect for that error at that spot.
/// `MissingField` names the field: std.json only says "a required field
/// is absent", which leaves the model to guess which one — the missing
/// key is the whole fix.
fn describeParseError(comptime T: type, alloc: std.mem.Allocator, err: []const u8, json: []const u8, byte_offset: u64) []const u8 {
    const at: usize = @intCast(@min(byte_offset, json.len));
    const ctx_lo = at -| 24;
    const ctx_hi = @min(at + 16, json.len);
    const hint: []const u8 = missingFieldHint(T, alloc, err, json) orelse
        if (std.mem.eql(u8, err, "SyntaxError"))
            (if (at < json.len and (json[at] == '\n' or json[at] == '\r' or json[at] == '\t'))
                "a raw control character inside a string — escape newlines as \\n, tabs as \\t, quotes as \\\", backslashes as \\\\"
            else if (at > 0 and json[at - 1] == '\\')
                "a stray or incomplete backslash escape in a string"
            else
                "malformed JSON — check quotes, commas and brackets")
        else if (std.mem.eql(u8, err, "UnexpectedToken"))
            "a field has the wrong JSON type (string vs number vs object?)"
        else
            "see the error name";
    return std.fmt.allocPrint(alloc, "{s} at byte {d} of the arguments ({s}); text there: <<{s}>>", .{ err, at, hint, json[ctx_lo..ctx_hi] }) catch "unparseable arguments.";
}

/// For a MissingField failure, the required fields of `T` that the JSON
/// object does not carry, in words; null for any other error.
fn missingFieldHint(comptime T: type, alloc: std.mem.Allocator, err: []const u8, json: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, err, "MissingField")) return null;
    var missing: std.ArrayList(u8) = .empty;
    defer missing.deinit(alloc);
    // The same test std.json applies when it raises MissingField, so the
    // names agree with the parser by construction.
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, field_type, attrs| {
        if (attrs.defaultValue(field_type) != null) continue; // optional in the schema
        if (!hasTopLevelKey(json, name)) {
            if (missing.items.len > 0) missing.appendSlice(alloc, ", ") catch return null;
            missing.appendSlice(alloc, name) catch return null;
        }
    }
    if (missing.items.len == 0) return "a required field is absent";
    return std.fmt.allocPrint(alloc, "required field(s) absent: {s}", .{missing.items}) catch "a required field is absent";
}

/// Does `json`, a flat JSON object, have a top-level key `key`? Matches
/// key names only, never text inside string values. Assumes schema-style
/// keys (plain identifiers, no escapes) — true of every tool here.
fn hasTopLevelKey(json: []const u8, key: []const u8) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    var i: usize = 0;
    while (i < json.len) : (i += 1) {
        const c = json[i];
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '{' => depth += 1,
            '}' => if (depth > 0) {
                depth -= 1;
            },
            '"' => {
                // A quote at depth 1 starts a key; deeper, a value.
                if (depth == 1) {
                    const close = std.mem.indexOfScalarPos(u8, json, i + 1, '"') orelse return false;
                    if (std.mem.eql(u8, json[i + 1 .. close], key)) return true;
                    i = close;
                } else {
                    in_string = true;
                }
            },
            else => {},
        }
    }
    return false;
}

// ---- read.

const ReadArgs = struct {
    path: []const u8,
    offset: i64 = 1,
    limit: ?i64 = null,
};

pub fn read(ctx: Context, args_json: []const u8) Result {
    const a = switch (Args(ReadArgs).parse(ctx, args_json)) {
        .ok => |v| v,
        else => |p| return Args(ReadArgs).failResult(ctx, "read", p),
    };
    if (a.offset < 1) return .{ .text = "offset must be >= 1.", .failed = true };

    var dir = workDir(ctx, a.path) catch |e| return noWorkDir(ctx, e);
    defer dir.close(ctx.io);
    // A directory opens fine on macOS and only fails at read time with a
    // bare error name; name it up front.
    if (dir.statFile(ctx.io, a.path, .{})) |st| {
        if (st.kind == .directory) return fail(ctx, "{s} is a directory.", .{a.path});
    } else |_| {}
    // Read one byte past the cap so an over-limit file is detected without
    // discarding what was read: `.limited` returns StreamTooLong with every
    // preceding byte gone, which left the model nothing to work with.
    const f = dir.openFile(ctx.io, a.path, .{}) catch |e|
        return fail(ctx, "Cannot read {s}: {s}", .{ a.path, explain(e) });
    defer f.close(ctx.io);
    var rbuf: [4096]u8 = undefined;
    var fr = f.reader(ctx.io, &rbuf);
    const data = fr.interface.readAllocShort(ctx.alloc, max_read_bytes + 1) catch |e|
        return fail(ctx, "Cannot read {s}: {s}", .{ a.path, explain(e) });
    defer ctx.alloc.free(data);
    const over_limit = data.len > max_read_bytes;
    const text: []const u8 = if (over_limit) data[0..max_read_bytes] else data;

    // Slice into lines, keep [offset, offset+limit).
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(ctx.alloc);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |ln| lines.append(ctx.alloc, ln) catch return .{ .text = "Out of memory.", .failed = true };
    // Drop a trailing empty element produced by a final newline.
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();

    const start: usize = @intCast(a.offset - 1);
    if (start >= lines.items.len) {
        // offset re-reads from byte 0, so it can never reach past the cap:
        // say that, rather than pretending the file ends where the read did.
        if (over_limit) return fail(ctx, "offset {d} is past the {d} lines read; the file exceeds the {d}-byte read limit — use bash (tail -c +{d} {s}) for the rest.", .{ a.offset, lines.items.len, max_read_bytes, max_read_bytes + 1, a.path });
        return fail(ctx, "offset {d} is past end of file ({d} lines).", .{ a.offset, lines.items.len });
    }
    const end: usize = if (a.limit) |l| @min(lines.items.len, start + @as(usize, @intCast(@max(l, 0)))) else lines.items.len;

    var aw: std.Io.Writer.Allocating = .init(ctx.alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    const width = std.fmt.count("{d}", .{end});
    for (lines.items[start..end], start..) |ln, i| {
        if (aw.written().len > max_output_bytes) {
            w.print("... [truncated at {d} bytes; {d} more lines not shown — use offset {d}]\n", .{ max_output_bytes, end - i, i + 1 }) catch {};
            break;
        }
        var num_buf: [24]u8 = undefined;
        const num = std.fmt.bufPrint(&num_buf, "{d}", .{i + 1}) catch unreachable;
        for (num.len..width) |_| w.writeByte(' ') catch {};
        // One line can exceed the whole output budget (minified JS, data
        // files); cap it so the tool result stays bounded and one line
        // cannot crowd out the rest.
        const max_line = max_output_bytes / 4;
        const shown = ln[0..@min(ln.len, max_line)];
        w.print("{s}  {s}{s}\n", .{ num, shown, if (shown.len < ln.len) " …[line truncated]" else "" }) catch {};
    }
    // The file outran the read cap: say so, and where to continue.
    if (over_limit) w.print("... [file exceeds the {d}-byte read limit; only the first {d} bytes were read — use bash (tail -c +{d} {s}) for the rest]\n", .{ max_read_bytes, max_read_bytes, max_read_bytes + 1, a.path }) catch {};
    return .{ .text = aw.toOwnedSlice() catch "Out of memory." };
}

// ---- bash.

/// A command's outcome in pieces, so a caller can present the streams
/// its own way. `term_text` is the `exit: …` line's tail: the reason a
/// command was cut short (`stopped`), else the process's exit status.
pub const ShellRun = struct {
    stdout: []const u8,
    stderr: []const u8,
    /// Set when the command was cut short: "timed out", "interrupted by
    /// user", "output limit exceeded".
    stopped: ?[]const u8,
    /// `exited with code N`, `signal N`, … (a `Term` formatted), or the
    /// stop reason when `stopped` is set.
    term_text: []const u8,
    /// The command did not finish cleanly: stopped, or a failing status.
    failed: bool,
    /// bash is done, but a process it left in the background still has
    /// the output open: that process runs on, and what it prints is lost.
    background: bool = false,
};

/// When a running command is stopped: after this long without output,
/// and after this long altogether.
pub const Limits = struct {
    quiet_ms: ?i64 = null,
    total_ms: ?i64 = null,
    /// Past `ctx.max_output_bytes`, drop the middle of the output and let
    /// the command go on, instead of stopping it.
    keep_ends: bool = false,
};

/// Output within a budget: all of it, or its start and its end. The
/// middle is dropped as it arrives, so memory stays bounded whatever a
/// command prints. Three quarters go to the end: that is where a build or
/// a test run says what went wrong.
const Ends = struct {
    buf: std.ArrayList(u8) = .empty,
    /// Bytes dropped so far, all from after `startLen` of the budget.
    dropped: usize = 0,
    budget: usize = 0,

    fn startLen(budget: usize) usize {
        return budget / 4;
    }

    /// Cut down to `budget` bytes. Repeatable, with the same budget or a
    /// smaller one.
    fn squeeze(self: *Ends, budget: usize) void {
        const b = self.buf.items;
        if (b.len <= budget) return;
        const start = startLen(budget);
        const end = budget - start;
        std.mem.copyForwards(u8, b[start..budget], b[b.len - end ..]);
        self.dropped += b.len - budget;
        self.budget = budget;
        self.buf.shrinkRetainingCapacity(budget);
    }

    /// The text, with a line where the middle was. Cut at line ends where
    /// one is near, so neither side shows half a line as if it were whole.
    fn toText(self: *Ends, alloc: std.mem.Allocator, hint: []const u8) ![]const u8 {
        if (self.dropped == 0) return self.buf.toOwnedSlice(alloc);
        const b = self.buf.items;
        const near = 4096;
        var start: []const u8 = b[0..startLen(self.budget)];
        var end: []const u8 = b[start.len..];
        if (std.mem.lastIndexOfScalar(u8, start, '\n')) |i| {
            if (start.len - i <= near) start = start[0 .. i + 1];
        }
        if (std.mem.indexOfScalar(u8, end, '\n')) |i| {
            if (i < near and i + 1 < end.len) end = end[i + 1 ..];
        }
        const omitted = self.dropped + b.len - start.len - end.len;
        const nl: []const u8 = if (start.len > 0 and start[start.len - 1] != '\n') "\n" else "";
        const text = try std.fmt.allocPrint(alloc, "{s}{s}... [{d} bytes omitted here; {s}]\n{s}", .{ start, nl, omitted, hint, end });
        self.buf.deinit(alloc);
        self.* = .{};
        return text;
    }
};

/// `text` within `max` bytes, as `bash` output is kept: whole, or its
/// start and its end.
pub fn clip(alloc: std.mem.Allocator, text: []const u8, max: usize, hint: []const u8) ![]const u8 {
    if (text.len <= max) return text;
    var ends = Ends{};
    errdefer ends.buf.deinit(alloc);
    try ends.buf.appendSlice(alloc, text);
    ends.squeeze(max);
    return ends.toText(alloc, hint);
}

const BashArgs = struct {
    command: []const u8,
    timeout: ?i64 = null,
};

pub fn bash(ctx: Context, args_json: []const u8) Result {
    const a = switch (Args(BashArgs).parse(ctx, args_json)) {
        .ok => |v| v,
        else => |p| return Args(BashArgs).failResult(ctx, "bash", p),
    };
    const limits: Limits = if (a.timeout) |ms|
        .{ .keep_ends = true, .total_ms = std.math.clamp(ms, 100, max_bash_timeout_ms) }
    else
        .{ .keep_ends = true, .quiet_ms = default_bash_quiet_ms, .total_ms = max_bash_timeout_ms };
    const run = runShellLimited(ctx, a.command, limits) catch |e|
        return fail(ctx, "bash failed to start: {s}", .{explain(e)});

    var aw: std.Io.Writer.Allocating = .init(ctx.alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    w.print("exit: {s}\n", .{run.term_text}) catch {};
    if (run.background) w.writeAll("note: a background process was left running with this command's output still open. What it prints from now on is lost and may end it; to keep one alive, redirect its output (cmd >log 2>&1 &).\n") catch {};
    if (run.stdout.len > 0) {
        w.writeAll("--- stdout ---\n") catch {};
        w.writeAll(run.stdout) catch {};
        if (run.stdout[run.stdout.len - 1] != '\n') w.writeByte('\n') catch {};
    }
    if (run.stderr.len > 0) {
        w.writeAll("--- stderr ---\n") catch {};
        w.writeAll(run.stderr) catch {};
        if (run.stderr[run.stderr.len - 1] != '\n') w.writeByte('\n') catch {};
    }
    return .{ .text = aw.toOwnedSlice() catch "Out of memory.", .failed = run.failed };
}

/// Run one shell line in the session cwd — the same executor the `bash`
/// tool uses — for a caller that shows the output itself (the TUI's
/// `!command`). Stopped after `default_bash_quiet_ms` without output; no
/// limit in all, since the user is there to interrupt it. Everything it
/// returns is allocated from `ctx.alloc`.
pub fn runShell(ctx: Context, command: []const u8) !ShellRun {
    return runShellLimited(ctx, command, .{ .quiet_ms = default_bash_quiet_ms });
}

/// Run a command under `limits`, the interrupt flag and the output cap,
/// all checked on every pass whatever the command is doing: printing
/// without a pause, running on with its output closed, or gone with a
/// background job still holding the pipes. (They were only checked when
/// nothing had been printed for 100 ms, and not at all once the output
/// was closed, so such commands could not be stopped.)
pub fn runShellLimited(ctx: Context, command: []const u8, limits: Limits) !ShellRun {
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ "bash", "-c", command },
        .cwd = .{ .path = ctx.cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // Own process group: an interrupt must take the whole tree, or
        // bash's children keep the pipes open and the read never ends.
        .pgid = 0,
    });
    // The pipes are polled here; `child` keeps only the process to reap.
    const pipes = [2]std.Io.File{ child.stdout.?, child.stderr.? };
    child.stdout = null;
    child.stderr = null;
    defer for (pipes) |p| p.close(ctx.io);
    // A command that is cut short dies with everything it started. One
    // that ended by itself has been reaped, and `id` is null.
    defer if (child.id) |id| {
        killGroup(id);
        child.kill(ctx.io);
    };

    const max = ctx.max_output_bytes;
    var out = [2]Ends{ .{}, .{} };
    errdefer for (&out) |*o| o.buf.deinit(ctx.alloc);
    var fds: [2]std.posix.pollfd = undefined;
    for (&fds, pipes) |*fd, p| fd.* = .{ .fd = p.handle, .events = std.posix.POLL.IN, .revents = 0 };

    const started = nowMs(ctx.io);
    var last_output = started;
    var term: ?std.process.Child.Term = null;
    var exited_at: i64 = 0;
    var background = false;
    var nap: i32 = 1;
    const stopped: ?[]const u8 = run: while (true) {
        // With both pipes at their end there is only the exit to wait
        // for, usually a moment away: look again soon, then less often.
        const was_open = fds[0].fd >= 0 or fds[1].fd >= 0;
        const ready = try std.posix.poll(&fds, if (was_open) 100 else nap);
        if (!was_open) nap = @min(nap * 2, 50);
        const now = nowMs(ctx.io);
        if (ready > 0) last_output = now;
        for (&fds, &out) |*fd, *o| {
            if (fd.revents == 0) continue;
            var buf: [16 * 1024]u8 = undefined;
            const n = std.posix.read(fd.fd, &buf) catch 0; // unreadable is as good as ended
            if (n == 0) fd.fd = -1; // poll skips a negative fd
            try o.buf.appendSlice(ctx.alloc, buf[0..n]);
            if (limits.keep_ends) {
                if (o.buf.items.len >= 2 * max) o.squeeze(max);
                if (o.dropped > max_flood_bytes) break :run "output limit exceeded";
            } else if (o.buf.items.len > max) {
                o.buf.shrinkRetainingCapacity(max);
                break :run "output limit exceeded";
            }
        }
        const open = fds[0].fd >= 0 or fds[1].fd >= 0;

        if (term == null) {
            term = reapIfExited(&child);
            exited_at = now;
            // What bash wrote before exiting may have landed since the
            // poll above: go round once more before deciding anything.
            if (term != null and open) continue;
        }
        if (term != null) {
            if (!open) break null;
            // A pipe still open is held by something bash left behind.
            // Take what is there (it may never stop printing), then go.
            if (ready == 0 or now - exited_at > 250) {
                background = true;
                break null;
            }
            continue;
        }

        if (ctx.interrupt) |flag| if (flag.load(.acquire)) break "interrupted by user";
        if (limits.quiet_ms) |ms| if (now - last_output >= ms) break "timed out";
        if (limits.total_ms) |ms| if (now - started >= ms) break "timed out";
    };

    if (limits.keep_ends) {
        // One result holds both streams: half the room each, and what a
        // short one leaves goes to the other.
        for (&out) |*o| o.squeeze(max);
        const lens = [2]usize{ out[0].buf.items.len, out[1].buf.items.len };
        for (&out, 0..) |*o, i| o.squeeze(@max(max / 2, max -| lens[1 - i]));
    }
    const hint = "to see it all, run again with the output in a file (cmd >log 2>&1) and read that";
    const stdout = try out[0].toText(ctx.alloc, hint);
    errdefer ctx.alloc.free(stdout);
    const stderr = try out[1].toText(ctx.alloc, hint);
    errdefer ctx.alloc.free(stderr);
    if (stopped) |why| return .{ .stdout = stdout, .stderr = stderr, .stopped = why, .term_text = why, .failed = true };
    // Term.format, not "{t}": the tag name alone drops the exit code the
    // model needs to tell success from failure.
    var tw: std.Io.Writer.Allocating = .init(ctx.alloc);
    errdefer tw.deinit();
    try term.?.format(&tw.writer);
    const term_text = try tw.toOwnedSlice();
    return .{ .stdout = stdout, .stderr = stderr, .stopped = null, .term_text = term_text, .failed = !term.?.success(), .background = background };
}

/// The child's exit status if it has exited, without waiting for it.
fn reapIfExited(child: *std.process.Child) ?std.process.Child.Term {
    var status: c_int = 0;
    const pid = std.c.waitpid(child.id.?, &status, std.posix.W.NOHANG);
    if (pid == 0) return null;
    child.id = null; // reaped, so not ours to kill any more
    if (pid < 0) return .{ .unknown = 0 };
    return std.Io.Threaded.statusToTerm(@bitCast(status));
}

/// For durations: it never jumps, as the time of day can.
pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// SIGKILL the child's whole process group: it was spawned with pgid 0,
/// so the group id is its pid.
fn killGroup(id: std.process.Child.Id) void {
    const pid: std.posix.pid_t = @intCast(id);
    std.posix.kill(-pid, .KILL) catch std.posix.kill(pid, .KILL) catch {};
}

// ---- edit.

const EditArgs = struct {
    path: []const u8,
    oldText: []const u8,
    newText: []const u8,
};

pub const SpliceError = error{ NotFound, Ambiguous, OutOfMemory };

/// Replace the single occurrence of `old_text` in `data` with
/// `new_text`. Ambiguity is an error on purpose: a tool that guesses
/// which occurrence the model meant silently edits the wrong place.
pub fn spliceEdit(alloc: std.mem.Allocator, data: []const u8, old_text: []const u8, new_text: []const u8) SpliceError![]u8 {
    const first = std.mem.indexOf(u8, data, old_text) orelse return error.NotFound;
    if (std.mem.indexOfPos(u8, data, first + 1, old_text) != null) return error.Ambiguous;

    const out = try alloc.alloc(u8, data.len - old_text.len + new_text.len);
    @memcpy(out[0..first], data[0..first]);
    @memcpy(out[first..][0..new_text.len], new_text);
    @memcpy(out[first + new_text.len ..], data[first + old_text.len ..]);
    return out;
}

pub fn edit(ctx: Context, args_json: []const u8) Result {
    const a = switch (Args(EditArgs).parse(ctx, args_json)) {
        .ok => |v| v,
        else => |p| return Args(EditArgs).failResult(ctx, "edit", p),
    };
    if (a.oldText.len == 0) return .{ .text = "oldText must not be empty.", .failed = true };

    var dir = workDir(ctx, a.path) catch |e| return noWorkDir(ctx, e);
    defer dir.close(ctx.io);
    const data = dir.readFileAlloc(ctx.io, a.path, ctx.alloc, .limited(max_edit_bytes)) catch |e| switch (e) {
        // .limited is "read up to the limit; more remains -> error":
        // StreamTooLong is how an over-limit file reports itself.
        error.StreamTooLong => return fail(ctx, "Cannot edit {s}: file exceeds the {d}-byte edit limit; rewrite it with bash instead.", .{ a.path, max_edit_bytes }),
        else => return fail(ctx, "Cannot read {s}: {s}", .{ a.path, explain(e) }),
    };
    defer ctx.alloc.free(data);

    const out = spliceEdit(ctx.alloc, data, a.oldText, a.newText) catch |e| switch (e) {
        error.NotFound => return fail(ctx, "oldText not found in {s}.", .{a.path}),
        error.Ambiguous => return fail(ctx, "oldText matches more than once in {s}; include more surrounding context.", .{a.path}),
        error.OutOfMemory => return .{ .text = "Out of memory.", .failed = true },
    };
    defer ctx.alloc.free(out);

    dir.writeFile(ctx.io, .{ .sub_path = a.path, .data = out }) catch |e|
        return fail(ctx, "Cannot write {s}: {s}", .{ a.path, explain(e) });
    return .{ .text = std.fmt.allocPrint(ctx.alloc, "Edited {s}.", .{a.path}) catch "Edited." };
}

// ---- write.

const WriteArgs = struct {
    path: []const u8,
    content: []const u8,
};

pub fn write(ctx: Context, args_json: []const u8) Result {
    const a = switch (Args(WriteArgs).parse(ctx, args_json)) {
        .ok => |v| v,
        else => |p| return Args(WriteArgs).failResult(ctx, "write", p),
    };
    if (a.content.len > max_edit_bytes) return fail(ctx, "write refused: content is {d} bytes, over the {d}-byte limit; write it in pieces or with bash.", .{ a.content.len, max_edit_bytes });

    var dir = workDir(ctx, a.path) catch |e| return noWorkDir(ctx, e);
    defer dir.close(ctx.io);

    // Create parent directories like the pi tool does.
    if (std.fs.path.dirname(a.path)) |parent| {
        dir.createDirPath(ctx.io, parent) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return fail(ctx, "Cannot create directory {s}: {s}", .{ parent, explain(e) }),
        };
    }

    dir.writeFile(ctx.io, .{ .sub_path = a.path, .data = a.content }) catch |e|
        return fail(ctx, "Cannot write {s}: {s}", .{ a.path, explain(e) });
    return .{ .text = std.fmt.allocPrint(ctx.alloc, "Wrote {d} bytes to {s}.", .{ a.content.len, a.path }) catch "Wrote." };
}
