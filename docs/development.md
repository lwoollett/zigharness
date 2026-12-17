# Development

## Layout

```
src/main.zig      CLI entry: tui / run / resume / improve / list / show; no args = tui
src/tui.zig       inline UI: worker thread, event rendering, slash commands
src/card.zig      a tool call as the terminal shows it, with what came of it
src/markdown.zig  markdown → ANSI, line at a time (TUI and tty one-shots)
src/term.zig      terminal primitives: raw mode, key decoder, line editor, rows redrawn in place
src/agent.zig     the loop, UI-agnostic: events in, persistence out
src/skills.zig    skills: where they are, what the model is told of them
src/providers.zig  providers.yaml, and which model a name means
src/llm.zig       SSE chat-completions client (std.http, TLS), stream assembly
src/tools.zig     the tools (built-ins, schemas)
src/mcp.zig       stdio MCP servers
src/ext.zig       extensions: manifests, the subprocess host, catalog, chords, hooks
src/model.zig     zom classes: Session owns a Seq of Turn
src/store.zig     persistence; transcript rebuild
src/harness_test.zig
```

`zig build test` runs the suite (it builds `zig-out/bin/zigharness` and
the MCP echo server first; the pty and MCP tests fail, never skip, when
those are missing). `zig build test-direct` runs the same test binary as
a plain child, so its own `All N tests passed.` line and exit code are
the gate, with no build-runner summary in between. Each test pins
something that broke live: the `tool_calls` replay must be an array (not the whole message
object), `tx.get` strings must be copied out of the transaction arena,
API error bodies must classify as `HttpStatus` not `BadJson`, fragmented
tool-call deltas must reassemble by index.

## Self-improvement

`zigharness improve` runs an improvement cycle on the harness's own
source tree: a normal agent session whose working directory is this
repo and whose first message is a cycle protocol hardcoded in the
binary — read CYCLE-NOTES.md and `git log`, pick ONE small improvement,
implement it, gate on `zig build test`, commit, then append and commit
a dated CYCLE-NOTES.md entry (What / Learned / Tests / Next-cycle
candidates). A cycle that finds nothing safe appends a no-op entry
instead of forcing a change. Completed cycles push their commits to
`origin main` automatically (the push is part of the cycle protocol).

The repo is resolved without any compiled-in path: `ZIGHARNESS_SELF_REPO`
if set (it must point at a checkout), else a walk up from the binary —
`zig-out/bin` and `.zig-cache` both sit inside the repo — else a walk
up from the process cwd. A binary copied out of its checkout says so
instead of guessing. An optional argument is an operator hint that
rides at the end of the protocol — steering, not an order:

```sh
./zig-out/bin/zigharness improve "write the missing AGENTS.md"
```

Cycles are ordinary sessions: `list`, `show` and `resume` work on them.
History: cycles 1–12 were run externally by zom's 5-hourly improvement
cycle (their entries live in `../zom/CYCLE-NOTES.md`); from cycle 13
the log lives in this repo's CYCLE-NOTES.md, and the harness runs its
own cycles. Note that a cycle inherits the launching environment — a
cron-driven `improve` needs `zig` on its PATH.
