//! The four tools. Each handler takes its raw JSON arguments string
//! (as the model produced it), runs against the real filesystem or
//! shell, and returns the text fed back to the model as the tool
//! message. Errors are returned as text too — the model should see
//! "No such file" and recover, not crash the loop.
const std = @import("std");

pub const max_read_bytes: usize = 64 * 1024;
pub const max_output_bytes: usize = 64 * 1024;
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
    const data = dir.readFileAlloc(ctx.io, a.path, ctx.alloc, .limited(max_read_bytes)) catch |e| {
        if (e == error.FileTooBig) return .{ .text = "File exceeds read limit.", .failed = true };
        return fail(ctx, "Cannot read {s}: {s}", .{ a.path, @errorName(e) });
    };
    defer ctx.alloc.free(data);

    // Slice into lines, keep [offset, offset+limit).
    var lines = std.ArrayList([]const u8).empty;
    defer lines.deinit(ctx.alloc);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |ln| lines.append(ctx.alloc, ln) catch return .{ .text = "Out of memory.", .failed = true };
    // Drop a trailing empty element produced by a final newline.
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();

    const start: usize = @intCast(a.offset - 1);
    if (start >= lines.items.len) return fail(ctx, "offset {d} is past end of file ({d} lines).", .{ a.offset, lines.items.len });
    const end: usize = if (a.limit) |l| @min(lines.items.len, start + @as(usize, @intCast(@max(l, 0)))) else lines.items.len;

    var aw: std.Io.Writer.Allocating = .init(ctx.alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    const width = std.fmt.count("{d}", .{end});
    for (lines.items[start..end], start..) |ln, i| {
        if (aw.written().len > max_output_bytes) {
            w.print("... [truncated at {d} bytes]\n", .{max_output_bytes}) catch {};
            break;
        }
        var num_buf: [24]u8 = undefined;
        const num = std.fmt.bufPrint(&num_buf, "{d}", .{i + 1}) catch unreachable;
        for (num.len..width) |_| w.writeByte(' ') catch {};
        w.print("{s}  {s}\n", .{ num, ln }) catch {};
    }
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

    const res = std.process.run(ctx.alloc, ctx.io, .{
        .argv = &.{ "bash", "-c", a.command },
        .cwd = .{ .path = ctx.cwd },
        .stdout_limit = .limited(max_output_bytes),
        .stderr_limit = .limited(max_output_bytes),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .boot } },
    }) catch |e| {
        return fail(ctx, "bash failed to run: {s}", .{@errorName(e)});
    };
    defer ctx.alloc.free(res.stdout);
    defer ctx.alloc.free(res.stderr);

    var aw: std.Io.Writer.Allocating = .init(ctx.alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    w.writeAll("exit: ") catch {};
    // Term.format, not "{t}": the tag name alone drops the exit code the
    // model needs to tell success from failure.
    res.term.format(w) catch {};
    w.writeByte('\n') catch {};
    if (res.stdout.len > 0) {
        w.writeAll("--- stdout ---\n") catch {};
        w.writeAll(res.stdout) catch {};
        if (res.stdout[res.stdout.len - 1] != '\n') w.writeByte('\n') catch {};
    }
    if (res.stderr.len > 0) {
        w.writeAll("--- stderr ---\n") catch {};
        w.writeAll(res.stderr) catch {};
        if (res.stderr[res.stderr.len - 1] != '\n') w.writeByte('\n') catch {};
    }
    return .{ .text = aw.toOwnedSlice() catch "Out of memory.", .failed = !res.term.success() };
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
    const data = dir.readFileAlloc(ctx.io, a.path, ctx.alloc, .unlimited) catch |e|
        return fail(ctx, "Cannot read {s}: {s}", .{ a.path, @errorName(e) });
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
