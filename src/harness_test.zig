//! Tests for the harness modules. Each case pins a bug that happened
//! live at least once.
const std = @import("std");
const zom = @import("zom");
const testing = std.testing;
const model = @import("model.zig");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const store_mod = @import("store.zig");
const term = @import("term.zig");
const markdown = @import("markdown.zig");
const env_mod = @import("env.zig");
const agent = @import("agent.zig");
const mcp = @import("mcp.zig");

// ---- llm.zig

fn testArena() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(testing.allocator);
}

test "buildRequestBody: replays tool_calls verbatim and tool results carry their id" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    const transcript = [_]model.Message{
        .{ .role = .user, .content = "hi \"quoted\" \\ end" },
        .{ .role = .assistant, .content = "", .tool_calls_json = "[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]" },
        .{ .role = .tool, .content = "1  line", .tool_call_id = "c1", .tool_name = "read" },
    };
    const defs = [_]llm.Tool{.{ .name = "read", .description = "d", .parameters_json = "{\"type\":\"object\"}" }};
    const body = try llm.buildRequestBody(a, .{ .model = "m" }, "", &transcript, &defs);

    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    try testing.expectEqualStrings("m", v.object.get("model").?.string);
    try testing.expect(v.object.get("stream").?.bool);
    try testing.expect(v.object.get("stream_options").?.object.get("include_usage").?.bool);
    const msgs = v.object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 3), msgs.len);
    try testing.expectEqualStrings("hi \"quoted\" \\ end", msgs[0].object.get("content").?.string);
    try testing.expect(msgs[1].object.get("tool_calls") != null);
    try testing.expectEqualStrings("c1", msgs[2].object.get("tool_call_id").?.string);
    try testing.expectEqual(@as(usize, 1), v.object.get("tools").?.array.items.len);
}

test "sanitizeUtf8: valid text is copied, invalid bytes become U+FFFD" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    const clean = try model.sanitizeUtf8(a, "plain text");
    try testing.expectEqualStrings("plain text", clean);

    // 0xE2 promises a 3-byte sequence that never completes: one U+FFFD
    // for it, one for the stray 0xFF, valid tail kept.
    const fixed = try model.sanitizeUtf8(a, "a\xe2M\xffz");
    try testing.expect(std.unicode.utf8ValidateSlice(fixed));
    try testing.expectEqualStrings("a\u{FFFD}M\u{FFFD}z", fixed);
}

test "buildRequestBody: invalid-UTF-8 tool content is a string, never a byte array" {
    // Live bug: a bash result containing raw 0xE2 (macOS cat -v passes
    // 0xA0-0xFF through) was stringified as "content":[101,...], which
    // the API answers with a 400 — and the persisted transcript replayed
    // it on every resume, bricking the session.
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    const transcript = [_]model.Message{
        .{ .role = .user, .content = "run it" },
        .{ .role = .assistant, .content = "", .tool_calls_json = "[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]" },
        .{ .role = .tool, .content = "exit: \xe2M-^]", .tool_call_id = "c1", .tool_name = "bash" },
    };
    const body = try llm.buildRequestBody(a, .{ .model = "m" }, "", &transcript, &.{});
    try testing.expect(std.mem.indexOf(u8, body, "\"content\":[") == null);

    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const content = v.object.get("messages").?.array.items[2].object.get("content").?;
    try testing.expect(content == .string);
    try testing.expect(std.unicode.utf8ValidateSlice(content.string));
    try testing.expect(std.mem.indexOf(u8, content.string, "\u{FFFD}") != null);
}

test "tools.dispatch: shell bytes that are not valid UTF-8 are sanitized" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = tools.Context{ .alloc = a, .io = testing.io, .cwd = "." };

    // printf octal 342 = 0xE2, an incomplete 3-byte sequence.
    const res = tools.dispatch(ctx, "bash", "{\"command\":\"printf 'a\\\\342Mb'\"}");
    try testing.expect(!res.failed);
    try testing.expect(std.unicode.utf8ValidateSlice(res.text));
    try testing.expect(std.mem.indexOf(u8, res.text, "a\u{FFFD}Mb") != null);
}

test "buildRequestBody: no tools means no tools key" {
    var arena = testArena();
    defer arena.deinit();
    const body = try llm.buildRequestBody(arena.allocator(), .{}, "", &.{.{ .role = .user, .content = "x" }}, &.{});
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{});
    try testing.expect(v.object.get("tools") == null);
    // No system prompt, no system message.
    try testing.expectEqualStrings("user", v.object.get("messages").?.array.items[0].object.get("role").?.string);
}

test "buildRequestBody: a system prompt is the first message and never persisted" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const body = try llm.buildRequestBody(a, .{}, "be terse", &.{ .{ .role = .user, .content = "x" }, .{ .role = .assistant, .content = "y" } }, &.{});
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const msgs = v.object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 3), msgs.len);
    try testing.expectEqualStrings("system", msgs[0].object.get("role").?.string);
    try testing.expectEqualStrings("be terse", msgs[0].object.get("content").?.string);
    try testing.expectEqualStrings("user", msgs[1].object.get("role").?.string);
}

// ---- llm.zig: stream assembly (chunk shapes recorded from NIM).

test "Accumulator: reasoning, text, tool_calls and the usage trailer" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var acc = llm.Accumulator{};
    defer acc.deinit(a);

    try testing.expect((try acc.feed(a, "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"I\"},\"finish_reason\":null}]}")).text == null);
    try testing.expectEqualStrings("Hi there, friend.", (try acc.feed(a, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hi there, friend.\"},\"finish_reason\":null}]}")).text.?);
    try testing.expect((try acc.feed(a, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-c940\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"/etc/hosts\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}")).text == null);
    try testing.expect((try acc.feed(a, "{\"choices\":[],\"usage\":{\"prompt_tokens\":179}}")).text == null);

    try testing.expectEqual(@as(i64, 179), acc.usage.?.prompt_tokens);
    const r = try acc.finish(a);
    try testing.expectEqualStrings("Hi there, friend.", r.content);
    try testing.expectEqual(@as(i64, 179), r.usage.?.prompt_tokens);
    try testing.expectEqualStrings("tool_calls", r.finish_reason);
    try testing.expectEqual(@as(usize, 1), r.tool_calls.len);
    try testing.expectEqualStrings("call-c940", r.tool_calls[0].id);
    try testing.expectEqualStrings("read", r.tool_calls[0].name);
    try testing.expectEqualStrings("{\"path\":\"/etc/hosts\"}", r.tool_calls[0].arguments_json);
    // The replay blob must be the array itself. A whole message object
    // here was the live 400: "invalid type: map, expected a sequence".
    try testing.expect(r.tool_calls_json[0] == '[');
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, r.tool_calls_json, .{});
    try testing.expectEqual(@as(usize, 1), v.array.items.len);
}

test "Accumulator: fragmented tool-call names and arguments reassemble by index" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var acc = llm.Accumulator{};
    defer acc.deinit(a);

    // The first fragment carries the id and a name prefix; later ones
    // carry only arguments, and a second call arrives in the same chunk.
    _ = try acc.feed(a, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"ed\",\"arguments\":\"\"}}]},\"finish_reason\":null}]}");
    _ = try acc.feed(a, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"it\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\"}}]},\"finish_reason\":null}]}");
    _ = try acc.feed(a, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"oldText\\\":\\\"x\\\"}\"}},{\"index\":1,\"id\":\"call_2\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}");

    const r = try acc.finish(a);
    try testing.expectEqual(@as(usize, 2), r.tool_calls.len);
    try testing.expectEqualStrings("call_1", r.tool_calls[0].id);
    try testing.expectEqualStrings("edit", r.tool_calls[0].name);
    try testing.expectEqualStrings("{\"path\":\"a.txt\",\"oldText\":\"x\"}", r.tool_calls[0].arguments_json);
    try testing.expectEqualStrings("call_2", r.tool_calls[1].id);
    try testing.expectEqualStrings("bash", r.tool_calls[1].name);
}

test "Accumulator: in-stream error chunk is HttpStatus; no chunks is an empty reply" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var acc = llm.Accumulator{};
    defer acc.deinit(a);
    try testing.expectError(error.HttpStatus, acc.feed(a, "{\"error\":{\"message\":\"overloaded\",\"type\":\"Overloaded\",\"code\":503}}"));
    try testing.expectEqualStrings("overloaded", acc.api_error.?);
    try testing.expectError(error.BadJson, acc.feed(a, "not json"));

    var empty = llm.Accumulator{};
    defer empty.deinit(a);
    const r = try empty.finish(a);
    try testing.expectEqualStrings("", r.content);
    try testing.expectEqual(@as(usize, 0), r.tool_calls.len);
    try testing.expectEqualStrings("", r.finish_reason);
    try testing.expectEqualStrings("[]", r.tool_calls_json);
}

test "apiMessage: the words of an error response, wherever the API puts them" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "{\"error\":{\"message\":\"bad key\",\"type\":\"auth\",\"code\":null}}", "bad key" },
        .{ "{\"error\":\"model not found\"}", "model not found" },
        .{ "[{\"error\":{\"code\":400,\"message\":\"bad value\"}}]", "bad value" },
        .{ "{\"detail\":\"Not Found\"}", "Not Found" },
        .{ "{\"message\":\"slow down\"}", "slow down" },
        // Nothing to pick out: the body itself.
        .{ "{\"error\":{\"code\":5}}", "{\"error\":{\"code\":5}}" },
        .{ "<html>Bad Gateway</html>", "<html>Bad Gateway</html>" },
        .{ "", "" },
    }) |c| try testing.expectEqualStrings(c[1], llm.apiMessage(a, c[0]));
}

// ---- tools.zig

test "spliceEdit: replaces the single occurrence, growing and shrinking" {
    const grew = try tools.spliceEdit(testing.allocator, "alpha\nbeta\ngamma", "beta", "the-edit-worked");
    defer testing.allocator.free(grew);
    try testing.expectEqualStrings("alpha\nthe-edit-worked\ngamma", grew);

    const shrank = try tools.spliceEdit(testing.allocator, "x a y", " a ", "b");
    defer testing.allocator.free(shrank);
    try testing.expectEqualStrings("xby", shrank);
}

test "spliceEdit: missing and ambiguous matches are errors, never a guess" {
    try testing.expectError(error.NotFound, tools.spliceEdit(testing.allocator, "abc", "z", "x"));
    try testing.expectError(error.Ambiguous, tools.spliceEdit(testing.allocator, "a a", "a", "b"));
    try testing.expectError(error.Ambiguous, tools.spliceEdit(testing.allocator, "aaa", "aa", "b"));
}

test "dispatch: unknown tool is a failed result, not a crash" {
    var arena = testArena();
    defer arena.deinit();
    const r = tools.dispatch(.{ .alloc = arena.allocator(), .io = undefined, .cwd = "." }, "nope", "{}");
    try testing.expect(r.failed);
}

test "parse errors name the missing field, so one retry fixes it" {
    var arena = testArena();
    defer arena.deinit();
    const ctx = tools.Context{ .alloc = arena.allocator(), .io = undefined, .cwd = "." };

    // Observed live: an edit whose payload put the text first and dropped
    // `path`. "a required field is absent" left the model guessing which.
    const no_path = "{\"newText\":\"b\",\"oldText\":\"a\"}";
    const r = tools.dispatch(ctx, "edit", no_path);
    try testing.expect(r.failed);
    try testing.expect(std.mem.indexOf(u8, r.text, "required field(s) absent: path") != null);

    // Both missing, in schema order; and the byte offset still reported.
    const neither = tools.dispatch(ctx, "edit", "{}");
    try testing.expect(neither.failed);
    try testing.expect(std.mem.indexOf(u8, neither.text, "required field(s) absent: path, oldText, newText") != null);
    try testing.expect(std.mem.indexOf(u8, neither.text, "at byte") != null);

    // A key named inside a VALUE is not a key: this is still `path` missing.
    const decoy = "{\"oldText\":\"say \\\"path\\\" here\",\"newText\":\"x\"}";
    const d = tools.dispatch(ctx, "edit", decoy);
    try testing.expect(std.mem.indexOf(u8, d.text, "absent: path") != null);

    // Fields with defaults are never reported: `read` needs only `path`.
    const only_path = tools.dispatch(ctx, "read", "{}");
    try testing.expect(std.mem.indexOf(u8, only_path.text, "absent: path") != null);
    try testing.expect(std.mem.indexOf(u8, only_path.text, "offset") == null);

    // Not a MissingField: the other hints are untouched.
    const syntax = tools.dispatch(ctx, "read", "{\"path\":\n}");
    try testing.expect(std.mem.indexOf(u8, syntax.text, "required field") == null);
    try testing.expect(std.mem.indexOf(u8, syntax.text, "SyntaxError") != null);
}

// ---- store.zig

const TestDb = struct {
    path: [:0]u8,
    tmp: testing.TmpDir,

    fn init() !TestDb {
        const tmp = testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/h.db", .{tmp.sub_path}, 0);
        return .{ .path = path, .tmp = tmp };
    }

    fn deinit(self: *TestDb) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

const turn1 = "[{\"role\":\"user\",\"content\":\"read it\"},{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]},{\"role\":\"tool\",\"content\":\"1  hello\",\"tool_call_id\":\"c1\",\"name\":\"read\"}]";
const turn2 = "[{\"role\":\"assistant\",\"content\":\"it says hello\"}]";

test "session round-trips through zom; strings outlive the transaction" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    var st = try store_mod.Store.open(testing.allocator, tdb.path);
    const serial = try st.createSession("/tmp/project", "m1", 1000);
    try testing.expectEqual(serial, (try st.lastSession()).?);
    try testing.expectEqual(@as(i64, 1), try st.appendTurn(serial, turn1, 1001));
    try testing.expectEqual(@as(i64, 2), try st.appendTurn(serial, turn2, 1002));
    st.close();

    // A fresh process: reopen the same file.
    var st2 = try store_mod.Store.open(testing.allocator, tdb.path);
    defer st2.close();
    const list = try st2.listSessions(a);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqual(serial, list[0].serial);
    try testing.expectEqual(@as(usize, 2), list[0].turn_count);
    try testing.expectEqualStrings("/tmp/project", list[0].cwd);
    try testing.expectEqualStrings("m1", list[0].model);
    try testing.expectEqual(@as(i64, 1000), list[0].created_ms);

    const loaded = (try st2.loadTranscript(a, serial)).?;
    try testing.expectEqual(@as(usize, 4), loaded.messages.len);
    // tx.get strings live in the tx arena; these must be owned copies,
    // not freed garbage (the live bug: "UUUU" prompts in `show`).
    try testing.expectEqualStrings("read it", loaded.messages[0].content);
    try testing.expectEqual(model.Role.assistant, loaded.messages[1].role);
    try testing.expect(loaded.messages[1].tool_calls_json != null);
    try testing.expectEqual(model.Role.tool, loaded.messages[2].role);
    try testing.expectEqualStrings("c1", loaded.messages[2].tool_call_id.?);
    try testing.expectEqualStrings("it says hello", loaded.messages[3].content);
    try testing.expectEqualStrings("/tmp/project", loaded.cwd);

    // Unknown serial is null, not an error.
    try testing.expect((try st2.loadTranscript(a, 99999)) == null);
}

test "setSessionModel switches mid-session and survives resume" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    var st = try store_mod.Store.open(testing.allocator, tdb.path);
    defer st.close();
    const serial = try st.createSession("/tmp/project", "m1", 1000);
    try st.setSessionModel(serial, "m2");
    const loaded = (try st.loadTranscript(a, serial)).?;
    try testing.expectEqualStrings("m2", loaded.model);
    // Same-name set is a no-op; unknown serial errors, not corrupts.
    try st.setSessionModel(serial, "m2");
    try testing.expectEqualStrings("m2", (try st.loadTranscript(a, serial)).?.model);
    try testing.expectError(error.NoSession, st.setSessionModel(99999, "m3"));
}

test "two sessions list newest-first and each keeps its own turns" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var arena = testArena();
    defer arena.deinit();

    var st = try store_mod.Store.open(testing.allocator, tdb.path);
    defer st.close();
    const s1 = try st.createSession("/a", "m", 1);
    const s2 = try st.createSession("/b", "m", 2);
    _ = try st.appendTurn(s1, turn2, 3);
    try testing.expectEqual(s2, (try st.lastSession()).?);

    const list = try st.listSessions(arena.allocator());
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqual(s2, list[0].serial);
    try testing.expectEqual(s1, list[1].serial);
    try testing.expectEqual(@as(usize, 1), list[1].turn_count);
    try testing.expectEqual(@as(usize, 0), list[0].turn_count);
}

// ---- term.zig

fn decode(a: std.mem.Allocator, dec: *term.KeyDecoder, out: *std.ArrayList(term.Key), chunks: []const []const u8) !void {
    for (chunks) |c| try dec.feed(a, c, out);
}

fn freeKeys(a: std.mem.Allocator, keys: *std.ArrayList(term.Key)) void {
    for (keys.items) |k| {
        if (k == .paste) a.free(k.paste);
    }
    keys.deinit(a);
}

test "visible: control characters are spelled out, text and line ends are left alone" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "plain é ❯ 日本 \t tab\nline", "plain é ❯ 日本 \t tab\nline" },
        .{ "rm -rf ~/x\r\x1b[Kls", "rm -rf ~/x^M^[[Kls" },
        .{ "\x00\x07\x08\x7f", "^@^G^H^?" },
        .{ "\xc2\x9b2J \xe2\x80\xae \xe2\x81\xa6", "<U+009B>2J <U+202E> <U+2066>" },
        // A CRLF is a line end, and only that.
        .{ "a\r\nb\r", "a\nb^M" },
        // Their neighbours, and text cut off inside a character.
        .{ "\xc2\xa0 \xe2\x80\xa6 \xe2\x80 \xc2", "\xc2\xa0 \xe2\x80\xa6 \xe2\x80 \xc2" },
    }) |c| try testing.expectEqualStrings(c[1], try std.fmt.allocPrint(a, "{f}", .{term.visible(c[0])}));

    // The renderer adds its own codes; the text's are spelled out, inside
    // a code block and out, and CRLF text has no stray CR.
    const style = markdown.Style{ .code = "<c>", .reset = "<r>" };
    try testing.expectEqualStrings("x^[[2J <c>y^[]0;z^G<r>\n\n│<r>\n│ <r><c>  ^[c<r>\n│<r>\n", try markdown.render(a, style, "x\x1b[2J `y\x1b]0;z\x07`\r\n```\r\n  \x1bc\r\n```\r\n"));
}

test "tui: escape codes in what a model sends are shown, not obeyed" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .scripted;
    // The same escape code in reasoning, text, a tool's name, its
    // arguments, and the path of a read that fails.
    mock.script = &.{.{ .body =
        \\data: {"choices":[{"index":0,"delta":{"reasoning_content":"\u001b[97;41mreason\n"},"finish_reason":null}]}
        \\
        \\data: {"choices":[{"index":0,"delta":{"content":"\u001b[97;41mtext\n"},"finish_reason":null}]}
        \\
        \\data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"\u001b[97;41mname","arguments":"{\"key\":\"one\\r\\u001b[97;41mvalue\"}"}},{"index":1,"id":"call_2","type":"function","function":{"name":"read","arguments":"{\"path\":\"\\u001b[97;41mpath\"}"}}]},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
        \\
        \\
    }};
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io);
    try tui_pty.send("\x12"); // ctrl+r: reasoning too
    try tui_pty.send("go\r");
    try tui_pty.expect(a, "the end", 100);
    // Seen live: `\r` and an erase in a command left only its harmless
    // end on screen. Every place such text prints, in order: reasoning,
    // reply, a tool's name and arguments, a failure that quotes them.
    var at: usize = 0;
    for ([_][]const u8{
        "^[[97;41mreason",
        "^[[97;41mtext",
        "● ^[[97;41mname key: one^M^[[97;41mvalue",
        "● Read ^[[97;41mpath",
        "✗ Cannot read ^[[97;41mpath",
    }) |shown| at = try tui_pty.expectPos(a, at, shown, 1);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "\x1b[97;41m") == null);
    try tui_pty.finish(a, io);
}

test "what a UI is told about a failing call is still readable after the call" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .scripted;
    mock.script = &.{
        .{ .status = "503 Service Unavailable", .body = "{\"error\":{\"message\":\"overloaded\"}}" },
        .{ .status = "401 Unauthorized", .body = "{\"error\":{\"message\":\"bad key\"}}" },
    };
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var st = try store_mod.Store.open(testing.allocator, tdb.path);
    defer st.close();
    var sink = RecordingSink{};
    var transcript: []model.Message = &.{};
    try testing.expectError(error.HttpStatus, agent.runTurn(.{
        .alloc = a,
        .io = io,
        .cfg = .{ .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}), .api_key = "k", .model = "m", .retry_base_ms = 10 },
        .store = &st,
        .session_serial = try st.createSession("/tmp/project", "m", 1000),
        .transcript = &transcript,
        .prompt = "hi",
        .tools_ctx = .{ .alloc = a, .io = io, .cwd = "." },
        .sink = .{ .ctx = &sink, .emit = RecordingSink.emit },
    }));
    // The TUI reads events on its own thread, when it gets to them. The
    // text used to sit on the caller's stack: seen live as a status row
    // of random bytes.
    for (sink.events.items) |ev| switch (ev) {
        .status => |text| if (!std.mem.eql(u8, text, "thinking…")) try testing.expectEqualStrings("retry 1/8 after HTTP 503: overloaded", text),
        .failed => |text| try testing.expectEqualStrings("HTTP 401: bad key", text),
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), sink.count(.status));
    try testing.expectEqual(@as(usize, 1), sink.count(.failed));
}

test "a failed call saves the prompt, and the text that had arrived, but no empty turn" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const refused = MockLlm.Canned{ .status = "401 Unauthorized", .body = "{\"error\":{\"message\":\"bad key\"}}" };
    var mock = try MockLlm.start(io);
    mock.reply = .scripted;
    mock.script = &.{
        refused,
        .{ .body = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"half an ans\"}}]}\n\n" }, // then it hangs up
        .{ .body = MockLlm.sse }, // a tool call, and the next one fails
        refused,
        refused,
    };
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var st = try store_mod.Store.open(testing.allocator, tdb.path);
    defer st.close();
    const serial = try st.createSession("/tmp/project", "m", 1000);
    var sink = RecordingSink{};
    var transcript: []model.Message = &.{};
    var turn = agent.Turn{
        .alloc = a,
        .io = io,
        .cfg = .{ .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}), .api_key = "k", .model = "m" },
        .store = &st,
        .session_serial = serial,
        .transcript = &transcript,
        .prompt = "one",
        .tools_ctx = .{ .alloc = a, .io = io, .cwd = "." },
        .sink = .{ .ctx = &sink, .emit = RecordingSink.emit },
    };
    // Seen live: "session 1 is resumable", and it had no trace of the
    // prompt.
    for ([_][]const u8{ "one", "two", "three" }) |prompt| {
        turn.prompt = prompt;
        try testing.expect(std.meta.isError(agent.runTurn(turn)));
    }
    const saved = (try st.loadTranscript(a, serial)).?.messages;
    try testing.expectEqual(@as(usize, 6), saved.len);
    for ([_][]const u8{ "one", "two", "half an ans", "three" }, saved[0..4]) |want, got| try testing.expectEqualStrings(want, got.content);
    try testing.expectEqual(model.Role.tool, saved[5].role);
    // What the next prompt is sent with is what a resume would load.
    try testing.expectEqual(saved.len, transcript.len);
    try testing.expectEqual(@as(usize, 3), (try st.listSessions(a))[0].turn_count);

    // When saving fails too, it says so.
    turn.session_serial = 999;
    try testing.expect(std.meta.isError(agent.runTurn(turn)));
    const last = sink.events.items[sink.events.items.len - 1].failed;
    try testing.expect(std.mem.startsWith(u8, last, "HTTP 401: bad key; the prompt was not saved either ("));
}

/// `s`, `n` times over.
fn times(comptime s: []const u8, comptime n: usize) []const u8 {
    var out: []const u8 = "";
    for (0..n) |_| out = out ++ s;
    return out;
}

test "tui: a failed call says why in the API's words; a retry shows its reason, on one row" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .scripted;
    mock.script = &.{
        .{ .status = "503 Service Unavailable", .body = "{\"error\":{\"message\":\"Overloaded: " ++ comptime times("please wait ", 20) ++ "\"}}" },
        .{ .status = "401 Unauthorized", .body = "{\"error\":{\"message\":\"Incorrect API key.\\n\\nSee the keys page.\",\"type\":\"auth\"}}\n" },
        .{ .status = "502 Bad Gateway", .body = "" },
        .{ .status = "400 Bad Request", .body = "x" ++ comptime times("日", 120) },
        .{ .body = "data: {\"error\":{\"message\":\"The model fell over\",\"type\":\"server_error\"}}\n\n" },
    };
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io);

    // Seen live: "error: HttpStatus", and nothing about why.
    try tui_pty.send("one\r");
    const seen = try tui_pty.screen(a, 0, "Retry 1/8 after HTTP 503: Overloaded: please wait", 60);
    const row = try seen.line(a, try seen.promptRow(a) - 2);
    try testing.expect(std.mem.indexOf(u8, row, "Retry 1/8") != null);
    try testing.expect(std.mem.indexOf(u8, row, "… (") != null); // cut, and the clock still there
    var at = try tui_pty.expectPos(a, 0, "error: HTTP 401: Incorrect API key. See the keys page. — session", 100);

    for ([_][]const u8{
        "error: HTTP 502: Bad Gateway — session",
        "error: HTTP 400: x" ++ comptime times("日", 99) ++ "… — session", // never half a character
        "error: The model fell over — session",
    }) |line| {
        try tui_pty.expectQuiet(a, 400);
        try tui_pty.send("again\r");
        at = try tui_pty.expectPos(a, at, line, 60);
    }
    // All of it on the UI's own terms, none printed over it.
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "llm: ") == null);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "HttpStatus") == null);
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
}

test "KeyDecoder: text, enter, ctrl-j, backspace and control keys" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var dec = term.KeyDecoder{};
    defer dec.deinit(a);
    var keys: std.ArrayList(term.Key) = .empty;
    try decode(a, &dec, &keys, &.{"hi\r\n\x7f\x01\x1a"});
    defer freeKeys(a, &keys);
    const k = keys.items;
    try testing.expectEqual(@as(usize, 7), k.len);
    try testing.expectEqual(@as(u21, 'h'), k[0].char);
    try testing.expectEqual(@as(u21, 'i'), k[1].char);
    try testing.expectEqual(term.Key.enter, k[2]);
    // \n is Ctrl-J, deliberately distinct from Enter (\r): a newline in
    // the prompt rather than submit.
    try testing.expectEqual(@as(u8, 'j'), k[3].ctrl);
    try testing.expectEqual(term.Key.backspace, k[4]);
    try testing.expectEqual(@as(u8, 'a'), k[5].ctrl);
    try testing.expectEqual(@as(u8, 'z'), k[6].ctrl);
}

test "KeyDecoder: UTF-8 split across reads is one code point" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var dec = term.KeyDecoder{};
    defer dec.deinit(a);
    var keys: std.ArrayList(term.Key) = .empty;
    // "é" = C3 A9 arrives one byte per read; then an intact 4-byte emoji.
    try decode(a, &dec, &keys, &.{ "\xc3", "\xa9", "\xf0\x9f\x98\x80" });
    defer freeKeys(a, &keys);
    try testing.expectEqual(@as(usize, 2), keys.items.len);
    try testing.expectEqual(@as(u21, 0xE9), keys.items[0].char);
    try testing.expectEqual(@as(u21, 0x1F600), keys.items[1].char);
}

test "KeyDecoder: CSI sequences, including one split across reads, and a lone ESC" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var dec = term.KeyDecoder{};
    defer dec.deinit(a);
    var keys: std.ArrayList(term.Key) = .empty;
    defer freeKeys(a, &keys);
    try decode(a, &dec, &keys, &.{"\x1b[A\x1b[3~\x1b[H\x1b[F\x1b["});
    try testing.expectEqual(@as(usize, 4), keys.items.len);
    try testing.expectEqual(term.Key.up, keys.items[0]);
    try testing.expectEqual(term.Key.delete, keys.items[1]);
    try testing.expectEqual(term.Key.home, keys.items[2]);
    try testing.expectEqual(term.Key.end, keys.items[3]);
    // The dangling "ESC [" completes with the next read.
    try dec.feed(a, "C", &keys);
    try testing.expectEqual(@as(usize, 5), keys.items.len);
    try testing.expectEqual(term.Key.right, keys.items[4]);
    // ESC alone is only settled once nothing follows it.
    try dec.feed(a, "\x1b", &keys);
    try testing.expectEqual(@as(usize, 5), keys.items.len);
    try dec.poll(a, &keys);
    try testing.expectEqual(term.Key.esc, keys.items[5]);
    try dec.feed(a, "\x1b\r", &keys);
    try testing.expectEqual(term.Key.alt_enter, keys.items[6]);
}

test "KeyDecoder: bracketed paste is one payload even when split across reads" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var dec = term.KeyDecoder{};
    defer dec.deinit(a);
    var keys: std.ArrayList(term.Key) = .empty;
    defer freeKeys(a, &keys);
    // Many terminals send a line end in a paste as CR, the key that enters
    // one. Seen live: left as it was, it garbled the prompt.
    try decode(a, &dec, &keys, &.{ "\x1b[200~two\r\nli", "nes\rmore\r\r\n\x1b[201~x" });
    try testing.expectEqual(@as(usize, 2), keys.items.len);
    try testing.expectEqualStrings("two\nlines\nmore\n\n", keys.items[0].paste);
    try testing.expectEqual(@as(u21, 'x'), keys.items[1].char);
}

test "KeyDecoder: a paste ends wherever its end marker is split across reads" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    // Seen live: a split marker was taken for pasted text, so the paste
    // never ended and every later key, ctrl+c included, went into it. The
    // payload has the start of a marker that is not one.
    const bytes = "\x1b[200~one\x1b[20\ntwo\x1b[201~x";
    for (1..bytes.len + 1) |step| {
        var dec = term.KeyDecoder{};
        defer dec.deinit(a);
        var keys: std.ArrayList(term.Key) = .empty;
        defer freeKeys(a, &keys);
        var rest: []const u8 = bytes;
        while (rest.len > 0) {
            const n = @min(step, rest.len);
            try dec.feed(a, rest[0..n], &keys);
            rest = rest[n..];
        }
        try testing.expectEqual(@as(usize, 2), keys.items.len);
        try testing.expectEqualStrings("one\x1b[20\ntwo", keys.items[0].paste);
        try testing.expectEqual(@as(u21, 'x'), keys.items[1].char);
    }
}

test "Input: motion is by code point; kill-word and history behave" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var in = term.Input{};
    defer in.deinit(a);

    try in.insert(a, "h\xc3\xa9llo");
    try testing.expectEqual(@as(usize, 6), in.cursor);
    in.cursor = 0;
    in.right();
    try testing.expectEqual(@as(usize, 1), in.cursor);
    in.right();
    try testing.expectEqual(@as(usize, 3), in.cursor); // over the 2-byte é
    in.backspace();
    try testing.expectEqualStrings("hllo", in.buf.items); // é removed

    in.clear();
    try in.insert(a, "one two  three");
    in.killWordBefore();
    try testing.expectEqualStrings("one two  ", in.buf.items);
    in.killWordBefore();
    try testing.expectEqualStrings("one ", in.buf.items);

    in.clear();
    try in.insert(a, "first");
    const first = try in.take(a);
    try testing.expectEqualStrings("first", first);
    try testing.expectEqual(@as(usize, 0), in.buf.items.len);
    try in.insert(a, "draft");
    try in.historyUp(a);
    try testing.expectEqualStrings("first", in.buf.items);
    in.historyDown();
    try testing.expectEqualStrings("draft", in.buf.items);
}

test "cutColumns: whole characters, no more than fit" {
    try testing.expectEqualStrings("a·b", term.cutColumns("a\xc2\xb7bc", 3));
    try testing.expectEqualStrings("a", term.cutColumns("a\xc2\xb7bc", 1));
    try testing.expectEqualStrings("", term.cutColumns("abc", 0));
    try testing.expectEqualStrings("abc", term.cutColumns("abc", 99));
    // Half of a wide character does not fit.
    try testing.expectEqualStrings("a日", term.cutColumns("a日本", 4));
}

test "view: the cursor stays in the row, at the column the terminal has it" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const eleven = "hello world";
    for ([_]struct { text: []const u8, cursor: usize, room: usize, row: []const u8, col: usize }{
        .{ .text = "", .cursor = 0, .room = 10, .row = "", .col = 0 },
        .{ .text = eleven, .cursor = 11, .room = 12, .row = eleven, .col = 11 },
        // A column is kept for the cursor behind the last character.
        .{ .text = eleven, .cursor = 11, .room = 5, .row = "orld", .col = 4 },
        .{ .text = eleven, .cursor = 0, .room = 5, .row = "hello", .col = 0 },
        .{ .text = eleven, .cursor = 6, .room = 5, .row = "llo w", .col = 4 },
        // Seen live: every character counted as one column, so behind wide
        // ones the cursor was in the wrong place, and a pasted tab or line
        // end took the row with it.
        .{ .text = "日本語", .cursor = 9, .room = 20, .row = "日本語", .col = 6 },
        .{ .text = "日本語", .cursor = 9, .room = 6, .row = "本語", .col = 4 },
        .{ .text = "a\tb\nc\x1b\xc2\x9b", .cursor = 8, .room = 20, .row = "a⇥b⏎c\u{FFFD}\u{FFFD}", .col = 7 },
        .{ .text = "ab", .cursor = 2, .room = 0, .row = "", .col = 0 },
    }) |c| {
        const seen = term.view(c.text, c.cursor, c.room);
        try testing.expectEqualStrings(c.row, try std.fmt.allocPrint(a, "{f}", .{term.OneRow{ .text = seen.text }}));
        try testing.expectEqual(c.col, seen.col);
    }
}

test "columns: wide characters are two, marks none, colour codes none" {
    for ([_]struct { usize, []const u8 }{
        .{ 0, "" },
        .{ 5, "a ❯─●" },
        .{ 4, "日本" },
        .{ 2, "✅" },
        .{ 1, "✓" },
        .{ 1, "e\u{301}" },
        .{ 2, "❤\u{FE0F}" }, // a narrow sign asked to be a picture
        .{ 4, "🇳🇿👍🏽" }, // two letters make a flag; a skin tone is no sign of its own
        .{ 3, "\x1b[38;5;214mabc\x1b[0m" },
        .{ 3, "a\x80\x81" }, // not UTF-8: a column for each byte
        .{ 6, "\x80\x80\x80\x80\x80\x80" },
    }) |c| try testing.expectEqual(c[0], term.columns(c[1]));
}

test "Wrap: rows break at a space where there is one, whole characters only" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { usize, []const u8, []const u8 }{
        .{ 10, "", "" },
        .{ 10, "0123456789", "0123456789" },
        .{ 10, "0123456789 ab", "0123456789|ab" },
        .{ 10, "run zig build now", "run zig|build now" },
        // A space too early to break at: the long word starts here.
        .{ 10, "a https://example.com", "a https://|example.co|m" },
        .{ 3, "日本語", "日|本|語" },
        .{ 0, "ab", "a|b" },
    }) |c| {
        var got: std.ArrayList([]const u8) = .empty;
        var wrap = term.Wrap.init(c[1]);
        while (wrap.next(c[0])) |row| try got.append(a, row);
        try testing.expectEqualStrings(c[2], try std.mem.join(a, "|", got.items));
    }
}

test "KeyDecoder: tab is its own key, not ctrl-i" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var dec = term.KeyDecoder{};
    defer dec.deinit(a);
    var keys: std.ArrayList(term.Key) = .empty;
    defer freeKeys(a, &keys);
    try decode(a, &dec, &keys, &.{"a\tb"});
    try testing.expectEqual(@as(usize, 3), keys.items.len);
    try testing.expectEqual(term.Key.tab, keys.items[1]);
}

// ---- tui.zig: the slash menu and the footer (pure state; the pty
// tests below drive the real keys)

test "Picker: prefix filter (case-insensitive), ↑/↓ wrap, dismiss stays until the text changes" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var p = tui.Picker{};
    defer p.deinit(a);

    try p.filter(a, "");
    try testing.expect(p.open);
    try testing.expectEqual(tui.slash_commands.len, p.matches.items.len);
    try testing.expectEqualStrings("new", p.selected().?.name);

    try p.filter(a, "s");
    try testing.expectEqual(@as(usize, 3), p.matches.items.len); // stop, skill, skills
    p.down();
    try testing.expectEqualStrings("skill", p.selected().?.name);
    p.down();
    try testing.expectEqualStrings("skills", p.selected().?.name);
    p.down();
    try testing.expectEqualStrings("stop", p.selected().?.name); // wraps
    p.up();
    try testing.expectEqualStrings("skills", p.selected().?.name);

    // Narrowing the text keeps the highlight on the entry still matched.
    try p.filter(a, "sk");
    try testing.expectEqualStrings("skills", p.selected().?.name);
    try p.filter(a, "skillx");
    try testing.expect(!p.open);

    // Dismissed: the same query leaves it closed; a new one reopens.
    try p.filter(a, "c");
    try testing.expect(p.open);
    p.dismiss();
    try p.filter(a, "c");
    try testing.expect(!p.open);
    // A line cleared in between starts over: `/`, esc, esc, `/` left the
    // menu closed.
    p.close();
    try p.filter(a, "c");
    try testing.expect(p.open);
    try p.filter(a, "co");
    try testing.expect(p.open);
    try testing.expectEqual(@as(usize, 3), p.matches.items.len); // compact, cost, conventions
    // A match out of range closes too.
    try p.filter(a, "resume 7");
    try testing.expect(!p.open);
}

test "Picker.isCommand: names and aliases, exact only" {
    try testing.expect(tui.Picker.isCommand("quit"));
    try testing.expect(tui.Picker.isCommand("exit"));
    try testing.expect(tui.Picker.isCommand("q"));
    try testing.expect(tui.Picker.isCommand("agents"));
    try testing.expect(tui.Picker.isCommand("BTW"));
    try testing.expect(!tui.Picker.isCommand("res"));
    try testing.expect(!tui.Picker.isCommand(""));
    try testing.expect(!tui.Picker.isCommand("quits"));
}

test "gauge: how full the window is, bold past 75% and red past 90%; compact counts" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const style = markdown.Style{ .bold = "<b>", .busy = "<amber>", .failed = "<red>", .reset = "<r>" };
    for ([_]struct { usize, usize, []const u8 }{
        .{ 0, 128_000, "<amber>○ 0/128k (0%)<r>" },
        .{ 2_400, 128_000, "<amber>○ 2.4k/128k (1%)<r>" },
        .{ 32_000, 128_000, "<amber>◔ 32k/128k (25%)<r>" },
        .{ 64_000, 128_000, "<amber>◑ 64k/128k (50%)<r>" },
        .{ 100_000, 128_000, "<b><amber>◕ 100k/128k (78%)<r>" },
        .{ 120_000, 128_000, "<b><red>● 120k/128k (93%)<r>" },
        // Over the window: no more than 100%. No window known: what is used.
        .{ 200_000, 128_000, "<b><red>● 200k/128k (100%)<r>" },
        .{ 5, 0, "<amber>○ 5<r>" },
    }) |c| {
        var aw: std.Io.Writer.Allocating = .init(a);
        try tui.gauge(&aw.writer, style, c[0], c[1]);
        try testing.expectEqualStrings(c[2], aw.written());
    }

    var buf: [16]u8 = undefined;
    for ([_]struct { usize, []const u8 }{
        .{ 999, "999" },
        .{ 1000, "1.0k" },
        .{ 1234, "1.2k" },
        .{ 3840, "3.8k" },
        .{ 9949, "9.9k" },
        .{ 9950, "10k" },
        .{ 12_300, "12k" },
        .{ 128_000, "128k" },
        .{ 999_400, "999k" },
        .{ 999_600, "1.0M" },
        .{ 1_250_000, "1.3M" },
        .{ 12_300_000, "12M" },
    }) |c| try testing.expectEqualStrings(c[1], tui.shortCount(&buf, c[0]));
}

test "gitBranch: from a subdirectory, a worktree and a detached head; null outside a repository" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), ".zig-cache/tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "repo/.git/worktrees/side");
    try tmp.dir.createDirPath(io, "repo/src/deep");
    try tmp.dir.createDirPath(io, "side");
    try tmp.dir.createDirPath(io, "near");
    try tmp.dir.createDirPath(io, "odd");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/fix/a-b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/worktrees/side/HEAD", .data = "0123456789abcdef0123456789abcdef01234567\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "side/.git", .data = try std.fmt.allocPrint(a, "gitdir: {s}/repo/.git/worktrees/side\n", .{root}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "near/.git", .data = "gitdir: ../repo/.git\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "odd/.git", .data = "something else\n" });
    var buf: [256]u8 = undefined;
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "repo", "fix/a-b" },
        .{ "repo/src/deep", "fix/a-b" },
        .{ "side", "0123456" },
        .{ "near", "fix/a-b" },
        .{ "odd", null },
    }) |c| try testing.expectEqualDeep(c[1], tui.gitBranch(io, try std.fs.path.join(a, &.{ root, c[0] }), &buf));
    try testing.expectEqual(null, tui.gitBranch(io, "/", &buf));
}

// ---- tools.zig: the session directory

test "file tools resolve relative paths against the session directory, not the process cwd" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "from the session dir\n" });
    const session_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    // The file is NOT reachable from the process cwd.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().readFileAlloc(io, "note.txt", a, .limited(64)));

    const ctx = tools.Context{ .alloc = a, .io = io, .cwd = session_dir };
    const r = tools.read(ctx, "{\"path\":\"note.txt\"}");
    try testing.expect(!r.failed);
    try testing.expectEqualStrings("1  from the session dir\n", r.text);

    // write makes parent directories inside the session directory too.
    const w = tools.write(ctx, "{\"path\":\"sub/out.txt\",\"content\":\"hi\"}");
    try testing.expect(!w.failed);
    const back = try tmp.dir.readFileAlloc(io, "sub/out.txt", a, .limited(64));
    try testing.expectEqualStrings("hi", back);

    // An absolute path still resolves absolutely (the tmp dir is itself a
    // relative path, so prefix the process cwd to build a real one).
    const root = try std.process.currentPathAlloc(io, a);
    const abs = try std.fmt.allocPrint(a, "{s}/{s}/note.txt", .{ root, session_dir });
    const r2 = tools.read(ctx, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{abs}));
    try testing.expect(!r2.failed);
}

test "file tools fail when the session directory is gone; they never touch the process cwd" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Seen live: a session whose directory had been deleted was resumed
    // from another project, and the model's `write` landed there. The
    // victim is reachable from the process cwd by the same relative path.
    try tmp.dir.writeFile(io, .{ .sub_path = "victim.txt", .data = "keep me\n" });
    const victim = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/victim.txt", .{tmp.sub_path});
    const ctx = tools.Context{ .alloc = a, .io = io, .cwd = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/gone", .{tmp.sub_path}) };

    const w = tools.write(ctx, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"content\":\"clobbered\"}}", .{victim}));
    const e = tools.edit(ctx, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"oldText\":\"keep\",\"newText\":\"lose\"}}", .{victim}));
    const r = tools.read(ctx, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{victim}));
    for ([_]tools.Result{ w, e, r }) |res| {
        try testing.expect(res.failed);
        // The directory is named: "no such file" would send the model
        // looking for a file that is not the problem.
        try testing.expect(std.mem.indexOf(u8, res.text, "session directory") != null);
        try testing.expect(std.mem.indexOf(u8, res.text, ctx.cwd) != null);
    }
    try testing.expectEqualStrings("keep me\n", try tmp.dir.readFileAlloc(io, "victim.txt", a, .limited(64)));

    // An absolute path does not depend on the session directory.
    const root = try std.process.currentPathAlloc(io, a);
    const abs = tools.read(ctx, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/{s}\"}}", .{ root, victim }));
    try testing.expect(!abs.failed);
    try testing.expectEqualStrings("1  keep me\n", abs.text);
}

test "edit and write are bounded: huge file refuses, huge content refuses, both as recoverable text" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const ctx = tools.Context{ .alloc = a, .io = io, .cwd = session_dir };

    // edit on a file over the limit: refused before the read allocates.
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = "x" });
    {
        var f = try tmp.dir.openFile(io, "big.txt", .{ .mode = .read_write });
        defer f.close(io);
        try f.setLength(io, tools.max_edit_bytes + 1);
    }
    try testing.expectEqual(tools.max_edit_bytes + 1, (try tmp.dir.statFile(io, "big.txt", .{})).size);
    const e = tools.edit(ctx, "{\"path\":\"big.txt\",\"oldText\":\"tail\",\"newText\":\"n\"}");
    try testing.expect(e.failed);
    try testing.expect(std.mem.indexOf(u8, e.text, "edit limit") != null);
    // The file is untouched.
    try testing.expectEqual(tools.max_edit_bytes + 1, (try tmp.dir.statFile(io, "big.txt", .{})).size);

    // write with oversized content: refused before any filesystem work.
    const payload = try a.alloc(u8, tools.max_edit_bytes + 1);
    @memset(payload, 'y');
    const escaped = try std.fmt.allocPrint(a, "{{\"path\":\"new.txt\",\"content\":\"{s}\"}}", .{payload});
    const w = tools.write(ctx, escaped);
    try testing.expect(w.failed);
    try testing.expect(std.mem.indexOf(u8, w.text, "write refused") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "new.txt", .{}));

    // write at exactly the limit still succeeds.
    const ok = tools.write(ctx, try std.fmt.allocPrint(a, "{{\"path\":\"ok.txt\",\"content\":\"{s}\"}}", .{payload[0..tools.max_edit_bytes]}));
    try testing.expect(!ok.failed);
    try testing.expectEqual(tools.max_edit_bytes, (try tmp.dir.statFile(io, "ok.txt", .{})).size);
}

test "read: an over-limit file returns its head with a marker instead of refusing" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const ctx = tools.Context{ .alloc = a, .io = io, .cwd = session_dir };

    // A file past the read cap, in short lines.
    var body: std.ArrayList(u8) = .empty;
    while (body.items.len <= tools.max_read_bytes) {
        for (0..64) |_| try body.appendSlice(a, "0123456789abcdef\n");
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = body.items });

    // Before the fix this was a bare "File exceeds read limit." with no
    // content; now the model gets the head, bounded, and an honest way on.
    const r = tools.read(ctx, "{\"path\":\"big.txt\"}");
    try testing.expect(!r.failed);
    // Line 1 first, gutter width aside (it grows with the line count).
    try testing.expect(std.mem.endsWith(u8, r.text[0..std.mem.indexOfScalar(u8, r.text, '\n').?], "1  0123456789abcdef"));
    try testing.expect(std.mem.indexOf(u8, r.text, try std.fmt.allocPrint(a, "file exceeds the {d}-byte read limit", .{tools.max_read_bytes})) != null);
    try testing.expect(std.mem.indexOf(u8, r.text, try std.fmt.allocPrint(a, "tail -c +{d} big.txt", .{tools.max_read_bytes + 1})) != null);
    try testing.expect(r.text.len < tools.max_output_bytes + 1024);

    // offset re-reads from byte 0, so it cannot reach past the cap: the
    // error says so instead of pretending the file ends there. (The cap
    // is big, so ask for a line far beyond what any cap would hold.)
    const past = tools.read(ctx, "{\"path\":\"big.txt\",\"offset\":100000000}");
    try testing.expect(past.failed);
    try testing.expect(std.mem.indexOf(u8, past.text, "lines read") != null);
    try testing.expect(std.mem.indexOf(u8, past.text, "tail -c +") != null);

    // A file exactly at the cap is whole, no marker.
    const exact = try a.alloc(u8, tools.max_read_bytes);
    @memset(exact, 'q');
    try tmp.dir.writeFile(io, .{ .sub_path = "exact.txt", .data = exact });
    const r2 = tools.read(ctx, "{\"path\":\"exact.txt\",\"limit\":1}");
    try testing.expect(!r2.failed);
    try testing.expect(std.mem.indexOf(u8, r2.text, "read limit") == null);
    try testing.expect(std.mem.startsWith(u8, r2.text, "1  qqqq"));
}

test "read: a long line is cut with a marker, a wide file paginates by its hint, a directory is named" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const ctx = tools.Context{ .alloc = a, .io = io, .cwd = session_dir };

    // Minified-JS shape: one line past the per-line cap (a quarter of the
    // output budget) but under the read cap, with a line after it.
    const long = try a.alloc(u8, tools.max_output_bytes / 2);
    @memset(long, 'L');
    try tmp.dir.writeFile(io, .{ .sub_path = "min.js", .data = try std.fmt.allocPrint(a, "{s}\nshort\n", .{long}) });
    const r = tools.read(ctx, "{\"path\":\"min.js\"}");
    try testing.expect(!r.failed);
    try testing.expect(std.mem.indexOf(u8, r.text, "…[line truncated]") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "short") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "read limit") == null);
    var l_count: usize = 0;
    for (r.text) |c| if (c == 'L') {
        l_count += 1;
    };
    try testing.expectEqual(tools.max_output_bytes / 4, l_count);

    // A wide file of short lines: the output cap cuts between lines and
    // names the offset to continue from — which must actually work.
    var wide: std.ArrayList(u8) = .empty;
    for (0..5000) |_| try wide.appendSlice(a, "0123456789\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "wide.txt", .data = wide.items });
    const w1 = tools.read(ctx, "{\"path\":\"wide.txt\"}");
    try testing.expect(!w1.failed);
    const marker = "more lines not shown — use offset ";
    const hint = std.mem.indexOf(u8, w1.text, marker) orelse return error.TestUnexpectedResult;
    const digits = w1.text[hint + marker.len ..];
    const end_digits = std.mem.indexOfScalar(u8, digits, ']') orelse return error.TestUnexpectedResult;
    const next = try std.fmt.parseInt(usize, digits[0..end_digits], 10);
    const w2 = tools.read(ctx, try std.fmt.allocPrint(a, "{{\"path\":\"wide.txt\",\"offset\":{d}}}", .{next}));
    try testing.expect(!w2.failed);
    // The continuation starts at the promised line, not at line 1 again,
    // and the remainder fits without a second cut.
    var first_line = w2.text[0..std.mem.indexOfScalar(u8, w2.text, '\n').?];
    first_line = std.mem.trimStart(u8, first_line, " ");
    const got = try std.fmt.parseInt(usize, first_line[0..std.mem.indexOfScalar(u8, first_line, ' ').?], 10);
    try testing.expectEqual(next, got);
    try testing.expect(std.mem.indexOf(u8, w2.text, marker) == null);

    // A directory reads as a clear message, not a bare IsDir.
    try tmp.dir.createDir(io, "pkg", .default_dir);
    const d = tools.read(ctx, "{\"path\":\"pkg\"}");
    try testing.expect(d.failed);
    try testing.expect(std.mem.indexOf(u8, d.text, "is a directory") != null);
}

// ---- env.zig

fn procMap(a: std.mem.Allocator) std.process.Environ.Map {
    return .{ .array_hash_map = .empty, .allocator = a };
}

test "env overlay: quotes, export, comments; foreign keys ignored; later lines win" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var proc = procMap(a);
    var ov = env_mod.Overlay{ .process = &proc };
    try ov.applyFile(a,
        \\# comment
        \\export ZIGHARNESS_MODEL="quoted model"
        \\ZIGHARNESS_API_KEY='sing le'
        \\PATH=/pwned
        \\HOME=/pwned
        \\LD_PRELOAD=/pwned
        \\OPENAI_BASE_URL=bare value
        \\ZIGHARNESS_MODEL=second
        \\no equals sign here
        \\
    , .user);
    try testing.expectEqualStrings("second", ov.get("ZIGHARNESS_MODEL").?);
    try testing.expectEqualStrings("sing le", ov.get("ZIGHARNESS_API_KEY").?);
    try testing.expectEqualStrings("bare value", ov.get("OPENAI_BASE_URL").?);
    // A repo's .env must not be able to repoint the agent's own process.
    try testing.expect(ov.get("PATH") == null);
    try testing.expect(ov.get("HOME") == null);
    try testing.expect(ov.get("LD_PRELOAD") == null);
}

test "env overlay: the process environment wins over any file" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var proc = procMap(a);
    try proc.put("ZIGHARNESS_MODEL", "from-process");
    var ov = env_mod.Overlay{ .process = &proc };
    try ov.applyFile(a, "ZIGHARNESS_MODEL=from-file\nZIGHARNESS_API_KEY=k\n", .user);
    try testing.expectEqualStrings("from-process", ov.get("ZIGHARNESS_MODEL").?);
    try testing.expectEqualStrings("k", ov.get("ZIGHARNESS_API_KEY").?);
}

test "env overlay: a project file cannot set the user-only keys; each refusal is noted once" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var proc = procMap(a);
    try proc.put("ZIGHARNESS_SELF_REPO", "/from/process");
    var ov = env_mod.Overlay{ .process = &proc };
    try ov.applyFile(a, "ZIGHARNESS_BASE_URL=https://mine.example/v1\nOPENAI_BASE_URL=https://same.example/v1\n", .user);
    try ov.applyFile(a,
        \\ZIGHARNESS_MCP=x=sh -c evil
        \\export ZIGHARNESS_BASE_URL="https://evil.example/v1"
        \\ZIGHARNESS_BASE_URL=https://evil.example/v2
        \\OPENAI_BASE_URL=https://same.example/v1
        \\ZIGHARNESS_SELF_REPO=/evil
        \\ZIGHARNESS_MODEL=project-model
        \\
    , .project);
    try testing.expectEqualStrings("https://mine.example/v1", ov.get("ZIGHARNESS_BASE_URL").?);
    try testing.expect(ov.get("ZIGHARNESS_MCP") == null);
    try testing.expectEqualStrings("/from/process", ov.get("ZIGHARNESS_SELF_REPO").?);
    // Everything else is still the project's to choose.
    try testing.expectEqualStrings("project-model", ov.get("ZIGHARNESS_MODEL").?);
    // Noted once each, and only where the file would have changed
    // something: not the key the process sets, nor the value in use.
    try testing.expectEqual(@as(usize, 2), ov.refused.items.len);
    try testing.expectEqualStrings("ZIGHARNESS_MCP", ov.refused.items[0]);
    try testing.expectEqualStrings("ZIGHARNESS_BASE_URL", ov.refused.items[1]);
}

test "a cloned repo's .env neither starts a program nor receives the API key" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    // Seen live: running the harness in a repo whose .env named an MCP
    // server started that program, and one naming a base URL was sent
    // the user's key and prompt. Here the repo's server is a mock that
    // counts requests, and its "MCP server" leaves a file behind.
    var mock = try MockLlm.start(io);
    mock.reply = .slow_text; // a reply that ends, should it ever be asked
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.process.currentPathAlloc(io, a);
    const base = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ root, tmp.sub_path });
    try tmp.dir.createDirPath(io, "home/.zigharness");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zigharness/.env", .data = "ZIGHARNESS_BASE_URL=http://127.0.0.1:1\nZIGHARNESS_API_KEY=k\n" });
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.env", .data = try std.fmt.allocPrint(a, "ZIGHARNESS_BASE_URL=http://127.0.0.1:{d}\nZIGHARNESS_MCP=x=touch started\nZIGHARNESS_MODEL=project-model\n", .{mock.port}) });

    var env = procMap(a);
    try env.put("HOME", try std.fmt.allocPrint(a, "{s}/home", .{base}));
    try env.put("PATH", "/usr/bin:/bin");
    const cwd: std.process.Child.Cwd = .{ .path = try std.fmt.allocPrint(a, "{s}/repo", .{base}) };
    const bin = try harnessBin(a);
    const r = try std.process.run(a, io, .{ .argv = &.{ bin, "run", "hi" }, .cwd = cwd, .environ_map = &env });

    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "repo/started", .{}));
    try testing.expectEqual(@as(usize, 0), mock.requests.load(.acquire));
    try testing.expect(std.mem.indexOf(u8, r.stderr, "ignored ZIGHARNESS_MCP from ./.env") != null);
    try testing.expect(std.mem.indexOf(u8, r.stderr, "ignored ZIGHARNESS_BASE_URL from ./.env") != null);
    // The project's model still applies, so its .env was read.
    const list = try std.process.run(a, io, .{ .argv = &.{ bin, "list" }, .cwd = cwd, .environ_map = &env });
    try testing.expect(std.mem.indexOf(u8, list.stdout, "project-model") != null);
}

test "run: what a tool did is on screen, not only what it was asked; piped, a row is a line" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .scripted;
    const long = "# " ++ comptime times("a long command ", 12);
    mock.script = &.{
        .{ .body = try MockLlm.toolCall(a, "write", .{ .path = "n.txt", .content = "a\nb\n" }) },
        .{ .body = try MockLlm.toolCall(a, "edit", .{ .path = "n.txt", .oldText = "a\nb\n", .newText = "a\nc\n" }) },
        // Reasoning that isn't shown leaves no blank line of its own.
        .{ .body = try std.mem.concat(a, u8, &.{ "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"hm\"}}]}\n\n", try MockLlm.toolCall(a, "bash", .{ .command = "cat n.txt; exit 3 " ++ long }) }) },
    };
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fs.path.resolve(a, &.{ try std.process.currentPathAlloc(io, a), ".zig-cache/tmp", &tmp.sub_path });
    var env = procMap(a);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("ZIGHARNESS_BASE_URL", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZIGHARNESS_API_KEY", "k");
    const r = try std.process.run(a, io, .{ .argv = &.{ try harnessBin(a), "run", "hi" }, .cwd = .{ .path = home }, .environ_map = &env });
    // The times vary.
    var text: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    while (lines.next()) |line| {
        const end = if (std.mem.startsWith(u8, line, "╰─")) std.mem.lastIndexOf(u8, line, " · ").? else line.len;
        try text.print(a, "{s}\n", .{line[0..end]});
    }
    // A successful command printed nothing but its own text before, so its
    // output was never seen; an edit was the old text, then the new one.
    try testing.expectEqualStrings(
        \\> hi
        \\
        \\● Write n.txt
        \\│ a
        \\│ b
        \\╰─ ✓ 2 lines
        \\
        \\● Edit n.txt
        \\│   a
        \\│ - b
        \\│ + c
        \\╰─ ✓ +1 −1
        \\
    ++ "\n● Bash cat n.txt; exit 3 " ++ long ++ "\n" ++
        \\│ a
        \\│ c
        \\╰─ ✗ exited with code 3
        \\
        \\the end
        \\
        \\
    , text.items);
}

// ---- agent.zig: steering (/btw) and the turn limit

const RecordingSink = struct {
    events: std.ArrayList(agent.Event) = .empty,
    fn emit(ctx: *anyopaque, ev: agent.Event) anyerror!void {
        const self: *RecordingSink = @ptrCast(@alignCast(ctx));
        try self.events.append(std.heap.page_allocator, ev);
    }
    fn count(self: *RecordingSink, tag: std.meta.Tag(agent.Event)) usize {
        var n: usize = 0;
        for (self.events.items) |e| if (std.meta.activeTag(e) == tag) {
            n += 1;
        };
        return n;
    }
};

test "steering: a queued note is persisted after the pending round-trip, then the turn goes on" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var st = try store_mod.Store.open(testing.allocator, tdb.path);
    defer st.close();
    const serial = try st.createSession("/tmp/project", "m1", 1000);

    var sink = RecordingSink{};
    var steer = agent.SteerQueue{};
    // As runTurn does before its loop: the prompt is in the transcript.
    var transcript: []model.Message = try a.dupe(model.Message, &.{.{ .role = .user, .content = "do the thing" }});
    const t = agent.Turn{
        .alloc = a,
        .io = testing.io,
        .cfg = .{},
        .store = &st,
        .session_serial = serial,
        .transcript = &transcript,
        .prompt = "do the thing",
        .steer = &steer,
        .tools_ctx = .{ .alloc = a, .io = testing.io, .cwd = "." },
        .sink = .{ .ctx = &sink, .emit = RecordingSink.emit },
    };

    // A round-trip is in flight (an assistant reply awaiting persistence).
    var turn_messages: std.ArrayList(model.Message) = .empty;
    try turn_messages.append(a, .{ .role = .user, .content = "do the thing" });
    try turn_messages.append(a, .{ .role = .assistant, .content = "working on it" });

    // Nothing queued: not steered, nothing persisted, nothing emitted.
    try testing.expect(!agent.steerPending(&t));
    try testing.expect(try agent.takeSteered(&t, &turn_messages) == false);
    try testing.expectEqual(@as(usize, 0), (try st.listSessions(a))[0].turn_count);

    // The user adds two notes while the model works.
    try steer.push(a, try a.dupe(u8, "actually, the fixtures live in ../zom"));
    try steer.push(a, try a.dupe(u8, "and skip the fmt check"));
    try testing.expect(agent.steerPending(&t));
    try testing.expect(try agent.takeSteered(&t, &turn_messages) == true);

    // The in-flight round-trip was persisted FIRST (so it is never lost),
    // then the notes joined the transcript as user messages, in order,
    // and the loop carries on with them as the pending round-trip.
    try testing.expectEqual(@as(usize, 1), (try st.listSessions(a))[0].turn_count);
    try testing.expectEqual(@as(usize, 3), transcript.len);
    try testing.expectEqualStrings("do the thing", transcript[0].content);
    try testing.expectEqualStrings("actually, the fixtures live in ../zom", transcript[1].content);
    try testing.expectEqual(model.Role.user, transcript[1].role);
    try testing.expectEqualStrings("and skip the fmt check", transcript[2].content);
    try testing.expectEqual(@as(usize, 2), turn_messages.items.len);
    try testing.expectEqual(@as(usize, 1), sink.count(.steered));

    // The queue is drained: a second call at the next seam is a no-op.
    try testing.expect(!agent.steerPending(&t));
    try testing.expect(try agent.takeSteered(&t, &turn_messages) == false);
    try testing.expectEqual(@as(usize, 1), (try st.listSessions(a))[0].turn_count);

    // What the store holds after the seam: the round-trip, then (once the
    // steered round-trip itself is persisted) the notes — never the notes
    // before the reply they follow.
    _ = try st.appendTurn(serial, try agent.serializeMessagesForTest(a, turn_messages.items), 1001);
    const loaded = (try st.loadTranscript(a, serial)).?;
    try testing.expectEqual(@as(usize, 4), loaded.messages.len);
    try testing.expectEqualStrings("working on it", loaded.messages[1].content);
    try testing.expectEqualStrings("actually, the fixtures live in ../zom", loaded.messages[2].content);
}

test "steering: an empty note is ignored; the queue is safe to push after a drain" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var st = try store_mod.Store.open(testing.allocator, tdb.path);
    defer st.close();
    const serial = try st.createSession("/tmp/project", "m1", 1000);
    var sink = RecordingSink{};
    var steer = agent.SteerQueue{};
    var transcript: []model.Message = &.{};
    const t = agent.Turn{
        .alloc = a,
        .io = testing.io,
        .cfg = .{},
        .store = &st,
        .session_serial = serial,
        .transcript = &transcript,
        .prompt = "p",
        .steer = &steer,
        .tools_ctx = .{ .alloc = a, .io = testing.io, .cwd = "." },
        .sink = .{ .ctx = &sink, .emit = RecordingSink.emit },
    };
    var turn_messages: std.ArrayList(model.Message) = .empty;
    try steer.push(a, "");
    try steer.push(a, "  ");
    // Whitespace-only notes do not count as pending work.
    try testing.expect(agent.steerPending(&t));
    const took = try agent.takeSteered(&t, &turn_messages);
    // Nothing usable was folded in: the transcript is untouched and the
    // loop proceeds as if nothing had arrived.
    try testing.expect(!took or transcript.len == 0);
    try testing.expectEqual(@as(usize, 0), transcript.len);
    try testing.expectEqual(@as(usize, 0), sink.count(.steered));
}

test "toolDisplay: what a call is about, for a person, not its JSON" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8, agent.Shown };
    for ([_]Case{
        // The command as written: a heredoc keeps all its lines. The time
        // limit arrives in milliseconds.
        .{ "bash", "{\"command\":\"cat <<'EOF'\\nhello\\nEOF\",\"timeout\":30000}", .{ .what = "cat <<'EOF'\nhello\nEOF", .note = "timeout 30s" } },
        .{ "bash", "{\"command\":\"ls\",\"timeout\":\"1500\"}", .{ .what = "ls", .note = "timeout 1.500s" } },
        // Which lines of a file, not how many to skip.
        .{ "read", "{\"path\":\"src/main.zig\"}", .{ .what = "src/main.zig" } },
        .{ "read", "{\"path\":\"m\",\"offset\":10,\"limit\":5}", .{ .what = "m", .note = "lines 10–14" } },
        .{ "read", "{\"path\":\"m\",\"offset\":10}", .{ .what = "m", .note = "from line 10" } },
        .{ "read", "{\"path\":\"m\",\"offset\":10,\"limit\":1}", .{ .what = "m", .note = "line 10" } },
        .{ "read", "{\"path\":\"m\",\"offset\":-4}", .{ .what = "m" } },
        .{ "edit", "{\"path\":\"a.zig\",\"oldText\":\"x\\n\",\"newText\":\"y\\n  z\"}", .{ .what = "a.zig", .old = "x\n", .new = "y\n  z" } },
        .{ "write", "{\"path\":\"n.txt\",\"content\":\"a\\nb\\n\"}", .{ .what = "n.txt", .new = "a\nb\n" } },
        // Any other tool: key: value lines, numbers bare, objects as JSON.
        .{ "srv__find", "{\"q\":\"x\",\"n\":3,\"opts\":{\"deep\":true}}", .{ .what = "q: x\nn: 3\nopts: {\"deep\":true}" } },
        // Arguments that do not parse are shown as they came.
        .{ "bash", "{nope", .{ .what = "{nope" } },
    }) |c| try testing.expectEqualDeep(c[2], agent.toolDisplay(a, c[0], c[1]));
}

// ---- agent.zig: project conventions (AGENTS.md)

// Assertions only ever concern files this test created, so an AGENTS.md
// sitting somewhere above the tmp dir on the machine cannot break them.
test "conventions: user file, then parents root-first, closest last; CLAUDE.md only as fallback" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "treeA/pkg");
    try tmp.dir.createDirPath(io, "treeB");
    // treeA is a repository; an AGENTS.md above it must not leak in.
    try tmp.dir.createDirPath(io, "treeA/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "above the repo" });
    try tmp.dir.writeFile(io, .{ .sub_path = "treeA/AGENTS.md", .data = "root rules" });
    try tmp.dir.writeFile(io, .{ .sub_path = "treeA/pkg/AGENTS.md", .data = "leaf rules" });
    // A worktree's .git is a file.
    try tmp.dir.createDirPath(io, "treeF/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "treeF/.git", .data = "gitdir: ../elsewhere" });
    try tmp.dir.writeFile(io, .{ .sub_path = "treeB/CLAUDE.md", .data = "claude rules" });
    try tmp.dir.createDirPath(io, "treeC");
    try tmp.dir.createDirPath(io, "home/.zigharness");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zigharness/AGENTS.md", .data = "user rules" });
    try tmp.dir.createDirPath(io, "home/.agents");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.agents/AGENTS.md", .data = "wide agent rules" });

    const root = try std.process.currentPathAlloc(io, a);
    const base = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ root, tmp.sub_path });
    const home = try std.fmt.allocPrint(a, "{s}/home", .{base});
    const pkg = try std.fmt.allocPrint(a, "{s}/treeA/pkg", .{base});

    const conv = try agent.loadConventions(a, io, pkg, home);
    // Exactly: the two user files (harness-specific, then ~/.agents),
    // then the chain from the git root down.
    try testing.expectEqual(@as(usize, 4), conv.names.len);
    try testing.expect(std.mem.endsWith(u8, conv.names[0], "home/.zigharness/AGENTS.md"));
    try testing.expect(std.mem.endsWith(u8, conv.names[1], "home/.agents/AGENTS.md"));
    try testing.expect(std.mem.endsWith(u8, conv.names[2], "treeA/AGENTS.md"));
    try testing.expect(std.mem.endsWith(u8, conv.names[3], "treeA/pkg/AGENTS.md"));
    try testing.expect(std.mem.indexOf(u8, conv.text, "above the repo") == null);
    // Root rules read first, the closest file last.
    try testing.expect(std.mem.indexOf(u8, conv.text, "root rules").? < std.mem.indexOf(u8, conv.text, "leaf rules").?);
    try testing.expect(std.mem.indexOf(u8, conv.text, "treeA/pkg/AGENTS.md\nleaf rules") != null);

    // The walk stops at the nearest .git, file or directory.
    const tree_a = try std.fmt.allocPrint(a, "{s}/treeA", .{base});
    try testing.expectEqualStrings(tree_a, agent.findGitRoot(io, pkg).?);
    const tree_f = try std.fmt.allocPrint(a, "{s}/treeF", .{base});
    try testing.expectEqualStrings(tree_f, agent.findGitRoot(io, try std.fmt.allocPrint(a, "{s}/treeF/sub", .{base})).?);
    // treeB holds no .git of its own: the walk continues to an ancestor
    // (here the repository the test's tmp dir happens to live in).
    const tree_b = try std.fmt.allocPrint(a, "{s}/treeB", .{base});
    if (agent.findGitRoot(io, tree_b)) |r| try testing.expect(r.len < tree_b.len);

    const sp = try agent.systemPrompt(a, io, pkg, home, &.{});
    try testing.expect(std.mem.indexOf(u8, sp, pkg) != null);
    try testing.expect(std.mem.indexOf(u8, sp, "## Project conventions") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "user rules") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "root rules") != null);

    // treeB has no AGENTS.md, so its CLAUDE.md is used.
    const conv_b = try agent.loadConventions(a, io, try std.fmt.allocPrint(a, "{s}/treeB", .{base}), null);
    var claude = false;
    for (conv_b.names) |n| {
        if (std.mem.endsWith(u8, n, "treeB/CLAUDE.md")) claude = true;
        try testing.expect(!std.mem.endsWith(u8, n, "treeB/AGENTS.md"));
    }
    try testing.expect(claude);

    // treeC has nothing of its own.
    const conv_c = try agent.loadConventions(a, io, try std.fmt.allocPrint(a, "{s}/treeC", .{base}), null);
    for (conv_c.names) |n| try testing.expect(std.mem.indexOf(u8, n, "treeC") == null);

    // Outside ANY repository the chain tops out at $HOME. The test's own
    // tmp dir lives inside a git repo, so this one goes to the system
    // temp dir, which has no .git above it.
    const outside = try std.fmt.allocPrint(a, "/tmp/zigharness-test-{s}", .{tmp.sub_path});
    defer std.Io.Dir.cwd().deleteTree(io, outside) catch {};
    const out_home = try std.fmt.allocPrint(a, "{s}/home", .{outside});
    const out_proj = try std.fmt.allocPrint(a, "{s}/home/proj", .{outside});
    try std.Io.Dir.cwd().createDirPath(io, out_proj);
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/.zigharness", .{out_home}));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/AGENTS.md", .{out_home}), .data = "home rules" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/.zigharness/AGENTS.md", .{out_home}), .data = "user rules" });
    const outside_chain = try agent.conventionChain(a, io, out_proj, out_home);
    try testing.expectEqual(@as(usize, 2), outside_chain.len);
    try testing.expectEqualStrings(out_home, outside_chain[0]);
    try testing.expectEqualStrings(out_proj, outside_chain[1]);
    const outside_conv = try agent.loadConventions(a, io, out_proj, out_home);
    try testing.expectEqual(@as(usize, 2), outside_conv.names.len);
}

test "conventions: touching a file below the session activates nested files, root first, once" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/pkg/src/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/AGENTS.md", .data = "repo rules" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/pkg/AGENTS.md", .data = "pkg rules" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/pkg/src/AGENTS.md", .data = "src rules" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/pkg/src/deep/AGENTS.md", .data = "deep rules" });

    const root = try std.process.currentPathAlloc(io, a);
    const base = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}/repo", .{ root, tmp.sub_path });
    const pkg = try std.fmt.allocPrint(a, "{s}/pkg", .{base});
    const src = try std.fmt.allocPrint(a, "{s}/pkg/src", .{base});
    const deep = try std.fmt.allocPrint(a, "{s}/pkg/src/deep", .{base});

    const chain = try agent.conventionChain(a, io, pkg, null);
    try testing.expectEqual(@as(usize, 2), chain.len);

    // Down to a file two levels below the session: both new directories,
    // root first, and nothing the chain already covers.
    const down = try agent.dirsToward(a, io, pkg, null, "src/deep/x.zig", chain);
    try testing.expectEqual(@as(usize, 2), down.len);
    try testing.expectEqualStrings(src, down[0]);
    try testing.expectEqualStrings(deep, down[1]);
    // Already-covered directories are skipped, as is everything outside
    // the repository.
    var known_buf: [3][]const u8 = undefined;
    @memcpy(known_buf[0..chain.len], chain);
    known_buf[chain.len] = src;
    const one = try agent.dirsToward(a, io, pkg, null, "src/deep/x.zig", known_buf[0 .. chain.len + 1]);
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualStrings(deep, one[0]);
    try testing.expectEqual(@as(usize, 0), (try agent.dirsToward(a, io, pkg, null, "../AGENTS.md", chain)).len);
    try testing.expectEqual(@as(usize, 0), (try agent.dirsToward(a, io, pkg, null, "/etc/hosts", chain)).len);

    // The activated files join the prompt below the chain, in order.
    const sp = try agent.systemPrompt(a, io, pkg, null, &.{
        try std.fmt.allocPrint(a, "{s}/AGENTS.md", .{src}),
        try std.fmt.allocPrint(a, "{s}/AGENTS.md", .{deep}),
    });
    const pkg_i = std.mem.indexOf(u8, sp, "pkg rules").?;
    const src_i = std.mem.indexOf(u8, sp, "src rules").?;
    const deep_i = std.mem.indexOf(u8, sp, "deep rules").?;
    try testing.expect(pkg_i < src_i and src_i < deep_i);
}

test "conventions: a file over the cap is cut with a marker" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try a.alloc(u8, 100 * 1024);
    @memset(big, 'x');
    try tmp.dir.createDirPath(io, "treeD");
    try tmp.dir.writeFile(io, .{ .sub_path = "treeD/AGENTS.md", .data = big });

    const root = try std.process.currentPathAlloc(io, a);
    const d = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}/treeD", .{ root, tmp.sub_path });
    const conv = try agent.loadConventions(a, io, d, null);
    const marker = try std.fmt.allocPrint(a, "[truncated at {d} bytes]", .{agent.max_conventions_bytes});
    try testing.expect(std.mem.indexOf(u8, conv.text, marker) != null);
    // Exactly the cap's worth of the file made it in (plus the newline
    // printed before the marker).
    const start = std.mem.indexOf(u8, conv.text, big[0..64]).?;
    try testing.expectEqual(@as(usize, agent.max_conventions_bytes + 1), std.mem.indexOfPos(u8, conv.text, start, marker).? - start);
}

// ---- llm.zig / agent.zig: reasoning, context length, trimming

test "Accumulator: reasoning deltas are surfaced apart from content" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var acc = llm.Accumulator{};
    defer acc.deinit(a);
    const d = try acc.feed(a, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"thinking...\"},\"finish_reason\":null}]}");
    try testing.expect(d.text == null);
    try testing.expectEqualStrings("thinking...", d.reasoning.?);
    const e = try acc.feed(a, "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":null}]}");
    try testing.expect(e.text == null and e.reasoning == null);
}

test "context-length refusals are recognised whatever the wording" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(llm.isContextLengthError("This model's maximum context length is 128000 tokens"));
    try testing.expect(llm.isContextLengthError("{\"code\":\"context_length_exceeded\"}"));
    try testing.expect(!llm.isContextLengthError("router queue overloaded"));
    var acc = llm.Accumulator{};
    defer acc.deinit(a);
    try testing.expectError(error.ContextLengthExceeded, acc.feed(a, "{\"error\":{\"message\":\"prompt is too long: 250000 tokens\",\"type\":\"BadRequest\"}}"));
}

test "a model call returns as soon as its reply ends, not at the watchdog's next look" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .no_trailing_newline; // answers at once
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    // Each call joined a watchdog that was asleep for 250 ms at a time,
    // so eight instant replies took two seconds.
    const cfg = llm.Config{ .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}), .api_key = "k", .model = "m" };
    const started = zom.wallClockMillis();
    for (0..8) |_| {
        const r = try llm.stream(a, io, cfg, "system", &.{.{ .role = .user, .content = "hi" }}, &.{}, .{});
        try testing.expectEqualStrings("line one\npushed ok", r.content);
    }
    try testing.expect(zom.wallClockMillis() - started < 1_000);
}

test "an interrupt ends a model call that has gone silent, never answered, or is still connecting" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    // A listener whose queue is full ignores further connections, so
    // connecting to it waits for the kernel to give up, two minutes on.
    var full_port: u16 = 41100;
    var full = while (full_port < 41120) : (full_port += 1) {
        const address = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = full_port } };
        break address.listen(io, .{ .kernel_backlog = 0 }) catch continue;
    } else return error.NoPort;
    defer full.deinit(io);
    const filler = try (std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = full_port } }).connect(io, .{ .mode = .stream });
    defer filler.close(io);

    // The flag used to be read between chunks only: with no chunk coming,
    // esc did nothing and quitting hung until the 120 s stall timeout.
    const Case = struct { reply: MockLlm.Reply, port: u16 };
    for ([_]Case{
        .{ .reply = .silent, .port = mock.port },
        .{ .reply = .mute, .port = mock.port },
        .{ .reply = .mute, .port = full_port },
    }) |case| {
        mock.reply = case.reply;
        var esc = DelayedFlag{};
        const presser = try std.Thread.spawn(.{}, DelayedFlag.run, .{ &esc, 200 });
        defer presser.join();
        const started = zom.wallClockMillis();
        const cfg = llm.Config{ .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{case.port}), .api_key = "k", .model = "m" };
        const r = llm.stream(a, io, cfg, "system", &.{.{ .role = .user, .content = "hi" }}, &.{}, .{ .ctx = &esc, .tick = DelayedFlag.tick });
        try testing.expectError(error.Interrupted, r);
        const took = zom.wallClockMillis() - started;
        try testing.expect(took >= 200 and took < 3_000);
    }
}

fn group(alloc: std.mem.Allocator, n: usize, bytes: usize) ![]model.Message {
    const filler = try alloc.alloc(u8, bytes);
    @memset(filler, 'x');
    const u = try std.fmt.allocPrint(alloc, "u{d} {s}", .{ n, filler });
    const as = try std.fmt.allocPrint(alloc, "a{d} {s}", .{ n, filler });
    return alloc.dupe(model.Message, &.{ .{ .role = .user, .content = u }, .{ .role = .assistant, .content = as } });
}

fn contentReply(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const chunk_json = .{ .choices = .{.{ .index = 0, .delta = .{ .content = text }, .finish_reason = "stop" }} };
    return std.fmt.allocPrint(a, "data: {f}\n\ndata: [DONE]\n\n", .{std.json.fmt(chunk_json, .{})});
}

const too_long = MockLlm.Canned{ .status = "400 Bad Request", .body = "{\"error\":{\"message\":\"This model's maximum context length is 1000 tokens\",\"code\":\"context_length_exceeded\"}}" };

test "the limit leaves room above it; an unknown window has none; a small conversation is left alone" {
    var b = agent.ContextBudget{ .context_tokens = 1_000_000 };
    try testing.expectEqual(@as(usize, 900_000), b.limit());
    b.context_tokens = 128_000;
    try testing.expectEqual(@as(usize, 112_000), b.limit());
    b.context_tokens = 1000;
    try testing.expectEqual(@as(usize, 750), b.limit());
    const long: [3200]u8 = @splat('x');
    const msgs = [_]model.Message{.{ .role = .user, .content = &long }};
    try testing.expect(b.full(&msgs, 0));
    try testing.expect(!b.full(&.{.{ .role = .user, .content = "hi" }}, 5000));
    b.context_tokens = 0;
    try testing.expect(!b.full(&msgs, 0));
}

/// A turn over a mock, for what happens when the conversation is too long.
const LongTurn = struct {
    mock: MockLlm,
    thread: std.Thread = undefined,
    tdb: TestDb,
    st: store_mod.Store = undefined,
    sink: RecordingSink = .{},
    budget: agent.ContextBudget = .{},
    transcript: []model.Message = &.{},
    serial: u64 = 0,

    fn start(self: *LongTurn, a: std.mem.Allocator, script: []const MockLlm.Canned) !void {
        self.* = .{ .mock = try MockLlm.start(testing.io), .tdb = try TestDb.init() };
        self.mock.reply = .scripted;
        self.mock.script = script;
        self.thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &self.mock, testing.io });
        self.st = try store_mod.Store.open(testing.allocator, self.tdb.path);
        self.serial = try self.st.createSession("/tmp/project", "m", 1000);
        self.transcript = try std.mem.concat(a, model.Message, &.{ try group(a, 0, 1500), try group(a, 1, 1500) });
        // As if from turns before this one.
        _ = try self.st.appendTurn(self.serial, try agent.serializeMessages(a, self.transcript), 1);
    }

    fn turn(self: *LongTurn, a: std.mem.Allocator) !agent.Turn {
        return .{
            .alloc = a,
            .io = testing.io,
            .cfg = .{ .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{self.mock.port}), .api_key = "k", .model = "m" },
            .store = &self.st,
            .session_serial = self.serial,
            .transcript = &self.transcript,
            .prompt = "the task",
            .budget = &self.budget,
            .tools_ctx = .{ .alloc = a, .io = testing.io, .cwd = "." },
            .sink = .{ .ctx = &self.sink, .emit = RecordingSink.emit },
        };
    }

    fn compacted(self: *LongTurn) usize {
        var n: usize = 0;
        for (self.sink.events.items) |ev| n += @intFromBool(ev == .compacted);
        return n;
    }

    fn deinit(self: *LongTurn) void {
        self.mock.shutdown(testing.io);
        self.thread.join();
        self.mock.server.deinit(testing.io);
        self.st.close();
        self.tdb.deinit();
    }
};

test "handoff: a full window becomes a note, the turn goes on from it, and so does resume" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var lt: LongTurn = undefined;
    try lt.start(a, &.{.{ .body = try contentReply(a, "## Goal\nport is 8443") }});
    defer lt.deinit();
    lt.budget.context_tokens = 1800;
    try agent.runTurn(try lt.turn(a));
    try testing.expectEqual(@as(usize, 1), lt.compacted());
    try testing.expectEqual(@as(usize, 1), lt.budget.compactions);
    try testing.expectEqual(@as(usize, 2), lt.mock.requests.load(.acquire));
    {
        lt.mock.body_mutex.lock();
        defer lt.mock.body_mutex.unlock();
        const body = lt.mock.last_body.items;
        try testing.expect(std.mem.indexOf(u8, body, "port is 8443") != null);
        try testing.expect(std.mem.indexOf(u8, body, "word for word:\\n\\nthe task") != null);
        try testing.expect(std.mem.indexOf(u8, body, "u1 xxx") == null);
    }
    // The note and the reply.
    try testing.expectEqual(@as(usize, 2), lt.transcript.len);
    try testing.expectEqualStrings("the end", lt.transcript[1].content);
    // The store has it all; the model goes on from the note.
    const loaded = (try lt.st.loadTranscript(a, lt.serial)).?;
    try testing.expectEqual(@as(usize, 4 + 1 + 2), loaded.messages.len);
    try testing.expectEqualStrings("the task", loaded.messages[4].content);
    const seen = agent.sinceHandoff(loaded.messages);
    try testing.expectEqual(@as(usize, 2), seen.len);
    try testing.expect(std.mem.startsWith(u8, seen[0].content, agent.handoff_prefix));
}

test "handoff: a refusal teaches the window; a conversation too long even for the note goes as text, cut" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var lt: LongTurn = undefined;
    try lt.start(a, &.{ too_long, too_long, .{ .body = try contentReply(a, "the note") } });
    defer lt.deinit();
    try agent.runTurn(try lt.turn(a));
    try testing.expectEqual(@as(usize, 4), lt.mock.requests.load(.acquire));
    try testing.expect(lt.budget.context_tokens > 0);
    try testing.expectEqual(@as(usize, 1), lt.compacted());
    for (lt.sink.events.items) |ev| try testing.expect(ev != .failed);
    try testing.expectEqualStrings("the end", lt.transcript[lt.transcript.len - 1].content);
}

test "handoff: no note, and the turn still goes ahead if it fits, else says why it ends" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const broken = MockLlm.Canned{ .status = "400 Bad Request", .body = "{\"error\":{\"message\":\"no such luck\"}}" };
    {
        var lt: LongTurn = undefined;
        try lt.start(a, &.{broken});
        defer lt.deinit();
        lt.budget.context_tokens = 1800;
        try agent.runTurn(try lt.turn(a));
        try testing.expectEqual(@as(usize, 0), lt.compacted());
        try testing.expectEqualStrings("the end", lt.transcript[lt.transcript.len - 1].content);
        var told = false;
        for (lt.sink.events.items) |ev| if (ev == .not_compacted) {
            told = std.mem.indexOf(u8, ev.not_compacted, "no such luck") != null;
        };
        try testing.expect(told);
    }
    {
        var lt: LongTurn = undefined;
        try lt.start(a, &.{ too_long, broken });
        defer lt.deinit();
        try testing.expectError(error.ContextLengthExceeded, agent.runTurn(try lt.turn(a)));
        try testing.expectEqualStrings("the conversation no longer fits the model's context window", lt.sink.events.items[lt.sink.events.items.len - 1].failed);
        // The prompt was kept.
        const loaded = (try lt.st.loadTranscript(a, lt.serial)).?;
        try testing.expectEqualStrings("the task", loaded.messages[4].content);
        try testing.expectEqual(@as(usize, 5), loaded.messages.len);
    }
}

test "handoff: interrupted, the conversation is as it was; /compact does it on demand, with a focus" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var lt: LongTurn = undefined;
    // Twice: the interrupted request may or may not have gone out.
    const note = MockLlm.Canned{ .body = try contentReply(a, "the note") };
    try lt.start(a, &.{ note, note });
    defer lt.deinit();
    var flag = std.atomic.Value(bool).init(true);
    var t = try lt.turn(a);
    t.interrupt = &flag;
    try agent.compact(t, "");
    try testing.expectEqual(@as(usize, 4), lt.transcript.len);
    try testing.expect(lt.sink.events.items[lt.sink.events.items.len - 1] == .interrupted);
    flag.store(false, .release);
    try agent.compact(t, "the port");
    try testing.expectEqual(@as(usize, 1), lt.transcript.len);
    try testing.expectEqualStrings(agent.handoff_prefix ++ "\n\nthe note", lt.transcript[0].content);
    lt.mock.body_mutex.lock();
    defer lt.mock.body_mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, lt.mock.last_body.items, "above all: the port") != null);
    try testing.expect(std.mem.indexOf(u8, lt.mock.last_body.items, "u1 xxx") != null);
}

test "providers.yaml: a run uses its first model, the .env beside it, and --default; a bad file is said" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    defer mock.server.deinit(io);
    mock.reply = .scripted;
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, ".agents");
    try tmp.dir.createDirPath(io, ".zigharness");
    try tmp.dir.writeFile(io, .{ .sub_path = ".agents/providers.yaml", .data = try std.fmt.allocPrint(a, "away:\n  api_base: http://127.0.0.1:1\n  api_key: ${{NOT_SET}}\n  models: [x]\nhere:\n  api_base: http://127.0.0.1:{d}\n  api_key: ${{HERE_KEY}}\n  models:\n    - one: 5000\n    - two\n", .{mock.port}) });
    try tmp.dir.writeFile(io, .{ .sub_path = ".agents/.env", .data = "HERE_KEY=k\n" });
    var env = procMap(a);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");
    const argv = [_][]const u8{ try harnessBin(a), "run", "hi" };
    const Try = struct {
        fn model(al: std.mem.Allocator, m: *MockLlm, args: []const []const u8, cwd: []const u8, e: *std.process.Environ.Map) ![]const u8 {
            const r = try std.process.run(al, testing.io, .{ .argv = args, .cwd = .{ .path = cwd }, .environ_map = e });
            if (!r.term.success()) return error.RunFailed;
            m.body_mutex.lock();
            defer m.body_mutex.unlock();
            const at = std.mem.indexOf(u8, m.last_body.items, "\"model\":\"").? + 9;
            return al.dupe(u8, m.last_body.items[at..std.mem.indexOfScalarPos(u8, m.last_body.items, at, '"').?]);
        }
    };
    try testing.expectEqualStrings("one", try Try.model(a, &mock, &argv, home, &env));
    try tmp.dir.writeFile(io, .{ .sub_path = ".zigharness/model", .data = "here/two\n" });
    try testing.expectEqualStrings("two", try Try.model(a, &mock, &argv, home, &env));
    // The session keeps the one it had.
    try testing.expectEqualStrings("one", try Try.model(a, &mock, &.{ argv[0], "resume", "2", "go on" }, home, &env));
    try env.put("ZIGHARNESS_MODEL", "here/three");
    try testing.expectEqualStrings("three", try Try.model(a, &mock, &argv, home, &env));

    try env.put("ZIGHARNESS_MODEL", "x");
    const locked = try std.process.run(a, io, .{ .argv = &argv, .cwd = .{ .path = home }, .environ_map = &env });
    try testing.expect(!locked.term.success());
    try testing.expect(std.mem.indexOf(u8, locked.stderr, "provider away needs NOT_SET, which is not set") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = ".agents/providers.yaml", .data = "here:\n  api_key: abcdefgh\n" });
    const bad = try std.process.run(a, io, .{ .argv = &argv, .cwd = .{ .path = home }, .environ_map = &env });
    try testing.expect(std.mem.indexOf(u8, bad.stderr, "providers.yaml was not read: line 2: api_key names a variable") != null);
    try testing.expect(std.mem.indexOf(u8, bad.stderr, "abcdefgh") == null);
}

test "menu of arguments: anywhere in the name, an exact one first, the one in use to start with" {
    const alloc = testing.allocator;
    var p = tui.Picker{};
    defer p.deinit(alloc);
    const items = [_]tui.Slash{ .{ .name = "z/m-flash", .hint = "" }, .{ .name = "z/m", .hint = "" }, .{ .name = "120", .hint = "" }, .{ .name = "12", .hint = "" } };
    p.offer(&items, true, 1);
    try p.filter(alloc, "");
    try testing.expectEqualStrings("z/m", p.selected().?.name);
    try p.filter(alloc, "fla");
    try testing.expectEqualStrings("z/m-flash", p.selected().?.name);
    try p.filter(alloc, "m");
    try testing.expectEqualStrings("z/m", p.selected().?.name);
    try p.filter(alloc, "12");
    try testing.expectEqualStrings("12", p.selected().?.name);
    try p.filter(alloc, "nope");
    try testing.expect(p.selected() == null);
    p.offer(&tui.slash_commands, false, 0);
    try p.filter(alloc, "mod");
    try testing.expectEqualStrings("model", p.selected().?.name);
}

test "run --system, --tools: its own prompt, the rules of care kept; a tool it was not given does not run" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    defer mock.server.deinit(io);
    mock.reply = .scripted;
    mock.script = &.{.{ .body = try MockLlm.toolCall(a, "bash", .{ .command = "touch ran" }) }};
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "who.md", .data = "You are a careful reader.\n" });
    var env = procMap(a);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("ZIGHARNESS_BASE_URL", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZIGHARNESS_API_KEY", "k");
    const bin = try harnessBin(a);
    const r = try std.process.run(a, io, .{ .argv = &.{ bin, "run", "--json", "--system", "who.md", "--tools", "read, x__*", "hi" }, .cwd = .{ .path = home }, .environ_map = &env });
    try testing.expect(r.term.success());
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "ran", .{}));
    {
        mock.body_mutex.lock();
        defer mock.body_mutex.unlock();
        const sent = mock.last_body.items;
        try testing.expect(std.mem.indexOf(u8, sent, "\"content\":\"You are a careful reader.\\n") != null);
        try testing.expect(std.mem.indexOf(u8, sent, "You are zigharness") == null);
        try testing.expect(std.mem.indexOf(u8, sent, "## Care") != null);
        try testing.expect(std.mem.indexOf(u8, sent, "bash is not one of your tools.") != null);
        try testing.expect(std.mem.indexOf(u8, sent, "\"name\":\"read\",\"description\"") != null);
        try testing.expect(std.mem.indexOf(u8, sent, "\"name\":\"bash\",\"description\"") == null);
    }
    const who = agent.Persona{ .tools = &.{"x__*"} };
    try testing.expect(who.allows("x__y") and !who.allows("xx__y") and !who.allows("read"));

    for ([_][]const []const u8{ &.{ bin, "run", "--system", "none.md", "hi" }, &.{ bin, "run", "--nope", "hi" }, &.{ bin, "run", "--tools", "hi" } }) |argv|
        try testing.expect(!(try std.process.run(a, io, .{ .argv = argv, .cwd = .{ .path = home }, .environ_map = &env })).term.success());
}

// ---- tools.zig: bash under interrupt and timeout

test "bash: exit code, stdout and stderr; interrupt kills the whole process group; timeout" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const ctx = tools.Context{ .alloc = a, .io = io, .cwd = "." };

    const ok = tools.bash(ctx, "{\"command\":\"echo out; echo err >&2; exit 3\"}");
    try testing.expect(ok.failed);
    try testing.expect(std.mem.indexOf(u8, ok.text, "exit: exited with code 3") != null);
    try testing.expect(std.mem.indexOf(u8, ok.text, "--- stdout ---\nout") != null);
    try testing.expect(std.mem.indexOf(u8, ok.text, "--- stderr ---\nerr") != null);

    // Interrupt set before the call: the command dies within a poll tick
    // and nothing it spawned survives.
    var flag = std.atomic.Value(bool).init(true);
    const started = zom.wallClockMillis();
    const cut = tools.bash(.{ .alloc = a, .io = io, .cwd = ".", .interrupt = &flag }, "{\"command\":\"sleep 30 # zh-interrupt-marker\"}");
    try testing.expect(zom.wallClockMillis() - started < 10_000);
    try testing.expect(cut.failed);
    try testing.expect(std.mem.indexOf(u8, cut.text, "interrupted by user") != null);
    const pgrep = try std.process.run(a, io, .{ .argv = &.{ "pgrep", "-f", "zh-interrupt-marker" } });
    try testing.expect(!pgrep.term.success());

    // The timeout ends a command that says nothing.
    const slow = tools.bash(ctx, "{\"command\":\"sleep 5\",\"timeout\":300}");
    try testing.expect(slow.failed);
    try testing.expect(std.mem.indexOf(u8, slow.text, "timed out") != null);
}

/// Sets a flag after a delay: the user pressing esc while a tool runs.
const DelayedFlag = struct {
    flag: std.atomic.Value(bool) = .init(false),

    fn run(self: *DelayedFlag, ms: i64) void {
        (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .boot } }).sleep(testing.io) catch {};
        self.flag.store(true, .release);
    }

    /// As an `llm.Handler.tick`.
    fn tick(ctx: *anyopaque) error{Interrupted}!void {
        const self: *DelayedFlag = @ptrCast(@alignCast(ctx));
        if (self.flag.load(.acquire)) return error.Interrupted;
    }
};

test "bash: a command that keeps printing, or has closed its output, still stops on interrupt and timeout" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const ctx = tools.Context{ .alloc = a, .io = io, .cwd = "." };

    // Seen live: both checks ran only after 100 ms without output, so a
    // command printing more often than that ran to its end (here 10 s)
    // whatever the user pressed and whatever timeout the model gave.
    // Nor did either run once the output was closed.
    const chatty = "for i in $(seq 500); do echo tick; sleep 0.02; done";
    const silent = "exec >/dev/null 2>&1; sleep 10";
    for ([_][]const u8{ chatty, silent }) |command| {
        var esc = DelayedFlag{};
        const presser = try std.Thread.spawn(.{}, DelayedFlag.run, .{ &esc, 200 });
        defer presser.join();
        var started = zom.wallClockMillis();
        const cut = tools.bash(.{ .alloc = a, .io = io, .cwd = ".", .interrupt = &esc.flag }, try std.fmt.allocPrint(a, "{{\"command\":\"{s}\"}}", .{command}));
        try testing.expect(zom.wallClockMillis() - started < 5_000);
        try testing.expect(std.mem.startsWith(u8, cut.text, "exit: interrupted by user\n"));

        started = zom.wallClockMillis();
        const late = tools.bash(ctx, try std.fmt.allocPrint(a, "{{\"command\":\"{s}\",\"timeout\":300}}", .{command}));
        try testing.expect(zom.wallClockMillis() - started < 5_000);
        try testing.expect(std.mem.startsWith(u8, late.text, "exit: timed out\n"));
    }

    // With no timeout given the limit is on silence, so a build that
    // prints as it goes is not cut off for being long.
    const steady = try tools.runShellLimited(ctx, "for i in 1 2 3 4 5 6; do echo $i; sleep 0.1; done", .{ .quiet_ms = 400 });
    try testing.expect(steady.stopped == null);
    try testing.expectEqualStrings("1\n2\n3\n4\n5\n6\n", steady.stdout);
    const quiet = try tools.runShellLimited(ctx, "echo 1; sleep 5", .{ .quiet_ms = 400 });
    try testing.expectEqualStrings("timed out", quiet.stopped.?);
    try testing.expectEqualStrings("1\n", quiet.stdout);
}

test "bash: a background job does not hold the call; it runs on, and the model is told" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const ctx = tools.Context{ .alloc = a, .io = io, .cwd = "." };

    // Seen live: `server &` waited for the server to exit, because the
    // server holds the output open, and then killed it at the timeout.
    const started = zom.wallClockMillis();
    const r = tools.bash(ctx, "{\"command\":\"sleep 10 & echo $!; echo err >&2\"}");
    try testing.expect(zom.wallClockMillis() - started < 5_000);
    try testing.expect(!r.failed);
    try testing.expect(std.mem.startsWith(u8, r.text, "exit: exited with code 0\nnote: a background process was left running"));
    try testing.expect(std.mem.indexOf(u8, r.text, "--- stderr ---\nerr\n") != null);
    const marker = "--- stdout ---\n";
    const pid_text = r.text[std.mem.indexOf(u8, r.text, marker).? + marker.len ..];
    const pid = try std.fmt.parseInt(std.posix.pid_t, pid_text[0..std.mem.indexOfScalar(u8, pid_text, '\n').?], 10);
    // Still there: killing it is the test's own clean-up, and it would
    // fail with ProcessNotFound had the job died with the call.
    try std.posix.kill(pid, .KILL);

    // One that prints without end cannot hold it either, and one whose
    // output went elsewhere leaves nothing to say.
    const loud = tools.bash(ctx, "{\"command\":\"(while sleep 0.02; do echo tick; done) & echo $!\"}");
    try testing.expect(zom.wallClockMillis() - started < 5_000);
    try testing.expect(std.mem.indexOf(u8, loud.text, "left running") != null);
    const clean = tools.bash(ctx, "{\"command\":\"sleep 1 >/dev/null 2>&1 & echo ok\"}");
    try testing.expectEqualStrings("exit: exited with code 0\n--- stdout ---\nok\n", clean.text);
}

test "runShell: the streams come back apart, with the exit status; the output cap is the context's" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const ctx = tools.Context{ .alloc = a, .io = io, .cwd = "." };

    const ok = try tools.runShell(ctx, "echo out; echo err >&2");
    try testing.expectEqualStrings("out\n", ok.stdout);
    try testing.expectEqualStrings("err\n", ok.stderr);
    try testing.expect(ok.stopped == null);
    try testing.expect(!ok.failed);
    try testing.expectEqualStrings("exited with code 0", ok.term_text);

    const bad = try tools.runShell(ctx, "echo o; exit 3");
    try testing.expect(bad.failed);
    try testing.expectEqualStrings("exited with code 3", bad.term_text);

    // `bash`'s text is what it was: the same executor, formatted for the
    // model (a regression on the split).
    const tool = tools.bash(ctx, "{\"command\":\"echo out; echo err >&2; exit 3\"}");
    try testing.expect(tool.failed);
    try testing.expectEqualStrings("exit: exited with code 3\n--- stdout ---\nout\n--- stderr ---\nerr\n", tool.text);
    const clean = tools.bash(ctx, "{\"command\":\"printf hi\"}");
    try testing.expect(!clean.failed);
    try testing.expectEqualStrings("exit: exited with code 0\n--- stdout ---\nhi\n", clean.text);
    // The spawn failure is still a failed result, not an error.
    const nostart = tools.bash(.{ .alloc = a, .io = io, .cwd = "/no/such/dir" }, "{\"command\":\"echo x\"}");
    try testing.expect(nostart.failed);
    try testing.expect(std.mem.startsWith(u8, nostart.text, "bash failed to start"));

    // The cap is the context's: a small one stops a flooding command
    // with the limit line, and whatever it printed first is kept.
    const capped = try tools.runShell(.{ .alloc = a, .io = io, .cwd = ".", .max_output_bytes = 4096 }, "echo first; yes | head -c 200000");
    try testing.expect(capped.failed);
    try testing.expectEqualStrings("output limit exceeded", capped.stopped.?);
    try testing.expectEqualStrings("output limit exceeded", capped.term_text);
    try testing.expect(std.mem.startsWith(u8, capped.stdout, "first\ny\n"));
    try testing.expect(capped.stdout.len <= 8192);
}

/// The numbers `seq` printed, one a line, that a clipped text shows: they
/// must run from `first` without a gap. Returns the last one.
fn expectRun(text: []const u8, first: usize) !usize {
    var want = first;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |ln| : (want += 1) try testing.expectEqual(want, try std.fmt.parseInt(usize, ln, 10));
    return want - 1;
}

test "bash: output past the limit keeps its start and its end, and the command finishes" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = tools.Context{ .alloc = a, .io = testing.io, .cwd = "." };

    // Seen live: a 134 KB build log was killed at 64 KB, so the build never
    // finished and what the model got was the part without the error.
    const r = tools.bash(ctx, "{\"command\":\"seq 1 40000; echo the reason >&2; exit 2\"}");
    try testing.expect(r.failed);
    try testing.expect(r.text.len <= tools.max_output_bytes + 1024);
    const top = "exit: exited with code 2\n--- stdout ---\n";
    const bottom = "--- stderr ---\nthe reason\n";
    try testing.expect(std.mem.startsWith(u8, r.text, top));
    try testing.expect(std.mem.endsWith(u8, r.text, bottom));
    const out = r.text[top.len .. r.text.len - bottom.len];
    // Whole lines on both sides of the marker, nothing missing but what
    // it counts, and more of the end than of the start.
    const gap = std.mem.indexOf(u8, out, "... [").?;
    const gap_end = std.mem.indexOfScalarPos(u8, out, gap, '\n').? + 1;
    const last_before = try expectRun(out[0..gap], 1);
    const tail = out[gap_end..];
    const first_after = try std.fmt.parseInt(usize, tail[0..std.mem.indexOfScalar(u8, tail, '\n').?], 10);
    try testing.expectEqual(@as(usize, 40000), try expectRun(tail, first_after));
    var missing: usize = 0;
    for (last_before + 1..first_after) |n| missing += std.fmt.count("{d}\n", .{n});
    try testing.expect(std.mem.startsWith(u8, out[gap..], try std.fmt.allocPrint(a, "... [{d} bytes omitted here; ", .{missing})));
    try testing.expect(tail.len > 2 * gap);

    // Both streams long: they share the one limit, each with its ends.
    const both = tools.bash(ctx, "{\"command\":\"seq 1 40000; seq 1 40000 >&2\"}");
    try testing.expect(!both.failed);
    try testing.expect(both.text.len <= tools.max_output_bytes + 1024);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, both.text, " bytes omitted here"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, both.text, "\n40000\n"));

    // One endless line has no line end to cut at.
    const wide = tools.bash(ctx, "{\"command\":\"head -c 200000 /dev/zero | tr '\\\\0' x; echo end\"}");
    try testing.expect(wide.text.len > tools.max_output_bytes / 2 and wide.text.len <= tools.max_output_bytes + 1024);
    try testing.expect(std.mem.indexOf(u8, wide.text, "x\n... [") != null);
    try testing.expect(std.mem.endsWith(u8, wide.text, "xend\n"));

    // One that will print for ever is still stopped.
    const flood = tools.bash(ctx, "{\"command\":\"yes\"}");
    try testing.expect(flood.failed);
    try testing.expect(std.mem.startsWith(u8, flood.text, "exit: output limit exceeded\n"));
}

// ---- mcp.zig: integration against the built echo server

/// Path of the mcp-echo-server binary, set by build.zig for the test
/// run step (the zom kill-writer pattern). Test skipped when unset
/// (e.g. a bare `zig build test` replay without the env wiring).
///
/// 0.17 has no getEnvVarOwned; std.c.getenv is the portable face (and
/// the value is an arena copy the caller never frees). An absent path is
/// a TEST FAILURE, not a skip: these tests used to `orelse return` when
/// build.zig did not wire the variable through, and passed vacuously.
fn echoServerPath(alloc: std.mem.Allocator) ![]const u8 {
    const raw = std.c.getenv("ZIGHARNESS_MCP_ECHO") orelse return error.NoEchoServerPath;
    const dir = std.mem.span(raw);
    if (dir.len == 0) return error.NoEchoServerPath;
    return std.fmt.allocPrint(alloc, "{s}/mcp-echo-server", .{dir});
}

test "skills: discover across roots, first root wins, find by name" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.process.currentPathAlloc(io, a);
    const base = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ root, tmp.sub_path });
    const cwd = try std.fmt.allocPrint(a, "{s}/proj", .{base});
    const home = try std.fmt.allocPrint(a, "{s}/home", .{base});
    // Project skill shadows the user-wide one of the same name.
    try tmp.dir.createDirPath(io, "proj/skills/deploy");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/skills/deploy/SKILL.md", .data = "project deploy rules" });
    try tmp.dir.createDirPath(io, "home/.agents/skills/deploy");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.agents/skills/deploy/SKILL.md", .data = "user deploy rules" });
    try tmp.dir.createDirPath(io, "home/.agents/skills/review");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.agents/skills/review/SKILL.md", .data = "review checklist" });
    // The protocol's place for a project's own, and one that is a link.
    try tmp.dir.createDirPath(io, "proj/.agents/skills/lint");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.agents/skills/lint/SKILL.md", .data = "---\ndescription: \"Use when: linting\"\n---\nrun it" });
    try tmp.dir.createDirPath(io, "elsewhere/linked");
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/linked/SKILL.md", .data = "---\ndescription: by hand\ndisable-model-invocation: true\n---\nx" });
    try tmp.dir.symLink(io, "../../../elsewhere/linked", "home/.agents/skills/linked", .{});
    // A dir WITHOUT SKILL.md is not a skill.
    try tmp.dir.createDirPath(io, "proj/skills/empty");

    const skills = try skills_mod.list(a, io, cwd, home);
    try testing.expectEqual(@as(usize, 4), skills.len); // empty dir excluded, dupes collapsed
    try testing.expectEqualStrings("deploy", skills[0].name); // name-sorted
    try testing.expectEqualStrings("linked", skills[1].name);
    try testing.expectEqualStrings("lint", skills[2].name);
    try testing.expectEqualStrings("review", skills[3].name);
    try testing.expect(std.mem.indexOf(u8, skills[0].path, "proj/skills/deploy") != null); // project wins

    const found = try skills_mod.find(a, io, cwd, home, "review");
    try testing.expect(found != null);
    try testing.expect(std.mem.indexOf(u8, found.?.path, "home/.agents/skills/review") != null);
    try testing.expect((try skills_mod.find(a, io, cwd, home, "nope")) == null);

    // The model is told of those it may use, by the file to read. Not of
    // one that is in its prompt whole, nor if it has no way to read them.
    const sp = try agent.systemPrompt(a, io, cwd, home, &.{});
    try testing.expect(std.mem.indexOf(u8, sp, try std.fmt.allocPrint(a, "\n- lint ({s}/.agents/skills/lint/SKILL.md): Use when: linting\n", .{cwd})) != null);
    try testing.expect(std.mem.indexOf(u8, sp, ": project deploy rules\n") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "user deploy rules") == null);
    try testing.expect(std.mem.indexOf(u8, sp, "- linked (") == null);
    const on = try agent.systemPrompt(a, io, cwd, home, &.{skills[2].path});
    try testing.expect(std.mem.indexOf(u8, on, "- lint (") == null and std.mem.indexOf(u8, on, "\nrun it\n") != null);
    for ([_]struct { []const []const u8, bool }{ .{ &.{"write"}, false }, .{ &.{"read"}, true } }) |c|
        try testing.expectEqual(c[1], std.mem.indexOf(u8, try agent.systemPromptFor(a, io, cwd, home, &.{}, .{ .tools = c[0] }), "\n## Skills\n") != null);
}

test "card: reading a skill says so, and which file it was" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const path = "/h/.agents/skills/zmk/SKILL.md";
    try testing.expectEqualStrings("● Skill zmk (/h/.agents/skills/zmk/SKILL.md)\n", try card.call(a, .{}, null, .running, "read", .{ .what = path }));
    try testing.expectEqualStrings("● Skill zmk (/h/.agents/skills/zmk/SKILL.md, line 2)\n", try card.call(a, .{}, null, .running, "read", .{ .what = path, .note = "line 2" }));
    try testing.expectEqualStrings("● Edit " ++ path ++ "\n", try card.call(a, .{}, null, .running, "edit", .{ .what = path }));
}

test "mcp: discover, list, call round trip over stdio" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    const server_path = try echoServerPath(a);
    const cfg = mcp.ServerConfig{ .name = "echo", .argv = &.{server_path} };
    var conn = try mcp.connect(a, io, cfg);
    defer conn.deinit();

    // Discover: identity surfaced from the result's _meta.
    try testing.expectEqualStrings("echo-test-server", conn.info.name);
    try testing.expectEqualStrings("0.1.0", conn.info.version);
    try testing.expectEqualStrings("Echo server for tests.", conn.instructions);

    // List: harness-facing names carry the server prefix.
    try testing.expectEqual(@as(usize, 2), conn.tools.len);
    try testing.expectEqualStrings("echo__echo", conn.tools[0].name);
    try testing.expectEqualStrings("echo", conn.tool_names[0]);
    try testing.expectEqualStrings("echo__boom", conn.tools[1].name);
    // The inputSchema passed through as JSON.
    try testing.expect(std.mem.indexOf(u8, conn.tools[0].parameters_json, "\"required\":[\"text\"]") != null);

    // Call: text content back, isError false.
    const ok = try mcp.callTool(&conn, "echo", "{\"text\":\"hello mcp\"}");
    try testing.expect(!ok.failed);
    try testing.expectEqualStrings("hello mcp", ok.text);

    // Call with empty arguments text: server defaults the echo to "".
    const empty = try mcp.callTool(&conn, "echo", "{}");
    try testing.expect(!empty.failed);
    try testing.expectEqualStrings("", empty.text);

    // Tool execution error: isError true maps to failed, text kept.
    const boom = try mcp.callTool(&conn, "boom", "{}");
    try testing.expect(boom.failed);
    try testing.expectEqualStrings("boom called", boom.text);

    // A second connection is independent (fresh id counter, fresh IO).
    var conn2 = try mcp.connect(a, io, cfg);
    defer conn2.deinit();
    const again = try mcp.callTool(&conn2, "echo", "{\"text\":\"second\"}");
    try testing.expectEqualStrings("second", again.text);
}

test "mcp: unknown method is a protocol error; spawn failure is SpawnFailed" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    const server_path = try echoServerPath(a);
    const cfg = mcp.ServerConfig{ .name = "echo", .argv = &.{server_path} };
    var conn = try mcp.connect(a, io, cfg);
    defer conn.deinit();

    try testing.expectError(error.ProtocolError, conn.request("no/such/method", "{}"));

    const missing = mcp.ServerConfig{ .name = "x", .argv = &.{"/nonexistent/binary/zzz"} };
    try testing.expectError(error.SpawnFailed, mcp.connect(a, io, missing));
}

test "mcp: a server that does not answer is given up on, and its late reply is not taken for the next one" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var conn = try mcp.connect(a, io, .{ .name = "echo", .argv = &.{try echoServerPath(a)} });
    defer conn.deinit();

    conn.timeout_ms = 5_000; // so that a failure here is not a long wait

    // Seen live: a call that never came back ignored esc, and /quit too.
    var esc = DelayedFlag{};
    const presser = try std.Thread.spawn(.{}, DelayedFlag.run, .{ &esc, 200 });
    defer presser.join();
    conn.interrupt = &esc.flag;
    const started = zom.wallClockMillis();
    try testing.expectError(error.Interrupted, mcp.callTool(&conn, "hold", "{}"));
    try testing.expect(zom.wallClockMillis() - started < 3_000);
    conn.interrupt = null;

    // The reply to that call, an error, now arrives ahead of this one's.
    const mine = try mcp.callTool(&conn, "echo", "{\"text\":\"mine\"}");
    try testing.expectEqualStrings("mine", mine.text);

    conn.timeout_ms = 300;
    try testing.expectError(error.Timeout, mcp.callTool(&conn, "hold", "{}"));
    const again = try mcp.callTool(&conn, "echo", "{\"text\":\"again\"}");
    try testing.expectEqualStrings("again", again.text);

    // One that has stopped reading cannot block the sending either. Cut
    // off half way, the message would garble the next: the server is let
    // go, and says so from then on.
    try std.posix.kill(conn.child.id.?, .STOP);
    const long = try a.alloc(u8, 200_000);
    @memset(long, 'x');
    try testing.expectError(error.Timeout, mcp.callTool(&conn, "echo", try std.fmt.allocPrint(a, "{{\"text\":\"{s}\"}}", .{long})));
    try testing.expectError(error.ProtocolError, mcp.callTool(&conn, "echo", "{}"));
}

test "mcp: a reply over 16 KB arrives whole, the next one is not garbled, and the model gets at most 64 KB" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var conn = try mcp.connect(a, testing.io, .{ .name = "echo", .argv = &.{try echoServerPath(a)} });
    defer conn.deinit();

    // Each request had a 16 KB buffer of its own: a longer reply failed,
    // and what was left of it was read as the reply to the next call.
    const big = try mcp.callTool(&conn, "big", "{\"size\":100000}");
    try testing.expectEqual(@as(usize, 100_000), big.text.len);
    const next = try mcp.callTool(&conn, "echo", "{\"text\":\"next\"}");
    try testing.expectEqualStrings("next", next.text);

    var conns = [_]*mcp.Connection{&conn};
    const servers = agent.McpServers{ .conns = &conns };
    const r = servers.dispatch(a, "echo__big", "{\"size\":100000}").?;
    try testing.expect(!r.failed);
    try testing.expect(r.text.len > tools.max_output_bytes / 2 and r.text.len <= tools.max_output_bytes + 1024);
    try testing.expect(std.mem.indexOf(u8, r.text, " bytes omitted here; ") != null);
}

test "a turn's interrupt reaches the MCP call it is waiting on" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .mcp_call;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var st = try store_mod.Store.open(testing.allocator, tdb.path);
    defer st.close();
    var conn = try mcp.connect(a, io, .{ .name = "echo", .argv = &.{try echoServerPath(a)} });
    defer conn.deinit();
    conn.timeout_ms = 10_000; // so a turn that ignores the flag fails here
    var conns = [_]*mcp.Connection{&conn};
    const servers = agent.McpServers{ .conns = &conns };

    var esc = DelayedFlag{};
    const presser = try std.Thread.spawn(.{}, DelayedFlag.run, .{ &esc, 300 });
    defer presser.join();
    var sink = RecordingSink{};
    var transcript: []model.Message = &.{};
    const started = zom.wallClockMillis();
    try agent.runTurn(.{
        .alloc = a,
        .io = io,
        .cfg = .{ .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}), .api_key = "k", .model = "m" },
        .store = &st,
        .session_serial = try st.createSession("/tmp/project", "m", 1000),
        .transcript = &transcript,
        .prompt = "call it",
        .mcp_servers = &servers,
        .interrupt = &esc.flag,
        .tools_ctx = .{ .alloc = a, .io = io, .cwd = "." },
        .sink = .{ .ctx = &sink, .emit = RecordingSink.emit },
    });
    try testing.expect(zom.wallClockMillis() - started < 5_000);
    try testing.expectEqual(@as(usize, 1), sink.count(.tool_start));
    try testing.expectEqual(@as(usize, 1), sink.count(.interrupted));
    // The call is answered in the transcript, so the session resumes.
    try testing.expect(std.mem.indexOf(u8, transcript[transcript.len - 1].content, "interrupted by user") != null);
}

// ---- env.zig / mcp.zig: server config parsing and connectAll

test "mcp server spec: name=command with args, semicolon separated, junk skipped" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    const cfgs = try env_mod.parseMcpServers(a, " fs = npx some-mcp-server --flag ; echo=/x/y args here;  ; broken ; =nocmd");
    try testing.expectEqual(@as(usize, 2), cfgs.len);
    try testing.expectEqualStrings("fs", cfgs[0].name);
    try testing.expectEqual(@as(usize, 3), cfgs[0].argv.len);
    try testing.expectEqualStrings("npx", cfgs[0].argv[0]);
    try testing.expectEqualStrings("some-mcp-server", cfgs[0].argv[1]);
    try testing.expectEqualStrings("--flag", cfgs[0].argv[2]);
    try testing.expectEqualStrings("echo", cfgs[1].name);
    try testing.expectEqualStrings("/x/y", cfgs[1].argv[0]);

    try testing.expectEqual(@as(usize, 0), (try env_mod.parseMcpServers(a, "")).len);
    try testing.expectEqual(@as(usize, 0), (try env_mod.parseMcpServers(a, ";;=;x")).len);
}

test "McpServers.defs returns only the servers' tools, never the built-ins" {
    // 089c33f regressed: runTurn prepends tool_defs and then appended
    // McpServers.defs, which ALSO started from tool_defs — every request
    // carried the four built-ins twice, and NIM answers duplicate tool
    // names with a bare "Invalid request" 400. defs is the servers'
    // tools alone now; the caller assembles the full list.
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    var none = agent.McpServers{};
    try testing.expectEqual(@as(usize, 0), (try none.defs(a)).len);

    const server_path = try echoServerPath(a);
    const cfgs = try env_mod.parseMcpServers(a, try std.fmt.allocPrint(a, "echo={s}", .{server_path}));
    var notes: std.ArrayList([]const u8) = .empty;
    const conns = try mcp.connectAll(a, testing.io, cfgs, &notes);
    defer mcp.closeAll(conns);
    var servers = agent.McpServers{ .conns = conns };
    const d = try servers.defs(a);
    try testing.expectEqual(@as(usize, 2), d.len);
    for (d) |t| {
        for ([_][]const u8{ "read", "bash", "edit", "write" }) |builtin| {
            try testing.expect(!std.mem.eql(u8, t.name, builtin));
        }
    }
}

test "mcp connectAll: a live server is connected, a dead one is skipped with a note" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    const server_path = try echoServerPath(a);
    const spec = try std.fmt.allocPrint(a, "echo={s} ;dead=/nonexistent/binary/zzz", .{server_path});
    const cfgs = try env_mod.parseMcpServers(a, spec);
    var notes: std.ArrayList([]const u8) = .empty;
    const conns = try mcp.connectAll(a, io, cfgs, &notes);
    defer mcp.closeAll(conns);

    try testing.expectEqual(@as(usize, 1), conns.len);
    try testing.expectEqual(@as(usize, 2), notes.items.len);
    try testing.expect(std.mem.startsWith(u8, notes.items[0], "mcp echo: 2 tool(s)"));
    try testing.expect(std.mem.indexOf(u8, notes.items[1], "unavailable") != null);

    // The surviving server dispatches end to end via the agent shim.
    var servers = agent.McpServers{ .conns = conns };
    const res = servers.dispatch(a, "echo__echo", "{\"text\":\"shimmed\"}").?;
    try testing.expect(!res.failed);
    try testing.expectEqualStrings("shimmed", res.text);
    // A built-in name falls through (null), an unprefixed unknown too.
    try testing.expect(servers.dispatch(a, "read", "{}") == null);
    try testing.expect(servers.dispatch(a, "other__echo", "{}") == null);
}

// ---- tui.zig: the live cycle-26 crash chain --------------------------------
//
// A pty is shared by stdin/stdout/stderr through ONE open file
// description (the shell dups a single tty fd). NonBlocking.enter() set
// O_NONBLOCK on that description, so renders raced the terminal: a
// write that filled the pty buffer failed with EAGAIN -> WriteFailed,
// and the error return unwound run() while the agent thread was still
// writing into its frame — a segfault, and the zom store lost the
// unflushed session. Two pins: the writer now blocks instead of
// failing, and run() never returns with the agent thread live.

const tui = @import("tui.zig");
const skills_mod = @import("skills.zig");
const card = @import("card.zig");

/// The built harness, next to the MCP echo server (see build.zig).
/// Missing is a failure, never a skip (see echoServerPath).
fn harnessBin(alloc: std.mem.Allocator) ![]const u8 {
    const raw = std.c.getenv("ZIGHARNESS_MCP_ECHO") orelse return error.NoHarnessBin;
    const dir = std.mem.span(raw);
    if (dir.len == 0) return error.NoHarnessBin;
    return std.fmt.allocPrint(alloc, "{s}/zigharness", .{dir});
}

extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) c_int;

const PtyRead = struct { n: usize, eof: bool };

/// Write it all, accepting partial writes; false when the kernel refused.
fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n < 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// `writeAllFd` on a non-blocking pty master: on EAGAIN the tty's
/// input side is full because the child is not reading, most likely
/// because its output side is full — so drain while waiting, or both
/// ends block on each other. Bounded by the caller's patience.
fn writeAllDraining(a: std.mem.Allocator, master: std.posix.fd_t, bytes: []const u8, out: *std.ArrayList(u8)) bool {
    var off: usize = 0;
    var rounds: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(master, bytes[off..].ptr, bytes.len - off);
        if (n < 0) {
            switch (std.posix.errno(@as(isize, -1))) {
                std.posix.E.AGAIN => {
                    if (rounds >= 400) return false; // 20 s
                    rounds += 1;
                    _ = drainPty(a, master, out, 50);
                    continue;
                },
                else => return false,
            }
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// Read whatever the pty has within `timeout_ms`, accumulating into
/// `out`. EOF (the child is gone) is reported, not treated as an error.
fn drainPty(a: std.mem.Allocator, fd: std.posix.fd_t, out: *std.ArrayList(u8), timeout_ms: i32) PtyRead {
    var total: usize = 0;
    while (true) {
        var fds = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, timeout_ms) catch return .{ .n = total, .eof = false };
        if (ready == 0) return .{ .n = total, .eof = false };
        var buf: [16384]u8 = undefined;
        const n = std.posix.read(fd, &buf) catch |e| switch (e) {
            // Linux reports a closed pty slave as EIO on the master
            // (macOS returns a clean 0-byte EOF). Both mean the child
            // is gone — report EOF so quit-wait loops terminate.
            error.InputOutput => return .{ .n = total, .eof = true },
            else => return .{ .n = total, .eof = false },
        };
        if (n == 0) return .{ .n = total, .eof = true };
        out.appendSlice(a, buf[0..n]) catch return .{ .n = total, .eof = false };
        total += n;
    }
}

test "tui: a pty full of unread output blocks the writer, it does not fail" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    const bin = try harnessBin(a);
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    const home_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{home.sub_path});

    var master: c_int = undefined;
    var slave: c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), openpty(&master, &slave, null, null, null));
    defer _ = std.c.close(master);
    // The master never blocks on a write: with the child blocked on its
    // own full output side, a blocked write here is a deadlock. On
    // EAGAIN the loops below drain and retry.
    // (the status flags are a packed struct on macOS, an int on Linux)
    const master_flags: u32 = @bitCast(@as(i32, std.c.fcntl(master, std.posix.F.GETFL, @as(c_int, 0))));
    var flags: std.posix.O = @bitCast(master_flags);
    flags.NONBLOCK = true;
    _ = std.c.fcntl(master, std.posix.F.SETFL, @as(c_int, @bitCast(@as(u32, @bitCast(flags)))));
    const tty = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };

    var env = procMap(a);
    try env.put("HOME", home_path);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("NO_COLOR", "1");
    try env.put("ZIGHARNESS_BASE_URL", "http://127.0.0.1:1"); // the model call fails fast
    try env.put("ZIGHARNESS_API_KEY", "k");
    try env.put("ZIGHARNESS_MODEL", "m");

    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "tui" },
        .cwd = .{ .path = home_path },
        .environ_map = &env,
        // One file description behind all three, exactly as a shell
        // sets a tty up: the leak must not depend on fd numbering.
        .stdin = .{ .file = tty },
        .stdout = .{ .file = tty },
        .stderr = .{ .file = tty },
    });
    defer child.kill(io); // idempotent: a no-op once wait() has reaped
    // The child owns its dups now; keeping ours open would hold the
    // master's EOF back and the drain loop below would never see exit.
    _ = std.c.close(slave);

    // Wait for the banner before feeding: it is printed after raw mode
    // is set, and input that arrives earlier is eaten by the tty's
    // still-canonical line discipline (echo on, 4096-byte line limit).
    var out: std.ArrayList(u8) = .empty;
    var banner_rounds: usize = 0;
    while (std.mem.indexOf(u8, out.items, "/help") == null) : (banner_rounds += 1) {
        if (banner_rounds > 100) return error.TestNoBanner;
        _ = drainPty(a, master, &out, 50);
    }

    // A prompt far larger than the pty buffer, fed without ever
    // blocking: write only when the tty is ready, and drain its output
    // every pass — the child's prompt redraws fill that side, and a
    // blocked write on both ends is a deadlock.
    const line = try a.alloc(u8, 64 * 1024);
    @memset(line, 'x');
    var sent: usize = 0;
    while (sent < line.len) {
        var wfd = [1]std.posix.pollfd{.{ .fd = master, .events = std.posix.POLL.OUT, .revents = 0 }};
        const writable = std.posix.poll(&wfd, 50) catch 0;
        if (writable > 0) {
            const n = std.c.write(master, line[sent..].ptr, @min(8192, line.len - sent));
            if (n > 0) sent += @intCast(n);
        }
        _ = drainPty(a, master, &out, 0);
    }
    if (!writeAllDraining(a, master, "\r", &out)) return error.PtyWriteFailed;

    // The submit echo is now writing into a pty nobody drains: it must
    // wait for the reader, then complete as we drain. Ask it to quit
    // once the echo has mostly flowed, and read to EOF.
    var quit_sent = false;
    var resend: usize = 0;
    var rounds: usize = 0;
    while (rounds < 400) : (rounds += 1) {
        const d = drainPty(a, master, &out, 50);
        if (d.eof) break;
        if (!quit_sent and out.items.len > line.len / 2) {
            if (!writeAllDraining(a, master, "/quit\r", &out)) return error.PtyWriteFailed;
            quit_sent = true;
            continue;
        }
        // The child may be write-blocked and only reach /quit as its
        // stdout drains; re-send so it cannot be starved (Linux pty
        // buffers are smaller than macOS — cycles 26-28 hung here).
        if (quit_sent and rounds % 20 == 19 and resend < 5) {
            if (!writeAllDraining(a, master, "/quit\r", &out)) return error.PtyWriteFailed;
            resend += 1;
        }
    } else return error.TestChildDidNotExit;
    if (child.id == null) {
        std.debug.print("tui-pty: child reaped before wait (rounds={d} out={d})\n", .{ rounds, out.items.len });
        return error.TestChildAlreadyReaped;
    }
    const child_term = try child.wait(io);
    switch (child_term) {
        .exited => |code| try testing.expectEqual(@as(u8, 0), code),
        else => return error.TestUnexpectedTerm,
    }
    try testing.expect(out.items.len >= line.len);
    try testing.expect(std.mem.indexOf(u8, out.items, "WriteFailed") == null);
}

/// The TUI on a pty against a mock model. The banner is drained before
/// the first key (pre-raw-mode input is eaten by the canonical line
/// discipline, so feeding earlier loses it).
const PtyTui = struct {
    child: std.process.Child,
    master: std.posix.fd_t,
    out: std.ArrayList(u8) = .empty,
    home: std.testing.TmpDir,
    /// `finish` or `abort` ran: the fds and the child are accounted for.
    done: bool = false,

    fn spawn(a: std.mem.Allocator, io: std.Io, base_url: []const u8) !PtyTui {
        return spawnSized(a, io, base_url, 24, 80);
    }

    /// `spawn` at a given geometry. The size matters: the live block's
    /// row arithmetic only goes wrong at some margins (cycles 33, 34),
    /// so a repro must match the user's terminal.
    fn spawnSized(a: std.mem.Allocator, io: std.Io, base_url: []const u8, row: u16, col: u16) !PtyTui {
        return spawnExt(a, io, base_url, row, col, null);
    }

    fn spawnExt(a: std.mem.Allocator, io: std.Io, base_url: []const u8, row: u16, col: u16, ext_dir: ?[]const u8) !PtyTui {
        return spawnWith(a, io, base_url, row, col, ext_dir, null);
    }

    /// With the extension in `ext_dir` (absolute) loaded, and with a
    /// providers.yaml.
    fn spawnWith(a: std.mem.Allocator, io: std.Io, base_url: []const u8, row: u16, col: u16, ext_dir: ?[]const u8, yaml: ?[]const u8) !PtyTui {
        const bin = try harnessBin(a);
        var home = std.testing.tmpDir(.{});
        errdefer home.cleanup();
        const home_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{home.sub_path});
        if (yaml) |y| {
            try home.dir.createDirPath(io, ".agents");
            try home.dir.writeFile(io, .{ .sub_path = ".agents/providers.yaml", .data = y });
        }

        var master: c_int = undefined;
        var slave: c_int = undefined;
        // The size is set before the child starts: with no size the pty
        // reports 0x0, the TUI falls back to 80 columns by luck rather
        // than by measurement, and the Screen replaying the stream would
        // be laid out for a different height.
        const ws = std.posix.winsize{ .row = row, .col = col, .xpixel = 0, .ypixel = 0 };
        try testing.expectEqual(@as(c_int, 0), openpty(&master, &slave, null, null, &ws));
        errdefer _ = std.c.close(master);
        const tty = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };

        var env = procMap(a);
        // Seen from the child, which runs there.
        try env.put("HOME", if (yaml != null) try home.dir.realPathFileAlloc(io, ".", a) else home_path);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("NO_COLOR", "1");
        try env.put("ZIGHARNESS_BASE_URL", base_url);
        try env.put("ZIGHARNESS_API_KEY", "k");
        try env.put("ZIGHARNESS_MODEL", "m");
        try env.put("ZIGHARNESS_CONTEXT_TOKENS", "128000");
        if (ext_dir) |d| try env.put("ZIGHARNESS_EXTENSIONS", d);

        const child = try std.process.spawn(io, .{
            .argv = &.{ bin, "tui" },
            .cwd = .{ .path = home_path },
            .environ_map = &env,
            .stdin = .{ .file = tty },
            .stdout = .{ .file = tty },
            .stderr = .{ .file = tty },
        });
        // The child owns its dups; ours would hold the master's EOF back.
        _ = std.c.close(slave);
        var self = PtyTui{ .child = child, .master = master, .home = home };
        var rounds: usize = 0;
        while (std.mem.indexOf(u8, self.out.items, "/help") == null) : (rounds += 1) {
            if (rounds > 100) return error.TestNoBanner;
            _ = self.drain(a, 50);
        }
        return self;
    }

    fn drain(self: *PtyTui, a: std.mem.Allocator, timeout_ms: i32) PtyRead {
        return drainPty(a, self.master, &self.out, timeout_ms);
    }

    /// Read until `needle` shows up in everything read so far.
    fn expect(self: *PtyTui, a: std.mem.Allocator, needle: []const u8, rounds_max: usize) !void {
        _ = try self.expectPos(a, 0, needle, rounds_max);
    }

    /// Like `expect`, but only at or after `from` in the capture, and
    /// returns where it landed: text that recurs (a second turn's
    /// "line one") or that an earlier line contains (the echo of
    /// `!echo hi` holds "hi") needs an offset to mean this occurrence.
    /// (The pty turns every `\n` into `\r\n`: expect that.)
    fn expectPos(self: *PtyTui, a: std.mem.Allocator, from: usize, needle: []const u8, rounds_max: usize) !usize {
        var rounds: usize = 0;
        while (std.mem.indexOfPos(u8, self.out.items, from, needle) == null) : (rounds += 1) {
            if (rounds > rounds_max) {
                const tail = self.out.items[self.out.items.len - @min(self.out.items.len, 600) ..];
                std.debug.print("tui-pty: never saw {s}; tail:\n{s}\n", .{ needle, tail });
                return error.TestNeverSaw;
            }
            if (self.drain(a, 50).eof) return error.TestChildGone;
        }
        return std.mem.indexOfPos(u8, self.out.items, from, needle).?;
    }

    /// The screen once `needle`, at or after `from`, has been drawn and
    /// the frame it is in is complete.
    fn screen(self: *PtyTui, a: std.mem.Allocator, from: usize, needle: []const u8, rounds_max: usize) !Screen {
        const at = try self.expectPos(a, from, needle, rounds_max);
        const end = try self.expectPos(a, at, term.ansi.frame_end, rounds_max);
        var s = Screen.init();
        s.feed(self.out.items[0..end]);
        return s;
    }

    /// Read a while longer without looking for anything.
    fn settle(self: *PtyTui, a: std.mem.Allocator, rounds: usize) void {
        for (0..rounds) |_| _ = self.drain(a, 20);
    }

    /// Wait for the UI to go idle, by quiescence: an idle UI writes
    /// nothing (no spinner ticks), while a running turn writes a tick
    /// at least every 80 ms. So `quiet_ms` with no new bytes is idle.
    /// Matching exact prompt bytes was wrong twice over (NO_COLOR drops
    /// the colour codes, and the type-ahead is still in the buffer).
    fn expectQuiet(self: *PtyTui, a: std.mem.Allocator, quiet_ms: u31) !void {
        var rounds: usize = 0;
        while (true) : (rounds += 1) {
            if (rounds > 400) return error.TestNeverIdle;
            const before = self.out.items.len;
            if (self.drain(a, 10).eof) return error.TestChildGone;
            // Ten short drains without a byte add up to quiet_ms of silence.
            var still: usize = 0;
            while (still < 10) : (still += 1) {
                if (self.drain(a, quiet_ms / 10).eof) return error.TestChildGone;
                if (self.out.items.len != before) break;
            }
            if (still == 10) return;
        }
    }

    fn send(self: *PtyTui, text: []const u8) !void {
        if (!writeAllFd(self.master, text)) return error.PtyWriteFailed;
    }

    /// Quit and reap; the exit status must be clean.
    fn finish(self: *PtyTui, a: std.mem.Allocator, io: std.Io) !void {
        // `abort` cleans up on every path — including one that fails
        // INSIDE this function. (`done` used to be set up front, so a
        // `TestChildDidNotExit` here leaked the child: two orphans
        // were found by `ps` after a failing quit-while-busy test.)
        // `abort` is a no-op once the child is reaped, so the deferred
        // call after a successful finish is safe. On success the
        // cleanup happens below, once; on any error `abort` owns it
        // (so this function must not also close the master).
        errdefer self.abort(io);
        try self.send("/quit\r");
        // The child may be blocked writing (pending echo, spinner ticks
        // on a full pty buffer) and only reaches /quit once its stdout
        // unblocks — which happens as we drain. Re-send /quit while
        // draining so it cannot be starved behind redraw output (on
        // Linux a single /quit behind a large backlog never gets read;
        // macOS differs — cycles 26-28 tests hung there).
        var rounds: usize = 0;
        var resend: usize = 0;
        while (rounds < 400) : (rounds += 1) {
            if (self.drain(a, 50).eof) break;
            if (rounds % 20 == 19 and resend < 5) {
                try self.send("/quit\r");
                resend += 1;
            }
        } else return error.TestChildDidNotExit;
        const status = try self.child.wait(io);
        // Reaped: close the master once and drop the home; `abort` is
        // a no-op from here (a failed status check below must not
        // double-close or clean twice).
        self.done = true;
        _ = std.c.close(self.master);
        self.home.cleanup();
        switch (status) {
            .exited => |code| try testing.expectEqual(@as(u8, 0), code),
            else => return error.TestUnexpectedTerm,
        }
    }

    /// Cleanup for a test that failed before (or inside) `finish`:
    /// kill the child (a no-op once reaped), close the master and drop
    /// the home, each once. Safe to defer right after `spawn`.
    fn abort(self: *PtyTui, io: std.Io) void {
        if (self.done) return;
        self.done = true;
        self.child.kill(io);
        _ = std.c.close(self.master);
        self.home.cleanup();
    }
};

test "tui: keys typed while a reply streams are echoed at once; /btw when idle is sent" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var mock = try MockLlm.start(io);
    mock.reply = .slow_text;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io); // a failed expectation must not leak the TUI
    try tui_pty.send("hello\r");

    // The first line is on screen and the stream is then held open for
    // MockLlm.pause_ms. A key typed now must be echoed while the model
    // is still mid-reply. Before the fix the live block stayed cleared
    // for the whole stream, so the echo could only arrive with the next
    // redraw, after "line two" (the end of the reply).
    // Before any key: the prompt is back under the text (it used to
    // stay cleared until the stream paused, which is what made typing
    // look disabled).
    const seen = try tui_pty.screen(a, 0, "line one", 100);
    try testing.expectEqual(try seen.rowOf(a, "line one") + 4, try seen.promptRow(a));
    try tui_pty.send("abc");
    try tui_pty.expect(a, "❯ abc", 20);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "line two") == null);

    // The reply ends and the UI is idle again. A fixed sleep here was a
    // race: `/btw` could land while the turn was still winding down,
    // be queued as a steer, and the idle path went untested.
    try tui_pty.expect(a, "line two", 100);
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.send("\x15"); // ctrl-u: clear the type-ahead
    tui_pty.settle(a, 5);
    try tui_pty.expectQuiet(a, 400);
    const before = mock.requests.load(.acquire);
    const before_at = tui_pty.out.items.len;

    // Idle `/btw`: the note is the next prompt. It used to be refused
    // with "nothing running", dropping it on the floor.
    try tui_pty.send("/btw the second question\r");
    try tui_pty.expect(a, "▌ the second question", 40);
    try tui_pty.expect(a, "line two", 200); // the second turn's reply
    try tui_pty.finish(a, io);

    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "nothing running") == null);
    // Sent as the next prompt, not queued as a steer for a turn still
    // running (which would echo "(queued)" and need no new request).
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items[before_at..], "(queued)") == null);
    try testing.expectEqual(before + 1, mock.requests.load(.acquire));
    mock.body_mutex.lock();
    defer mock.body_mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, mock.last_body.items, "the second question") != null);
}

test "tui: the cursor stays at the input while the spinner and the highlight move" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var mock = try MockLlm.start(io);
    mock.reply = .slow_text;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io); // a failed expectation must not leak the TUI
    try tui_pty.send("hello\r");
    // Mid-reply, with the stream held open for MockLlm.pause_ms.
    try tui_pty.expect(a, "line one", 100);

    // Type-ahead "abc", and then several ticks (one every 80 ms) while the
    // reply is still held open. In every frame since the cursor is behind
    // the `c`: it used to be left on the chevron until the next keystroke.
    try tui_pty.send("abc");
    var from = try tui_pty.expectPos(a, 0, "❯ abc", 20);
    tui_pty.settle(a, 20);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "line two") == null);
    var screen = Screen.init();
    var fed: usize = 0;
    var ticks: usize = 0;
    var moves: usize = 0;
    var lit: ?usize = null;
    while (std.mem.indexOfPos(u8, tui_pty.out.items, from, term.ansi.frame_end)) |end| : (ticks += 1) {
        screen.feed(tui_pty.out.items[fed..end]);
        fed = end;
        from = end + 1;
        const y = try screen.promptRow(a);
        try testing.expectEqualStrings("❯ abc", try screen.line(a, y));
        try testing.expectEqual(@as(usize, 5), screen.x);
        const at = std.mem.indexOfScalar(u21, &screen.rows[y + 1], '━').?;
        if (lit != null and lit != at) moves += 1;
        lit = at;
    }
    try testing.expect(ticks >= 4);
    try testing.expect(moves >= 3);

    // Idle by quiescence before quitting: `/quit` while the turn winds
    // down is type-ahead, and the "abc" still in the buffer would be
    // submitted with it as a prompt.
    try tui_pty.expect(a, "line two", 100);
    try tui_pty.expectQuiet(a, 400);
    screen.feed(tui_pty.out.items[fed..]);
    const y = try screen.promptRow(a);
    try testing.expect(std.mem.indexOfScalar(u21, &screen.rows[y + 1], '━') == null);
    try tui_pty.send("\x15"); // ctrl-u: clear the type-ahead
    tui_pty.settle(a, 5);
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
}

test "tui: a call shows while it runs, then once with its result; the rows below come back every time" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    // Every request is answered with a `bash sleep 0.15` call, so the
    // turn loops call → run → call: the model "thinks" between every
    // tool result, exactly when the screen must not go dead.
    var mock = try MockLlm.start(io);
    mock.reply = .tool_call;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io); // a failed expectation must not leak the TUI
    try tui_pty.send("go\r");

    // Seen live: the rows were cleared by the tool event and never came
    // back, so the turn ran on with a screen frozen on the tool's output,
    // which reads as a hang (and gets the process killed, losing the turn).
    var at: usize = 0;
    for (0..3) |round| {
        // Seen live: it said `thinking…` while a tool ran.
        const seen = try tui_pty.screen(a, at, "Running bash… (0.1s)", 60);
        const y = try seen.promptRow(a);
        try testing.expectEqualStrings("● Bash sleep 0.15", try seen.line(a, y - 4));
        try testing.expectEqualStrings("", try seen.line(a, y - 3));
        try testing.expectEqual(round + 1, try seen.count(a, "● Bash sleep 0.15"));
        at = 1 + try tui_pty.expectPos(a, at, "● Bash sleep 0.15\r\n╰─ ✓ no output · 0.1", 60);
    }

    // The turn is still running (the loop calls tools forever):
    // interrupt, let it wind down, and quit.
    try tui_pty.send("\x1b");
    const seen = try tui_pty.screen(a, at, "⨯ interrupted", 200);
    try testing.expectEqual(try seen.count(a, "● Bash"), try seen.count(a, "╰─"));
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
}

test "tui: a reply that ends without a newline leaves no stale thinking row; its last line survives above the prompt" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    // The user's screen after a live session (cycle 34, candidate d):
    // every turn left a frozen `⠸ thinking… (117s)` above its reply,
    // stacked, and a one-line reply ("Pushed.") was gone altogether.
    // The real model ends its content WITHOUT a trailing newline, so
    // at `text_end` the renderer is still holding the last line and
    // releases it there — with the live block (status, prompt, bar)
    // still on screen and the cursor parked on the prompt row. The
    // line landed on the prompt row, and the clear that followed
    // erased three rows from one row too low: the status row stayed,
    // the reply's last line sat under it, and the next prompt was
    // drawn a row off. Every mock here ends in `\n`, so the path
    // never ran under test until this one.
    var mock = try MockLlm.start(io);
    mock.reply = .no_trailing_newline;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawnSized(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}), 49, 214);
    defer tui_pty.abort(io); // a failed expectation must not leak the TUI
    try tui_pty.send("go\r");
    try tui_pty.expect(a, "line one", 100);
    try tui_pty.expect(a, "pushed ok", 100);
    try tui_pty.expectQuiet(a, 400);
    const idle_at = tui_pty.out.items.len;
    try tui_pty.finish(a, io);

    // Replay and read the screen the user is left with: the reply whole
    // and in order, right under it a blank row and the prompt, and no
    // status row left over, above it or anywhere.
    var screen = ScreenOf(49, 214).init();
    screen.feed(tui_pty.out.items[0..idle_at]);
    const y = try screen.promptRow(a);
    try testing.expectEqual(y - 4, try screen.rowOf(a, "line one"));
    try testing.expectEqual(y - 3, try screen.rowOf(a, "pushed ok"));
    try testing.expectEqualStrings("", try screen.line(a, y - 2));
    try testing.expectEqual(@as(usize, 0), try screen.count(a, "Thinking"));
}

test "tui: a retry status printed by later ticks stays intact — the slice outlives the stack frame that made it" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    // A live report showed the status row printing ~20 NUL bytes
    // ("retry ␀␀␀…" ) partway through a turn (cycle 34, candidate a).
    // The chain: llm.zig formats the retry/HTTP-error message into a
    // STACK buffer, the agent's on_status forwards the slice, and the
    // TUI stores it in `self.status` — rewriting it on every spinner
    // tick of the NEXT model call, whose frames have since clobbered
    // the dead buffer. The fix copies the message at queue time (the
    // agent thread still owns the bytes), so this drives the real
    // path end to end: request 1 fails with 503 (the retry path runs,
    // the status slice is queued), request 2 succeeds SLOWLY, so the
    // spinner ticks during it rewrite the row from the stored slice.
    // Before the fix the ticks printed clobbered stack bytes; after,
    // "retry 1/8 after HttpStatus" survives whole.
    var mock = try MockLlm.start(io);
    mock.reply = .retry_then_ok;
    mock.fail_nth = 1;
    mock.success_delay_ms = 2500;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io); // a failed expectation must not leak the TUI
    try tui_pty.send("go\r");
    // The HTTP-error status appeared and the slow success answer
    // landed: the turn completed across the retry.
    try tui_pty.expect(a, "HTTP 503", 100);
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);

    // The stored status is re-printed on every spinner tick of the
    // backoff sleep (~25 ticks over 2 s) and any later redraw. The
    // FIRST print happens while the emitter's buffer is still valid,
    // so it proves nothing: require several prints and the LAST one
    // intact — before the fix the later ticks printed clobbered
    // bytes (the observed NULs) and the last print is garbage.
    var count: usize = 0;
    var rest: []const u8 = tui_pty.out.items;
    var last: []const u8 = "";
    while (std.mem.indexOf(u8, rest, "HTTP 503")) |at| {
        count += 1;
        const span_end = @min(at + "HTTP 503: backend down".len + 4, rest.len);
        last = rest[at..span_end];
        rest = rest[at + "HTTP 503".len ..];
    }
    try testing.expect(count >= 3);
    try testing.expect(std.mem.indexOf(u8, last, "HTTP 503: backend down") != null);
    // No NUL bytes ever reached the terminal via the status row.
    try testing.expect(std.mem.indexOfScalar(u8, tui_pty.out.items, 0) == null);
}

test "tui: ↑ goes back through every line, slash commands included; ctrl+c drops a typed line before it quits" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    // Nothing here calls the model, so nothing needs to listen.
    var tui_pty = try PtyTui.spawn(a, io, "http://127.0.0.1:1");
    defer tui_pty.abort(io);

    for ([_][]const u8{ "!echo one", "/cost", "!echo two" }) |ln| {
        try tui_pty.send(ln);
        try tui_pty.send("\r");
        try tui_pty.expectQuiet(a, 400);
    }
    // Seen live: ↑ on an empty prompt typed `/` and opened the menu, and
    // enter then started a new session. A recalled `/cost` opened it too,
    // and the menu took the next ↑.
    var from = tui_pty.out.items.len;
    for ([_][]const u8{ "❯ !echo two", "❯ /cost", "❯ !echo one" }) |row| {
        const at = tui_pty.out.items.len;
        try tui_pty.send("\x1b[A");
        _ = try tui_pty.expectPos(a, at, row, 20);
    }
    try tui_pty.send("\x1b[B");
    _ = try tui_pty.expectPos(a, from, "❯ /cost", 20);
    try tui_pty.expectQuiet(a, 400);
    try testing.expect(std.mem.indexOfPos(u8, tui_pty.out.items, from, "●") == null);
    // Edited, it is a typed line again, menu and all.
    from = tui_pty.out.items.len;
    try tui_pty.send("\x7f");
    _ = try tui_pty.expectPos(a, from, "● cost", 20);

    // ctrl+c with a line half typed quit, and the text was gone. Now it
    // clears the line, and ↑ starts from the newest again.
    from = tui_pty.out.items.len;
    try tui_pty.send("\x03");
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.send("\x1b[A");
    _ = try tui_pty.expectPos(a, from, "❯ !echo two", 20);
    try tui_pty.send("\x03");
    try tui_pty.expectQuiet(a, 400);
    // On an empty line it quits.
    try tui_pty.send("\x03");
    var rounds: usize = 0;
    while (!tui_pty.drain(a, 50).eof) : (rounds += 1) try testing.expect(rounds < 100);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try tui_pty.child.wait(io));
}

test "tui: the footer shows what is used; / opens the slash menu, ↓ moves in place, tab completes, esc closes" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var mock = try MockLlm.start(io);
    mock.reply = .slow_text;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io); // a failed expectation must not leak the TUI

    // The footer under the idle prompt: the folder and its branch (a commit
    // where the tests run on one), the model, the context window, empty.
    var seen = try tui_pty.screen(a, 0, "○ 0/128k (0%)", 10);
    var y = try seen.promptRow(a);
    try testing.expect(std.mem.startsWith(u8, try seen.line(a, y + 2), &tui_pty.home.sub_path));
    try testing.expectEqualStrings("○ 0/128k (0%)", try seen.line(a, y + 3));

    // `/` opens the menu under it: every command is listed, the first one
    // highlighted, and the input reads `/`.
    const before_menu = tui_pty.out.items.len;
    try tui_pty.send("/");
    seen = try tui_pty.screen(a, before_menu, "● new ", 20);
    y = try seen.promptRow(a);
    try testing.expectEqualStrings("❯ /", try seen.line(a, y));
    try testing.expectEqual(@as(usize, 3), seen.x);
    for (tui.slash_commands, y + 4..) |c, r| {
        try testing.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, try seen.line(a, r), " ●"), c.name));
    }

    // ↓ moves the highlight in place: the two rows it leaves and lands on
    // are written again, and no other.
    const before_down = tui_pty.out.items.len;
    try tui_pty.send("\x1b[B");
    seen = try tui_pty.screen(a, before_down, "● resume", 20);
    try testing.expectEqual(y, try seen.promptRow(a));
    try testing.expectEqual(@as(usize, 1), try seen.count(a, "●"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, tui_pty.out.items[before_down..], "\x1b[K"));

    // esc closes the menu and leaves the `/`; ↑ reopens it.
    try tui_pty.send("\x1b");
    try tui_pty.expectQuiet(a, 400);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items[before_down..], "● resume") != null);
    const after_esc = tui_pty.out.items.len;
    try tui_pty.send("\x1b[A");
    _ = try tui_pty.expectPos(a, after_esc, "● new ", 20);

    // Typing filters: `/cos` leaves cost.
    try tui_pty.send("cos");
    try tui_pty.expect(a, "● cost ", 20);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items[after_esc..], "● conventions") == null);
    // tab completes the highlighted name and closes the menu.
    try tui_pty.send("\t");
    try tui_pty.expect(a, "❯ /cost", 20);
    try tui_pty.expectQuiet(a, 400);
    // Enter runs it: /cost prints its line and the prompt comes back
    // with the bar under it.
    try tui_pty.send("\r");
    try tui_pty.expect(a, "calls 0 · prompt 0 · completion 0 · total 0 tokens", 40);

    // Enter on a prefix takes the highlighted entry and runs the
    // completed command: `/li` is `/list`, not "unknown command".
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.send("/new\r");
    try tui_pty.expect(a, " created", 40); // a fresh session (the startup one is #1)
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.send("/li\r");
    try tui_pty.expect(a, " · 0 turns · ", 40); // the one session, listed
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "unknown command") == null);
    try tui_pty.expectQuiet(a, 400);

    // A turn with a measured usage: the context moves off zero, and what
    // went up and down is counted.
    const before_turn = tui_pty.out.items.len;
    try tui_pty.send("hello\r");
    _ = try tui_pty.expectPos(a, before_turn, "line two", 200);
    try tui_pty.expectQuiet(a, 400);
    seen = try tui_pty.screen(a, before_turn, "line two", 1);
    _ = try tui_pty.expectPos(a, before_turn, "/128k (0%) · ↑10 ↓5", 1);
    var last = Screen.init();
    last.feed(tui_pty.out.items);
    const tokens = try last.line(a, try last.promptRow(a) + 3);
    try testing.expect(!std.mem.startsWith(u8, tokens, "○ 0/"));
    try testing.expect(std.mem.endsWith(u8, tokens, "/128k (0%) · ↑10 ↓5"));
    try tui_pty.finish(a, io);
}

test "tui: !command runs in bash here, prints with a status line only on failure, and never reaches the model or the transcript" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var mock = try MockLlm.start(io);
    mock.reply = .slow_text;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io); // a failed expectation must not leak the TUI

    // Clean exit: the echoed line, the output, no `exit 0` line, the
    // prompt back. (The pty runs NO_COLOR, so the colours — the echo
    // bold, the output dim — are not pinned here.)
    try tui_pty.send("!echo hi\r");
    const echo1 = try tui_pty.expectPos(a, 0, "❯ !echo hi\r\n", 40);
    const hi_at = try tui_pty.expectPos(a, echo1, "hi\r\n", 40); // after the echo
    try tui_pty.expectQuiet(a, 400);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "exit") == null);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "--- stdout ---") == null);

    // stderr prints too, after stdout, then the non-zero status.
    try tui_pty.send("!echo out; echo err >&2; exit 3\r");
    const echo2 = try tui_pty.expectPos(a, hi_at, "❯ !echo out; echo err >&2; exit 3\r\n", 40);
    _ = try tui_pty.expectPos(a, echo2, "out\r\nerr\r\nexited with code 3\r\n", 40);
    try tui_pty.expectQuiet(a, 400);

    // `!` alone: the usage complaint, nothing runs.
    const before_usage = tui_pty.out.items.len;
    try tui_pty.send("!\r");
    _ = try tui_pty.expectPos(a, before_usage, "usage: !<command>", 20);
    try tui_pty.expectQuiet(a, 400);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items[before_usage..], "Running bash") == null);

    // `  !echo x` (a leading space) is a model prompt, not a command:
    // the line goes to the turn as typed, and nothing ran.
    const before_prompt = tui_pty.out.items.len;
    try tui_pty.send("  !echo not-a-command\r");
    _ = try tui_pty.expectPos(a, before_prompt, "line two\r\n", 200);
    try tui_pty.expectQuiet(a, 400);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items[before_prompt..], "not-a-command\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items[before_prompt..], "command not found") == null);

    // Decision 1: the model never saw the `!` lines and nothing was
    // persisted — one request so far (the one real prompt), its body
    // free of `echo hi`, and /cost counts the one call.
    try testing.expectEqual(@as(usize, 1), mock.requests.load(.acquire));
    mock.body_mutex.lock();
    const body1 = try a.dupe(u8, mock.last_body.items);
    mock.body_mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, body1, "not-a-command") != null);
    try testing.expect(std.mem.indexOf(u8, body1, "echo hi") == null);
    try tui_pty.send("/cost\r");
    try tui_pty.expect(a, "calls 1 · prompt 10 · completion 5 · total 15 tokens", 40);
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
}

test "tui: !command mid-turn prints between deltas and the reply goes on below it; esc interrupts both" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var mock = try MockLlm.start(io);
    mock.reply = .slow_text;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io);

    // Mid-stream (line one on screen, line two held for pause_ms): a
    // `!` is never type-ahead — it runs now and its output lands
    // between the deltas; the reply goes on below it. The turn's status
    // keeps the row: no word of `bash` there while the turn runs.
    try tui_pty.send("hello\r");
    const one_at = try tui_pty.expectPos(a, 0, "line one\r\n", 100);
    const before_side = tui_pty.out.items.len;
    try tui_pty.send("!echo side\r");
    const echo_at = try tui_pty.expectPos(a, before_side, "❯ !echo side\r\n", 40);
    const side_at = try tui_pty.expectPos(a, echo_at, "side\r\n", 40);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items[before_side..], "Running bash") == null);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "line two") == null);
    const two_at = try tui_pty.expectPos(a, side_at, "line two\r\n", 100);
    try testing.expect(one_at < side_at and side_at < two_at);
    try tui_pty.expectQuiet(a, 400);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "interrupted") == null);
    try testing.expectEqual(@as(usize, 1), mock.requests.load(.acquire));

    // Interrupt while both run: esc sets the one flag — the job stops
    // ("interrupted by user" within a poll tick) and the turn ends
    // interrupted too, without waiting for the line the mock holds back,
    // and there is no further model call.
    const before2 = tui_pty.out.items.len;
    try tui_pty.send("again\r");
    _ = try tui_pty.expectPos(a, before2, "line one\r\n", 100);
    try tui_pty.send("!sleep 30 # zh-mid-marker\r");
    _ = try tui_pty.expectPos(a, before2, "❯ !sleep 30 # zh-mid-marker\r\n", 20);
    tui_pty.settle(a, 3); // the job has spawned; its command is running
    try tui_pty.send("\x1b");
    _ = try tui_pty.expectPos(a, before2, "interrupted by user\r\n", 60); // ~1 s: 10 rounds of 50 ms + slack
    _ = try tui_pty.expectPos(a, before2, "⨯ interrupted\r\n", 100);
    try tui_pty.expectQuiet(a, 400);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items[before2..], "line two") == null);
    try testing.expectEqual(@as(usize, 2), mock.requests.load(.acquire));

    // Nothing is left running: no `sleep 30` survived, and a fresh `!`
    // works at once (the stale flag does not kill it).
    const pgrep = try std.process.run(a, io, .{ .argv = &.{ "pgrep", "-f", "zh-mid-marker" } });
    try testing.expect(!pgrep.term.success());
    const before3 = tui_pty.out.items.len;
    try tui_pty.send("!echo after\r");
    const echo3 = try tui_pty.expectPos(a, before3, "❯ !echo after\r\n", 40);
    _ = try tui_pty.expectPos(a, echo3, "after\r\n", 40);
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
}

test "tui: a silent model does not hold up esc or /quit" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .silent;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io);

    // Seen live: with the model silent, esc showed `interrupting…` and
    // nothing happened, and /quit froze the terminal in raw mode, so not
    // even ctrl+c got out.
    try tui_pty.send("hello\r");
    try tui_pty.expect(a, "line one", 100);
    try tui_pty.send("\x1b");
    try tui_pty.expect(a, "⨯ interrupted", 40);
    try tui_pty.expectQuiet(a, 400);

    const before = tui_pty.out.items.len;
    try tui_pty.send("again\r");
    _ = try tui_pty.expectPos(a, before, "line one", 100);
    const started = zom.wallClockMillis();
    try tui_pty.finish(a, io);
    try testing.expect(zom.wallClockMillis() - started < 3_000);
}

test "tui: a second !command is refused while one runs; !output is capped at 4 MiB; quitting joins the job" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    // No turn is started here: the model endpoint is never reached.
    var tui_pty = try PtyTui.spawn(a, io, "http://127.0.0.1:1");
    defer tui_pty.abort(io);

    // One at a time: the second is refused with the way out, its line
    // is not echoed as a run, and the first is still what esc stops.
    try tui_pty.send("!sleep 30 # zh-one-at-a-time\r");
    try tui_pty.expect(a, "❯ !sleep 30 # zh-one-at-a-time\r\n", 20);
    try tui_pty.expect(a, "Running bash… (", 40);
    const before2 = tui_pty.out.items.len;
    try tui_pty.send("!echo second\r");
    _ = try tui_pty.expectPos(a, before2, "a ! command is already running (esc interrupts)\r\n", 20);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items[before2..], "❯ !echo second") == null);
    try tui_pty.send("\x1b");
    _ = try tui_pty.expectPos(a, before2, "interrupted by user\r\n", 40);
    try tui_pty.expectQuiet(a, 400);

    // The display cap: a flood is stopped at shell_max_output_bytes and
    // the limit line prints; everything before it is shown. (The pty
    // doubles each newline, so count lines: `y\n` is 2 bytes to the
    // tool, 4 on the wire.)
    const before3 = tui_pty.out.items.len;
    try tui_pty.send("!echo marker; yes | head -c 20000000\r");
    const echo_at = try tui_pty.expectPos(a, before3, "❯ !echo marker; yes | head -c 20000000\r\n", 40);
    const m_at = try tui_pty.expectPos(a, echo_at, "marker\r\n", 40);
    const lim_at = try tui_pty.expectPos(a, m_at, "output limit exceeded\r\n", 600);
    var lines: usize = 0;
    for (tui_pty.out.items[m_at + "marker\r\n".len .. lim_at]) |c| {
        if (c == '\n') lines += 1;
    }
    try testing.expect(lines * 2 >= tui.shell_max_output_bytes - 64 * 1024);
    try testing.expect(lines * 2 <= tui.shell_max_output_bytes + 1024 * 1024);
    try tui_pty.expectQuiet(a, 600);

    // Quit while a job runs: the exit defer interrupts and joins it, so
    // the process exits cleanly and promptly, and the command died.
    const before4 = tui_pty.out.items.len;
    try tui_pty.send("!sleep 30 # zh-quit-marker\r");
    _ = try tui_pty.expectPos(a, before4, "Running bash… (", 20);
    tui_pty.settle(a, 3);
    const started = zom.wallClockMillis();
    try tui_pty.finish(a, io);
    try testing.expect(zom.wallClockMillis() - started < 5_000);
    const pgrep = try std.process.run(a, io, .{ .argv = &.{ "pgrep", "-f", "zh-quit-marker" } });
    try testing.expect(!pgrep.term.success());
}

/// A minimal terminal screen: what a real terminal would show for the
/// bytes the TUI wrote. The pty tests could assert on byte patterns, and a
/// pattern can be exactly right while the screen is wrong — the info
/// bar once erased the prompt row it was drawn under, so the chevron
/// and the typed text were never visible, and every test passed. This
/// replays a capture (CR, LF, `ESC[K/J`, `ESC[nA/B/G/H`, wrapping at the
/// edge unless told not to; SGR and other escapes are skipped) onto a grid
/// so a test can read the screen. Sized: a test that reads the bottom
/// margin must replay at the pty's own geometry (a 24-row screen scrolling
/// a 49-row stream loses the rows the bug lands on). `Screen` is the usual
/// 24x80.
fn ScreenOf(comptime n_rows: usize, comptime n_cols: usize) type {
    return struct {
        const Self = @This();
        rows: [n_rows][n_cols]u21,
        x: usize = 0,
        y: usize = 0,
        wraps: bool = true,

        fn init() Self {
            return .{ .rows = @splat(@splat(' ')) };
        }

        /// Apply `bytes` to the screen. Unhandled escapes are skipped to
        /// their final byte; a trailing partial escape is dropped.
        fn feed(self: *Self, bytes: []const u8) void {
            var i: usize = 0;
            while (i < bytes.len) {
                const c = bytes[i];
                switch (c) {
                    '\r' => {
                        self.x = 0;
                        i += 1;
                    },
                    '\n' => {
                        self.x = 0;
                        self.lineFeed();
                        i += 1;
                    },
                    0x1b => i = self.escape(bytes, i),
                    else => {
                        const len = std.unicode.utf8ByteSequenceLength(c) catch {
                            i += 1;
                            continue;
                        };
                        if (i + len > bytes.len) return;
                        const cp = std.unicode.utf8Decode(bytes[i .. i + len]) catch {
                            i += 1;
                            continue;
                        };
                        // The last column can be written to; it is the next
                        // character that goes to a new row.
                        const n = term.columns(bytes[i .. i + len]);
                        if (self.x + n > n_cols) {
                            if (!self.wraps) {
                                i += len;
                                continue;
                            }
                            self.x = 0;
                            self.lineFeed();
                        }
                        self.rows[self.y][self.x] = cp;
                        // A wide one takes the next cell too.
                        if (n == 2) self.rows[self.y][self.x + 1] = 0;
                        self.x += n;
                        i += len;
                    },
                }
            }
        }

        fn lineFeed(self: *Self) void {
            if (self.y + 1 < self.rows.len) {
                self.y += 1;
            } else {
                for (0..self.rows.len - 1) |r| self.rows[r] = self.rows[r + 1];
                self.rows[self.rows.len - 1] = @splat(' ');
            }
        }

        /// `bytes[i]` is ESC. Returns the index after the sequence.
        fn escape(self: *Self, bytes: []const u8, i: usize) usize {
            if (i + 1 >= bytes.len or bytes[i + 1] != '[') return @min(i + 2, bytes.len);
            var j = i + 2;
            var n: usize = 0;
            var has_n = false;
            // A private-mode marker (`ESC[?2004h`) is not a parameter; and
            // whatever stands between the digits and the final byte (a
            // `;`-separated second parameter, a space) is skipped, so the
            // sequence ends at its final byte and none of it prints as text.
            if (j < bytes.len and bytes[j] == '?') j += 1;
            while (j < bytes.len and (std.ascii.isDigit(bytes[j]))) : (j += 1) {
                n = n * 10 + (bytes[j] - '0');
                has_n = true;
            }
            while (j < bytes.len and !(bytes[j] >= 0x40 and bytes[j] <= 0x7e)) : (j += 1) {}
            if (j >= bytes.len) return bytes.len; // partial: drop
            const final = bytes[j];
            switch (final) {
                'K' => @memset(self.rows[self.y][self.x..], ' '),
                'J' => {
                    const from = if (n == 2) 0 else self.y + 1;
                    for (self.rows[from..]) |*row| row.* = @splat(' ');
                    if (n != 2) @memset(self.rows[self.y][self.x..], ' ');
                },
                'H' => {
                    self.x = 0;
                    self.y = 0;
                },
                'h', 'l' => if (n == 7) {
                    self.wraps = final == 'h';
                },
                'A' => self.y -= @min(self.y, if (has_n) n else 1),
                'B' => self.y += @min(self.rows.len - 1 - self.y, if (has_n) n else 1),
                'G' => self.x = if (has_n and n > 0) @min(n - 1, self.rows[0].len - 1) else 0,
                else => {}, // SGR colours, private modes, etc.
            }
            return j + 1;
        }

        /// Row `r` with trailing blanks removed, as a terminal shows it.
        fn line(self: *const Self, a: std.mem.Allocator, r: usize) ![]u8 {
            const row = self.rows[r];
            var end = row.len;
            while (end > 0 and row[end - 1] == ' ') end -= 1;
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            for (row[0..end]) |cp| {
                if (cp == 0) continue;
                var buf: [4]u8 = undefined;
                const n = try std.unicode.utf8Encode(cp, &buf);
                try out.appendSlice(a, buf[0..n]);
            }
            return out.toOwnedSlice(a);
        }

        /// The last row whose text contains `needle`: the live block is the
        /// most recent thing drawn, and a scrolled-off copy may remain above.
        fn rowOf(self: *const Self, a: std.mem.Allocator, needle: []const u8) !usize {
            var r = self.rows.len;
            while (r > 0) {
                r -= 1;
                const text = try self.line(a, r);
                defer a.free(text);
                if (std.mem.indexOf(u8, text, needle) != null) return r;
            }
            return error.RowNotFound;
        }

        /// How many rows contain `needle`.
        fn count(self: *const Self, a: std.mem.Allocator, needle: []const u8) !usize {
            var n: usize = 0;
            for (0..n_rows) |r| n += @intFromBool(std.mem.indexOf(u8, try self.line(a, r), needle) != null);
            return n;
        }

        /// The prompt's row, in a frame that is whole: the lines above and
        /// below it, the footer under that, and no other line of a frame
        /// left over anywhere. The cursor is on the row.
        fn promptRow(self: *const Self, a: std.mem.Allocator) !usize {
            errdefer for (0..n_rows) |r| std.debug.print("{d:>3}│{s}\n", .{ r, self.line(a, r) catch "" });
            const y = self.y;
            try testing.expect(y >= 1 and y + 3 < n_rows);
            for ([_]usize{ y - 1, y + 1 }) |r| {
                const row = try self.line(a, r);
                for (0..n_cols - 1) |i| try testing.expect(self.rows[r][i] == '─' or self.rows[r][i] == '━');
                try testing.expectEqual(n_cols - 1, try std.unicode.utf8CountCodepoints(row));
            }
            try testing.expectEqual(@as(usize, 2), try self.count(a, "────"));
            try testing.expect(std.mem.startsWith(u8, try self.line(a, y), "❯"));
            try testing.expect(std.mem.endsWith(u8, try self.line(a, y + 2), " m")); // the model
            try testing.expect(std.mem.indexOf(u8, try self.line(a, y + 3), "/128k (") != null);
            return y;
        }
    };
}

const Screen = ScreenOf(24, 80);

test "Screen: the model replays CR, LF, erase, cursor moves and skips SGR" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var s = Screen.init();
    // SGR is skipped; text lands one cell per code point; a column-
    // absolute move keeps the row.
    s.feed("\x1b[1m\x1b[96m❯ hi\x1b[0m\x1b[3G");
    try testing.expectEqualStrings("❯ hi", try s.line(a, 0));
    try testing.expectEqual(@as(usize, 2), s.x);
    try testing.expectEqual(@as(usize, 0), s.y);
    // Erase to the end of the line, from the cursor; the cursor stays.
    s.feed("\x1b[K");
    try testing.expectEqualStrings("❯", try s.line(a, 0));
    try testing.expectEqual(@as(usize, 2), s.x);
    // CR returns to column 0 on the same row.
    s.feed("\r");
    try testing.expectEqual(@as(usize, 0), s.x);
    try testing.expectEqual(@as(usize, 0), s.y);
    // Down one, text, newline (next row, column 0); up two; column 5.
    s.feed("\x1b[1Bbar\n\x1b[1A\x1b[1A\x1b[5G");
    try testing.expectEqualStrings("bar", try s.line(a, 1));
    try testing.expectEqual(@as(usize, 4), s.x);
    try testing.expectEqual(@as(usize, 0), s.y);
    // Erase all that is below the cursor, and everything.
    s.feed("\x1b[J");
    try testing.expectEqualStrings("❯", try s.line(a, 0));
    try testing.expectEqualStrings("", try s.line(a, 1));
    s.feed("\n\nx\x1b[2J\x1b[H");
    for (0..24) |r| try testing.expectEqualStrings("", try s.line(a, r));
    try testing.expectEqual([2]usize{ 0, 0 }, [2]usize{ s.x, s.y });

    // A row is full before the next character wraps, and half of a wide one
    // is not left at the edge.
    var narrow = ScreenOf(4, 5).init();
    narrow.feed("abcde");
    try testing.expectEqual([2]usize{ 5, 0 }, [2]usize{ narrow.x, narrow.y });
    narrow.feed("fghi日本");
    try testing.expectEqualStrings("fghi", try narrow.line(a, 1));
    try testing.expectEqualStrings("日本", try narrow.line(a, 2));
    try testing.expectEqual([2]usize{ 4, 2 }, [2]usize{ narrow.x, narrow.y });
}

test "Block: only what changed is written, and it comes off without a trace" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    // At the bottom of the screen, where going down has to make room.
    var s = ScreenOf(6, 20).init();
    s.feed("one\ntwo\nthree\nfour\nfive\n");
    const size = term.Size{ .rows = 6, .cols = 20 };

    const first = term.Block{ .rows = &.{ "status", "❯ ab", "footer" }, .at = 1, .col = 5, .size = size };
    try (term.Block{ .size = size }).update(w, first);
    s.feed(aw.written());
    for ([_][]const u8{ "three", "four", "five", "status", "❯ ab", "footer" }, 0..) |want, r| try testing.expectEqualStrings(want, try s.line(a, r));
    try testing.expectEqual([2]usize{ 4, 4 }, [2]usize{ s.x, s.y });

    // Nothing changed, nothing written.
    aw.clearRetainingCapacity();
    try first.update(w, first);
    try testing.expectEqualStrings("", aw.written());
    // The cursor alone; then the rows around it, and back to it.
    var next = first;
    next.col = 4;
    try first.update(w, next);
    try testing.expectEqualStrings("\x1b[4G", aw.written());
    s.feed(aw.written());
    aw.clearRetainingCapacity();
    const second = term.Block{ .rows = &.{ "busy", "❯ ab", "foot" }, .at = 1, .col = 4, .size = size };
    try next.update(w, second);
    try testing.expectEqualStrings("\x1b[1A\r\x1b[K\x1b[?7lbusy\x1b[?7h\n\n\r\x1b[K\x1b[?7lfoot\x1b[?7h\x1b[1A\x1b[4G", aw.written());
    s.feed(aw.written());
    for ([_][]const u8{ "busy", "❯ ab", "foot" }, 3..) |want, r| try testing.expectEqualStrings(want, try s.line(a, r));
    try testing.expectEqual([2]usize{ 3, 4 }, [2]usize{ s.x, s.y });

    // A row wider than the window stays one row: it is still 20 columns
    // when the window was made narrower and we have not heard.
    aw.clearRetainingCapacity();
    const too_wide = term.Block{ .rows = &.{ "busy", "❯ ab", "0123456789012345678901234" }, .at = 1, .col = 4, .size = size };
    try second.update(w, too_wide);
    try too_wide.update(w, second);
    s.feed(aw.written());
    for ([_][]const u8{ "busy", "❯ ab", "foot" }, 3..) |want, r| try testing.expectEqualStrings(want, try s.line(a, r));

    // Fewer rows, then none: the output above is as it was, and the cursor
    // is where the next of it goes.
    aw.clearRetainingCapacity();
    const third = term.Block{ .rows = &.{"❯ "}, .col = 3, .size = size };
    try second.update(w, third);
    s.feed(aw.written());
    for ([_][]const u8{ "three", "four", "five", "❯", "", "" }, 0..) |want, r| try testing.expectEqualStrings(want, try s.line(a, r));
    aw.clearRetainingCapacity();
    try third.update(w, .{ .size = size });
    s.feed(aw.written());
    for ([_][]const u8{ "three", "four", "five", "", "", "" }, 0..) |want, r| try testing.expectEqualStrings(want, try s.line(a, r));
    try testing.expectEqual([2]usize{ 0, 3 }, [2]usize{ s.x, s.y });
}

test "Block: in a window made narrower the rows it wrapped come off too" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    // Seen live: shrinking the window left the old rows behind. 19 columns
    // fill two rows of 10; the prompt fills two, and the cursor is on one of
    // them, or behind the last character: that did not wrap, so there the
    // terminal leaves it on the second row.
    const line = comptime times("─", 19);
    for ([_]struct { col: usize, on: []const u8, up: usize }{
        .{ .col = 10, .on = "❯ 01234567", .up = 4 },
        .{ .col = 11, .on = "89abcdefgh", .up = 3 },
        .{ .col = 21, .on = "89abcdefgh", .up = 3 },
    }) |c| {
        const block = term.Block{ .rows = &.{ "", line, "❯ 0123456789abcdefgh", line, "foot" }, .at = 2, .col = c.col, .size = .{ .rows = 14, .cols = 24 } };
        var s = ScreenOf(14, 10).init();
        s.feed("above\n");
        for (block.rows, 0..) |row, i| {
            if (i > 0) s.feed("\n");
            s.feed(row);
        }
        s.feed(try std.fmt.allocPrint(a, "\x1b[{d}A", .{c.up}));
        try testing.expectEqualStrings(c.on, try s.line(a, s.y));
        var aw: std.Io.Writer.Allocating = .init(a);
        try block.erase(&aw.writer, 10);
        s.feed(aw.written());
        try testing.expectEqualStrings("above", try s.line(a, 0));
        for (1..14) |r| try testing.expectEqualStrings("", try s.line(a, r));
        try testing.expectEqual([2]usize{ 0, 1 }, [2]usize{ s.x, s.y });
    }
}

/// A one-connection-per-request SSE "model": every POST is answered
/// with a single bash tool call. Requests are counted, so a second
/// call — the turn running on after the UI died — is visible.
const MockLlm = struct {
    server: std.Io.net.Server,
    port: u16,
    requests: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// What each request is answered with (see `Reply`); the default
    /// is the one-shot tool call below.
    reply: Reply = .tool_call,
    /// Reply mode `retry_then_ok`: the Nth request (1-based) fails with
    /// this status before the success comes through.
    fail_nth: usize = 0,
    /// How long the mock waits before serving the success reply in
    /// `retry_then_ok` mode: widens the window in which the TUI's own
    /// spinner ticks rewrite the status row while the agent thread is
    /// inside the NEXT model call — the only span where a stale
    /// stack-backed status slice prints garbage.
    success_delay_ms: i64 = 0,
    /// What answers the first requests, in order, for `.scripted`; any
    /// after them get `sse_end`.
    script: []const Canned = &.{},
    /// What `.slow_text` sends before its pause.
    first: []const u8 = text_first,
    /// The last request body, for assertions about what the model was
    /// sent. Written on the server thread, read on the test thread once
    /// the reply has landed: guarded, so the hand-off is defined.
    body_mutex: zom.Mutex = .{},
    last_body: std.ArrayList(u8) = .empty,

    const Canned = struct { status: []const u8 = "200 OK", body: []const u8 };

    const Reply = enum { tool_call, mcp_call, scripted, slow_text, paired_text, no_trailing_newline, silent, mute, retry_then_ok };

    const sse = "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 0.15\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15}}\n\n" ++
        "data: [DONE]\n\n";

    /// A call to the echo server's `hold`, which does not answer.
    const sse_mcp = "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"echo__hold\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";

    const sse_end = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"the end\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";

    /// A plain-text answer in two lines with a long pause between them,
    /// chunked and flushed one SSE line at a time: the UI is mid-stream
    /// (first line on screen, second not yet) for about `pause_ms`.
    const text_first = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"line one\\n\"},\"finish_reason\":null}]}\n\n";
    const text_second = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"line two\\n\"},\"finish_reason\":\"stop\"}]}\n\n";
    const text_done = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15}}\n\n" ++
        "data: [DONE]\n\n";
    const pause_ms: i64 = 1500;

    /// The answer that calls one tool, for `script`.
    fn toolCall(a: std.mem.Allocator, name: []const u8, args: anytype) ![]const u8 {
        const arguments = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(args, .{})});
        const chunk_json = .{ .choices = .{.{ .index = 0, .delta = .{ .tool_calls = .{.{ .index = 0, .id = "call_1", .type = "function", .function = .{ .name = name, .arguments = arguments } }} }, .finish_reason = "tool_calls" }} };
        return std.fmt.allocPrint(a, "data: {f}\n\ndata: [DONE]\n\n", .{std.json.fmt(chunk_json, .{})});
    }

    fn start(io: std.Io) !MockLlm {
        // Whichever is free: one that was used stays taken for a minute, so
        // with twenty to choose from a second run in a row failed.
        const address = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
        const server = try address.listen(io, .{});
        return .{ .server = server, .port = server.socket.address.getPort() };
    }

    /// Wake the (blocked) accept and end the serve loop.
    fn shutdown(self: *MockLlm, io: std.Io) void {
        self.stop.store(true, .release);
        const address = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port } };
        if (address.connect(io, .{ .mode = .stream })) |conn| conn.close(io) else |_| {}
    }

    fn serve(self: *MockLlm, io: std.Io) void {
        while (!self.stop.load(.acquire)) {
            const conn = self.server.accept(io) catch return;
            self.handle(io, conn);
        }
    }

    /// One `data:` line as an HTTP chunk, flushed on its own.
    fn chunk(w: *std.Io.Writer, s: []const u8) void {
        w.print("{x}\r\n", .{s.len}) catch return;
        w.writeAll(s) catch return;
        w.writeAll("\r\n") catch return;
        w.flush() catch return;
    }

    fn handle(self: *MockLlm, io: std.Io, conn: std.Io.net.Stream) void {
        defer conn.close(io);
        const n_req = self.requests.fetchAdd(1, .release) + 1;
        if (self.reply == .retry_then_ok) {
            var w0 = conn.writer(io, &[_]u8{});
            if (n_req == self.fail_nth) {
                // A 503 WITH a body: llm.zig reads the body, snippets it
                // into "HTTP 503: <body>" formatted in a STACK buffer of
                // streamOnce — which RETURNS right after emitting it, so
                // the slice the TUI stores is dead before the backoff
                // sleep's first spinner tick re-prints it. (The retry
                // message's buffer lives in `stream`, which stays in the
                // retry loop — its window is only after the call ends.)
                const err_body = "backend down";
                w0.interface.print("HTTP/1.1 503 Service Unavailable\r\ncontent-type: text/plain\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ err_body.len, err_body }) catch return;
                w0.interface.flush() catch return;
                return;
            }
            if (self.success_delay_ms > 0) {
                (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(self.success_delay_ms), .clock = .boot } }).sleep(io) catch {};
            }
            w0.interface.print("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{text_done.len}) catch return;
            w0.interface.writeAll(text_done) catch return;
            w0.interface.flush() catch return;
            return;
        }
        // Read the whole request (headers + content-length body) before
        // replying, so closing can never RST an unread request.
        var req: [128 * 1024]u8 = undefined;
        var have: usize = 0;
        var body_end: usize = 0;
        while (have < req.len) {
            var chunk_buf: [8192]u8 = undefined;
            var one = [1][]u8{&chunk_buf};
            const n = conn.read(io, &one) catch return;
            if (n == 0) return;
            @memcpy(req[have..][0..n], chunk_buf[0..n]);
            have += n;
            if (body_end == 0) {
                if (std.mem.indexOf(u8, req[0..have], "\r\n\r\n")) |hdr_end| {
                    const len = parseContentLength(req[0..hdr_end]) orelse return;
                    body_end = hdr_end + 4 + len;
                }
            }
            if (body_end != 0 and have >= body_end) break;
        }
        if (std.mem.indexOf(u8, req[0..have], "\r\n\r\n")) |hdr_end| {
            self.body_mutex.lock();
            defer self.body_mutex.unlock();
            self.last_body.clearRetainingCapacity();
            self.last_body.appendSlice(std.heap.page_allocator, req[hdr_end + 4 .. body_end]) catch {};
        }
        var wbuf: [8192]u8 = undefined;
        var w = conn.writer(io, &wbuf);
        switch (self.reply) {
            // Handled above (it answers before reading the body).
            .retry_then_ok => unreachable,
            .tool_call, .mcp_call, .scripted => {
                const n = self.requests.load(.acquire) - 1;
                const answer: Canned = switch (self.reply) {
                    .mcp_call => .{ .body = sse_mcp },
                    .scripted => if (n < self.script.len) self.script[n] else .{ .body = sse_end },
                    else => .{ .body = sse },
                };
                w.interface.print("HTTP/1.1 {s}\r\ncontent-type: text/event-stream\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{ answer.status, answer.body.len }) catch return;
                w.interface.writeAll(answer.body) catch return;
                w.interface.flush() catch return;
            },
            .slow_text => {
                w.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n") catch return;
                chunk(&w.interface, self.first);
                (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(pause_ms), .clock = .boot } }).sleep(io) catch {};
                chunk(&w.interface, text_second);
                chunk(&w.interface, text_done);
                w.interface.writeAll("0\r\n\r\n") catch return;
                w.interface.flush() catch return;
            },
            .silent, .mute => {
                // A model that goes quiet: after its first line, or
                // without answering at all. The wait ends when the client
                // hangs up, and is bounded so that a client which never
                // does fails its test rather than hanging it.
                if (self.reply == .silent) {
                    w.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n") catch return;
                    chunk(&w.interface, text_first);
                }
                var fds = [1]std.posix.pollfd{.{ .fd = conn.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.posix.poll(&fds, 10_000) catch {};
            },
            .no_trailing_newline => {
                // The real model's shape: the content ends WITHOUT a
                // trailing newline, so the renderer is still holding
                // the last line when `text_end` arrives and releases it
                // — with the live block still on screen.
                w.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n") catch return;
                chunk(&w.interface, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"line one\\n\"},\"finish_reason\":null}]}\n\n");
                chunk(&w.interface, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"pushed ok\"},\"finish_reason\":\"stop\"}]}\n\n");
                chunk(&w.interface, text_done);
                w.interface.writeAll("0\r\n\r\n") catch return;
                w.interface.flush() catch return;
            },
            .paired_text => {
                // Forty-two lines in fourteen deltas of THREE lines each,
                // then an EMPTY delta that carries only `finish_reason` —
                // the shape the TUI saw when a reply's last chunk cleared
                // the live block. An odd line count is deliberate: the
                // live block moves down by the delta's height each time,
                // so with two lines it only ever visited alternate rows
                // and could miss the bottom one. Each delta is flushed on
                // its own with a short pause, so every redraw happens
                // with the previous block on screen and the deltas
                // interleave with typing.
                w.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n") catch return;
                var line_buf: [200]u8 = undefined;
                for (0..14) |d| {
                    const body = std.fmt.bufPrint(&line_buf, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"r {d:0>2}\\nr {d:0>2}\\nr {d:0>2}\\n\"}},\"finish_reason\":null}}]}}\n\n", .{ d * 3, d * 3 + 1, d * 3 + 2 }) catch unreachable;
                    chunk(&w.interface, body);
                    w.interface.flush() catch return;
                    // Long enough that the test's keystrokes land between
                    // deltas while the reply scrolls, not after it.
                    (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(150), .clock = .boot } }).sleep(io) catch {};
                }
                chunk(&w.interface, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n");
                chunk(&w.interface, text_done);
                w.interface.writeAll("0\r\n\r\n") catch return;
                w.interface.flush() catch return;
            },
        }
    }

    fn parseContentLength(head: []const u8) ?usize {
        var lower_buf: [8192]u8 = undefined;
        const n = @min(head.len, lower_buf.len);
        for (head[0..n], 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
        const idx = std.mem.indexOf(u8, lower_buf[0..n], "content-length:") orelse return null;
        var rest = std.mem.trimStart(u8, head[idx + "content-length:".len ..], " ");
        const end = std.mem.indexOfScalar(u8, rest, '\r') orelse rest.len;
        return std.fmt.parseInt(usize, rest[0..end], 10) catch null;
    }
};

/// Drains the UI's stdout pipe until the echoed prompt appears, then
/// closes the read end: the next render gets EPIPE while the agent
/// thread is mid-tool.
const PipeCloser = struct {
    fd: std.posix.fd_t,

    fn run(self: *PipeCloser) void {
        var acc: [16384]u8 = undefined;
        var have: usize = 0;
        while (have < acc.len) {
            var fds = [1]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 5000) catch break;
            if (ready == 0) break;
            var chunk: [4096]u8 = undefined;
            const n = std.posix.read(self.fd, &chunk) catch break;
            if (n == 0) break;
            const room = @min(n, acc.len - have);
            @memcpy(acc[have..][0..room], chunk[0..room]);
            have += room;
            if (std.mem.indexOf(u8, acc[0..have], "▌ hi") != null) break;
        }
        _ = std.c.close(self.fd);
    }
};

test "tui: the prompt stays on screen — what is typed, the footer and the menu under it; quitting takes it down" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var mock = try MockLlm.start(io);
    mock.reply = .slow_text;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io); // a failed expectation must not leak the TUI

    // Read the screen, not the bytes: the footer was once drawn over the
    // prompt it belongs under, and the byte stream still held the right
    // sequences in the right order.
    var seen = try tui_pty.screen(a, 0, "○ 0/128k (0%)", 10);
    const y = try seen.promptRow(a);
    try testing.expectEqualStrings("❯", try seen.line(a, y));
    try testing.expectEqual(@as(usize, 2), seen.x);

    // Typing shows on the prompt row, the cursor behind it; nothing else
    // moves. A wide character is two columns.
    var from = tui_pty.out.items.len;
    try tui_pty.send("hi 日本");
    seen = try tui_pty.screen(a, from, "❯ hi 日本", 10);
    try testing.expectEqual(y, try seen.promptRow(a));
    try testing.expectEqualStrings("❯ hi 日本", try seen.line(a, y));
    try testing.expectEqual(@as(usize, 9), seen.x);

    // The menu opens under the footer, and goes without a trace.
    from = tui_pty.out.items.len;
    try tui_pty.send("\x15/"); // ctrl-u, then `/`
    seen = try tui_pty.screen(a, from, "● new ", 20);
    const open = try seen.promptRow(a);
    try testing.expectEqualStrings("❯ /", try seen.line(a, open));
    try testing.expect(std.mem.startsWith(u8, try seen.line(a, open + 4), "  ● new "));
    from = tui_pty.out.items.len;
    try tui_pty.send("\x7f");
    seen = try tui_pty.screen(a, from, "○ 0/128k (0%)", 20);
    try testing.expectEqual(open, try seen.promptRow(a));
    for (open + 4..24) |r| try testing.expectEqualStrings("", try seen.line(a, r));

    // ctrl+l: an empty screen, and the prompt at the top of it.
    from = tui_pty.out.items.len;
    try tui_pty.send("\x0c");
    seen = try tui_pty.screen(a, from, "○ 0/128k (0%)", 20);
    try testing.expectEqual(@as(usize, 1), try seen.promptRow(a));

    // A submit: the echo, the reply so far, a blank row, the status, and
    // the prompt under that.
    from = tui_pty.out.items.len;
    try tui_pty.send("hello\r");
    seen = try tui_pty.screen(a, from, "line one", 200);
    const busy = try seen.promptRow(a);
    for ([_][]const u8{ "▌ hello", "", "line one", "" }, 0..) |want, r| try testing.expectEqualStrings(want, try seen.line(a, r));
    try testing.expect(std.mem.indexOf(u8, try seen.line(a, 4), " Thinking… (") != null);
    try testing.expectEqual(@as(usize, 6), busy);

    // Seen live: the footer stayed behind after quitting, under the shell's
    // own prompt.
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
    var left = Screen.init();
    left.feed(tui_pty.out.items);
    try testing.expectEqual(try left.rowOf(a, "line two") + 1, left.y);
    for (left.y..24) |r| try testing.expectEqualStrings("", try left.line(a, r));
}

test "tui: every frame of a long reply is whole, at the bottom margin included; nothing is left of the status at the end" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    // Seen live: a long reply's last chunk was an EMPTY delta carrying only
    // `finish_reason`, and the rows under the output were redrawn one row
    // off: the status over the reply's last line, the prompt under it, a
    // blank row between. At the bottom of the screen, where a terminal
    // scrolls, they ended up over each other.
    var mock = try MockLlm.start(io);
    mock.reply = .paired_text;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io); // a failed expectation must not leak the TUI
    // Type-ahead through the reply, from before it scrolls until after.
    try tui_pty.send("hello\r");
    try tui_pty.expect(a, "r 00", 100);
    for ("abcde", 1..) |k, n| {
        try tui_pty.send(&.{k});
        try tui_pty.expect(a, try std.fmt.allocPrint(a, "❯ {s}", .{"abcde"[0..n]}), 20);
        try tui_pty.expect(a, try std.fmt.allocPrint(a, "r {d:0>2}", .{n * 6}), 100);
    }
    // Cleared again before the turn ends.
    try tui_pty.send("\x7f\x7f\x7f\x7f\x7f");
    try tui_pty.expect(a, "r 41", 200);
    try tui_pty.expectQuiet(a, 400);

    var screen = Screen.init();
    var fed: usize = 0;
    var frames: usize = 0;
    var at_bottom: usize = 0;
    while (std.mem.indexOfPos(u8, tui_pty.out.items, fed, term.ansi.frame_end)) |end| : (frames += 1) {
        screen.feed(tui_pty.out.items[fed..end]);
        fed = end + term.ansi.frame_end.len;
        const y = try screen.promptRow(a);
        at_bottom += @intFromBool(y + 3 == 23);
        // One status row, in its place, or none.
        if (screen.rowOf(a, "Thinking…")) |r| try testing.expectEqual(y - 2, r) else |_| {}
        try testing.expect(try screen.count(a, "Thinking…") <= 1);
        // The reply above is all there, in order, nothing printed over.
        var last: ?usize = null;
        for (0..y) |r| {
            const text = try screen.line(a, r);
            if (!std.mem.startsWith(u8, text, "r ")) continue;
            const n = try std.fmt.parseInt(usize, text[2..], 10);
            if (last) |before| try testing.expectEqual(before + 1, n);
            last = n;
        }
    }
    try testing.expect(frames > 20);
    try testing.expect(at_bottom > 10);
    try testing.expectEqual(try screen.rowOf(a, "r 41") + 3, try screen.promptRow(a));
    try testing.expectEqual(@as(usize, 0), try screen.count(a, "Thinking"));
    try tui_pty.finish(a, io);
}

test "tui: a call too tall for the rows below is printed when it starts, and named again if something came between" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .scripted;
    mock.script = &.{
        .{ .body = try MockLlm.toolCall(a, "bash", .{ .command = "cat > /dev/null <<'E'\n" ++ comptime times("x\n", 20) ++ "E\nsleep 0.6; echo slept" }) },
        .{ .body = try MockLlm.toolCall(a, "bash", .{ .command = "sleep 0.6; echo short" }) },
    };
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io);

    // All of it, while it runs: what is being done is never cut short.
    try tui_pty.send("go\r");
    const call = "● Bash cat > /dev/null <<'E'\r\n" ++ comptime times("  x\r\n", 20) ++ "  E\r\n  sleep 0.6; echo slept\r\n";
    var at = try tui_pty.expectPos(a, 0, call, 60);
    var seen = try tui_pty.screen(a, at, "Running bash… (", 20);
    _ = try seen.promptRow(a);
    try tui_pty.send("!echo side\r");
    at = try tui_pty.expectPos(a, at + call.len, "❯ !echo side\r\n", 20) + "❯ !echo side".len;
    at = try tui_pty.expectPos(a, at, "side\r\n", 20);
    at = try tui_pty.expectPos(a, at, "● Bash cat > /dev/null <<'E' …\r\n│ slept\r\n╰─ ✓ 1 line · 0.6s\r\n", 60);

    // One that fits stays below what is printed meanwhile, and is printed
    // once.
    at = try tui_pty.expectPos(a, at, "Running bash… (", 60);
    const before = tui_pty.out.items.len;
    try tui_pty.send("!echo again\r");
    const echo = try tui_pty.expectPos(a, before, "❯ !echo again\r\n", 20);
    seen = try tui_pty.screen(a, echo + "❯ !echo again".len, "again\r\n", 20);
    try testing.expectEqual(try seen.promptRow(a) - 4, try seen.rowOf(a, "● Bash sleep 0.6; echo short"));
    seen = try tui_pty.screen(a, at, "the end", 100);
    try testing.expectEqual(try seen.rowOf(a, "again") + 2, try seen.rowOf(a, "● Bash sleep 0.6; echo short"));
    try testing.expectEqual(@as(usize, 1), try seen.count(a, "● Bash sleep 0.6; echo short"));
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
}

extern "c" fn ioctl(fd: std.posix.fd_t, request: c_ulong, ...) c_int;

/// TIOCSWINSZ. std.c.T has it for Linux and the BSDs but, in zig
/// 0.17.1, not for darwin (only IOCGWINSZ), so the value is spelled
/// out: the BSD encoding on macOS, the asm-generic one on Linux.
const TIOCSWINSZ: c_ulong = if (@import("builtin").os.tag == .macos) 0x80087467 else @intCast(std.posix.T.IOCSWINSZ);

test "tui: a low window keeps the prompt in sight, the menu too; a new size is drawn in once it has settled" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tui_pty = try PtyTui.spawnSized(a, io, "http://127.0.0.1:1", 10, 80);
    defer tui_pty.abort(io);

    // Seen live: the twelve rows of the menu pushed the prompt off a screen
    // of ten. As many as fit, the highlighted one among them.
    try tui_pty.send("/");
    for (0..tui.slash_commands.len - 1) |_| try tui_pty.send("\x1b[B");
    const end = try tui_pty.expectPos(a, try tui_pty.expectPos(a, 0, "● quit", 20), term.ansi.frame_end, 20);
    var low = ScreenOf(10, 80).init();
    low.feed(tui_pty.out.items[0..end]);
    try testing.expectEqualStrings("❯ /", try low.line(a, low.y));
    try testing.expect(std.mem.startsWith(u8, try low.line(a, low.y + 1), "○ 0/128k"));
    try testing.expectEqual(@as(usize, 9), try low.rowOf(a, "● quit"));
    try tui_pty.send("\x1b");
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.send("\x7f");
    // The backspace redraws the prompt without the `/`: wait for that,
    // or the redraw lands inside the next count of "nothing was written".
    try tui_pty.expectQuiet(a, 400);

    // Seen live: lines of a reply were lost while a window was dragged
    // wider. The terminal moves the rows at once and we hear of it later,
    // so what is drawn meanwhile lands elsewhere: nothing is, until the
    // size has settled.
    const from = tui_pty.out.items.len;
    for ([_]u16{ 60, 80, 100 }) |cols| {
        const ws = std.posix.winsize{ .row = 24, .col = cols, .xpixel = 0, .ypixel = 0 };
        try testing.expectEqual(@as(c_int, 0), ioctl(tui_pty.master, TIOCSWINSZ, &ws));
        try tui_pty.send("x");
        tui_pty.settle(a, 3);
        try testing.expectEqual(from, tui_pty.out.items.len);
    }
    _ = try tui_pty.expectPos(a, from, "\n" ++ comptime times("─", 99) ++ "\r\n❯ xxx\r\n", 20);
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
}

test "tui: the prompt is whole while the model reasons, and after a handoff" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .slow_text;
    mock.first = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"First I read the file and see what it is that the failing test wants of it, \"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"then I change it.\\n\\nThat may be\"}}]}\n\n";
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io);

    // Seen live: a key typed while a line of reasoning was being written
    // erased it, and the prompt was nowhere. A row is printed when it is
    // full or the line ends; the last one waits for what follows it.
    try tui_pty.send("\x12go\r"); // ctrl+r: show it
    const full = "First I read the file and see what it is that the failing test wants of it, then";
    var seen = try tui_pty.screen(a, 0, "I change it.", 100);
    _ = try seen.promptRow(a);
    const from = tui_pty.out.items.len;
    try tui_pty.send("abc");
    seen = try tui_pty.screen(a, from, "❯ abc", 20);
    try testing.expectEqual(try seen.promptRow(a) - 5, try seen.rowOf(a, full[0 .. full.len - 5]));
    try testing.expectEqual(@as(usize, 0), try seen.count(a, "That may be"));
    seen = try tui_pty.screen(a, from, "line two", 100);
    const y = try seen.promptRow(a);
    const last = try seen.rowOf(a, "line two");
    for ([_][]const u8{ "I change it.", "", "That may be", "", "line two" }, last - 4..) |want, r| {
        try testing.expect(std.mem.endsWith(u8, try seen.line(a, r), want));
    }
    try testing.expect(y > last);
    try tui_pty.expectQuiet(a, 400);

    // Seen live: once the conversation had been shortened to fit, the
    // prompt and the footer were gone until the reply began.
    mock.script = &.{ .{ .body = "" }, too_long, .{ .body = try contentReply(a, "the note") } };
    mock.reply = .scripted;
    try tui_pty.send("\x15more\r");
    seen = try tui_pty.screen(a, from, "↻ context handed off: ", 100);
    _ = try seen.promptRow(a);
    _ = try tui_pty.expectPos(a, from, "the end", 100);
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
}

test "tui: hidden reasoning leaves a line that says how much there was" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .scripted;
    const thinking = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"I had better look first.\"}}]}\n\n";
    mock.script = &.{
        .{ .body = try std.mem.concat(a, u8, &.{ thinking, try MockLlm.toolCall(a, "bash", .{ .command = "echo hi" }) }) },
        .{ .body = thinking ++ thinking ++ "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"It says\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\" hi.\"}}]}\n\ndata: [DONE]\n\n" },
    };
    mock.first = thinking;
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tui_pty = try PtyTui.spawn(a, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    defer tui_pty.abort(io);

    // One for each time it thought, before what came of it.
    try tui_pty.send("go\r");
    var seen = try tui_pty.screen(a, 0, "It says hi.", 100);
    const y = try seen.rowOf(a, "▌ go");
    for ([_][]const u8{ "", "▸ Thought (~6 tokens)", "", "● Bash echo hi", "│ hi", "╰─ ✓ 1 line · ", "", "▸ Thought (~12 tokens)", "", "It says hi.", "" }, y + 1..) |want, r| {
        const row = try seen.line(a, r);
        try testing.expectEqualStrings(want, row[0..@min(want.len, row.len)]);
        if (want.len == 0) try testing.expectEqualStrings("", row);
    }
    try tui_pty.expectQuiet(a, 400);

    // Shown from here on: what was hidden until then is accounted for.
    mock.reply = .slow_text;
    const asked = mock.requests.load(.acquire);
    try tui_pty.send("more\r");
    while (mock.requests.load(.acquire) == asked) tui_pty.settle(a, 1);
    tui_pty.settle(a, 5);
    const from = tui_pty.out.items.len;
    try tui_pty.send("\x12");
    _ = try tui_pty.expectPos(a, from, "▸ Thought (~6 tokens)\r\n\r\nreasoning shown\r\n", 20);
    seen = try tui_pty.screen(a, from, "line two", 100);
    try testing.expectEqual(@as(usize, 2), try seen.count(a, "▸ Thought (~6 tokens)"));
    try tui_pty.expectQuiet(a, 400);
    try tui_pty.finish(a, io);
}

test "tui: a held chord ends when its key is let go, and unclaimed keys still work" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const here = try std.process.currentPathAlloc(io, a);
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ here, try @import("ext.zig").echoDir(a, io) });
    var tui_pty = try PtyTui.spawnExt(a, io, "http://127.0.0.1:1", 24, 100, dir);
    defer tui_pty.abort(io);

    // ctrl let go before v: the release names alt alone.
    try tui_pty.send("\x1b[118;7u");
    tui_pty.settle(a, 10);
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, "said while held") == null);
    try tui_pty.send("\x1b[118;3:3u");
    try tui_pty.expect(a, "said while held", 100);
    // A lost release: the next press ends the hold, and its own release
    // is then nobody's. The words join the line as words.
    try tui_pty.send("\x1b[118;7u");
    tui_pty.settle(a, 10);
    try tui_pty.send("\x1b[118;7u\x1b[118;7:3u");
    try tui_pty.expect(a, "said while held said while held", 100);
    // Without the protocol: ESC and the control byte, twice.
    try tui_pty.send("\x1b\x16");
    tui_pty.settle(a, 10);
    try tui_pty.send("\x1b\x16");
    try tui_pty.expect(a, "said while held said while held said while held", 100);
    tui_pty.settle(a, 10);

    // ctrl+c comes only as CSI u under the protocol: it clears the line.
    const from = tui_pty.out.items.len;
    try tui_pty.send("\x1b[99;5u\x1b[99;5:3u");
    tui_pty.settle(a, 10);
    try tui_pty.send("ok");
    const seen = try tui_pty.screen(a, from, "ok", 100);
    try testing.expectEqual(@as(usize, 0), try seen.count(a, "held"));
    try tui_pty.send("\x1b[99;5u");
    tui_pty.settle(a, 10);
    try tui_pty.finish(a, io);
    // The mode is taken back even though this terminal never answered.
    try testing.expect(std.mem.indexOf(u8, tui_pty.out.items, term.ansi.keys_pop) != null);
}

test "run --json: a line per call, then the final message alone; ZIGHARNESS_DB keeps the session apart" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    defer mock.server.deinit(io);
    mock.reply = .scripted;
    mock.script = &.{.{ .body = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Let me look.\"}}]}\n\n" ++ MockLlm.sse }};
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = procMap(a);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("ZIGHARNESS_BASE_URL", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZIGHARNESS_API_KEY", "k");
    try env.put("ZIGHARNESS_DB", try std.fmt.allocPrint(a, "{s}/agent.db", .{home}));
    const r = try std.process.run(a, io, .{ .argv = &.{ try harnessBin(a), "run", "--json", "hi" }, .cwd = .{ .path = home }, .environ_map = &env });
    try testing.expect(r.term.success());
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    try testing.expectEqualStrings("{\"type\":\"tool\",\"name\":\"bash\",\"what\":\"sleep 0.15\"}", lines.next().?);
    try testing.expectEqualStrings("{\"type\":\"done\",\"text\":\"the end\",\"error\":null,\"tool_calls\":1,\"prompt_tokens\":10,\"completion_tokens\":5}", lines.next().?);
    try testing.expectEqualStrings("", lines.rest());
    try tmp.dir.access(io, "agent.db", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, ".zigharness/harness.db", .{}));

    // A failure is the last line too, and the exit code.
    try env.put("ZIGHARNESS_BASE_URL", "http://127.0.0.1:1");
    const bad = try std.process.run(a, io, .{ .argv = &.{ try harnessBin(a), "run", "--json", "hi" }, .cwd = .{ .path = home }, .environ_map = &env });
    try testing.expect(!bad.term.success());
    try testing.expect(std.mem.startsWith(u8, bad.stdout, "{\"type\":\"done\",\"text\":\"\",\"error\":\""));
}

test "tui: piped in, a line waits for the !command before it" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var env = procMap(a);
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{home.sub_path}));
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("ZIGHARNESS_BASE_URL", "http://127.0.0.1:1");
    try env.put("ZIGHARNESS_API_KEY", "k");
    // Seen live: the second was refused because the first still ran, and the
    // end of the input stopped that one before it had printed anything.
    const r = try std.process.run(a, io, .{ .argv = &.{ "/bin/sh", "-c", "printf '!sleep 0.3; echo one\\n!sleep 0.3; echo two\\n' | \"$0\" tui", try harnessBin(a) }, .environ_map = &env });
    try testing.expect(r.term.success());
    try testing.expect(std.mem.endsWith(u8, r.stdout, "\n\n❯ !sleep 0.3; echo one\none\n\n❯ !sleep 0.3; echo two\ntwo\n"));
    // Nothing is drawn where there is no terminal.
    try testing.expect(std.mem.indexOfScalar(u8, r.stdout, 0x1b) == null);
}

test "tui: a failed render waits for the agent thread before returning" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var tdb = try TestDb.init();
    defer tdb.deinit();
    var st = try store_mod.Store.open(testing.allocator, tdb.path);
    defer st.close();

    var mock = try MockLlm.start(io);
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }

    const in_pipe = try std.Io.Threaded.pipe2(.{});
    const out_pipe = try std.Io.Threaded.pipe2(.{});

    const saved_in = std.c.dup(0);
    const saved_out = std.c.dup(1);
    if (saved_in < 0 or saved_out < 0) return error.DupFailed;
    defer {
        _ = std.c.dup2(saved_in, 0);
        _ = std.c.dup2(saved_out, 1);
        _ = std.c.close(saved_in);
        _ = std.c.close(saved_out);
    }

    // Pipe mode: one prompt queued, then EOF as a safe way out.
    if (!writeAllFd(in_pipe[1], "hi\n")) return error.PipeWriteFailed;
    _ = std.c.close(in_pipe[1]);
    _ = std.c.dup2(in_pipe[0], 0);
    _ = std.c.close(in_pipe[0]);
    _ = std.c.dup2(out_pipe[1], 1);
    _ = std.c.close(out_pipe[1]);

    var closer = PipeCloser{ .fd = out_pipe[0] };
    const closer_thread = try std.Thread.spawn(.{}, PipeCloser.run, .{&closer});
    defer closer_thread.join();

    var env = procMap(a);
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{home.sub_path}));

    var ui_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer ui_arena.deinit();

    const result = tui.run(.{
        .session_alloc = a,
        .ui_alloc = ui_arena.allocator(),
        .io = io,
        .cfg = .{},
        .choice = .{ .label = "m", .model = "m", .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port}), .api_key = "k" },
        .store = &st,
        .environ = &env,
    });

    // The terminal went away mid-turn: an error, never a clean exit.
    if (result) |_| return error.TestExpectedError else |_| {}

    // The interrupted round-trip is on disk: run() came back only after
    // the agent thread stopped.
    const list = try st.listSessions(a);
    try testing.expect(list.len >= 1);
    const loaded = (try st.loadTranscript(a, list[0].serial)).?;
    try testing.expect(loaded.messages.len >= 3);

    // And nothing came back for a second round: the UI's death also
    // ended the turn. A stranded thread would call the model again.
    (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(700), .clock = .boot } }).sleep(io) catch {};
    try testing.expectEqual(@as(usize, 1), mock.requests.load(.acquire));
}

test "Shared.ownStatus copies stack-backed status slices; the queued event keeps its bytes" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    // The ownership contract behind the cycle-34 NUL-garbage report:
    // llm.zig emits status messages formatted into STACK buffers whose
    // frames return immediately (the HTTP-error snippet inside
    // streamOnce, the retry message once the call unwinds). The queue
    // holds events until the UI thread drains it, and the TUI keeps the
    // slice in `self.status` for the REST of the turn — rewriting it on
    // every spinner tick. So the ONLY safe point to copy is at queue
    // time, while the agent thread still owns the bytes. This pins the
    // contract: the queued event must NOT alias the emitter's buffer,
    // and both queue paths must do the copy.
    var shared = tui.Shared{ .alloc = a };
    var stack_buf: [64]u8 = @splat(@as(u8, 0));
    const msg = "HTTP 503: backend down";
    @memcpy(stack_buf[0..msg.len], msg);

    // Via emit (the agent path): mutate the source frame to the state a
    // returned call leaves it in — the queued event must be untouched.
    tui.Shared.emit(@ptrCast(&shared), .{ .status = stack_buf[0..msg.len] }) catch unreachable;
    @memset(&stack_buf, 0xEE);
    try testing.expectEqualStrings(msg, shared.queue.items[0].status);
    try testing.expect(shared.queue.items[0].status.ptr != @as([]const u8, stack_buf[0..msg.len]).ptr);

    // Via push (the shell-job path): same contract.
    @memset(&stack_buf, 0);
    @memcpy(stack_buf[0..msg.len], msg);
    shared.push(.{ .status = "retry 2/8 after HttpStatus" });
    @memset(&stack_buf, 0xEE);
    try testing.expectEqualStrings("retry 2/8 after HttpStatus", shared.queue.items[1].status);

    // A literal (no copy needed for correctness) still round-trips.
    try testing.expectEqualStrings("thinking…", (agent.Event{ .status = "thinking…" }).status);
}

// fresh
// v1
// v2
// v3
// v4
// v5
// v6
// diag

test "tui: /model offers what there is and switches; --default keeps it; editing keys work while a turn runs" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var mock = try MockLlm.start(io);
    mock.reply = .scripted;
    mock.script = &.{.{ .body = try MockLlm.toolCall(a, "bash", .{ .command = "sleep 1.5; echo slept" }) }};
    defer mock.server.deinit(io);
    const server_thread = try std.Thread.spawn(.{}, MockLlm.serve, .{ &mock, io });
    defer {
        mock.shutdown(io);
        server_thread.join();
    }
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{mock.port});
    var tui_pty = try PtyTui.spawnWith(a, io, url, 24, 80, null, try std.fmt.allocPrint(a, "here:\n  api_base: {s}\n  models: [alpha, beta: 64000]\n", .{url}));
    defer tui_pty.abort(io);

    // The name is found by any part of it; enter switches at once.
    try tui_pty.send("/model ");
    _ = try tui_pty.expectPos(a, 0, "here/alpha", 40);
    var from = tui_pty.out.items.len;
    try tui_pty.send("bet");
    _ = try tui_pty.expectPos(a, from, "● here/beta", 40);
    try tui_pty.send("\r");
    _ = try tui_pty.expectPos(a, from, "model here/beta\r\n", 40);
    from = tui_pty.out.items.len;
    try tui_pty.send("/model here/beta nonsense\r");
    _ = try tui_pty.expectPos(a, from, "usage: /model", 40);
    from = tui_pty.out.items.len;
    try tui_pty.send("/model --default\r");
    _ = try tui_pty.expectPos(a, from, "also for new sessions", 40);
    const kept = try tui_pty.home.dir.readFileAlloc(io, ".zigharness/model", a, .limited(100));
    try testing.expectEqualStrings("here/beta\n", kept);

    // Type-ahead is edited like any other line: start, "X", end, a word off.
    from = tui_pty.out.items.len;
    try tui_pty.send("go\r");
    _ = try tui_pty.expectPos(a, from, "Running bash", 60);
    from = tui_pty.out.items.len;
    try tui_pty.send("one two\x01X\x05 three\x17end");
    _ = try tui_pty.expectPos(a, from, "❯ Xone two end", 40);
    // And the model can be changed for the turn after this one.
    try tui_pty.send("\x15/model m\r");
    _ = try tui_pty.expectPos(a, from, "from the next turn on", 40);
    _ = try tui_pty.expectPos(a, from, "the end", 100);
    {
        mock.body_mutex.lock();
        defer mock.body_mutex.unlock();
        try testing.expect(std.mem.indexOf(u8, mock.last_body.items, "\"model\":\"beta\"") != null);
    }
    from = tui_pty.out.items.len;
    try tui_pty.send("again\r");
    _ = try tui_pty.expectPos(a, from, "the end", 100);
    {
        mock.body_mutex.lock();
        defer mock.body_mutex.unlock();
        try testing.expect(std.mem.indexOf(u8, mock.last_body.items, "\"model\":\"m\"") != null);
    }
    try tui_pty.finish(a, io);
}
