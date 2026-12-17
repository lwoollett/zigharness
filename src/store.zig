//! Session persistence over zom. One SQLite file at
//! ~/.zigharness/harness.db; sessions are `Session` objects owning a
//! Seq of `Turn` objects. The transcript for the LLM is rebuilt by
//! concatenating every turn's stored messages in order.
const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

pub const Store = struct {
    db: *zom.Database,
    session: zom.Session,

    pub fn open(alloc: std.mem.Allocator, path: [:0]const u8) !Store {
        const db = try zom.Database.open(alloc, path, .{ .event_log = .off });
        errdefer db.close();
        try model.registerAll(db);
        return .{ .db = db, .session = db.session() };
    }

    pub fn close(self: *Store) void {
        self.db.close();
    }

    pub fn createSession(self: *Store, cwd: []const u8, model_name: []const u8, now_ms: i64) !u64 {
        var tx = try self.session.begin(.read_write);
        defer tx.deinit();
        const turns = try tx.createSeq(model.Turn);
        const s = try tx.create(model.Session, .{
            .cwd = cwd,
            .model = model_name,
            .created_ms = now_ms,
            .turns = turns,
        });
        try tx.setRoot(try rootName(tx.arena(), s.oid.serial), s);
        try tx.setRoot("last", s);
        const result = try tx.commit();
        switch (result) {
            .committed => {},
            .conflict => |c| {
                std.debug.print("commit conflict: {s}\n", .{@tagName(c.kind)});
                return error.CommitConflict;
            },
        }
        return s.oid.serial;
    }

    pub const SessionInfo = struct {
        serial: u64,
        cwd: []const u8,
        model: []const u8,
        created_ms: i64,
        turn_count: usize,
        /// How its first prompt begins.
        title: []const u8,
    };

    /// List all sessions newest-first. Strings are duped from `alloc`.
    pub fn listSessions(self: *Store, alloc: std.mem.Allocator) ![]SessionInfo {
        var tx = try self.session.begin(.read_only);
        defer tx.deinit();
        var out = std.ArrayList(SessionInfo).empty;
        errdefer out.deinit(alloc);
        var it = try tx.allInstances(model.Session);
        while (it.next()) |e| {
            const s = e.member;
            const turns = (try tx.get(s, .turns)).?;
            const n = try tx.seqCount(turns);
            var title: []const u8 = "";
            var first = try tx.seqIter(turns);
            if (first.next()) |t| title = try openingWords(alloc, try tx.get(t.member, .messages_json));
            try out.append(alloc, .{
                .serial = s.oid.serial,
                .title = title,
                .cwd = try alloc.dupe(u8, try tx.get(s, .cwd)),
                .model = try alloc.dupe(u8, try tx.get(s, .model)),
                .created_ms = try tx.get(s, .created_ms),
                .turn_count = n,
            });
        }
        // Serials ascend with creation; newest first.
        std.mem.reverse(SessionInfo, out.items);
        return out.toOwnedSlice(alloc);
    }

    /// Append one turn to a session. Caller owns nothing: strings are
    /// copied into the tx.
    pub fn appendTurn(self: *Store, session_serial: u64, messages_json: []const u8, finished_ms: i64) !i64 {
        var tx = try self.session.begin(.read_write);
        defer tx.deinit();
        const s = (try tx.getRoot(model.Session, try rootName(tx.arena(), session_serial))) orelse return error.NoSession;
        const turns = (try tx.get(s, .turns)) orelse return error.NoSession;
        const n = try tx.seqCount(turns);
        const t = try tx.create(model.Turn, .{
            .index = @as(i64, @intCast(n)) + 1,
            .messages_json = messages_json,
            .finished_ms = finished_ms,
        });
        try tx.seqAppend(turns, t);
        const result = try tx.commit();
        switch (result) {
            .committed => {},
            .conflict => return error.CommitConflict,
        }
        return @intCast(n + 1);
    }

    /// Load the session and rebuild its transcript. Strings live in
    /// `alloc`. Returns null when the serial is unknown.
    pub fn loadTranscript(self: *Store, alloc: std.mem.Allocator, session_serial: u64) !?Loaded {
        var tx = try self.session.begin(.read_only);
        defer tx.deinit();
        const s = (try tx.getRoot(model.Session, try rootName(alloc, session_serial))) orelse return null;
        // Touch a property to validate existence.
        const cwdStored = try tx.get(s, .cwd);
        const model_name = try alloc.dupe(u8, try tx.get(s, .model));
        const cwd = try alloc.dupe(u8, cwdStored);

        var msgs = std.ArrayList(model.Message).empty;
        errdefer msgs.deinit(alloc);
        const turns = (try tx.get(s, .turns)).?;
        var it = try tx.seqIter(turns);
        while (it.next()) |e| {
            // tx.get strings live in the tx arena; dupe before it dies.
            const mj = try alloc.dupe(u8, try tx.get(e.member, .messages_json));
            try parseMessages(alloc, mj, &msgs);
        }
        return .{
            .serial = session_serial,
            .cwd = cwd,
            .model = model_name,
            .messages = try msgs.toOwnedSlice(alloc),
        };
    }

    pub const Loaded = struct {
        serial: u64,
        cwd: []const u8,
        model: []const u8,
        messages: []model.Message,
    };

    /// Change a session's model mid-flight (`/model <name>`). Applies to
    /// the next turn and survives resume. A no-op when the stored name
    /// already matches; error.NoSession for an unknown serial.
    pub fn setSessionModel(self: *Store, session_serial: u64, model_name: []const u8) !void {
        var tx = try self.session.begin(.read_write);
        defer tx.deinit();
        const s = (try tx.getRoot(model.Session, try rootName(tx.arena(), session_serial))) orelse return error.NoSession;
        if (std.mem.eql(u8, try tx.get(s, .model), model_name)) return;
        try tx.set(s, .model, model_name);
        const result = try tx.commit();
        switch (result) {
            .committed => {},
            .conflict => return error.CommitConflict,
        }
    }

    /// Serial of the most recent session, if any.
    pub fn lastSession(self: *Store) !?u64 {
        var tx = try self.session.begin(.read_only);
        defer tx.deinit();
        const r = try tx.getRoot(model.Session, "last");
        return if (r) |s| s.oid.serial else null;
    }
};

/// Root name under which each session is registered so a serial can be
/// turned back into a typed Ref (the db id is private to zom; getRoot
/// builds the Ref for us).
fn rootName(alloc: std.mem.Allocator, serial: u64) ![]u8 {
    return std.fmt.allocPrint(alloc, "session.{d}", .{serial});
}

/// The start of the prompt in a stored turn, without parsing what follows:
/// that can be a megabyte of tool output, and this is for every session.
fn openingWords(alloc: std.mem.Allocator, json: []const u8) ![]const u8 {
    const lead = "[{\"role\":\"user\",\"content\":\"";
    if (!std.mem.startsWith(u8, json, lead)) return "";
    var i = lead.len;
    while (i < json.len and json[i] != '"' and i < lead.len + 400) i += if (json[i] == '\\' and i + 1 < json.len) (if (json[i + 1] == 'u') 6 else 2) else 1;
    i = @min(i, json.len);
    while (i > lead.len and i < json.len and json[i] & 0xC0 == 0x80) i -= 1;
    const quoted = try std.mem.concat(alloc, u8, &.{ json[lead.len - 1 .. i], "\"" });
    return std.json.parseFromSliceLeaky([]const u8, alloc, quoted, .{}) catch "";
}

/// Parse a stored turn's JSON array into Messages (strings duped into alloc).
fn parseMessages(alloc: std.mem.Allocator, json: []const u8, out: *std.ArrayList(model.Message)) !void {
    const Parsed = struct {
        role: []const u8,
        content: []const u8 = "",
        tool_calls: ?std.json.Value = null,
        tool_call_id: ?[]const u8 = null,
        name: ?[]const u8 = null,
    };
    const arr = try std.json.parseFromSliceLeaky([]Parsed, alloc, json, .{ .ignore_unknown_fields = true });
    for (arr) |p| {
        var m = model.Message{
            .role = std.meta.stringToEnum(model.Role, p.role) orelse .user,
            .content = p.content,
            .tool_call_id = p.tool_call_id,
            .tool_name = p.name,
        };
        if (p.tool_calls) |tc| {
            var aw: std.Io.Writer.Allocating = .init(alloc);
            try std.json.Stringify.value(tc, .{}, &aw.writer);
            m.tool_calls_json = try aw.toOwnedSlice();
        }
        try out.append(alloc, m);
    }
}
