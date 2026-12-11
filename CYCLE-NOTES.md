# zigharness cycle notes — cross-repo coordination log

zigharness has no CYCLE-NOTES.md of its own; per the cycle-11 precedent its
gates and decisions are recorded here in the zom repo (the harness dep is
`../zom`, and the 5-hourly improvement cycle reads this file first).

## 2026-12-11 (cycle 12) — zigharness cross-compile gates proven (4 targets)

**What**: The follow-up flagged by cycle 11: `zig build test -Dtarget=<t>`
compile checks for the harness (zig 0.17.1, main at 469438b, tree clean).
Zero compile errors on every leg — the only failures are the expected
"unable to spawn foreign binary" / "host system unable to execute" lines
(foreign binaries can't run on the pi; compile-before-spawn = compile PASSED):

- x86_64-linux-gnu: compile clean
- aarch64-macos: compile clean
- x86_64-macos: compile clean
- aarch64-linux-gnu: FULL RUN green (exit 0) — native target re-proof

The `run exe mcp-echo-server` step fails on foreign targets only because it
RUNS the built binary; no diagnostics in it.

**Learned**: (1) On foreign targets the build summary shows `7/10 steps
succeeded` with both failures being run steps — read the error lines, not
the summary, to judge a cross-compile leg. (2) Foreground timeouts above
600s promote to a tracked background process — one combined x86_64-macos +
aarch64-linux command hit that; the results were still recoverable via
process poll. (3) The aarch64-linux full run printed a benign `llm: api
error BadRequest` test-noise line yet exited 0 — exit code governs, as with
zom's fault-injection `failed command:` noise.

**Gates**: all four legs above on a fresh compile (the foreign legs cannot
replay a cached green — they always re-link for the new target). No code
changes to the harness; this cycle is gates + this notes file only.
Feature list remains complete per Luke's minimal direction — nothing added.
