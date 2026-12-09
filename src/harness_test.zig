//! Tests for the harness modules. Each case pins a bug that happened
//! live at least once.
const std = @import("std");
const testing = std.testing;
const model = @import("model.zig");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const store_mod = @import("store.zig");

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
    const body = try llm.buildRequestBody(a, .{ .model = "m" }, &transcript, &defs);

    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    try testing.expectEqualStrings("m", v.object.get("model").?.string);
    const msgs = v.object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 3), msgs.len);
    try testing.expectEqualStrings("hi \"quoted\" \\ end", msgs[0].object.get("content").?.string);
    try testing.expect(msgs[1].object.get("tool_calls") != null);
    try testing.expectEqualStrings("c1", msgs[2].object.get("tool_call_id").?.string);
    try testing.expectEqual(@as(usize, 1), v.object.get("tools").?.array.items.len);
}

test "buildRequestBody: no tools means no tools key" {
    var arena = testArena();
    defer arena.deinit();
    const body = try llm.buildRequestBody(arena.allocator(), .{}, &.{.{ .role = .user, .content = "x" }}, &.{});
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{});
    try testing.expect(v.object.get("tools") == null);
}

test "parseResponse: plain content reply" {
    var arena = testArena();
    defer arena.deinit();
    const r = try llm.parseResponse(arena.allocator(), "{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"pong\"},\"finish_reason\":\"stop\"}]}");
    try testing.expectEqualStrings("pong", r.content);
    try testing.expectEqual(@as(usize, 0), r.tool_calls.len);
    try testing.expectEqualStrings("stop", r.finish_reason);
    try testing.expectEqualStrings("[]", r.tool_calls_json);
}

test "parseResponse: tool_calls reply yields typed calls and an ARRAY for replay" {
    var arena = testArena();
    defer arena.deinit();
    // Includes vendor extras (reasoning_content) that must be ignored.
    const body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":null,\"reasoning_content\":\"...\",\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}";
    const r = try llm.parseResponse(arena.allocator(), body);
    try testing.expectEqual(@as(usize, 1), r.tool_calls.len);
    try testing.expectEqualStrings("call_1", r.tool_calls[0].id);
    try testing.expectEqualStrings("bash", r.tool_calls[0].name);
    try testing.expectEqualStrings("{\"command\":\"ls\"}", r.tool_calls[0].arguments_json);
    // The replay blob must be the array itself. A whole message object
    // here was the live 400: "invalid type: map, expected a sequence".
    try testing.expect(r.tool_calls_json[0] == '[');
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), r.tool_calls_json, .{});
    try testing.expectEqual(@as(usize, 1), v.array.items.len);
}

test "parseResponse: API error body and empty choices are distinct errors" {
    var arena = testArena();
    defer arena.deinit();
    try testing.expectError(error.HttpStatus, llm.parseResponse(arena.allocator(), "{\"error\":{\"message\":\"overloaded\",\"type\":\"Overloaded\",\"code\":503}}"));
    try testing.expectError(error.BadJson, llm.parseResponse(arena.allocator(), "{\"choices\":[]}"));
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
