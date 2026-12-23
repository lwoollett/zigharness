//! Skills: directories with a SKILL.md, which says how to do one kind of
//! task. The model is told of each by name and description, and reads the
//! file when one fits; the user can also switch one on for good.
const std = @import("std");

/// Roots, in lookup order: the session directory's `skills/` and
/// `.agents/skills/`, then `~/.zigharness/skills`, then `~/.agents/skills`.
/// The first hit wins: a project's skill shadows a user's of that name.
pub const Skill = struct {
    name: []const u8,
    path: []const u8, // absolute path of the SKILL.md
    /// What it is for and when to use it: the frontmatter's, else the first
    /// line of text.
    description: []const u8 = "",
    /// The author wants it used only when the user says so.
    manual: bool = false,
};

/// How much of a SKILL.md is looked at for its frontmatter.
const head_bytes = 16 * 1024;
/// The most one description takes in the prompt, and all of them together.
const max_description = 1024;
pub const max_listing = 32 * 1024;

fn roots(alloc: std.mem.Allocator, cwd: []const u8, home: ?[]const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "skills", ".agents/skills" }) |d| try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cwd, d }));
    if (home) |h| for ([_][]const u8{ ".zigharness/skills", ".agents/skills" }) |d| try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ h, d }));
    return out.items;
}

/// Every skill visible from `cwd`, name-sorted, each name once. `alloc` is
/// an arena.
pub fn list(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8) ![]Skill {
    var out: std.ArrayList(Skill) = .empty;
    for (try roots(alloc, cwd, home)) |root| {
        // Collect names with the dir open, close it, then probe each
        // SKILL.md — the Threaded Io backend reuses fd numbers, and a
        // file open/close nested inside an active readdir handed the
        // dir's fd back to getdents (BADF). No nesting, no problem.
        var names: std.ArrayList([]const u8) = .empty;
        {
            var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterateAssumeFirstIteration();
            while (it.next(io) catch null) |entry| {
                // Installers link skills in as often as they copy them.
                if (entry.kind != .directory and entry.kind != .sym_link) continue;
                try names.append(alloc, try alloc.dupe(u8, entry.name));
            }
        }
        next: for (names.items) |name| {
            for (out.items) |known| if (std.mem.eql(u8, known.name, name)) continue :next;
            const path = try std.fmt.allocPrint(alloc, "{s}/{s}/SKILL.md", .{ root, name });
            const head = readHead(alloc, io, path) orelse continue;
            if (head.len == 0) continue;
            var sk = try describe(alloc, head);
            sk.name = name;
            sk.path = path;
            try out.append(alloc, sk);
        }
    }
    std.mem.sort(Skill, out.items, {}, struct {
        fn lt(_: void, a: Skill, b: Skill) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    return out.items;
}

pub fn find(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8, name: []const u8) !?Skill {
    for (try list(alloc, io, cwd, home)) |sk| if (std.mem.eql(u8, sk.name, name)) return sk;
    return null;
}

/// The name of the skill whose SKILL.md `path` is; null for another file.
pub fn nameOf(path: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, std.fs.path.basename(path), "SKILL.md")) return null;
    const dir = std.fs.path.dirname(path) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(std.fs.path.dirname(dir) orelse return null), "skills")) return null;
    return std.fs.path.basename(dir);
}

fn readHead(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var r = f.reader(io, &buf);
    return r.interface.readAllocShort(alloc, head_bytes) catch null;
}

/// Description and flags out of the start of a SKILL.md.
fn describe(alloc: std.mem.Allocator, head: []const u8) !Skill {
    var out = Skill{ .name = "", .path = "" };
    var body = std.mem.trimStart(u8, head, "\xef\xbb\xbf");
    var lines = std.mem.splitScalar(u8, body, '\n');
    if (std.mem.eql(u8, std.mem.trim(u8, lines.first(), " \t\r"), "---")) {
        body = "";
        var value: std.ArrayList(u8) = .empty;
        var key: []const u8 = "";
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, " \t\r");
            const closing = std.mem.eql(u8, line, "---");
            const more = line.len == 0 or line[0] == ' ' or line[0] == '\t';
            if (!closing and more) {
                // The value goes on, as YAML lets it: folded into one line.
                const part = std.mem.trim(u8, line, " \t");
                if (part.len > 0 and value.items.len > 0) try value.append(alloc, ' ');
                try value.appendSlice(alloc, part);
                continue;
            }
            try set(alloc, &out, key, value.items);
            if (closing) {
                body = lines.rest();
                break;
            }
            value = .empty;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
                key = "";
                continue;
            };
            key = std.mem.trim(u8, line[0..colon], " \t");
            const first = std.mem.trim(u8, line[colon + 1 ..], " \t");
            // `>`, `|-` and the like only say that the text is below.
            if (first.len == 0 or ((first[0] == '>' or first[0] == '|') and first.len <= 3)) continue;
            try value.appendSlice(alloc, first);
        }
    }
    if (out.description.len == 0) {
        var it = std.mem.tokenizeAny(u8, body, "\r\n");
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, "# \t");
            if (line.len == 0) continue;
            out.description = line;
            break;
        }
    }
    out.description = try printable(alloc, out.description);
    return out;
}

fn set(alloc: std.mem.Allocator, out: *Skill, key: []const u8, raw: []const u8) !void {
    const eql = std.mem.eql;
    const value = try unquote(alloc, raw);
    if (eql(u8, key, "description")) {
        out.description = try alloc.dupe(u8, value);
    } else if (eql(u8, key, "disable-model-invocation")) {
        out.manual = out.manual or eql(u8, value, "true");
    } else if (eql(u8, key, "enabled")) {
        out.manual = out.manual or eql(u8, value, "false");
    }
}

fn unquote(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (s.len < 2 or s[0] != s[s.len - 1]) return s;
    const inner = s[1 .. s.len - 1];
    if (s[0] == '\'') return std.mem.replaceOwned(u8, alloc, inner, "''", "'");
    if (s[0] != '"') return s;
    return std.json.parseFromSliceLeaky([]const u8, alloc, s, .{}) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else inner;
}

/// One line of valid UTF-8: what goes into the prompt and on the screen.
fn printable(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try std.fmt.allocPrint(alloc, "{f}", .{std.unicode.fmtUtf8(text)});
    for (out) |*c| if (c.* < ' ' or c.* == 0x7f) {
        c.* = ' ';
    };
    return out;
}

/// At most `max` bytes of `text`, not ending within a character.
fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

/// What the model is told: a line per skill, by name, file and description.
/// Empty when there is none for it. Those in `active` are in the prompt
/// whole. With very many, each description gets less, but none is left out.
pub fn describeAll(alloc: std.mem.Allocator, skills: []const Skill, active: []const []const u8) ![]const u8 {
    var shown: std.ArrayList(Skill) = .empty;
    var fixed: usize = 0;
    var text: usize = 0;
    next: for (skills) |sk| {
        if (sk.manual) continue;
        for (active) |p| if (std.mem.eql(u8, p, sk.path)) continue :next;
        try shown.append(alloc, sk);
        fixed += sk.name.len + sk.path.len + 8;
        text += @min(sk.description.len, max_description);
    }
    if (shown.items.len == 0) return "";
    const each: usize = if (fixed + text <= max_listing) max_description else (max_listing -| fixed) / shown.items.len;
    var w: std.Io.Writer.Allocating = .init(alloc);
    for (shown.items) |sk| {
        const d = cut(sk.description, each);
        try w.writer.print("- {s} ({s}): {s}{s}\n", .{ sk.name, sk.path, d, if (d.len < sk.description.len) "…" else "" });
    }
    return w.written();
}

// ---- tests

const testing = std.testing;

test "describe: quoted, folded and plain descriptions; no frontmatter; who may use it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "---\nname: x\ndescription: \"Say \\\"hi\\\": \\u00e9\"\n---\nbody", "Say \"hi\": é" },
        .{ "---\r\ndescription: 'it''s: fine'\r\nversion: 1\r\n---\r\n", "it's: fine" },
        .{ "---\ndescription: >-\n  one\n  two: 2\n\n  three\nlicense: MIT\n---\n", "one two: 2 three" },
        .{ "---\ndescription: plain\n  goes on\n---\n", "plain goes on" },
        .{ "\n# Deploy rules\n\nmore", "Deploy rules" },
        .{ "---\nname: x\n---\n\n# Title\n", "Title" },
        .{ "---\ndescription: never closed\n", "" },
        .{ "---\ndescription: a\tb\x1b[2J\n---\n", "a b [2J" },
    }) |c| try testing.expectEqualStrings(c[1], (try describe(a, c[0])).description);
    try testing.expect((try describe(a, "---\ndescription: d\ndisable-model-invocation: true\n---\n")).manual);
    try testing.expect((try describe(a, "---\nenabled: false\n---\nx")).manual);
    try testing.expect(!(try describe(a, "---\nenabled: true\n---\nx")).manual);
}

test "describeAll: all are named, however many; not the manual ones, nor those already there" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [900]u8 = @splat('d');
    var many: [100]Skill = undefined;
    for (&many, 0..) |*s, i| s.* = .{ .name = try std.fmt.allocPrint(a, "s{d}", .{i}), .path = try std.fmt.allocPrint(a, "/s/{d}", .{i}), .description = &long };
    many[3].manual = true;
    const text = try describeAll(a, &many, &.{"/s/4"});
    try testing.expectEqual(@as(usize, 98), std.mem.count(u8, text, "\n"));
    try testing.expect(text.len < max_listing + 100 * 4);
    try testing.expect(std.mem.indexOf(u8, text, "- s99 (/s/99): ddd") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- s3 (") == null and std.mem.indexOf(u8, text, "- s4 (") == null);
    try testing.expectEqualStrings("", try describeAll(a, many[3..4], &.{}));
    try testing.expectEqualStrings("é", cut("éé", 3));
}

test "nameOf: a SKILL.md in a skills directory, nothing else" {
    try testing.expectEqualStrings("zmk", nameOf("/h/.agents/skills/zmk/SKILL.md").?);
    try testing.expect(nameOf("/h/.agents/skills/zmk/notes.md") == null);
    try testing.expect(nameOf("/h/docs/SKILL.md") == null);
    try testing.expect(nameOf("SKILL.md") == null);
}
