# NOTES — working state

The one-file answer to "where are we". Cycle history lives in
`CYCLE-NOTES.md`; the user/model feedback that drove the work is in
`FEEDBACK.md`. This file is the cross-cycle state: what is done, what is
installed, what is open, and the traps that cost time. Uncommitted
scratch belongs in `.zig-cache/`, not here.

Last updated: 2026-12-14, after cycle 21 (tree clean at `66f2f84`).

## Installed

- `~/.local/bin/zigharness` — ReleaseFast built from `6a58ee5`'s source
  (cycle 20; the installer fix `2af68a8` touched only `install.sh`).
  Verified end to end on the installed copy with a pty + slow SSE stub:
  `/btw` mid-turn → note folded → model answered → `/stop` idle
  harmless; transcript `user / assistant / user(note) / assistant`.
  Note: `zig-out/bin/zigharness` is whatever the last `zig build` made
  (test runs leave it debug), so its hash will differ from the installed
  copy — compare with `git diff --stat <commit> HEAD -- src/`, not sha.
- `~/.zigharness/.env` is the real one (14:16 mtime); `install.sh` never
  touches an existing `.env`.
- Reinstall with `./install.sh` (builds ReleaseFast, installs by
  rename — see trap 1).

## State of the feedback round (FEEDBACK.md)

| § | Status |
|---|---|
| 1 turn limit | done — `max_turns` 60; `MaxTurns` message names the number and "reply continue"; README documents it |
| 2 input while busy | done — `❯` stays visible while busy, type-ahead editable; `/stop`; `/btw` steers (persist-first, continue) |
| 3 edit refusals | done for zigharness's `edit` (parse errors carry byte + hint). The *harness this agent runs under* still refuses valid edits — see Open (b) |
| 4 errors name the fix | done — `explain()` |
| 5 read past 64 KB | cap raised to 16 MiB. The real fix (byte-offset start) is still new surface — Open (d) |

## Open

(a) **`install.sh` should run the installed binary once** (`list
    >/dev/null`). It prints a path and exits 0 even when macOS will
    refuse to exec the result; the user found out in their terminal.

(b) **Resolved in cycle 24 — not a harness defect.** The refusals
    were a missing `path` key in the model's payload. Proven by reading
    the raw `arguments` from the live store (`show <serial>`), not
    inferred: 56/56 argument strings parsed; the one failure lacked
    `path`. "Parallel edit blocks" (cycle 22 Learned 6) was a red
    herring — 8/8 parallel edits succeeded. The zigharness-side error
    now names the field (`required field(s) absent: path`), so the
    model's slip is a one-retry fix. See cycle 24.

(c) **`/btw` during a tool-calling round** has unit coverage at the
    seam but no pty smoke — the stub never emits tool calls. A stub that
    returns one `bash` call closes it.

(d) **`read` byte-offset start** (FEEDBACK §5). 64 KB output cap against
    a 16 MiB read cap means a 10 MiB file pages 64 KB at a time. New
    surface; needs an explicit candidate before building.

(e) **`workDir`'s silent cwd fallback** (cycle 19 (a)): a deleted or
    unmounted session directory makes `bash` run in the wrong place
    without a word.

(f) Smaller: fold "note folded" into the `❯ … (queued)` line; a
    `--btw`/stdin path for `improve`; dead code in llm.zig
    (`zomDebugClock`, `mapBodyError`); `install.sh` + README clone over
    ssh (https works for everyone).

## Traps (each cost real time — check before diagnosing)

1. **macOS kills a re-installed binary on exec** (`SIGKILL — Code
   Signature Invalid`, exit 137, no output) when `cp` overwrites an
   existing binary in place: the kernel's signature cache is keyed to
   the inode. Same SHA-256 as a working build; `codesign -v` passes.
   Fix = rename over, never truncate. Diagnostic:
   `~/Library/Logs/DiagnosticReports/*.ips`. In `install.sh` now.

2. **`strings` is not a probe on these binaries.** It found *zero*
   known strings in a working 2.7 MB Mach-O. Never use it to prove a
   build contains a change — run the binary and look for the behavior.

3. **`HOME=$(mktemp -d)` on the same line as `~`** — the tilde expands
   into the temp dir and the binary "does not exist". Use absolute
   paths for the binary under test.

4. **A probe-to-file is the only way to see anything** in the unit
   setup, and: the probe file must live under `src/`; `src/tests.zig`
   must reference it *inside* its `test { }` block (`_ = @import(...)`
   at file scope silently compiles nothing); restore `tests.zig` and
   delete the probe before committing.

5. **Python-heredoc edits of Zig source**: a Zig multiline literal `\\`
   must be written raw (`r'''…'''`) or the match fails in `count()`.
   Make the script all-or-nothing (`assert s.count(old) == n` before
   any `write_text`) so a bad anchor can't half-apply.

6. **std.json**: `default_max_value_len` (4 MiB) applies to the
   `Reader` scanner path only; `initCompleteInput` parses a 5 MiB
   string, so a 16 MiB `write` is coherent with a 16 MiB `read`.
   `Diagnostics` + `enableDiagnostics` is the whole "where did it
   break" API.

7. **Zig 0.17**: `ArrayList` has no allocator; `toOwnedSlice(alloc)`.
   `createDir` takes `File.Permissions`. `Dir.readFile` opens
   directories on POSIX (`IsDir` arrives at read time on macOS, at open
   on Windows). A generic `pub fn X(comptime T) type` — not `pub const`.

8. **Gate hygiene**: `zig build test` exits 0 even when a test fails if
   the failure line is grepped away — always print the exit code of the
   *test* step (`${PIPESTATUS[0]}`), and `--summary all` for the count.

9. **A live tool refusal: read the stored bytes before blaming the
   tool.** `show <serial>` prints each call's raw `arguments` string
   exactly as the harness received it. Re-parse those with a real JSON
   parser (Python, not `grep` with guessed backslash counts — that
   mislabelled every call in cycle 24) and count which ones lack a
   required key. A scratch `zig` probe against a hand-copied payload
   can fail for the *probe's* reasons and mislead.

## Smoke kit (reusable)

- Slow SSE stub: `.zig-cache/slow_stub.py` (3 s hold, two text chunks,
  `data: [DONE]`). Bind `127.0.0.1:18777`; point
  `ZIGHARNESS_BASE_URL=http://127.0.0.1:18777/v1`.
- pty driver: `expect` scripts `.zig-cache/pty_*.exp` (`spawn -noecho
  env HOME=<tmp> … <binary> tui`; `send`/`expect -re`; grep the
  `[SMOKE]`/`[INSTALLED]` lines).
- Dead-endpoint smoke (no stub): `ZIGHARNESS_BASE_URL=http://127.0.0.1:9`
  fails fast with `ConnectionRefused`.
- Verify a stored transcript: `HOME=<tmp> zigharness show 2`.
