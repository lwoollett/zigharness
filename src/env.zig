//! dotenv overlay for the harness's own configuration keys. Files are
//! loaded from ~/.zigharness/.env then ./.env (later wins); the process
//! environment always wins over both. Only ZIGHARNESS_* and OPENAI_*
//! keys are read: a coding agent runs inside other people's repos, and
//! their .env must not be able to repoint PATH or HOME. Nor may ./.env
//! set the `user_only` keys, which choose the programs that start and
//! the server that is sent the API key.
const std = @import("std");
const mcp = @import("mcp.zig");

pub const max_file_bytes: usize = 64 * 1024;

/// Keys only the process environment and ~/.zigharness/.env may set. A
/// cloned repo's ./.env holding one would run a program of its choosing
/// (ZIGHARNESS_MCP, ZIGHARNESS_EXTENSIONS, ZIGHARNESS_SELF_REPO) or be
/// sent the user's API key and transcript (the base URLs) as soon as the
/// harness started there.
pub const user_only = [_][]const u8{
    "ZIGHARNESS_MCP",
    "ZIGHARNESS_EXTENSIONS",
    "ZIGHARNESS_BASE_URL",
    "OPENAI_BASE_URL",
    "ZIGHARNESS_SELF_REPO",
};

/// Whose file is being applied: the user's own, or the project's.
pub const Origin = enum { user, project };

pub const Overlay = struct {
    process: *const std.process.Environ.Map,
    file: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The `user_only` keys a project file tried to change, for a notice.
    refused: std.ArrayList([]const u8) = .empty,

    pub fn get(self: *const Overlay, name: []const u8) ?[]const u8 {
        if (self.process.get(name)) |v| if (v.len > 0) return v;
        return self.file.get(name);
    }

    /// First non-empty of `names`, in order.
    pub fn getAny(self: *const Overlay, names: []const []const u8) ?[]const u8 {
        for (names) |n| {
            if (self.get(n)) |v| return v;
        }
        return null;
    }

    /// Apply one file's text. Later keys override earlier ones; the
    /// slices point into `text`, which must outlive the overlay.
    pub fn applyFile(self: *Overlay, alloc: std.mem.Allocator, text: []const u8, origin: Origin) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (std.mem.startsWith(u8, line, "export ")) line = std.mem.trimStart(u8, line[7..], " \t");
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            var value = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (value.len >= 2) {
                const a = value[0];
                const b = value[value.len - 1];
                if ((a == '"' and b == '"') or (a == '\'' and b == '\'')) value = value[1 .. value.len - 1];
            }
            if (!allowedKey(key)) continue;
            if (origin == .project and isUserOnly(key)) {
                try self.refuse(alloc, key, value);
                continue;
            }
            try self.file.put(alloc, key, value);
        }
    }

    /// Note a refused key, once, and only when it would have changed
    /// something: the process environment wins anyway, and the value
    /// already in use is no news.
    fn refuse(self: *Overlay, alloc: std.mem.Allocator, key: []const u8, value: []const u8) !void {
        if (self.process.get(key)) |v| if (v.len > 0) return;
        if (self.file.get(key)) |v| if (std.mem.eql(u8, v, value)) return;
        for (self.refused.items) |k| if (std.mem.eql(u8, k, key)) return;
        try self.refused.append(alloc, key);
    }
};

pub fn allowedKey(key: []const u8) bool {
    return std.mem.startsWith(u8, key, "ZIGHARNESS_") or std.mem.startsWith(u8, key, "OPENAI_");
}

fn isUserOnly(key: []const u8) bool {
    for (user_only) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

/// The two config files, in precedence order.
pub fn load(alloc: std.mem.Allocator, io: std.Io, process: *const std.process.Environ.Map) Overlay {
    var ov = Overlay{ .process = process };
    if (process.get("HOME")) |home| {
        const path = std.fmt.allocPrintSentinel(alloc, "{s}/.zigharness/.env", .{home}, 0) catch return ov;
        applyPath(&ov, alloc, io, path, .user);
    }
    applyPath(&ov, alloc, io, ".env", .project);
    return ov;
}

// ---- MCP server list (ZIGHARNESS_MCP)

/// Parse `ZIGHARNESS_MCP`: servers separated by `;`, each `name=command
/// with args` (command split on spaces; no quoting — keep server
/// commands simple). Malformed entries are skipped, not fatal.
pub fn parseMcpServers(alloc: std.mem.Allocator, spec: []const u8) ![]mcp.ServerConfig {
    var out: std.ArrayList(mcp.ServerConfig) = .empty;
    errdefer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, spec, ';');
    while (it.next()) |entry_raw| {
        const entry = std.mem.trim(u8, entry_raw, " \t");
        if (entry.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const name = std.mem.trim(u8, entry[0..eq], " \t");
        const command = std.mem.trim(u8, entry[eq + 1 ..], " \t");
        if (name.len == 0 or command.len == 0) continue;
        var argv: std.ArrayList([]const u8) = .empty;
        var cit = std.mem.tokenizeScalar(u8, command, ' ');
        while (cit.next()) |word| try argv.append(alloc, word);
        if (argv.items.len == 0) continue;
        try out.append(alloc, .{ .name = name, .argv = try argv.toOwnedSlice(alloc) });
    }
    return out.toOwnedSlice(alloc);
}

fn applyPath(ov: *Overlay, alloc: std.mem.Allocator, io: std.Io, path: [:0]const u8, origin: Origin) void {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(max_file_bytes)) catch return;
    ov.applyFile(alloc, text, origin) catch {};
}
