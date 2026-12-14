//! The four tools. Each handler takes its raw JSON arguments string
//! (as the model produced it), runs against the real filesystem or
//! shell, and returns the text fed back to the model as the tool
//! message. Errors are returned as text too — the model should see
//! "No such file" and recover, not crash the loop.
const std = @import("std");

pub const max_read_bytes: usize = 64 * 1024;
pub const max_output_bytes: usize = 64 * 1024;
/// Cap on what `edit` may load and what `write` will accept. `read` is
/// bounded by max_read_bytes, but a model emitting an endless write (or
/// an edit against a huge file) otherwise gets an unbounded allocation
/// on a path where failure is invisible to the model.
pub const max_edit_bytes: usize = 1024 * 1024;
pub const default_bash_timeout_ms: i64 = 60_000;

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
};

// ---- Tool schemas (JSON Schema for the arguments object).

pub const read_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"File path, absolute or relative to the working directory."},"offset":{"type":"integer","description":"1-based line number to start from.","default":1},"limit":{"type":"integer","description":"Maximum number of lines to return."}},"required":["path"]}
++ "";

pub const bash_schema =
    \\{"type":"object","properties":{"command":{"type":"string","description":"The shell command to run via bash -c."},"timeout":{"type":"integer","description":"Timeout in milliseconds (default 60000, max 600000)."}},"required":["command"]}
++ "";

pub const edit_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"File to edit."},"oldText":{"type":"string","description":"Exact text to replace. Must match exactly once in the file."},"newText":{"type":"string","description":"Replacement text."}},"required":["path","oldText","newText"]}
++ "";

pub const trim_schema =
    \\{"type":"object","properties":{"keep_last":{"type":"integer","description":"Keep only the last N turns of conversation in context; everything older is dropped from view (the full history stays on disk and resumes)."},"note":{"type":"string","description":"Short summary of what the dropped turns established — shown as a note so the facts survive the cut."}},"required":["keep_last"]}
++ "";

pub const write_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"File to create or overwrite."},"content":{"type":"string","description":"Full file content."}},"required":["path","content"]}
++ "";

// ---- Dispatch.

pub fn dispatch(ctx: Context, name: []const u8, args_json: []const u8) Result {
    if (std.mem.eql(u8, name, "read")) return read(ctx, args_json);
    if (std.mem.eql(u8, name, "bash")) return bash(ctx, args_json);
    if (std.mem.eql(u8, name, "edit")) return edit(ctx, args_json);
    if (std.mem.eql(u8, name, "write")) return write(ctx, args_json);
    return .{ .text = "Unknown tool.", .failed = true };
}

/// Relative paths resolve against the SESSION directory, not wherever
/// the process happened to be started from (bash already ran there). If
/// that directory is gone, fall back to the process cwd so the tool
/// reports the missing file rather than a confusing directory error.
fn workDir(ctx: Context) std.Io.Dir {
    return std.Io.Dir.cwd().openDir(ctx.io, ctx.cwd, .{}) catch std.Io.Dir.cwd();
}

fn fail(ctx: Context, comptime fmt: []const u8, args: anytype) Result {
    const text = std.fmt.allocPrint(ctx.alloc, fmt, args) catch return .{ .text = "Out of memory.", .failed = true };
    return .{ .text = text, .failed = true };
}

fn Args(comptime T: type) type {
    return struct {
        fn parse(ctx: Context, json: []const u8) ?T {
            return std.json.parseFromSliceLeaky(T, ctx.alloc, json, .{
                .ignore_unknown_fields = true,
            }) catch null;
        }
    };
}

// ---- read.

const ReadArgs = struct {
    path: []const u8,
    offset: i64 = 1,
    limit: ?i64 = null,
};

pub fn read(ctx: Context, args_json: []const u8) Result {
    const a = Args(ReadArgs).parse(ctx, args_json) orelse
        return .{ .text = "Invalid arguments for read.", .failed = true };
    if (a.offset < 1) return .{ .text = "offset must be >= 1.", .failed = true };

    var dir = workDir(ctx);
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
        return fail(ctx, "Cannot read {s}: {s}", .{ a.path, @errorName(e) });
    defer f.close(ctx.io);
    var rbuf: [4096]u8 = undefined;
    var fr = f.reader(ctx.io, &rbuf);
    const data = fr.interface.readAllocShort(ctx.alloc, max_read_bytes + 1) catch |e|
        return fail(ctx, "Cannot read {s}: {s}", .{ a.path, @errorName(e) });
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

const BashArgs = struct {
    command: []const u8,
    timeout: ?i64 = null,
};

pub fn bash(ctx: Context, args_json: []const u8) Result {
    const a = Args(BashArgs).parse(ctx, args_json) orelse
        return .{ .text = "Invalid arguments for bash.", .failed = true };
    const ms = std.math.clamp(a.timeout orelse default_bash_timeout_ms, 100, 600_000);

    var child = std.process.spawn(ctx.io, .{
        .argv = &.{ "bash", "-c", a.command },
        .cwd = .{ .path = ctx.cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // Own process group: an interrupt must take the whole tree, or
        // bash's children keep the pipes open and the read never ends.
        .pgid = 0,
    }) catch |e| return fail(ctx, "bash failed to start: {s}", .{@errorName(e)});
    defer child.kill(ctx.io);

    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(ctx.alloc, ctx.io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    // Poll in short slices so the interrupt flag is seen within ~100ms.
    // `ms` is an inactivity timeout, as std.process.run's was.
    var idle_ms: i64 = 0;
    var stopped: ?[]const u8 = null;
    while (true) {
        mr.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .boot } }) catch |e| switch (e) {
            error.EndOfStream => break,
            error.Timeout => {
                if (ctx.interrupt) |flag| {
                    if (flag.load(.acquire)) {
                        stopped = "interrupted by user";
                        break;
                    }
                }
                idle_ms += 100;
                if (idle_ms >= ms) {
                    stopped = "timed out";
                    break;
                }
                continue;
            },
            else => break,
        };
        idle_ms = 0;
        if (mr.reader(0).buffered().len > max_output_bytes or mr.reader(1).buffered().len > max_output_bytes) {
            stopped = "output limit exceeded";
            break;
        }
    }
    if (stopped != null) killGroup(child.id.?);

    const term = child.wait(ctx.io) catch std.process.Child.Term{ .unknown = 0 };
    const stdout = mr.toOwnedSlice(0) catch "";
    const stderr = mr.toOwnedSlice(1) catch "";
    defer ctx.alloc.free(stdout);
    defer ctx.alloc.free(stderr);

    var aw: std.Io.Writer.Allocating = .init(ctx.alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    w.writeAll("exit: ") catch {};
    if (stopped) |why| {
        w.print("{s}", .{why}) catch {};
    } else {
        // Term.format, not "{t}": the tag name alone drops the exit code the
        // model needs to tell success from failure.
        term.format(w) catch {};
    }
    w.writeByte('\n') catch {};
    if (stdout.len > 0) {
        w.writeAll("--- stdout ---\n") catch {};
        w.writeAll(stdout) catch {};
        if (stdout[stdout.len - 1] != '\n') w.writeByte('\n') catch {};
    }
    if (stderr.len > 0) {
        w.writeAll("--- stderr ---\n") catch {};
        w.writeAll(stderr) catch {};
        if (stderr[stderr.len - 1] != '\n') w.writeByte('\n') catch {};
    }
    return .{ .text = aw.toOwnedSlice() catch "Out of memory.", .failed = stopped != null or !term.success() };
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
    const a = Args(EditArgs).parse(ctx, args_json) orelse
        return .{ .text = "Invalid arguments for edit.", .failed = true };
    if (a.oldText.len == 0) return .{ .text = "oldText must not be empty.", .failed = true };

    var dir = workDir(ctx);
    defer dir.close(ctx.io);
    const data = dir.readFileAlloc(ctx.io, a.path, ctx.alloc, .limited(max_edit_bytes)) catch |e| switch (e) {
        // .limited is "read up to the limit; more remains -> error":
        // StreamTooLong is how an over-limit file reports itself.
        error.StreamTooLong => return fail(ctx, "Cannot edit {s}: file exceeds the {d}-byte edit limit; rewrite it with bash instead.", .{ a.path, max_edit_bytes }),
        else => return fail(ctx, "Cannot read {s}: {s}", .{ a.path, @errorName(e) }),
    };
    defer ctx.alloc.free(data);

    const out = spliceEdit(ctx.alloc, data, a.oldText, a.newText) catch |e| switch (e) {
        error.NotFound => return fail(ctx, "oldText not found in {s}.", .{a.path}),
        error.Ambiguous => return fail(ctx, "oldText matches more than once in {s}; include more surrounding context.", .{a.path}),
        error.OutOfMemory => return .{ .text = "Out of memory.", .failed = true },
    };
    defer ctx.alloc.free(out);

    dir.writeFile(ctx.io, .{ .sub_path = a.path, .data = out }) catch |e|
        return fail(ctx, "Cannot write {s}: {s}", .{ a.path, @errorName(e) });
    return .{ .text = std.fmt.allocPrint(ctx.alloc, "Edited {s}.", .{a.path}) catch "Edited." };
}

// ---- write.

const WriteArgs = struct {
    path: []const u8,
    content: []const u8,
};

pub fn write(ctx: Context, args_json: []const u8) Result {
    const a = Args(WriteArgs).parse(ctx, args_json) orelse
        return .{ .text = "Invalid arguments for write.", .failed = true };
    if (a.content.len > max_edit_bytes) return fail(ctx, "write refused: content is {d} bytes, over the {d}-byte limit; write it in pieces or with bash.", .{ a.content.len, max_edit_bytes });

    var dir = workDir(ctx);
    defer dir.close(ctx.io);

    // Create parent directories like the pi tool does.
    if (std.fs.path.dirname(a.path)) |parent| {
        dir.createDirPath(ctx.io, parent) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return fail(ctx, "Cannot create directory {s}: {s}", .{ parent, @errorName(e) }),
        };
    }

    dir.writeFile(ctx.io, .{ .sub_path = a.path, .data = a.content }) catch |e|
        return fail(ctx, "Cannot write {s}: {s}", .{ a.path, @errorName(e) });
    return .{ .text = std.fmt.allocPrint(ctx.alloc, "Wrote {d} bytes to {s}.", .{ a.content.len, a.path }) catch "Wrote." };
}
