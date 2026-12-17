//! Test root. Pulls in every module so its `test` blocks are compiled.
test {
    _ = @import("model.zig");
    _ = @import("llm.zig");
    _ = @import("providers.zig");
    _ = @import("skills.zig");
    _ = @import("tools.zig");
    _ = @import("store.zig");
    _ = @import("agent.zig");
    _ = @import("term.zig");
    _ = @import("tui.zig");
    _ = @import("env.zig");
    _ = @import("mcp.zig");
    _ = @import("ext.zig");
    _ = @import("markdown.zig");
    _ = @import("card.zig");
    _ = @import("main.zig");
    _ = @import("harness_test.zig");
}
