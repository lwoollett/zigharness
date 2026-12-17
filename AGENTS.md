# zigharness

A minimal coding-agent harness in Zig 0.17.1, persisted on the zom runtime.
Keep it small: fix, tighten, or document what exists. Add new surface only
when `CYCLE-NOTES.md` explicitly asks for it; when in doubt, make the
smallest safe change.

## Build and test

```sh
zig build          # build zig-out/bin/zigharness
zig build test     # required gate; do not commit unless it exits 0
zig build test-direct  # same binary, run directly: honest exit code
zig build run -- tui
```

The `zom` dependency is the sibling checkout at `../zom`. Tests are rooted
at `src/tests.zig`, which imports every module; most regression tests live
in `src/harness_test.zig`. The test step also builds and runs the MCP echo
server used by the stdio integration test. No API key or live model call is
needed for the unit suite.

## Working here

- Read a file before editing it. Prefer a focused edit over a rewrite.
- Keep changes inside this repository. Do not commit `.env`, credentials,
  `zig-out/`, or `.zig-cache/`.
- `docs/` documents behavior and configuration, `README.md` only what a new
  user needs; update them when a change makes them stale, and keep the README
  short. `CYCLE-NOTES.md` records improvement-cycle history; check
  its candidates against `git log` before trusting them.
- Preserve the small tool surface and the separation between the UI, agent
  loop, LLM transport, tools, and zom persistence. Add a regression test for
  behavior fixes, especially bugs observed live.
- Run `zig build test` after changes. Do not commit on a red or unrun gate.

## Commits

Use one lowercase, one-line subject in `what: summary` form, for example
`tools: reject ambiguous edits`. Commit only the intended change and leave
the working tree clean. Do not push, create branches, merge, or tag during
an improvement cycle.

Cycle notes are a separate commit: append a dated `## YYYY-MM-DD (cycle N)
— title` entry with **What**, **Learned**, **Tests**, and **Next-cycle
candidates**, then commit it as `cycle-notes: cycle N — one line`. `N` is
one more than the newest entry. If no change is safe, change no source and
commit only a short no-op notes entry.
