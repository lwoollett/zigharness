# zigharness improvement cycles — coordination notes

The harness improves itself: `zigharness improve` (run from this repo, or
anywhere the binary can walk up to it) boots a self-directed session
that reads this file first, lands ONE small improvement, gates on
`zig build test`, commits, and appends the next dated entry below.
Cycles 1–12 were run externally by the zom 5-hourly improvement cycle;
their entries live in `../zom/CYCLE-NOTES.md` (the zigharness sections).
Everything from cycle 13 on is recorded here.

## 2026-12-13 (cycle 13) — `improve`: the harness runs its own cycles

**What**: The self-improvement loop lands as a new subcommand.
`zigharness improve [hint]` is the existing `run` path with two things
swapped: the session's working directory is the harness's own source
tree, and the first message is a cycle protocol hardcoded in the binary
(read CYCLE-NOTES.md and `git log`, pick one small improvement,
implement, gate on `zig build test`, commit, append the dated entry,
commit the notes; a cycle that finds nothing safe appends a no-op entry
instead of forcing a change). The optional argument is an operator hint
appended to the protocol — steering without editing it. `max_turns` is
60 for a cycle (a chat turn's 25 is too tight); every round-trip is
persisted, so an over-long cycle is resumable, not lost. The repo is
resolved at runtime with no compiled-in path: `ZIGHARNESS_SELF_REPO`
(if set, it must point at a checkout), else a walk up from the
executable (`zig-out/bin` and `.zig-cache` both sit inside the repo),
else a walk up from the cwd; a binary that cannot find its checkout
says so and exits.

**Learned**: (1) `@srcDir` does not exist in zig 0.17, and
`@src().file` is module-relative under `zig build` ("main.zig", no
directory) — a compiled-in source root is not reliably obtainable, so
repo resolution is a pure runtime walk (exe path first, cwd second).
(2) The file tools resolve the session cwd against the process cwd and
silently fall back to it when the directory is missing, so `improve`
must pass an ABSOLUTE path or `bash` would run in the wrong place
without anyone noticing. (3) `zig build test` hides passing-test
output; to probe what the build system passes at compile time, have a
test write the value to a file (a debug print in a passing test is
invisible). (4) The first live improve attempt was blocked not by the
new code but by a pre-existing regression: since 089c33f every request
carried the four built-in tools TWICE (runTurn prepends `tool_defs`
and then appended `McpServers.defs`, which also started from
`tool_defs`); NIM answers duplicate tool names with a bare "Invalid
request" 400, which says nothing about duplication. Found by routing
the harness through a one-shot dumping proxy (captured body: 8 tools)
after curl replicas of the "same" request passed — never debug a 400
from a re-typed body; capture the real bytes. Fixed same session:
`defs` now returns only the servers' tools, with a regression test.

**Tests**: `zig build test` exit 0 (40 tests, three new: repo
resolution via the executable walk, the ZIGHARNESS_SELF_REPO override
plus its bogus-path error, and the protocol prompt format with and
without an operator hint). Live smoke: `improve` run from /tmp against
a dead endpoint resolved the repo from the binary path, printed the
full protocol, created a resumable session (2050) and exited 1; a bogus
SELF_REPO and an orphaned binary both exit 1 with their guidance
messages. Cross-compile legs: the cycle-12 gate (compile check for
x86_64-linux-gnu, x86_64-macos, aarch64-macos, aarch64-linux-gnu).

**Next-cycle candidates**: (a) the first live self-run — this entry was
written by the pi session that landed the feature, so `improve` itself
has not yet run a cycle; (b) this repo has no AGENTS.md — write one
(build/test commands, commit style, the minimal direction) so every
session started here, not just improve cycles, picks up the
conventions; (c) Linux remains compile-proven only — no live run on a
Linux host yet.

## 2026-12-13 (cycle 14) — repository agent conventions

**What**: Added the missing root `AGENTS.md`, completing cycle 13's
candidate (b). It records the Zig 0.17.1 build and test commands, the
sibling zom dependency and test layout, the minimal-change direction,
focused editing and regression-test expectations, and the commit and
cycle-notes conventions. No source or runtime behavior changed.

**Learned**: The candidate was still valid: `git log --all -- AGENTS.md`
showed no earlier file, and the working tree had none. The README already
contained most of the facts, but only a root conventions file is loaded
automatically into ordinary sessions started in this repository. Keeping
the file short and pointing to the README and cycle notes avoids creating
a second detailed manual.

**Tests**: `zig build test` exited 0 after adding the file. `git diff
--check` passed. This was documentation-only, so no new unit test was
needed.

**Next-cycle candidates**: (a) Linux remains compile-proven only; do a
live run on a Linux host when one is available. (b) Audit the README's
"four tools" wording against the current built-in and MCP tool surface,
then make the smallest documentation correction if it is stale. (c) Keep
future cycles focused on small fixes or regressions observed live rather
than adding features without an explicit candidate.

## 2026-12-13 (cycle 15) — README tool-surface audit

**What**: Landed cycle 14's candidate (b). The audit confirmed the
staleness and fixed three spots: the tagline said "Four tools" although
`trim` (089c33f) and MCP (d602e04) came later — now "Four built-in tools
plus `trim` and MCP tools"; the Layout comment for `src/tools.zig`
repeated the same claim; and MCP was entirely undocumented — zero
mentions of it in the README — so the Config table gained a
`ZIGHARNESS_MCP` row (format verified against `env.parseMcpServers`:
`;`-separated `name=command [args...]`, no quoting) and the tool list
gained one MCP line (`<server>__<tool>`, dispatched to the server's
`tools/call`). Five added lines, two changed, docs only.

**Learned**: The candidate was still valid — `grep -i mcp README.md`
matched nothing and "four" matched exactly the two stale lines. The
README's per-tool bullet list already included `trim`, so the tagline
contradicted the body two screens later; a tagline is a claim the rest
of the file must not falsify. When documenting a variable, copy its
grammar from the parser (`parseMcpServers`), not from memory — the
schema lives in the code, and "malformed entries are skipped, not
fatal" was worth not promising in a table cell.

**Tests**: `zig build test` exit 0 (documentation-only change, no new
test needed). `git diff` reviewed before committing; working tree clean
after both commits.

**Next-cycle candidates**: (a) Linux remains compile-proven only; do a
live run on a Linux host when one is available. (b) The Skills section
documents `/skills` and `/skill` but not how skill directories are
discovered (verify against the code first; add a line only if the
behavior is actually user-visible). (c) Keep future cycles focused on
small fixes or regressions observed live rather than adding features
without an explicit candidate.

## 2026-12-13 (cycle 16) — README config table gains ZIGHARNESS_SELF_REPO

**What**: Landed cycle 15's successor work after auditing both of its
candidates and finding them stale. The Config table — the README's
reference for every `ZIGHARNESS_*` variable — listed nine variables and
omitted `ZIGHARNESS_SELF_REPO`, which the code reads and the
Self-improvement section discusses only in prose. Added one row: unset
by default, pins the checkout `improve` runs on (must contain
`build.zig` and `src/main.zig`), else the repo is found by walking up
from the binary, then the cwd — wording verified against
`resolveSelfRepo`/`isRepoRoot`. Docs only; one line added.

**Learned**: (1) Both cycle-15 candidates were checked against reality
first: the Skills section already documents discovery (matching
`agent.listSkills`'s three roots and the project-wins precedence), and
"no live Linux run" had gone stale — this cycle *was* the live Linux
run, so the candidate self-retired. Lists go stale; code does not lie.
(2) The operator hint named "vecstore" with suggestions (top-k, delete,
length limits) matching nothing in this repo or `../zom` — treated as
steering aimed elsewhere and set aside rather than inventing a module.
(3) Drafted the row claiming `.env` files do not honor
`ZIGHARNESS_SELF_REPO`, then checked `env.Overlay.get`: it consults the
files for every key, and the raw `environ_map` lookups elsewhere only
detect explicitness — the draft was wrong and was trimmed before
committing. Copy claims from the code path, not from a plausible guess.

**Tests**: `zig build test` exit 0 (42/42). `git diff --stat` reviewed
before committing; working tree clean after both commits.

**Next-cycle candidates**: (a) `/list` prints serial, turn count and
cwd, but `SessionInfo` already carries `model` — surface it as a column
so a session can be picked by model when resuming. (b) Cycle-13's
candidate (a) still stands: this session itself was improve's first
live self-run on Linux, but a cycle run via the `zigharness improve`
binary end-to-end has not been observed from the outside. (c) Keep
future cycles focused on small fixes or regressions observed live
rather than adding features without an explicit candidate.

## 2026-12-13 (cycle 17) — /list and list show each session's model

**What**: Landed cycle 16's candidate (a). The TUI's `/list` printed
serial, turn count and cwd while the CLI `list` printed serial, turns,
created time and cwd — neither surfaced `SessionInfo.model`, so a
session could not be picked by model when resuming. `SessionInfo`
has carried `model` since it was introduced, so this was presentation
only: one format string per surface, model inserted between turns and
time/cwd (`{d} turns  {model}  {cwd}` in the TUI; a `{model}` column
in the CLI tab-separated row). No store or schema change.

**Learned**: The working tree was dirty at cycle start: `src/main.zig`
already contained exactly the CLI half of the candidate, uncommitted
and unstaged, with no notes entry claiming it — evidently a previous
session stopped mid-cycle. The session protocol says the tree should
be clean on entry, so the first act was to inspect the stray diff,
check it against the code (`listSessions` did supply `model`; the edit
was correct and minimal) and adopt it rather than reverting work that
matched the chosen improvement. Tests pin `SessionInfo` fields but not
either list format, so no test changes were needed; the TUI column has
no unit coverage of its rendered output, which is consistent with how
the other `/list` columns are tested (they are not).

**Tests**: `zig build test` exit 0 (the fixture stderr lines about
api errors are expected test output, not failures). Working tree clean
after the source commit.

**Next-cycle candidates**: (a) A follow-up session resumed onto a
model it no longer has access to still cannot switch models mid-session
— `model_explicit` decides only whether a resume keeps the old model;
if a mid-session `/model` switch is cheap, small and safe, verify
whether it exists before proposing it. (b) Cycle-16 candidate (b)
still stands: a cycle observed end-to-end via the `zigharness improve`
binary from the outside. (c) Keep future cycles focused on small fixes
or regressions observed live rather than adding features without an
explicit candidate.

## 2026-12-14 (cycle 18) — /model <name> switches mid-session

**What**: Landed cycle 17's candidate (a), matching the operator hint:
verified no `/model` switch existed (the command printed the name and
nothing else), then made it accept an argument. `/model` alone still
shows the model; `/model <name>` updates `cfg.model` from the next turn
on (dupe from `ui_alloc` — the agent thread reads the field, so the name
cannot live in the freed input buffer), stores it on the session row via
a new `Store.setSessionModel` (zom `tx.set` on the existing `Session`
object), and refuses while a turn is busy, same guard wording as `/new`
and `/resume`. A same-name switch is a no-op; `/help` and the README's
command list and model-persistence paragraph gained the argument.

**Learned**: (1) zom's `tx.set(ref, .field, value)` re-encodes the whole
object and treats an identical payload as a no-op that does not advance
the edition, so the store's same-name short-circuit is redundant with
the storage layer but keeps the TUI from printing "(unchanged)" after a
useless write. (2) Enter is only reachable when idle (`onKey`'s busy
branch never submits), so the busy guard is unreachable by typing, like
the `/new` one — kept for symmetry with the other session-changing
commands. (3) `zig fmt --check` fails on `src/mcp.zig` and
`src/mcp_echo_server.zig` — pre-existing, verified by stashing my diff
and re-running; my files are formatted and the drift was left untouched.

**Tests**: `zig build test` exit 0 (one new store test: the
switch persists, a same-name set is a no-op, an unknown serial errors
`error.NoSession`). The TUI rendering has no unit coverage, consistent
with the other slash commands. Live smoke in a non-tty session with a
throwaway HOME: `printf '/model other-model\n/model\n' | zigharness tui`
printed `model other-model` then `other-model`, and `list` showed the
session with the switched model.

**Next-cycle candidates**: (a) Cycle-16 candidate (b) still stands: a
cycle observed end-to-end via the `zigharness improve` binary from the
outside. (b) `zig fmt` drift in `src/mcp.zig` / `src/mcp_echo_server.zig`
is pre-existing; format those two files alone in a future cycle if the
gate ever starts caring. (c) Keep future cycles focused on small fixes
or regressions observed live rather than adding features without an
explicit candidate.


## 2026-12-14 (cycle 19) — `read` returns a window of an over-limit file

**What**: `read` used `readFileAlloc(.limited(64 KB))`, and `.limited`
means "over the cap → StreamTooLong with every preceding byte discarded"
(std docs). So any file over 64 KB came back as a bare "File exceeds read
limit." — no content, even with `limit: 5`. The tool now reads one byte
past the cap itself, keeps the head, and ends it with a marker naming the
cap and a working way on (`tail -c +65537 <path>`). Because `offset`
re-reads from byte 0, it can never reach past the cap: the past-the-end
error and the marker both say so instead of hinting at an offset that
would fail. Two adjacent gaps closed in the same loop: a single line over
a quarter of the output budget is cut with `…[line truncated]` (before,
the 64 KB output cap was enforced only *between* lines, so minified JS
blew through it unbounded), and the between-lines cut now names the
offset to continue from. A directory reads as `<path> is a directory.`
rather than a bare `IsDir`. No schema change; no new surface.

**Learned**: (1) The first draft's marker said "use offset 3857" — a hint
that could never work, since offset re-reads from byte 0. A probe test
that wrote `read`'s output to a file (cycle 13's trick) caught it before
the regression test did; the test then pinned the *correct* hint.
(2) The probe itself was invisible at first: `const _p = @import(...)`
at file scope in `src/tests.zig` never compiles the imported file's
`test` blocks — only a `_ = @import(...)` *inside* the `test { }` block
does. 45 tests ran, not 46, and nothing said so. (3) The `edit` tool
refused several multi-line replacements here as "Invalid arguments" —
treated as a tool bug to note, worked around with a Python splice.
(4) Zig 0.17: `createDir` takes `File.Permissions` (`.default_dir`), not
an options struct; `Dir.readFile` deliberately opens directories on
POSIX (`allow_directory = true`), so `error.IsDir` arrives at read time
on macOS but at open on Windows — hence the `statFile` check up front.

**Tests**: `zig build test` exit 0 (44 tests, two new: over-limit head +
marker + exact-at-cap; long-line cut + wide-file pagination where the
hinted offset is parsed and followed + directory message). `zig fmt
--check .` clean. Cross-compile gates (x86_64-linux-gnu, x86_64-macos,
aarch64-linux-gnu) all exit 0. Working tree clean after both commits.

**Next-cycle candidates**: (a) `workDir` (tools.zig) silently falls back
to the process cwd when the session directory is gone — a deleted or
unmounted checkout makes `bash` run in the wrong place without a word;
cycle 13's Learned (2) flagged this and it still stands. (b) Dead code in
llm.zig: `zomDebugClock` has no callers and `mapBodyError` none either.
(c) The `edit` tool's own multi-line `oldText` rejections during this
cycle — reproduce before touching anything; may be the uniqueness check
misfiring on text containing the `**` or `{` of a nearby line.
(d) `install.sh` and the README clone over ssh (`git@github.com:`), which
needs uploaded keys; an https URL works for everyone and the push remote
can still be ssh.

## 2026-12-14 (cycle 20) — feedback round: steering, the turn limit, honest errors

**What**: acted on `FEEDBACK.md` in full, in two commits. (1) `Turn.max_turns`
25 → 60 (the `improve` path already ran at 60; `main.zig` now uses one
number), and the `MaxTurns` failure says `MaxTurns: 60 model calls in one
prompt — session N is resumable; reply "continue"` instead of the bare
word. (2) The TUI keeps the `❯` prompt on screen while busy, under the
status line, so type-ahead is visible and editable (editing keys now
work on the type-ahead buffer; before, backspace was swallowed too).
`/stop` is the esc interrupt under a name. `/btw <note>` is steering: a
`SteerQueue` in `Turn` that the loop drains at three seams — loop top,
between tool calls (pending calls answered `[skipped: the user added a
note before this ran]` so the transcript stays API-valid), and the
final-reply exit — persisting the pending round-trip FIRST, then folding
the note in as a user message, then continuing the same turn. (3) The
shared `Args.parse` (`catch null` → "Invalid arguments") now keeps the
JSON error, its byte offset, the text there, and a hint ("a raw control
character inside a string — escape newlines as \n…"). (4) `explain()`
maps Zig error names to their cause ("FileNotFound — no such file
(relative paths resolve against the session directory)"). (5) `read`'s
cap 64 KB → 16 MiB; `max_edit_bytes` now follows it. README documents
all three limits, the two-row live block, and both commands.

**Learned**: (1) §3's diagnosis in FEEDBACK.md was wrong in an
interesting way: a probe with the real multi-line payload parsed fine.
The rejections were the *model's* payloads (a raw newline in a JSON
string: `SyntaxError` at byte 31). The tool was correct to refuse; its
sin was discarding the one fact — the byte — that would have fixed the
payload in one retry. Meanwhile the harness this agent runs under
refused the same valid edit five times with the identical message, so
the bug is live in some `edit` somewhere; zigharness's own now cannot
do it. (2) A probe-to-file is the only way to see anything in this test
setup — but `src/tests.zig` must reference the probe file *inside* its
`test { }` block, and the file must live under `src/` (an import from
`.zig-cache/` is "outside module path"). (3) The 4 MiB
`default_max_value_len` in std.json applies to the `Reader` path only;
`initCompleteInput` parses a 5 MiB string, so a 16 MiB `write` is
coherent with a 16 MiB `read` (verified before committing to the number).
(4) The smoke test found two real bugs the unit tests could not: Enter
was unhandled in the busy branch (so `/btw` could never fire from the
keyboard), and a note arriving during a *final* (no-tools) round-trip
was orphaned — the loop returned before any seam drained the queue. The
second is the "steering at the last seam" case; it now persists the
reply, folds the note, and continues. (5) `std.json.Diagnostics` +
`enableDiagnostics` is the whole API for "where did it break"; the
`catch null` had hidden it for every tool at once. (6) Python-heredoc
edits of Zig source: a Zig multiline literal `\\` in the source must be
written raw (`r'''…'''`) or the match fails silently in `count()`.

**Tests**: `zig build test` exit 0 (48 tests, three new: steering
persists the pending round-trip first, folds notes in order, emits
`.steered` once, drains, is a no-op on the second seam, and the stored
transcript reads reply → note; whitespace-only notes are ignored and
the seam reports not-steered; `max_turns` default is 60 and the
failure names the number). A pty smoke with a slow SSE stub (3 s hold)
proved the keyboard path end to end: `/btw` accepted mid-turn, "note
folded into this turn" printed, the model answered again, and the
stored transcript was `user / assistant / user(note) / assistant`.
`/stop` while idle is harmless. `zig fmt --check .` clean; cross-compile
gates (x86_64-linux-gnu, x86_64-macos, aarch64-linux-gnu) exit 0.

**Next-cycle candidates**: (a) `/btw` during a *tool-calling* round has
unit coverage at the seam but no pty smoke (the stub never emits tool
calls); a stub that returns one `bash` call would close it. (b) A
steered note is echoed as `❯ …  (queued for this turn)` and then
"note folded" — two lines for one event; fold the second into the first
once the timing is trusted. (c) `main.zig`'s one-shot commands have no
`/btw`; a `--btw` flag or reading stdin mid-run for `improve` would
let a long cycle be steered from a script. (d) The `max_output_bytes`
64 KB cap now sits far below the 16 MiB read cap; a `read` of a 10 MiB
file pages 64 KB at a time — a byte-offset start (FEEDBACK §5) is the
real fix and is still new surface. (e) `workDir`'s silent cwd fallback
(cycle 19 (a)) still stands.

## 2026-12-14 (cycle 21) — install.sh: the reinstalled binary was killed on exec

**What**: `install.sh` now installs by rename (copy to `$dst.new.$$`,
chmod, `mv -f`) instead of `cp` over the existing path. With the old
`cp`, a re-install produced a binary macOS refused to run: 40/40 execs
died with SIGKILL before `main`, crash report `EXC_CRASH / SIGKILL
(Code Signature Invalid)`, termination `CODESIGNING / Taskgated Invalid
Signature`. Same bytes as the working build (identical SHA-256, same
xattrs, `codesign -v` passes on the broken copy) — the only difference
was that the kernel's signature cache was keyed to the inode `cp` had
truncated and rewritten. A fresh inode (new path, or rename) is fine.

**Learned**: (1) "The installed binary does nothing" is a *very*
different bug from "the binary crashes": no stderr, no output, exit
137. The diagnostic was `~/Library/Logs/DiagnosticReports/*.ips`,
which names the signal and the codesigning reason in its first JSON
object — read that before touching the code. (2) Several false leads
cost more than the fix: `strings` found *no* known strings in either
binary (Mach-O + `strings` on this box is just not a probe — never use
it to prove a build contains a change), `cmp` on the two files was
itself killed (exit 137, misread as memory), and `HOME=$(mktemp -d)`
on the same line made `~` point into the temp dir so the binary "was
not found". Behavioral verification (run the thing) beat every static
check here. (3) A ReleaseFast build was only implicated because
`install.sh` builds ReleaseFast; the debug `zig-out` passing while the
installed copy died was a build-mode red herring — the installed copy
was simply a different inode. (4) The harness `edit` tool refused a
single-line, unique `oldText` this cycle too ("Invalid arguments for
edit"), so FEEDBACK §3's "multi-line" framing is wrong — the common
factor is still unidentified; every edit in this session went through
Python. Candidate for the harness that runs this agent.

**Tests**: installed copy: 10/10 execs exit 0 (was 0/10). pty smoke on
`~/.local/bin/zigharness` with the slow SSE stub: `/btw` accepted
mid-turn, "note folded into this turn", model answered again, `/stop`
idle harmless; stored transcript `user / assistant / user(note) /
assistant`. `sh -n install.sh` parses. `zig build test` exit 0 (48),
`zig fmt --check .` clean. `.env` preserved (14:16 mtime).

**Next-cycle candidates**: (a) `install.sh` prints the installed path
but never verifies the binary runs; one `"$BIN_DIR/zigharness" list
>/dev/null` after install would have surfaced this in the installer
instead of in the user's terminal. (b) FEEDBACK §3: the harness `edit`
refusal is not multi-line-specific (single-line refusal seen in cycle
21); needs the harness's own repro. (c) Cycle 20 (a)–(e) still stand.

## 2026-12-14 (cycle 22) — replies render as markdown; a cut turn releases the held line

**What**: `src/markdown.zig` (new) renders assistant text as markdown
on a terminal — headings (`▌` bar, bold magenta), fenced and indented
code (dim `│` bar, body verbatim and colour-only), lists, quotes,
rules, inline `code`/`**bold**`/`*italic*`. `Stream` is line-at-a-time
for deltas: a partial line is held until its newline, so a heading is
styled before it prints. The TUI uses it always (palette only under
`ui.colors`); the one-shot commands use it when stdout is a tty and
pass the model's bytes through verbatim when piped. It is a renderer
for chat text, not CommonMark: unknown syntax passes through. The
renderer and its wiring were found uncommitted in the tree from an
earlier session (16:20–16:33, committed around by `e47878b`); nothing
in the notes had asked for it. This cycle reviewed it, fixed three
defects and shipped it rather than leave it to rot or drop it.

**Learned**: (1) Two of the defects were in the *seam*, not the
renderer: `feed`/`finish` is a stateful pair and the sinks only called
`finish` on `text_end`, but `callModel` emits no `text_end` when a
stream is interrupted or fails — so the held partial line was printed
nowhere (the user saw text in the transcript that the screen never
showed) and an open fence leaked into the next message. Any
"begin/stream/end" renderer needs an explicit *abort* path on every
event that can end the output. (2) `emit` trimmed every line with
`std.mem.trim`, which flattened code-block indentation — the body of a
fence is verbatim and must only lose a CR. (3) `finish` closed an open
fence with a bare reset; it now emits the closing bar so a cut block
does not look like it runs on. (4) The pty transcripts of old and new
binaries had *identical line structure* around the end of a reply, so
the blank line before the prompt is not new — compare against a
worktree build of HEAD before believing a rendering change caused a
spacing difference. (5) A `/stop` cannot land during a silent stall:
`tick` runs only between reads, so the interrupt waits for the next
chunk or the stall timeout. Pre-existing; a smoke that needs a
mid-stream `/stop` must keep the stub streaming slowly. (6) The harness
`edit` tool refused two `edit` calls issued in parallel in one block
("Invalid arguments"), and the same two payloads applied one at a time
went through — a candidate trigger for NOTES (b), not yet proven.

**Tests**: `markdown.zig` 11 unit tests (4 new: fenced body keeps its
indentation and a trailing-space fence still closes; `finish` releases
a mid-fence partial line and closes the bar; an empty `finish` between
paragraphs adds no gap; CRLF input). `zig build test` exit 0 (62),
`zig fmt --check .` clean. pty smokes against SSE stubs: rendered reply
(heading styled, `**1**` literal inside the fence, list markers dim);
piped `run` byte-identical to the model's text; `/stop` mid-fence —
held line printed as a fence line, bar closed, `⨯ interrupted` on its
own line, next turn rendered as a paragraph (old binary: raw partial
line, `tail11⨯ interrupted` glued together); one-shot on a tty with a
stall — held line released before the `[harness] turn failed` line.
Compared old vs new with a `git worktree` build of `e47878b`.

**Next-cycle candidates**: (a) Piped one-shot: `[harness] turn failed`
is appended to partial text with no newline (`## Plan[harness] …`) —
the CLI sink has no "text streamed" flag; a one-line fix if wanted.
(b) `NO_COLOR` is honoured by the TUI palette but a tty one-shot always
gets the fence bars and `▌`/`┃` glyphs; a `--plain` or `NO_COLOR` check
in `main.zig` would make that consistent. (c) `/stop` during a silent
stall waits for the stall timeout (Learned 5) — the read loop would
need a deadline shorter than the stall to poll the flag. (d) The
renderer has no coverage of nested lists, tables, links or setext
headings; they pass through as text, which is the intended floor.
(e) Cycle 21 (a)–(c) and cycle 20 (a)–(e) still stand.

## 2026-12-14 (cycle 23) — no args opens the TUI; bare `resume` reopens the last session

**What**: `zigharness` with no arguments used to print the usage, like
`--help`; it now opens the TUI on a new session, the same as `tui`.
`zigharness resume` with no text — previously a usage error — now opens
the TUI on the most recent session (`lastSession()`), or on a new one
when there is none. `resume "prompt"` and `resume N "prompt"` keep
their one-shot meaning. `tui`'s launch block moved into `launchTui`,
shared by the three entry points, and its argument parsing into
`tuiResumeTarget`, which is unit-tested. Usage text and README updated.

**Learned**: (1) The bare-command case is easy to get subtly wrong: the
original condition was `argv.len == 0 or -h or --help`, so removing the
empty case from it (rather than reordering) is what keeps `-h` as the
only non-TUI zero-arg-free path. (2) `tui junk` and `tui resume junk`
have always silently started a *new* session; keeping that exactly was
worth a test row each, since a "smarter" parse could quietly turn a
typo into the wrong resumed session. (3) Session serials are zom object
ids and jump (2, 1026, 2050…) — `lastSession()` reads the `last` root,
which correctly tracks the newest rather than the largest; a smoke that
only checked "a session was resumed" would have passed even if it had
picked the wrong one. (4) Editing a fenced README code block by
replacing the whole block dropped an unrelated line (`improve`); diff
the docs after a block rewrite.

**Tests**: `main.zig` +1 (`tuiResumeTarget`: `tui N`, `tui resume N`,
bare, non-number, bare `resume`, `resume x`, extra args). `zig build
test` exit 0 (63), `zig fmt --check .` clean. End-to-end against the
built binary with an isolated `HOME`, pipe-driven: no args → new
session; bare `resume` with no sessions → new session, listed; with two
sessions → lands on the newest; `tui`, `tui N`, `tui resume N`,
`tui junk`, `tui 999` (exit 1), `--help`, unknown command — all as
before.

**Next-cycle candidates**: (a) Bare `resume` reopens the latest
session; a `resume` picker (list + choose) would need new UI surface.
(b) With no args the TUI starts a *new* session every time, so a
habitual launch accumulates empty sessions; `/new`-on-start vs.
resume-last is a product decision worth a note. (c) Cycle 22 (a)–(e)
and cycle 21 (a)–(c) still stand.

## 2026-12-14 (cycle 24) — NOTES (b) closed: `edit` refusals were a missing `path`; the error now names the field

**What**: A tool call whose JSON is missing a required key now fails
with `required field(s) absent: path` (all absent fields, schema order)
instead of std.json's `a required field is absent`. The names come from
the same test std.json applies when it raises `MissingField`
(`field_attrs.defaultValue(field_type)`), so they agree with the parser
by construction; a small scanner (`hasTopLevelKey`) checks top-level
keys only, so a value that merely contains the word `path` cannot mask
a missing `path` key. The byte offset and the other hints are
unchanged.

**Learned**: (1) **NOTES (b) is closed — there was no harness defect.**
The investigation finally had ground truth: the raw `arguments` string
of the failing call, read from the live session's store (`show 33794`).
It is valid JSON that simply lacks `path`. Of 56 tool calls in that
session every arguments string parsed, and exactly one lacked `path` —
the one that failed. The model (the agent running this cycle) composed
the payload text-first and dropped the required key. (2) The "parallel
`edit` block" theory from cycle 22 (Learned 6) and FEEDBACK §3 is dead:
four `edit,edit` blocks — eight edits — all succeeded, and the failure
was in a single-call block. The earlier refusals had the same cause as
this one, misread as a tool bug. (3) Key order is not a signal: 12 of
13 edits put `path` first or second and succeeded; the two that put it
last or dropped it both led with `newText`. (4) Two `edit` refusals
during this cycle were *also* correct — one lacked `path` (again), one
had the wrong indentation in `oldText`; `read`-then-`edit` fixed each.
(5) `std.meta.fields` is a compile error in 0.17; use
`@typeInfo(T).@"struct".{field_names,field_types,field_attrs}`.
(6) A probe needs the real entry point: `parseFromSliceLeaky` on the
stored bytes in a scratch file reported `MissingField` for the wrong
reason (the probe's own struct differed), which is why the finding was
confirmed through `show` + a JSON re-parse of the transcript instead.

**Tests**: `harness_test.zig` +1 (`parse errors name the missing
field…`, six cases: the live payload; `{}` naming three fields in
order; a value containing `\"path\"` not masking the key; defaulted
fields like `offset` never reported; a non-MissingField error keeping
its own hint; byte offset still present). `zig build test` exit 0 (64),
`zig fmt --check .` clean. End to end against the built binary with an
SSE stub issuing the exact stored payload: the TUI shows
`required field(s) absent: path`; the decoy payload too.

**Next-cycle candidates**: (a) The model drops `path` when it writes
`newText`/`oldText` first; the tool schemas could list `path` first and
the system prompt could ask for that order — cheap, but measure before
and after. (b) `hasTopLevelKey` assumes flat objects (every tool is);
a nested-args tool would need a real parser. (c) Cycle 23 (a)–(b),
cycle 22 (a)–(e) and cycle 21 (a)–(c) still stand.

## 2026-12-14 (cycle 25) — prompts go cyan; tool calls render as code blocks

**What**: The user's prompt and a markdown heading were the same
colour (bold magenta; only `❯` vs `▌` told them apart), and a tool call
was one dim line of truncated JSON (`[tool bash] {"command":"cd …` cut
at 120 bytes). Now: the prompt is **bright cyan** — echoed prompt, the
live input chevron and the `/btw` echo alike, via one `user_color`
constant — and a heading stays magenta. A tool call is a **yellow**
label above a code block drawn exactly like a markdown fence (dim `│`
bar, body verbatim) and exactly as tall as its content. The body is
what the call does, not its JSON: `agent.toolDisplay` extracts the
command for `bash` (all heredoc lines, plus `# timeout Ns`), the path
and `offset · limit` for `read`, a `--- old / +++ new` diff for `edit`,
path + content for `write`, and `key: value` lines for `trim`/MCP tools;
numbers are accepted as numbers or strings. The one-shot `run` gets the
same block with the default (unstyled) shape. New `markdown.codeBlock`
and `markdown.userBlock` primitives; `Style` gains `user` and `tool`.

**Learned**: (1) The event carried only `brief(args)` — a 120-byte JSON
prefix — so the UI could never have shown the real command. The fix is
at the seam: the agent emits `display` (formatted, verbatim) alongside
`summary`; the UI still owns presentation. (2) `timeout`/`offset`/
`limit` arrive as JSON *numbers*, and a string-only lookup silently
dropped them — the unit test caught it before the eye did. (3) A
trailing `\n` in `oldText` rendered as a spurious blank line in the
diff; one trailing newline is dropped, a genuinely blank last line is
kept (pinned by test). (4) In the pty, `\n` is ctrl+j (newline inside
the prompt), not submit — a driver must send `\r`. (5) A stub that
emits tool calls runs REAL tools in the real cwd: the smoke's fake
`write` created `notes.txt` in the repo (caught, removed). Run such
smokes from a temp dir. (6) The one-shot `[tool x] failed: …` line had
no trailing newline, gluing the next label on — fixed while here.

**Tests**: `harness_test.zig` +1 (`toolDisplay`: bash heredoc + numeric
timeout, read with and without a window, the edit diff incl. the
trailing-newline rule, write, an MCP tool with number + object values,
unparseable args); `markdown.zig` +2 (`codeBlock` one/many/empty/
styled; `userBlock` single, multi-line continuation, styled). `zig
build test` exit 0 (67), `zig fmt --check .` clean. pty smoke with a
5-call stub: colours as described, `NO_COLOR` plain; piped `run` shows
the same block and each failure on its own line.

**Next-cycle candidates**: (a) Tool *output* is still only the first
line (now 400 bytes); a collapsible or `tail`-style result block is
new surface. (b) The `⠋ thinking…` live line redraws between tool
calls; with blocks now tall, consider not drawing it when a tool is
mid-flight. (c) `toolDisplay` for `edit` could colour the `-`/`+` lines
red/green under colour. (d) Cycle 24 (a)–(b), cycle 23 (a)–(b), cycle
22 (a)–(e), cycle 21 (a)–(c) still stand.

## 2026-12-14 (cycle 26) — install.sh runs the installed binary once

**What**: Landed cycle 21's candidate (a) / NOTES (a). After the
rename-install, `install.sh` now runs `"$BIN_DIR/zigharness" list
>/dev/null` under the script's `set -e`, so an installed binary that
will not start terminates the installer instead of being announced as
"installed" (the exact failure of cycle 21: macOS killed the
re-installed copy on every exec, and `install.sh` printed a path and
exited 0). README's install section documents the run-once.

This entry is a reconstruction: the cycle died composing it. Mid-edit
of the append — cut at the words "printed a path a" — the harness
printed `error: WriteFailed` and segfaulted, and the unflushed session,
draft included, was lost from the store. Diagnosed and fixed after, as
plain commits (`eb68692`, `d874829`): O_NONBLOCK set on stdin is a
flag of the open file description 0/1/2 share, so every render raced
the terminal — a render big enough to fill the pty buffer hit EAGAIN,
and the error return unwound `tui.run` while the agent thread was
still writing events into its dead frame and round-trips into the
closing store. `term.NonBlocking` is gone (stdin is poll-gated, the
tty stays blocking), `run` interrupts and joins the worker on ANY
exit, and both are pinned by regression tests. Re-gating then exposed
`mcp`'s server reaper calling `std.os.linux.waitpid` — a Linux
syscall number, SIGSYS on macOS — which had been crashing the test
runner at the first MCP teardown all along.

**Learned**: (1) `fcntl(0, F_SETFL, O_NONBLOCK)` is not scoped to
fd 0: a shell dups one tty description to 0/1/2, so stdout writes went
non-blocking too; provable in five lines with openpty + dup2. (2) The
segfault was the stranded worker, not the write error: an error return
from the TUI loop used to skip the post-loop join — the same exit path
must own the join, not just the happy path. (3) `zig build test` can
print `failed command` and still exit 0 with "69/69 passed": the
listen-mode runner's reported results win over the process exit, so
the gate masked a crashing runner for days. Running the test binary
directly is the honest check — that is how the SIGSYS surfaced. (4) A
pty test must wait for the banner before feeding input (pre-raw-mode
input is eaten by the canonical line discipline: echo, BEL, 4096-byte
lines) and must close its own slave fd, or the master never EOFs. (5)
An undrained macOS pty accepts only a few KB, so a non-blocking stdout
fails on the first sizable render.

**Tests**: the cycle's own change is script-only (no unit surface);
`zig build test` exit 0 (67 at commit time — unknowingly then, through
the masking of Learned (3)). The follow-up commits carry the new pins:
a pty backpressure e2e and an agent-join mock-LLM test in
`harness_test.zig` (69 total; both red on the pre-fix code — exit 1 +
`WriteFailed`, and an unpersisted round-trip).

**Next-cycle candidates**: (a) The gate itself: also run the test
binary directly (or at least document the listen-mode masking) — a
crashing suite must never look green. (b) Cycle 21 (c), cycle 22
(a)–(e), cycle 23 (a)–(b), cycle 24 (a)–(b) still stand.

## 2026-12-14 (cycle 27) — the prompt row stays under streaming text; `test-direct`; the gate stops skipping

**What**: Operator feedback: typing while a reply streamed felt
"disabled" and "janky". Cause, from a pty trace of the old binary: on
every text delta `render(.text)` cleared the live block (status row +
prompt row) and did not put it back until the stream paused, so the
`❯` row was absent for the whole reply and keys went unechoed —
typing looked disabled because the input row was not on screen. The
jank was the spinner: every 80 ms tick erased and rewrote both rows.
Now the block is redrawn under the text that just arrived (a delta
that renders nothing, a held partial line, leaves it untouched), the
two rows are rewritten independently — the tick touches only the
status row, a keystroke only the prompt row — and a tick that changes
neither the frame nor the second writes nothing. Also: `/btw <note>`
with nothing running is sent as the next prompt instead of being
refused with "nothing running". Second thread, the gate: `build.zig`
ran the MCP echo server as a build step and set `ZIGHARNESS_MCP_ECHO`
on that step, not on the test step, so the four MCP tests silently
returned since 2026-12-10 (`d602e04`; four days — and the pty test
from `eb68692` the same day would have too: both read the same
variable); both helpers now fail when the binary is missing, the test step depends on the install step (both
binaries are built by `zig build test` on a clean checkout), and
`zig build test-direct` runs the test binary as a plain child whose
own `All N tests passed.` and exit code are the gate (cycle 26 (a)).

**Learned**: (1) Correction to cycle 26 (3): the Maker does count a
runner crash (`crash_count`, and `isSuccess` treats it as failure);
"failed command" under a green summary was the cached stderr of an
earlier failed attempt replayed on a cache hit, not a crash being
reported as success. The masking was real but lived elsewhere: in
tests that `orelse return` when their fixtures are absent. (2) The
test binary is not the only thing the pty tests run: they spawn
`zig-out/bin/zigharness`, so `test-direct` without an edge to the
install step tests whatever `zig build` last installed. That cost an
hour: a mutation "passed" 3/3 because the mutated harness was never
installed; the dump that ended it showed `nothing running — just type
the message`, a string that existed in no source file on disk. Read
the artifact's mtime, not the build summary's `compile test success`.
(3) `zig build test`/`test-direct` cache the run: a green "nothing
printed" after a mutation is a cache hit, not a pass. Rerun the binary
by hand for a red proof, and show `compile test success` and the
install line in the summary. (4) A pty test must wait for idle by
quiescence (no bytes for 400 ms — an idle UI writes nothing, a turn
ticks every 80 ms), not by a fixed sleep and not by matching prompt
bytes: NO_COLOR drops the colour codes and the type-ahead is still in
the buffer. A settle of 200 ms let `/btw` land while the turn was
still winding down, as a steer, and the idle path went untested. (5)
An in-place redraw needs an invariant for where the cursor rests; with
"on the prompt row whenever the block is up", up/rewrite/down for the
status row and plain rewrite for the prompt row are both correct by
construction. (6) `git checkout -- <file>` in a shell chain, with
uncommitted work, reverted the whole test file mid-session; rebuilt
from the session's own edits. Never chain a checkout with other
commands, and no `|| true` on it.

**Tests**: new pty test "keys typed while a reply streams are echoed
at once; /btw when idle is sent" against a `MockLlm.slow_text` reply
(chunked, flushed per line, 1.5 s between the two lines): the prompt
row is back under `line one` before any key, `❯ abc` is echoed while
`line two` has not arrived, and after quiescence an idle `/btw` is
echoed without `(queued)`/`nothing running` and the mock's second
request body carries the note. Red on two mutations, each proven with
`install zigharness success` in the summary: the old `nothing running`
refusal (`never saw ❯ the second question`), and dropping the block
redraw after text (`line two` arrived before the echo). 10/10 direct
runs green. `zig build test` 70/70, exit 0; `test-direct` exit 0.

**Next-cycle candidates**: (a) The operator's split: a one-line info
row in the live block — cwd, model, the `/cost` context estimate —
refreshed only when its content changes, truncated by priority on a
narrow terminal. Git branch/dirty is a subprocess: its own change, off
the UI thread, cached, refreshed at turn end, never on the tick. (b)
An alt-screen layout was considered and declined: it needs a scrollback
renderer and gives up native scrollback, selection and search. (c)
`show_reasoning` clears the block and prints without a newline, so the
prompt is absent while reasoning streams; same shape as this fix.
(d) Cycle 21 (c), cycle 22 (a)–(e), cycle 23 (a)–(b), cycle 24 (a)–(b)
still stand.

## 2026-12-15 (cycle 28) — the cursor returns to the input, not the chevron

**What**: Operator feedback: while typing, "cursor returns to the
starting chevron", bad UX. Cause, from a pty trace of the old binary:
the spinner tick (`tickStatus`) rewrote the status row with up-one-row
/ rewrite / newline, and that trailing newline lands the cursor at
column 1 of the prompt row — on the chevron — where it then rested
until the next keystroke. So every 80 ms, during a turn, the cursor
sat on the `❯` even with text in the buffer. (The trace also shows
the idle keystroke path: `drawPrompt` erases and rewrites the whole row
and then addresses the cursor, so the cursor visits the chevron for
the duration of the write — a redraw artifact, inherent to the
line-editor approach, and not the persistent park the operator saw.)
`writePrompt` now records the column it addressed the cursor to
(`cursor_col`), and after a status-row rewrite the tick calls
`parkCursor`, which emits the same column again. The row beneath is
not touched; only the cursor comes back.

**Learned**: (1) The cycle-27 invariant "with the block on screen the
cursor rests on the prompt row" was true and still wrong: resting on
the row is not resting at the input position. A cursor invariant has
to name the column, not just the row. (2) Prove the mechanism before
the fix: a 60-line Python `pty` trace (escape sequences rendered
readably) took minutes and showed the tick's output ending in
`...(0s)\r\n` with nothing after it — the cause on one line. (3) The
test's `finish` failed first time, not from the fix but from teardown:
`/quit` sent while the turn was still winding down is type-ahead, and
the `abc` still in the buffer would have been submitted with it. The
existing test already solves this (quiescence, ctrl-u, quiescence);
reuse that shape rather than inventing a sleep. (4) `zig build test`
can print a bare summary on a cache hit; for evidence, run the test
binary by hand and show its own `All N tests passed.` and exit code.

**Tests**: new pty test "the cursor returns to the input, not the
chevron, after a spinner tick" against `MockLlm.slow_text`: type-ahead
`abc` mid-reply, then every status-row rewrite (`ESC[1A CR ESC[K`)
must be followed, immediately after its newline, by `ESC[6G` (column
6 = `❯ ` + three characters), at least three such ticks observed while
the reply is held open. Red on the mutation (the `parkCursor` call
dropped from `tickStatus`), with the installed binary's mtime checked
to be the mutant's; green on the fix, 5/5 direct runs `All 71 tests
passed.`, `zig build test` exit 0, `test-direct` exit 0.

**Next-cycle candidates**: (a) The idle keystroke redraw still visits
the chevron for the duration of the write: `drawPrompt` erases and
rewrites the whole row (`CR ESC[K … ESC[nG`). A diffing editor — emit
only the changed tail of the row, then the column — would remove the
flash entirely, at the cost of tracking what is on screen. (b)
`clearLive` and `line` rewrite by erasing the live rows; a resize
(SIGWINCH) mid-turn leaves `live` stale. (c) Cycle 27 (a)–(d) still
stand.


## 2026-12-15 (cycle 29) — a slash-command menu and a context info bar

**What**: Operator request: make the slash commands discoverable and
show the context window in use, both without disturbing the
cycle-27/28 invariants (text in the scrollback, prompt row under it,
cursor at the input column, one short write per keystroke). The live
block is now status (busy only), prompt, bar, menu rows. `/` opens the
menu (also ↑ on an empty line); the text after `/` filters by prefix;
↑/↓ move the highlight (↓ off the end closes, leaving the `/`); tab
completes the name; enter completes the argument-taking commands and
runs the others; esc closes and keeps the text. The bar is the `/cost`
estimate, right-aligned and dim: a ten-cell gauge, `used/window`, the
percentage, yellow past 75% and red past 90%. `Picker` is pure state
and unit-tested; `term.cutColumns` cuts hints on a code point.

**Learned**: (1) The gate was green and the binary was still wrong:
enter on `/li` ran an unknown command, because the "runs the rest"
branch returned before completing the name. Found only by tracing
the real keys through a pty after the tests passed. A test asserts the
behaviour the author thought of; a trace of the actual keys shows the
behaviour. Do both. (2) A pty test that fails before `finish` leaked
its TUI child — two orphans from two failed runs, found by `ps` on
`.zig-cache/tmp` homes. Every `PtyTui.spawn` now carries `defer
abort`. A test helper that owns a child needs an ownership transfer
(`done`) so the deferred cleanup and the normal teardown do not both
run. (3) Dead plumbing written for a theory: `bar_stale`/`refreshBar`
existed for "a usage event lands with no block redraw", but the bar's
estimate comes from the transcript, which only changes with a block
redraw anyway. Removed rather than wired. (4) Small traps: the pty
turns `\n` into `\r\n`, so expect without the newline; the TUI creates
session 1 at startup, so `/new` makes #2 — do not pin serials in a
test. (5) The larger idle redraw deadlocked the 64 KB-line pty test:
test blocked writing the line, child blocked writing its redraw.
A non-blocking master plus drain-while-waiting fixes it; see the
test's comment.

**Tests**: unit tests for `Picker` (filter, case, wrap, dismiss,
aliases), `isCommand`, `contextBar` (fill, 50%, colours, NO_COLOR),
`shortCount`, `cutColumns` (ASCII, multi-byte, narrow), and the tab
key. One pty test drives the real keys end to end: ↑ opens, every
command listed, ↓ in place (no block erase), esc closes, ↑ reopens,
`/co` filters, tab completes, enter runs `/cost`, `/li` + enter runs
`/list`, the bar moves off zero after a turn. `zig build test` exit 0,
`test-direct` exit 0, `All 76 tests passed.`; no orphaned TUI after
the suite or after a deliberate failure.

**Next-cycle candidates**: (a) The menu while busy rewrites the whole
block on each character (a filter change changes the rows); a
rows-only rewrite would keep the keystroke cost down there too.
(b) The bar's estimate is the `/cost` one — an estimate; a measured
usage from the last call could be shown beside it. (c) Cycle 28 (a)–(c)
still stand.

## 2026-12-15 (cycle 30) — `!command`: a shell line for the screen, mid-turn too

**What**: Operator request (plan in `bash_plan.md`, three decisions):
a line starting with `!` runs in bash here — the session cwd, the
`bash` tool's executor (`tools.runShell`, committed first with its
own tests) — and its output prints dim, stdout then stderr, with a
status line only when the exit was not clean. Local only: nothing
enters the transcript, nothing is persisted, `/cost` and the gauge do
not move. It runs while a turn is running too (never type-ahead); the
output lands between the model's deltas and the reply continues below
it. One at a time, because the job shares the turn's one interrupt
flag: esc stops both. A display cap of 4 MiB replaces the tool's
64 KB one for this path (the command is stopped; the line says so).
The job runs on its own thread with its own arena (the session arena
is already shared by two threads); the result travels as
`Event.shell_end` carrying that arena, freed at the one render site.
`Ui.running()` (turn or job) now gates the status row, the spinner
and the pipe-mode pacing; `busy` stays "a turn runs". `/help` and the
README describe it.

**Learned**: (1) A dangling slice passed the suite and failed by
hand: `runNow` sliced the trimmed line out of the input buffer
*before* `take`, which may move the storage, so `/quit` while busy
arrived as freed `0xAA` bytes, matched no command, and the UI never
quit. The existing tests finish only when idle; the new quit-while-
busy test caught it — a 30 s spinner, then `/quit/quit/quit/quit` in
the prompt. Rule: take the owned line first, slice that. (2) While
moving the busy-branch slash dispatch into `runNow` I dropped it
entirely for a moment — `/btw`, `/stop`, `/quit` while busy became
type-ahead — and no existing test noticed, because every busy test
either tests `/btw` from idle or finishes idle. Coverage follows the
keys the author thought to press. (3) Cycle 29 (2) repeated one layer
deeper: `finish` set `done` up front, so a failure *inside* `finish`
leaked the child (two orphans, by `ps`). `done` now moves only once
the child is reaped; `errdefer abort` covers the inside. (4) A trace
script that SIGKILLs at its own deadline reports "exited" for a
process it killed: the first quit trace was green and the TUI was
still running. Measure the exit, do not assume it from a closed pty.
(5) The stream loop polls the interrupt flag between lines, so a
turn holding a silent model call ends "interrupted" only at the next
chunk — the held chunk may still print first. Documented in the test
and README rather than papered over. (6) `zig build` prints the
*previous* failed run's `failed command: … --listen=-` line from the
cache even when the re-run passed; `test-direct` is the honest exit.

**Tests**: three pty tests: idle (`!echo hi` clean and silent,
stdout+stderr+`exited with code 3`, `!` usage, `  !echo` is a prompt,
one model call, no `echo hi` in its body, `/cost` `calls 1`);
mid-turn (`side` lands between `line one` and `line two`, no `bash`
label over the turn's status, esc stops the job within ~1 s and the
turn ends `⨯ interrupted`, no `sleep` survives, a fresh `!` runs at
once); one-at-a-time, the 4 MiB cap (line count between the cap and
cap + 1 MiB), and quit-while-running (exit 0 within 5 s, no `sleep`
left). `PtyTui.expectPos` searches from an offset (recurring text,
and the echo line holds the output word). `zig build test` exit 0,
`test-direct` exit 0, `All 80 tests passed.`; no orphans after the
suite.

**Next-cycle candidates**: (a) `!command` output is buffered until
the job ends; a streaming display (pipe to the screen as it arrives)
would serve `!tail -f` — the plan's option (ii), deferred. (b) A
`!timeout`-style flag for lines that need longer than the 60 s
inactivity timeout. (c) `.tool_start` does not `finish()` the markdown
stream: a model that emits text and a tool call in one message splits
its paragraph around the tool block (pre-existing, same class as the
mid-stream fix here). (d) `session_alloc` is a plain arena shared by
the UI thread and the turn's worker; wrap it in
`std.heap.ThreadSafeAllocator` as its own commit with a test. (e)
The `!` echo/output colours were not pinned in the pty tests
(NO_COLOR); a colour-terminal trace could confirm them. (f) Cycle 29
(a)–(c) still stand.

## 2026-12-15 (cycle 31) — no-op: the "black typing / invisible chevron" report did not reproduce

**What**: Operator report: typing renders black on the background
and the `❯` at the start of user messages cannot be seen. No source
change: the report did not reproduce. A pty trace of the current
binary shows the prompt row as `ESC[1m ESC[96m ❯ ␠ ESC[0m` + input,
and the echoed prompt as `ESC[1;96m ❯ … ESC[0m` — bold bright cyan,
no background set anywhere in the repo (the only SGRs outside
`term.ansi` are cursor motion, erase and the italic/code/quote
palette). The installed binary matched `zig-out` and HEAD. Ghostty's
resolved defaults (`+show-config --default`): bright cyan `#70c0b1`
on `#282c34`, visible; the user's config sets only window padding,
and nothing in the repo, `install.sh` or the shell rc emits an OSC
4/10/11 palette change. The operator ran the five-line SGR probe and
reported all lines fine.

**Learned**: (1) "Text is the background colour" is a terminal-side
symptom the program cannot observe: confirm what the bytes *are*
(a pty trace, cheap and decisive) before touching the palette. (2)
`strings` cannot recover Ghostty's palette (stored as packed ints);
`ghostty +show-config --default` prints the resolved values. (3) On
macOS the Ghostty config lives in `~/Library/Application
Support/com.mitchellh.ghostty/config`, not `~/.config/ghostty` — an
empty `~/.config` does not mean "no config". (4) The live prompt row
closes the colour after `❯ ` and writes the typed text outside it,
while the echoed block colours chevron and text alike. Intentional
(input stays default), but worth knowing when reading a report that
names both.

**Tests**: none added. `zig build test` exit 0, `test-direct` exit 0
(80 tests).

**Next-cycle candidates**: (a) If the report returns, ask for the
SGR probe result first: A-only black points at bold (`bold-color`);
all black points at a palette remapped by a leftover OSC 4 (fix:
`ESC]104 ESC\`). A `ZIGHARNESS_USER_COLOR`-style override or dropping
bold from `user_color` are the two smallest fixes, each one line plus
the two tests pinning `\x1b[1;96m`. (b) Cycle 30 (a)–(f), cycle 29
(a)–(c) still stand.

## 2026-12-15 (cycle 32) — the prompt row is drawn, not erased: the bar and the menu go under it

**What**: Follow-up to cycle 31. The operator still could not see
the chevron or the text being typed, and this time the cause was in
the repo, not the terminal. Cycle 29's info bar erased the prompt row
it was meant to sit under: `writePrompt` parks the cursor with a
column-absolute `ESC[nG` (the row does not change), and `writeBar`
then began with `clear_line` (`\r ESC[K`) on that very row, painted
the bar over the chevron and the input, and only then moved up. The
same wrong assumption was in `writePicker`: the menu rows were
cleared from the prompt row down, so the `/` menu covered the prompt
and the bar. Byte for byte the old stream even looked right —
`❯ /` was written before each erase — which is why 80 pty tests
passed on a screen that showed nothing. Now `writeBar` steps down one
row before clearing and comes back up two (`ESC[1B … \n ESC[1A
ESC[1A ESC[nG`), and `writePicker` steps down two (prompt, bar, then
the rows) and returns `menu_rows + 2` rows up; `drawPickerInPlace`
no longer adds its own step-down. The invariant every caller relied
on is unchanged: after a draw the cursor rests on the prompt row at
the input column.

**Learned**: (1) A byte-pattern assertion on a terminal stream
proves the bytes, not the screen. The pty trace read correctly and
the screen was blank; replaying the same capture through a VT model
(pyte, then a 60-line Zig `Screen`) showed row 2 holding only the
bar. When the question is "what does the user see", render it. (2)
The colour red herring cost a cycle: "black text" was literally true
(the row was erased to the background) and the palette probe was
irrelevant. Ask for a screenshot or a screen replay before a theme
investigation. (3) A regression test must be shown to fail: with the
`writeBar` fix reverted the new test goes red at the idle prompt,
and with the `writePicker` fix reverted at the menu assertion —
checked both ways before committing. (4) An assertion written from
memory of the format (`endsWith "thinking… ("`) failed on a correct
screen; print the rows, then assert on what is there, by content and
relative position rather than fixed offsets (the reply scrolls
between the user block and the busy block). (5) `testing.allocator`
plus a helper that returns owned strings is a leak per call; the
house arena pattern exists for this.

**Tests**: `harness_test.zig` +2: `Screen` (CR, LF, `ESC[K`,
`ESC[nA/B/G`, SGR skipped, UTF-8 one cell per code point) and
"the prompt row stays on screen": idle prompt `❯` above the bar with
the cursor at the input, `❯ hi` after typing, `❯ /` with the menu
under the bar, and after a submit the echoed block, the status row,
the bare `❯` and the bar, cursor on the prompt. Both new tests fail
on the pre-fix code. `zig build test` exit 0, `test-direct` exit 0,
`All 82 tests passed.`, no leaks; pyte replay of idle, menu,
filter, esc, busy, type-ahead and turn end all clean.

**Next-cycle candidates**: (a) Fold `Screen` into `PtyTui` so every
pty test can assert on the screen instead of byte offsets, and retire
the byte-pattern assertions that encode cursor choreography (the
`writePickerInPlace` prefix check still passes but no longer means
what its comment says). (b) `drawBlock`/`writeBar`/`writePicker` each
re-derive "where is the cursor" from conventions; an explicit
`cursor_row` next to `cursor_col` would let every erase assert its
row instead of trusting it. (c) The typed text on the live prompt is
outside the user colour (only `❯ ` is coloured) while the echoed
block colours both — intentional, but one colour for the whole row
would be more consistent. (d) Cycle 31 (a), cycle 30 (a)–(f), cycle 29
(a)–(c) still stand.

## 2026-12-15 (cycle 33) — the block descends by newline: at the bottom margin the next draw lands on the right row

**What**: The live report — a long reply whose last lines were eaten,
a stale `⠴ thinking…` left above the prompt at the end, and keystrokes
landing one row off once the reply had scrolled — had three causes in
`tui.zig`, all the same wrong assumption about where the cursor is.
(1) `clearLive` and `writeBar` stepped down with `CUD` (`ESC[1B`), a
no-op on the terminal's last row: with the prompt on that row the bar
was erased over the prompt, its newline scrolled the screen, and from
then on every tick, keystroke and redraw was a row off — the status
row wrote over the reply's last line on every delta. Both now step
down with a newline, which moves exactly one row whether it scrolls or
not, and the rows climbed back with `CUU` match it; `writePicker` steps
down the same way. (2) A text delta that ended inside a line (held by
the renderer) cleared the block and did not redraw it: the prompt and
the bar were a bare blank row until the next event. `drawStatus` now
runs after every delta. (3) At turn end `busy` was cleared before
`clearLive`, so `promptRow` already said the prompt was the top row and
the erase climbed from the wrong row — over the reply's last line — and
stopped one short, leaving the stale status. The flag flips after the
erase now, for the turn and for the shell job. The `writePickerInPlace`
test's `\x1b[1B\x1b[1B` prefix (a byte pattern standing in for "in
place, no clear") was replaced by the property: two-row descent, no
erase-then-climb before the rows are rewritten.

**Learned**: (1) A regression test must be shown to fail, and the way
to do that for a terminal bug is a screen replay of the real binary:
the pre-fix binary on the same mock session (14 three-line deltas, a
key typed every six lines) loses `r 20`, `r 23`, … `r 41` and keeps the
status row at both 24 and 10 rows; the fixed binary shows `r 22`–`r 41`
consecutive with the prompt directly under `r 41`. (2) Deltas of an
odd line count: with two lines per delta the block only ever visited
alternate rows, and the bottom row was never hit. (3) Replay the whole
capture through the model first, then instrument: the per-redraw
detector was wrong for a while (the prompt's `CHA` park is mid-draw —
the bar follows; a block ends at the `CHA` after `CUU`s; the bar's
trailing newline means the bar is never *seen* on the last row at a
park, it scrolls first), and a lost `i = j - 1` fed every tick's `CUU`
twice, which looked exactly like the bug. A second `Screen` fed the
same tokens in one call was the control that found it. (4) Counting
feed sites with a bitmap beats reasoning about five `continue` paths.
(5) No ctrl key but `c` and `r` reaches the type-ahead buffer while
busy (`onKey`'s busy branch): ctrl-u, w, k, a, e do nothing mid-turn;
backspace does, and the test clears type-ahead with it. (6) The user asked to keep the `max_turns` removal that was in
the tree (commit `689b5cb`): a turn ends on a reply without tool calls,
a failed tool, or the interrupt; the README says so.

**Tests**: `harness_test.zig` +1: "the prompt row is the prompt at
every redraw of a long reply, at the bottom margin included; turn end
leaves no stale status" — 42 lines in fourteen 3-line deltas at 150 ms,
keys typed between deltas (`r 20`, then `ab`; `r 32`, then `cde`),
backspaced clean before the end so the turn ends idle; the capture is
replayed through `Screen`, and at every block-end park the cursor row
reads `❯`, the bar is directly under it and the status directly above
(blocks in the screen's last three rows included, which is the
bottom-margin geometry), every clear ends on the status row, and the
idle screen shows `r 41` intact with the prompt directly under it,
the bar under that and no `thinking` above. On the pre-fix `tui.zig`
the first seven parks pass — the reply has not reached the bottom yet
— and the eighth, the first with the block at the bottom margin, fails:
the cursor rests on the status row, one above the prompt, where `CUD`
stayed put. The menu test's ↓ assertion now checks
the in-place property. `zig build test` exit 0, `test-direct` exit 0,
`All 82 tests passed.`; the cap's own test went with the cap
(`689b5cb`, gated on its own tree before the TUI commit).

**Next-cycle candidates**: (a) `onKey` while busy: bind ctrl-u (and
ctrl-w/k/a/e, which the idle path has) to the type-ahead buffer — the
editing keys already work there, and "clear the line" doing nothing
mid-turn is surprising. (b) The replay detector in the new test
duplicates a tokenizer and park/clear recognition that `PtyTui` will
want as soon as cycle 32 (a) is done; fold it in rather than copy it
a third time. (c) `writeBar`'s trailing newline scrolls when the bar is
on the last row, so the block as drawn is never the block as parked;
the replay is right about it, but an explicit `cursor_row` (cycle 32
(b)) would make the geometry checkable in the Ui itself rather than
only in a test. (d) Cycle 32 (a)–(d), cycle 31 (a), cycle 30 (a)–(f),
cycle 29 (a)–(c) still stand.

## 2026-12-15 (cycle 34) — "crashing during thinking" was the spinner dying at the first tool call

**What**: A live report — "seems to be crashing during thinking", three
times in one day, turns lost from the store — turned out to be no crash
and no hang. `sample`/`lldb` on the wedged process: main thread alive in
its 15 ms stdin poll, agent and watchdog threads already gone, the turn
persisted, the UI idle and healthy. The zom store's `finished_ms` values
(timeline decoded with a standalone `zig run` tool over the store
modules) proved the "lost" prompts had died unpersisted in the FIRST
model call while later turns ran to completion. The repro that matched
the user exactly: a pty at their terminal size, 49×214 — the ticks
stopped at the first `[tool bash]` render. Root cause: `.tool_start`
cleared the live block (`live = 0`) and never redrew it, and the
`.status` handler — the one that says `thinking…` before every model
call — only rewrites when `live >= 2`. After the first tool event the
spinner was dead for the rest of the turn: ticks wrote nothing (guard
`live < 2`), the "thinking…" before each retry landed nowhere, and the
screen sat on stale pixels that `clearLive`'s bottom-margin erase had
missed — which reads as a hang and gets the process killed, losing the
in-flight turn. Fix (`d80085d`): `.tool_start` redraws the block under
the tool output (as `.text` always did), and `.status` does a full
`drawStatus` when the block is off-screen, so every model call restores
the indicator.

**Learned**: (1) The screen is a claim, not the truth: a frozen
spinner is the UI's model desyncing from what it drew, and "the process
is wedged" must be proven with `sample` — the CPU column and the thread
list alone already separate hang (blocked threads, no CPU) from
invisible-idle (all waits, no CPU, no threads). (2) `term.stdout_buf`
plus `Io.File.Writer` field dumps in lldb prove whether bytes were
written and how many; `TIOCOUTQ` on the tty proves whether the kernel
delivered them — with `0` on both, the bytes reached the emulator and
the app is healthy. (3) Two dead ends worth remembering: no EINTR
signal storm (stop-on-signal in lldb disproved it), and the five
`Io.Threaded.condWait` workers are an idle pool, not a deadlock. (4) The
`frame variable` DWARF path on the live `tui.run` frame reads `busy`,
`worker_state.done`, `worker`, `live`, `status` directly — the fastest
"is the app or the display lying" check this repo has. (5) Match the
user's terminal geometry in a repro before theorizing: 30×100 ticked
fine for 211 s; 49×214 froze in 16 s — the row math only breaks at
their margin. (6) Bisect costs one build: pre-cycle-33 `tui.zig` also
froze at 2 s, which killed the "cycle 33 regression" theory in minutes.

**Tests**: `harness_test.zig` +1: "the spinner survives a tool call —
the block redraws under the output and the ticks continue" — the mock
answers every request with a `bash sleep 0.15` call so the turn loops
call → run → call; after the tool output, ≥2 distinct elapsed seconds
must appear (before the fix: zero status writes after the first tool
event). `zig build test`, `test-direct`, and the raw binary: `All 83
tests passed`, exit 0. Live: the 49×214 pty repro against the real
model — 99 consecutive tick seconds through a multi-tool turn, turn
completed and persisted, where the pre-fix build stopped at 16 s.

**Next-cycle candidates**: (a) `.status` events carry stack-lifetime
strings: `llm.zig`'s retry path `bufPrint`s into a stack buffer and
the TUI stores the slice in `self.status` — a later tick printed 20 NUL
bytes (use-after-stack-free; the status row must dupe or the emitter
must own it). (b) `main.zig` builds the TUI's `llm.Config` without
`.debug`: `ZIGHARNESS_DEBUG` is silently ignored in TUI mode (pipe mode
honors it) — it cost real time tonight. (c) The masked gate is live
again: `zig build test` printed `failed command` and still exited 0
("All 83 tests passed"); the raw binary is the honest gate and the
22:23 `.ips` (an `unwrapNull` inside the info-bar/menu test) is
intermittent and unexplained. (d) The stacked stale rows on the user's
screen (a frozen `thinking (Ns)` per turn) should be rechecked live
now the block is tracked again; cycle 33 (c) — `writeBar`'s trailing
newline scrolling at the last row — is the same family. (e) The
morning's truly lost prompts: persisting the user message at submit
(not only at round-trip end) would make a mid-first-call kill
resumable. (f) Cycle 33 (a)–(d), 32 (a)–(d), 31 (a), 30 (a)–(f), 29
(a)–(c) still stand.

## 2026-12-16 (cycle 35) — a stale `thinking (Ns)` per turn: `text_end` wrote the last line over the prompt before the block was cleared

**What**: The user pasted their screen after a short session, and it
showed cycle 34's candidate (d) in full: a frozen `⠸ thinking… (117s)`
above every reply, stacked one per turn, a last one above the idle
prompt — and a one-line reply ("Pushed.") gone altogether. The pty
replays of the obvious flows (text, a screen-filling reply, a narrated
tool call) at the user's 49×214 were all clean, which was the clue: the
real model ends its content WITHOUT a trailing newline, and every mock
in the suite ends WITH one. So at `text_end` the renderer was still
holding the last line and released it there — with the live block
(status, prompt, bar) on screen and the cursor parked on the prompt
row. The line landed over the prompt, its newline stepped onto the bar,
and the `clearLive` that followed (the turn's end) erased three rows
from one row too low: the status row was never erased and scrolled
into history as the stale `thinking (Ns)`, the reply's last line sat
under it, and the next prompt was drawn a row off — over a one-line
reply. Fix (`d72964f`): `.text_end` clears the block before writing
the released line, as `.text` always did. The other `releaseHeld`
callers (`.interrupted`, `.failed`, `.shell_end`) already clear first.

**Learned**: (1) A pty replay that passes is only evidence for the flow
it drives; the one property the real stream had that the mocks lacked
— no trailing newline — was the whole bug. Mocks should share the real
shape, or the suite proves nothing about it. (2) The screen is the
ground truth: the pasted transcript, read top to bottom, said exactly
where the stale row was relative to the text (above it, with text
continuing above that), which narrows the search to "a status row that
was never erased", not "one drawn in the wrong place". (3) The test
suite's `Screen` is now `ScreenOf(rows, cols)` and `PtyTui.spawnSized`
spawns at a given geometry; a repro must match the user's terminal
before it can rule anything out (cycle 34's lesson, now cheap).

**Tests**: `harness_test.zig` +1: "a reply that ends without a newline
leaves no stale thinking row; its last line survives above the prompt"
— mock reply `no_trailing_newline` (line one, then `pushed ok` with no
`\n`), 49×214; before the fix the idle screen held `⠼ thinking… (0s)`
where `pushed ok` belonged. `zig build test`, `test-direct`: `All 84
tests passed`, exit 0.

**Next-cycle candidates**: (a) The other side of the same coin: a
reply whose last delta is a partial line followed by a TOOL call
(`text_end` then `tool_start`) now clears twice — harmless, but the
`.text`/`.text_end` pair could share one `clearLive`. (b) Cycle 34
(a)–(f) still stand, in particular (a) the stack-lifetime `.status`
strings and (b) `ZIGHARNESS_DEBUG` ignored in TUI mode. (c) Ghostty
1.4.0 is installed here and has a `write_screen_file` action; a
real-terminal replay of a captured pty stream would catch what the
`Screen` model forgives — worth one experiment.

## 2026-12-16 (cycle 36) — `.status` slices are copied at queue time; the stack-lifetime status bug (cycle 34 candidate a) is fixed

**What**: Cycle 34's candidate (a) landed. `llm.zig` formats status
messages into STACK buffers — the HTTP-error snippet inside
`streamOnce` (`var buf: [600]u8`), the retry message inside `stream`
(`var buf: [96]u8`) — and both frames return or clobber long before the
TUI stops using the slice: it stores it in `self.status` and rewrites it
on every spinner tick for the rest of the turn. The live report was ~20
NUL bytes on the status row mid-turn. Fix (`065eab1`, branch
`dev/status-slice-ownership`): `Shared.push`/`emit` dupe every
`.status` payload into the session arena at queue time — the only point
where the agent thread still owns the bytes. The copies are never freed
individually: freeing the previous one at queue time could yank the
slice the UI thread is still displaying between ticks (it replaces
`self.status` only when it renders the NEXT status event, after the
free); ~30 bytes × the retry cap per turn, reclaimed by the session
arena at session end.

**Tests**: two layers. (1) A contract test pins the ownership directly
on `Shared` (now `pub` for it): queue an event whose slice points at a
stack buffer, memset the buffer, the queued event must be intact and
must not alias — verified to FAIL without the fix in `emit`. (2) A new
`MockLlm.retry_then_ok` mode (fail_nth with a 503-with-body — the body
is what makes `streamOnce` emit its stack-formatted message — then a
slow success) drives the real retry path over a pty end to end.
Honesty note: the pty test alone does NOT discriminate (a pre-fix run
passed — the stack bytes happened to survive in that path); the unit
contract test is the one that catches the regression, the pty test
proves the path works live. 86 tests (was 84, then +2), Debug and
ReleaseSafe `zig build test` exit 0; `zig fmt --check` clean; pipe-mode
smoke against a dead endpoint: clean error path, resumable session.

**Learned**: (1) For cross-thread event queues, the ownership rule must
be enforced at ENQUEUE time — drain-time checks can never be
deterministic, and post-drain lifetime (the TUI keeps the slice for the
whole turn) outruns any single hand-off point. (2) A timing-dependent
repro that passes pre-fix proves nothing on its own; pair it with a
deterministic unit contract before trusting a green gate. (3) `zig fmt`
in 0.17.1 rewrites `** 64` to `**64` and then the compiler rejects the
fmt output ("binary operator '*' has whitespace on one side") — the
avoid is `var buf: [64]u8 = @splat(@as(u8, 0))`, which fmt leaves
alone.

**Next-cycle candidates**: (a) cycle-35's leftovers stand: the
`.text`/`.text_end` double `clearLive`, (b) `ZIGHARNESS_DEBUG` ignored
in TUI mode, (c) the Ghostty `write_screen_file` real-terminal replay
experiment. (d) The direct-binary run of the test suite reports
16 failures — all `NoHarnessBin`/`NoEchoServerPath` (the harness binary
and the MCP echo server only exist via the build system's run step);
a build-system-level `--test-filter` equivalent would let subsets run
without the rename dance.

**Merge for Luke** (zigharness): `git checkout main && git merge --no-ff dev/status-slice-ownership && git push origin main && git push origin --delete dev/status-slice-ownership`

## 2026-12-17 (cycle 37) — extensions: a subprocess speaking JSON lines, and voice on a held key

**What**: A new surface, asked for explicitly. An extension is a
program the harness runs as a subprocess and talks to over stdio, one
JSON line per frame — no SDK, any language (the two in the tree are
Python). It is found by `~/.zigharness/extensions/<dir>/zigharness-ext.json`
(a symlink to a checkout is how one installs from a repo) or by
`ZIGHARNESS_EXTENSIONS` (user-only, like `ZIGHARNESS_MCP`: a cloned
repo's `.env` cannot start a program). On start the harness sends
`hello` and the extension answers its catalog: **tools** (join every
turn as `<id>__<tool>`, beside MCP's), **commands** (`/ext <id> <cmd>
[args]`, `/ext` lists them and their state), **keys** (chords like
`ctrl+alt+v`, forwarded as `key_down`/`key_up` notifications), and
**hooks** (`session_start`, `turn_end`, `tool_result`). At any time an
extension may push an event; a `transcript` event with `action`
`insert`/`submit` lands in or sends the prompt, anything else's `text`
prints as a note. `src/ext.zig` (host, ~1050 lines with tests),
`src/term.zig` (CSI-u key frames: press/release with modifiers, the
kitty keyboard protocol, pushed only when an extension has a chord;
the flags query's silence means the terminal lacks it and a chord
toggles on press instead), `src/tui.zig` (routing, `/ext`, the
per-loop poll), `src/agent.zig` (defs + dispatch). Faults: a broken
protocol, a 10 s / 120 s / 4 MB limit, or a hang-up takes the extension
out — contributions gone, session intact, `/ext` says why in words
("hung up or broke the protocol", "did not answer in time").

`extensions/voice/` is the first one and the reason for the surface:
hold `ctrl+alt+v`, speak, let go — ffmpeg records the microphone, the
wav is transcribed (`macos`: the system recognizer through a tiny
Swift helper; `openai`: any OpenAI-compatible `/audio/transcriptions`),
and the text is put in the prompt. The harness never touches a
microphone; the extension never touches the terminal or the session.
Commits `11801d2`..`be01c22` on branch `extensions` (8 commits; the
first is the unrelated resize-test fix the gate needed on macOS).

**Tests**: 125 → 135, Debug `zig build test` and `test-direct` exit 0;
`zig fmt --check` clean. New: manifest validation (bad id, `..`/absolute
entry, wrong api, non-array args), chord parse/format (one char or a
named key; doubles, junk and `escape` refused), the full host round trip
against a Python echo extension built into a temp dir (handshake,
catalog, tool call, `ok:false` as a *failed result not a fault*, an
event queued mid-call, command, hook), timeout → fault, interrupt → no
fault, a late response dropped, an event pushed after a *notify* read by
the poll with no call open, hang-up → fault by the poll, discover via a
symlinked directory, CSI-u decoding (press, release, repeat dropped,
split frames, the flags reply not a key, legacy sequences beside it).
Live, through a pty: banner shows the extension, `/ext` lists, a
command runs, the chord reaches the extension (press → "listening…",
second press in toggle mode → "transcribing…"), a model turn calls
`echo__echo` and the card shows the result in 1 ms, a hung-up
extension is reported at once while its sibling keeps serving.

**Learned**: (1) Three bugs were caught by tests written *after* the
code seemed fine: `Chord.parse` returned a slice into a stack buffer
(`v␃` in the output), `pollEvents` and `nextLine` fought over the same
carry buffer (an index panic), and a symlinked extension directory was
skipped (the iterator reports `.sym_link`, not `.directory`) — only the
live run found the last one, which is why the pty drive stays in
`.scratch/`. (2) "Hold a key" needs key *release*, which legacy encodings
cannot say; the kitty protocol's CSI-u with event types is the way, and
a feature query with a short deadline is a clean capability probe. A
terminal that lacks it gets toggle mode, which is still usable. (3) The
harness's `.env` is an in-process overlay and is NOT exported to
children — correct for security, but it means an extension carries its
own credentials (voice reads a `.env` beside itself). (4) macOS speech
recognition needs `requestAuthorization` before the first task or the
task never calls back (reads as a hang); the helper now asks, waits 10 s,
and reports `.denied`/unanswered as a one-line reason in the UI. (5)
`std.Thread.Condition` is gone in 0.17.1 — synchronisation is
`std.Io.Mutex`/`Condition` tied to an `Io`; the synchronous
poll-with-deadline pattern from `mcp.zig` avoids needing any. (6) The
test suite's time is dominated by the build, not the 135 tests (3.8 s
CPU); a cached `zig build test-direct` is 0.15 s.

**Not verified live**: the actual transcription. The harness's z.ai
endpoint has no audio model, there is no OpenAI key here, and the
Speech Recognition permission dialog cannot be clicked from this
session — `stt` on a real 2 s recording reports "permission was not
answered in time", which is the honest state. The first real hold on
Luke's terminal will show the macOS dialog once; after Allow, the path
is complete. The kitty release path (`key_up` on a real release) was
exercised by the decoder test and the pty's synthetic frames, not by a
physical key in Ghostty.

**Next-cycle candidates**: (a) `key_releases` could be re-probed on
`SIGWINCH`-like occasions or a `/ext keys` command, for a terminal
started before the push (tmux inside Ghostty, say). (b) A `tool_result`
hook currently gets the first 8 KB; a hook that wants the whole result
could ask for it (`"full": true`). (c) `drainExtEvents` inserts a
transcript at the cursor with no visual cue beyond the text; a short
`voice: inserted 12 words` note would make it legible. (d) The voice
extension's `VOICE_DEVICE` default `:0` picked the Realtek USB audio
on this machine, not the MacBook mic (`:1`); a `device` command that
*lists* inputs (parsing `ffmpeg -list_devices`) would save the manual
step. (e) Cycle 36's candidates (a)–(d) stand.
