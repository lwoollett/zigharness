//! Model providers: `~/.agents/providers.yaml`, and which of them a model
//! name means. See docs/providers.md for the format.
//!
//! Only the user's own file: it says where the keys are sent, and a
//! cloned repository must have no say in that.
const std = @import("std");
const llm = @import("llm.zig");

pub const Model = struct {
    name: []const u8,
    /// Its context window in tokens; 0 is unknown.
    context: usize = 0,
};

pub const Provider = struct {
    name: []const u8,
    api_base: []const u8 = "",
    /// The environment variable its key is in; empty for a server that
    /// wants none.
    key_var: []const u8 = "",
    api_key: []const u8 = "",
    /// Empty: whatever the server says it has.
    models: []const Model = &.{},

    /// Why it cannot be used now, or null.
    pub fn unusable(self: Provider, alloc: std.mem.Allocator) !?[]const u8 {
        if (self.key_var.len == 0 or self.api_key.len > 0) return null;
        return try std.fmt.allocPrint(alloc, "provider {s} needs {s}, which is not set", .{ self.name, self.key_var });
    }
};

/// A model and where it is served.
pub const Choice = struct {
    /// What it is called here, in the session and on screen:
    /// `provider/model`, or the model alone for the environment's server.
    label: []const u8,
    model: []const u8,
    base_url: []const u8,
    api_key: []const u8,
    context: usize = 0,
};

pub const Providers = struct {
    list: []const Provider = &.{},
    /// The server of ZIGHARNESS_BASE_URL, when that is set.
    env: ?Provider = null,
    /// ZIGHARNESS_CONTEXT_TOKENS, for whatever model; 0 when unset.
    context: usize = 0,

    /// The choice `wanted` names, or in `why` the reason there is none.
    /// `provider/model` is exact. A bare name is the provider that lists
    /// it, else the environment's server, else the only provider there is.
    pub fn resolve(self: *const Providers, alloc: std.mem.Allocator, wanted: []const u8, why: *[]const u8) !?Choice {
        if (wanted.len == 0) {
            why.* = "no model name given";
            return null;
        }
        // A model's own name may have a slash in it: the part before the
        // first is a provider only if there is one called that.
        if (std.mem.indexOfScalar(u8, wanted, '/')) |slash| for (self.list) |p| {
            if (std.mem.eql(u8, p.name, wanted[0..slash]) and slash + 1 < wanted.len) return self.choose(alloc, p, wanted[slash + 1 ..], why);
        };
        var found: ?Provider = null;
        for (self.list) |p| for (p.models) |m| if (std.mem.eql(u8, m.name, wanted)) {
            if (found) |f| {
                why.* = try std.fmt.allocPrint(alloc, "both {s} and {s} have {s}: say {s}/{s} or {s}/{s}", .{ f.name, p.name, wanted, f.name, wanted, p.name, wanted });
                return null;
            }
            found = p;
        };
        // One whose key is missing does not stand in the way of a server
        // that was set up in the environment.
        if (found) |p| if (self.env == null or try p.unusable(alloc) == null) return self.choose(alloc, p, wanted, why);
        if (self.env) |e| {
            // Often the same server under its name: then it goes by that.
            for (self.list) |p| if (std.mem.eql(u8, p.api_base, e.api_base) and std.mem.eql(u8, p.api_key, e.api_key)) return self.choose(alloc, p, wanted, why);
            return self.choose(alloc, e, wanted, why);
        }
        if (self.list.len == 1) return self.choose(alloc, self.list[0], wanted, why);
        why.* = try std.fmt.allocPrint(alloc, "no provider lists {s}: say provider/{s}", .{ wanted, wanted });
        return null;
    }

    fn choose(self: *const Providers, alloc: std.mem.Allocator, p: Provider, name: []const u8, why: *[]const u8) !?Choice {
        if (try p.unusable(alloc)) |reason| {
            why.* = reason;
            return null;
        }
        var context: usize = 0;
        for (p.models) |m| if (std.mem.eql(u8, m.name, name)) {
            context = m.context;
        };
        return .{
            .label = if (p.name.len > 0) try std.fmt.allocPrint(alloc, "{s}/{s}", .{ p.name, name }) else try alloc.dupe(u8, name),
            .model = try alloc.dupe(u8, name),
            .base_url = p.api_base,
            .api_key = p.api_key,
            .context = if (self.context > 0) self.context else context,
        };
    }

    /// `label` is at a provider whose models we know, and not among them:
    /// allowed, for lists lag behind, but more likely a slip.
    pub fn unlisted(self: *const Providers, label: []const u8) bool {
        for (self.list) |p| {
            if (p.models.len == 0 or label.len <= p.name.len or label[p.name.len] != '/' or !std.mem.startsWith(u8, label, p.name)) continue;
            for (p.models) |m| if (std.mem.eql(u8, m.name, label[p.name.len + 1 ..])) return false;
            return true;
        }
        return false;
    }

    /// The first model of the first provider that can be used.
    pub fn first(self: *const Providers, alloc: std.mem.Allocator) !?[]const u8 {
        for (self.list) |p| {
            if (p.models.len > 0 and try p.unusable(alloc) == null) return try std.fmt.allocPrint(alloc, "{s}/{s}", .{ p.name, p.models[0].name });
        }
        return null;
    }
};

/// The file's providers, in its order, or an error and in `why` what is
/// wrong and on which line. A part of YAML: two levels of `key: value`,
/// and a list. What it does not read, it refuses: a setting that is passed
/// over in silence looks like one that does not work.
pub fn parse(alloc: std.mem.Allocator, text: []const u8, why: *[]const u8) error{ Invalid, OutOfMemory }![]Provider {
    var out: std.ArrayList(Provider) = .empty;
    var models: std.ArrayList(Model) = .empty;
    var in_models = false;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const bad = struct {
        fn f(a: std.mem.Allocator, w: *[]const u8, at: usize, comptime fmt: []const u8, args: anytype) error{ Invalid, OutOfMemory } {
            w.* = try std.fmt.allocPrint(a, "line {d}: " ++ fmt, .{at} ++ args);
            return error.Invalid;
        }
    }.f;
    while (lines.next()) |raw| {
        n += 1;
        const full = std.mem.trimEnd(u8, uncomment(raw), " \t\r");
        const line = std.mem.trimStart(u8, full, " ");
        if (line.len == 0 or std.mem.eql(u8, full, "---")) continue;
        if (line[0] == '\t') return bad(alloc, why, n, "indent with spaces, not tabs", .{});
        const indented = line.len < full.len;

        if (line[0] == '-' and (line.len == 1 or line[1] == ' ')) {
            if (!in_models) return bad(alloc, why, n, "a list is only for models", .{});
            try models.append(alloc, model(std.mem.trim(u8, line[1..], " ")) orelse return bad(alloc, why, n, "expected `- model` or `- model: context window in tokens`", .{}));
            out.items[out.items.len - 1].models = models.items;
            continue;
        }
        const colon = keyEnd(line) orelse return bad(alloc, why, n, "expected `key: value`", .{});
        const key = unquote(line[0..colon]);
        const value = std.mem.trim(u8, line[colon + 1 ..], " ");
        in_models = false;
        if (!indented) {
            if (value.len > 0) return bad(alloc, why, n, "{s} is a provider: its settings go on the lines below, indented", .{key});
            if (key.len == 0 or std.mem.indexOfAny(u8, key, "/ \t") != null) return bad(alloc, why, n, "a provider's name has no spaces or slashes", .{});
            for (out.items) |p| if (std.mem.eql(u8, p.name, key)) return bad(alloc, why, n, "{s} is there twice", .{key});
            try out.append(alloc, .{ .name = key });
            models = .empty;
            continue;
        }
        if (out.items.len == 0) return bad(alloc, why, n, "{s} belongs under a provider's name", .{key});
        const p = &out.items[out.items.len - 1];
        if (std.mem.eql(u8, key, "api_base")) {
            p.api_base = std.mem.trimEnd(u8, unquote(value), "/");
            if (!std.mem.startsWith(u8, p.api_base, "http://") and !std.mem.startsWith(u8, p.api_base, "https://")) return bad(alloc, why, n, "api_base starts with http:// or https://", .{});
        } else if (std.mem.eql(u8, key, "api_key")) {
            const v = unquote(value);
            if (v.len == 0) continue;
            if (v.len < 4 or !std.mem.startsWith(u8, v, "${") or v[v.len - 1] != '}') return bad(alloc, why, n, "api_key names a variable, as ${{MY_KEY}}: a key itself does not belong in this file", .{});
            p.key_var = v[2 .. v.len - 1];
        } else if (std.mem.eql(u8, key, "models")) {
            in_models = true;
            if (value.len == 0) continue;
            if (value.len < 2 or value[0] != '[' or value[value.len - 1] != ']') return bad(alloc, why, n, "models is a list", .{});
            var it = std.mem.tokenizeScalar(u8, value[1 .. value.len - 1], ',');
            while (it.next()) |item| try models.append(alloc, model(std.mem.trim(u8, item, " ")) orelse return bad(alloc, why, n, "cannot read the model {s}", .{item}));
            p.models = models.items;
            in_models = false;
        } else return bad(alloc, why, n, "{s} is not a setting: there are api_base, api_key and models", .{key});
    }
    for (out.items) |p| if (p.api_base.len == 0) {
        why.* = try std.fmt.allocPrint(alloc, "{s} has no api_base", .{p.name});
        return error.Invalid;
    };
    return out.items;
}

/// `name`, or `name: 200000`.
fn model(item: []const u8) ?Model {
    const colon = keyEnd(item) orelse {
        const name = unquote(item);
        return if (name.len > 0) .{ .name = name } else null;
    };
    const name = unquote(item[0..colon]);
    if (name.len == 0) return null;
    const context = std.fmt.parseInt(usize, std.mem.trim(u8, item[colon + 1 ..], " "), 10) catch return null;
    return .{ .name = name, .context = context };
}

/// The colon that ends a key: one before a space or the end of the line,
/// so not the one in `qwen3:8b`.
fn keyEnd(line: []const u8) ?usize {
    const from = if (line.len > 0 and (line[0] == '"' or line[0] == '\'')) (std.mem.indexOfScalarPos(u8, line, 1, line[0]) orelse return null) else 0;
    for (line[from..], from..) |c, i| if (c == ':' and (i + 1 == line.len or line[i + 1] == ' ')) return i;
    return null;
}

/// A `#` starts a comment at the start of a line or after a space.
fn uncomment(line: []const u8) []const u8 {
    for (line, 0..) |c, i| if (c == '#' and (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t')) return line[0..i];
    return line;
}

fn unquote(text: []const u8) []const u8 {
    const s = std.mem.trim(u8, text, " ");
    if (s.len >= 2 and (s[0] == '"' or s[0] == '\'') and s[s.len - 1] == s[0]) return s[1 .. s.len - 1];
    return s;
}

/// What `name` is set to in the text of a .env file.
pub fn envValue(text: []const u8, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "export ")) line = std.mem.trimStart(u8, line[7..], " ");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), name)) found = unquote(line[eq + 1 ..]);
    }
    return found;
}

/// The models a server says it has: GET /models, as OpenAI has it. Most
/// leave out the context window; vLLM and OpenRouter each have a name for
/// it.
pub fn fetchModels(alloc: std.mem.Allocator, io: std.Io, p: Provider) ![]Model {
    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(alloc);
    const auth = try std.fmt.allocPrint(alloc, "Bearer {s}", .{p.api_key});
    const res = try client.fetch(.{
        .location = .{ .url = try std.fmt.allocPrint(alloc, "{s}/models", .{p.api_base}) },
        .headers = .{ .authorization = if (p.api_key.len > 0) .{ .override = auth } else .default },
        .response_writer = &body.writer,
    });
    if (res.status != .ok) return error.HttpStatus;
    return parseModels(alloc, body.written());
}

pub fn parseModels(alloc: std.mem.Allocator, body: []const u8) ![]Model {
    const Wire = struct {
        data: []const struct { id: []const u8, max_model_len: ?usize = null, context_length: ?usize = null },
    };
    const wire = try std.json.parseFromSliceLeaky(Wire, alloc, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const out = try alloc.alloc(Model, wire.data.len);
    for (wire.data, out) |m, *o| o.* = .{ .name = m.id, .context = m.max_model_len orelse m.context_length orelse 0 };
    return out;
}

/// `~/.agents/providers.yaml` with its keys filled in. `get` looks in the
/// environment; a key that is not there may be in `~/.agents/.env`.
pub fn load(alloc: std.mem.Allocator, io: std.Io, home: []const u8, env: anytype, why: *[]const u8) error{ Invalid, OutOfMemory }![]const Provider {
    const files = std.Io.Dir.cwd();
    const path = try std.fmt.allocPrint(alloc, "{s}/.agents/providers.yaml", .{home});
    const text = files.readFileAlloc(io, path, alloc, .limited(256 * 1024)) catch |e| {
        if (e == error.FileNotFound) return &.{};
        why.* = @errorName(e);
        return error.Invalid;
    };
    const list = try parse(alloc, text, why);
    const dotenv = files.readFileAlloc(io, try std.fmt.allocPrint(alloc, "{s}/.agents/.env", .{home}), alloc, .limited(256 * 1024)) catch "";
    for (list) |*p| if (p.key_var.len > 0) {
        p.api_key = env.get(p.key_var) orelse envValue(dotenv, p.key_var) orelse "";
    };
    return list;
}

/// The model new sessions start with, where `/model --default` puts it.
fn defaultPath(alloc: std.mem.Allocator, home: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/.zigharness/model", .{home});
}

pub fn readDefault(alloc: std.mem.Allocator, io: std.Io, home: []const u8) ?[]const u8 {
    const path = defaultPath(alloc, home) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4096)) catch return null;
    const name = std.mem.trim(u8, text, " \t\r\n");
    return if (name.len > 0) name else null;
}

pub fn writeDefault(alloc: std.mem.Allocator, io: std.Io, home: []const u8, label: []const u8) !void {
    const text = try std.fmt.allocPrint(alloc, "{s}\n", .{label});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try defaultPath(alloc, home), .data = text });
}

// ---- tests

test "the environment's server goes by its name in providers.yaml, if it is there with the same key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var why: []const u8 = "";
    var ps = Providers{
        .list = &.{.{ .name = "zai", .api_base = "http://z", .api_key = "k", .models = &.{} }},
        .env = .{ .name = "", .api_base = "http://z", .api_key = "k" },
    };
    try std.testing.expectEqualStrings("zai/m", (try ps.resolve(arena.allocator(), "m", &why)).?.label);
    ps.env.?.api_key = "another";
    try std.testing.expectEqualStrings("m", (try ps.resolve(arena.allocator(), "m", &why)).?.label);
}

const testing = std.testing;

test "a listed model whose provider lacks its key is asked of the environment's server, if there is one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var why: []const u8 = "";
    var ps = Providers{
        .list = &.{.{ .name = "zai", .api_base = "http://z", .key_var = "NOT_SET", .models = &.{.{ .name = "m" }} }},
        .env = .{ .name = "", .api_base = "http://z", .api_key = "k" },
    };
    try std.testing.expectEqualStrings("m", (try ps.resolve(arena.allocator(), "m", &why)).?.label);
    ps.env = null;
    try std.testing.expect(try ps.resolve(arena.allocator(), "m", &why) == null);
}

test "parse: providers in order, models with and without a window, comments and quotes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const list = try parse(a,
        \\# mine
        \\zai:
        \\  api_base: https://api.z.ai/api/coding/paas/v4/
        \\  api_key: ${Z_AI_API_KEY}   # from the shell
        \\  models:
        \\    - glm-5.4: 200000
        \\    - "glm-5.3-flash"
        \\
        \\local:
        \\    api_base: "http://localhost:8000/v1"
        \\    models: [qwen3:8b, 'big one': 1000]
        \\open:
        \\  api_base: https://x.y/v1
        \\  api_key:
        \\  models: []
    , &why);
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqualStrings("https://api.z.ai/api/coding/paas/v4", list[0].api_base);
    try testing.expectEqualStrings("Z_AI_API_KEY", list[0].key_var);
    try testing.expectEqualStrings("glm-5.4", list[0].models[0].name);
    try testing.expectEqual(@as(usize, 200_000), list[0].models[0].context);
    try testing.expectEqualStrings("glm-5.3-flash", list[0].models[1].name);
    try testing.expectEqualStrings("qwen3:8b", list[1].models[0].name);
    try testing.expectEqual(@as(usize, 1000), list[1].models[1].context);
    try testing.expectEqual(@as(usize, 0), list[2].models.len);
}

test "parse: what it cannot read is refused by line, a literal key above all, and never repeated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "a:\n  api_base: http://x\n  api_key: sk-123456", "line 3: api_key names a variable" },
        .{ "a:\n  api_base: x", "line 2: api_base starts with" },
        .{ "a:\n  url: http://x", "line 2: url is not a setting" },
        .{ "a:\n  models: []", "a has no api_base" },
        .{ "api_base: http://x", "line 1: api_base is a provider" },
        .{ "  api_base: http://x", "line 1: api_base belongs under" },
        .{ "a:\n\tapi_base: http://x", "line 2: indent with spaces" },
        .{ "a:\n  api_base: http://x\na:", "line 3: a is there twice" },
        .{ "a:\n  models:\n    - m: lots", "line 3: expected `- model`" },
        .{ "a/b:", "line 1: a provider's name" },
    };
    for (cases) |c| {
        var why: []const u8 = "";
        try testing.expectError(error.Invalid, parse(a, c[0], &why));
        if (!std.mem.startsWith(u8, why, c[1])) std.debug.print("{s}\n", .{why});
        try testing.expect(std.mem.startsWith(u8, why, c[1]));
        try testing.expect(std.mem.indexOf(u8, why, "123456") == null);
    }
}

test "resolve: exact, by listing, the environment's server, the only one; or why not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two = [_]Provider{
        .{ .name = "zai", .api_base = "http://z", .key_var = "K", .api_key = "k", .models = &.{ .{ .name = "glm", .context = 5 }, .{ .name = "both" } } },
        .{ .name = "local", .api_base = "http://l", .models = &.{ .{ .name = "both" }, .{ .name = "org/m" } } },
    };
    var why: []const u8 = "";
    var ps = Providers{ .list = &two };
    const glm = (try ps.resolve(a, "glm", &why)).?;
    try testing.expectEqualStrings("zai/glm", glm.label);
    try testing.expectEqualStrings("glm", glm.model);
    try testing.expectEqual(@as(usize, 5), glm.context);
    try testing.expectEqualStrings("http://l", (try ps.resolve(a, "local/new", &why)).?.base_url);
    try testing.expectEqualStrings("local/org/m", (try ps.resolve(a, "org/m", &why)).?.label);
    try testing.expect(try ps.resolve(a, "both", &why) == null);
    try testing.expectEqualStrings("both zai and local have both: say zai/both or local/both", why);
    try testing.expect(try ps.resolve(a, "other", &why) == null);
    try testing.expectEqualStrings("no provider lists other: say provider/other", why);
    ps.env = .{ .name = "", .api_base = "http://e" };
    try testing.expectEqualStrings("other", (try ps.resolve(a, "other", &why)).?.label);
    ps = .{ .list = two[1..], .context = 9 };
    try testing.expectEqual(@as(usize, 9), (try ps.resolve(a, "other", &why)).?.context);
    const locked = [_]Provider{.{ .name = "p", .api_base = "http://p", .key_var = "NOPE", .models = &.{.{ .name = "m" }} }};
    ps = .{ .list = &locked };
    try testing.expect(try ps.resolve(a, "m", &why) == null);
    try testing.expectEqualStrings("provider p needs NOPE, which is not set", why);
    try testing.expect(try ps.first(a) == null);
}

test "envValue, parseModels" {
    try testing.expectEqualStrings("b", envValue("# x\nexport A=\"b\"\nAA=c\n", "A").?);
    try testing.expect(envValue("AA=c", "A") == null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try parseModels(arena.allocator(), "{\"object\":\"list\",\"data\":[{\"id\":\"a\",\"created\":1},{\"id\":\"b\",\"max_model_len\":32}]}");
    try testing.expectEqualStrings("a", got[0].name);
    try testing.expectEqual(@as(usize, 32), got[1].context);
}
