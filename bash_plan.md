# Plan: `!command` — run a shell line from the prompt (cycle 30)

Status: planned, not built. Operator decisions (2026-12-15):

1. **Local only (A).** The output is printed and is *not* put in the
   transcript; the model never sees it. Nothing is persisted.
2. **Runs while a turn is running.** A `!` line is never type-ahead; it
   runs at once, concurrently with the model and its tools.
3. **Screen gets everything; nothing is capped for display.** The 64 KB
   tool cap does not apply to what the terminal shows (it is
   scrollback). The model is not involved, so there is no model-side
   cap to think about.

## Goal

Type `!ls` at the prompt: the line runs in bash (the session cwd, the
same executor the `bash` tool uses), its output prints in the
scrollback, and the prompt comes back. Works whether or not a turn is
running. esc / `ctrl+c` interrupt it exactly as they interrupt a tool.

## Non-goals

- Feeding the output to the model (decision 1). No transcript entry,
  no persistence, no context usage. `/cost` and the info bar do not
  move.
- History expansion (`!!`, `!$`). The text after `!` goes to bash
  verbatim; bash does not expand `!` in non-interactive `-c` mode.
- A different shell, per-session env, or a `cd` that persists. It is
  `bash -c`, the same as the tool.

## What exists to build on

- `tools.bash(ctx, args_json)`: `bash -c` in `ctx.cwd`, own process
  group, inactivity timeout (`default_bash_timeout_ms`, 60 s), 64 KB
  output cap that *stops the command*, interrupt flag polled every
  100 ms, `killGroup` on stop, result formatted `exit: …` +
  `--- stdout ---` / `--- stderr ---`. **Reused unchanged**, with one
  exception: the output cap (see "Output cap" below).
- `Worker` / `Shared` / `pump` in `tui.zig`: a job on a thread, events
  through the mutex-guarded queue, joined by `pump` once `done` is
  set. The interrupt flag in `Shared` is what the tool polls.
- The live block (status / prompt / bar / menu) and `clearLive`: any
  printed line clears the block first; the loop repaints it.

## Design

### Syntax and dispatch

`submit(text)`: after the `/` branch, a `!` as the first character
(not after trimming — `  !ls` is a model prompt; leading whitespace
should not surprise) → `runShell(text[1..])`. Empty after `!`
(`!` alone) → complain `usage: !<command>` and keep the line in the
buffer (like an unknown command keeps nothing — simpler: clear and
complain, matching slash errors).

History: `!` lines enter prompt history like any other line (↑
recalls them). No separate shell history.

Slash menu: unaffected (`!` does not open it).

### While a turn is running

`.enter` in the busy branch: today, a slash command runs at once and
anything else is type-ahead. A `!` line is added to the "runs at once"
set. It is *not* refused and *not* queued: the point of decision 2 is
"check something without stopping the model".

Only one `!` at a time: if a `!` is already running, a second is
refused (`a ! command is already running (esc interrupts)`). The
reason is the interrupt flag: it is one flag, shared with the turn;
a second job could not be interrupted alone (see "Interrupt").

### Threading

A second `Worker` variant, or a sibling struct `ShellWorker`:

```
const ShellWorker = struct {
    ctx: tools.Context,           // session_alloc, io, cwd, interrupt: &shared.interrupt
    command: []u8,                // ui_alloc-owned? see Ownership
    done: std.atomic.Value(bool),
    fn main(w: *ShellWorker) void {
        const res = tools.bash(w.ctx, json);
        // result → shared queue as Event.shell_end
        w.done.store(true, .release);
    }
};
```

The result text must reach the UI thread. Route it through
`Shared.queue` as a new `agent.Event` variant (the queue is typed on
that union, so the variant lives in `agent.zig`):

```
/// A `!command` finished; `text` is the tool's formatted result.
shell_end: struct { command: []const u8, text: []const u8, failed: bool },
```

`command` is echoed at *start* on the UI thread (at submit time), so
the event needs only `text` + `failed`. The event is allocated with
`session_alloc` (like every event payload; `pump`→`render`→free).

Alternative considered: a dedicated slot on `Ui` (`shell_result: ?
tools.Result`) read by `pump` when `shell_worker.done`. Slightly less
plumbing (no Event variant) but splits result delivery across two
mechanisms and races the free against the next job. The queue is the
one path events already take; use it.

### Interrupt

`Shared.interrupt` is one flag read by *both* the turn's tools and the
shell job. Consequences, to be decided and documented:

- esc while a `!` runs **and** a turn runs: sets the flag; the shell
  job's `bash` sees it within 100 ms and stops ("interrupted by
  user"); the turn's running tool (if any) also sees it and stops, and
  the turn ends `.interrupted`. That is: esc interrupts both. This
  matches "esc interrupts what is running" and needs no new state.
- esc while only a `!` runs: the job stops; the turn is idle so
  nothing else sees the flag. But the flag stays `true` until the next
  `submit` resets it — **today** `submit` does `interrupt.store(false)`
  before spawning the turn, and `/btw` while idle goes through
  `submit`, so a stale `true` is harmless. Keep that reset; do not add
  another.
- `interrupt()` also sets `status = "interrupting…"` and that is fine
  for the shell job too: the status row reads `interrupting…` while
  the job winds down.

Spawn two jobs with the same flag and the UI cannot stop one alone —
hence "one `!` at a time".

### What prints, and when

At submit (UI thread):

1. `clearLive()`; `md.finish()` if streaming (see "Mid-stream"); the
   user block for the line, cyan, exactly as a prompt is echoed
   (`markdown.userBlock` with the full text `!ls -la`). So the
   scrollback shows what you ran, in your colour.
2. Nothing else: the spinner/status is the "running" indication.

Status row: while a `!` runs the status shows `bash` (the same label
the tool uses) *if* no turn is running; if a turn is running, its
status is shown as usual — the `!` is a side job, the turn's status
keeps the row. (The job's existence is visible from the echoed line
and the output that follows.)

At `.shell_end` (UI thread, via `pump`):

1. `clearLive()`; `md.finish()` if streaming.
2. The output, **verbatim and dim**, stdout then stderr, each as the
   tool separated them — *without* the `exit:`/`--- stdout ---`
   scaffolding. The UI strips it: the tool's text is
   `exit: <term>\n[--- stdout ---\n…][--- stderr ---\n…]`. Parse it
   back? No — fragile. Instead, give `tools` a small public shape so
   the UI does not re-parse: see "Tool result shape".
3. The exit line, dim, **only when it is not a clean 0**: `exit 1`,
   `timed out`, `interrupted by user`, `output limit exceeded`. Clean
   and silent prints nothing after the output.
4. The loop repaints the block (`dirty = true`).

Ordering with the turn's output: the queue is FIFO and `render` runs
on the UI thread, so a `!` result never interleaves *inside* a text
delta; it lands between deltas, after `md.finish()` closed the partial
line. The model's paragraph continues on a new line below the `!`
output. That is the one unavoidable artefact of concurrency (decision
2); it is the same shape as a tool block landing mid-reply.

### Mid-stream: the markdown stream

`markdown.Stream` holds a partial line in `pending` until its newline
arrives. If `!` output prints while a line is pending, the paragraph
would resume *after* the output — out of order on screen. So the
`.shell_end` handler (and the submit echo) must call `self.md.finish()`
when `self.streaming`, exactly as the interrupted path does: it
flushes the held line as-is and closes an open fence. The next delta
starts a new line. `streaming = false` after.

(Pre-existing, same class: `.tool_start` does not `finish()` the
stream; a model that emits text and a tool call in one message splits
its paragraph around the tool block. Not in scope; noted for the
notes.)

### Output cap

The tool's 64 KB cap **stops the command** and reports "output limit
exceeded"; decision 3 says the screen shows everything. So the `!`
path needs the cap lifted for the display path. Options:

- (i) Add `max_output_bytes: usize = tools.max_output_bytes` to
  `tools.Context`; `bash` reads `ctx.max_output_bytes`. The `!` path
  passes `std.math.maxInt(usize)` (no cap). Smallest change; the
  model's tool path is byte-for-byte unchanged (default).
- (ii) A separate streaming display path (pipe to the terminal as it
  arrives). Better UX for a long `!yes`/`!tail -f`, but it is a new
  executor and a new UI surface (incremental writes from a worker
  thread racing the UI thread's writes — exactly what the queue
  exists to avoid).

Take (i) for v1. Note the consequence honestly: with no cap, `!yes`
buffers without bound until the 60 s *inactivity* timeout — which
never fires while output flows. So the `!` path keeps a cap, but a
display-sized one: **4 MiB** (`shell_max_output_bytes`), after which
the command is stopped and the UI prints `output limit exceeded` like
the tool. Everything up to that is shown. Document it. The model's
64 KB cap is unchanged.

Timeout: the tool's 60 s inactivity timeout applies unchanged. A `!`
line that needs longer gets the same `timeout` semantics the tool
has — but there is no JSON to pass one from the prompt. v1: fixed
default; note "a `!timeout`-style flag" as a candidate, not built.

### Tool result shape

The UI wants stdout and stderr separately, without re-parsing the
tool's text. Make `tools.bash` return a small struct alongside the
text, or split it:

- Keep `pub fn bash(ctx, args_json) Result` as the model's entry
  (unchanged signature, text formatted as today).
- Add `pub const ShellRun = struct { term_text: []const u8, stdout: []const u8, stderr: []const u8, stopped: ?[]const u8 }` and `pub fn runShell(ctx, command) ShellRun`; `bash` becomes `runShell` + the text formatting. The UI calls `runShell` and formats for the screen itself. One executor, two presentations. No JSON building in the UI (no quoting bug with `"` in commands).

### Ownership / allocation

- `command`: `session_alloc.dupe` at submit; the worker frees it when
  done (or the event carries it and `render` frees it — pick the
  event-carries-it shape so one free site handles both payloads).
- `runShell`'s output: **`session_alloc` is a plain
  `ArenaAllocator`** (`main.zig`: `ArenaAllocator.init(init.gpa)`), and
  the turn's worker already allocates from it while the UI thread
  does (`pump` frees events, `submit` dupes the prompt) — two threads
  on one arena is a data race today, masked by the arena's bump
  pointer and the UI's light concurrent use. A second worker would be
  a third concurrent user. So: the shell worker gets **its own arena**
  (`std.heap.ArenaAllocator` over the process GPA, carried in
  `ShellWorker`), `runShell` allocates from it, the event carries the
  *arena* (not slices), and `render` destroys it after printing — one
  free site, no cross-allocator frees. The existing turn/arena race is
  a separate item: wrap `session_alloc` in
  `std.heap.ThreadSafeAllocator` in `main.zig`, as its own commit with
  its own test (a thread-sanitizer-free argument: two threads
  allocating 10k blocks each under the wrapper), before or after this
  cycle — not smuggled into the feature.
- `worker_state` is a single `Worker` in `Ui`; add `shell_worker:
  ?std.Thread` and `shell_state: ShellWorker`, joined in `pump` when
  its `done` is set, and in `run`'s exit defer (never leave a job
  running past the UI: set the interrupt flag, join — the cycle-26
  lesson).

### Line-driven (non-tty) mode

`submit` is called from the line reader; the same branch works. The
job runs, output prints, prompt continues. The loop's pipe-mode sleep
is gated on `ui.busy`; while only a `!` runs, `ui.busy` is false and
the loop would spin on `pump` with no pacing. Either set `busy` while
the job runs (then the spinner/status show — fine, that is what the
status row is for) or add the sleep for `shell_running` too. Prefer
**`busy`**: the job is the thing the UI is doing, esc's handler
already covers busy, and the "turn ended" path in `pump` must then
distinguish "turn done" from "job done". Make `busy` mean "a turn or a
job is running" and track `turn_running` / `shell_running` separately;
`pump` joins each when its own `done` is set. `.interrupted` from the
turn is rendered as today.

Hmm — that touches the invariant `busy ⇔ a turn runs` that the keys
table, the draw logic (`drawBlock` prints the status row when
`busy`) and the type-ahead rules all rely on. Lower-risk alternative:
**`busy` stays "turn running"; add `shell_running`.** esc while
`shell_running and !busy` → `interrupt()`. The status row: when
`shell_running and !busy`, show the spinner with status `bash` — so
`drawBlock`/`tickStatus`/the spinner gate need `busy or shell_running`
in three places, and the tick's elapsed time is the job's. That is
the honest cost of decision 2: the UI has two concurrent activities
and the status row shows the turn's when both run. Keep it explicit:
`fn active(self) bool { return self.busy or self.shell_running; }`,
and the draw/spinner/pipe-sleep gates use `active()`.

### Help and README

- `/help` text: `!<command>  run it in bash here; the output prints and is not sent to the model; esc interrupts`.
- README TUI section: one paragraph + a keys-table row `!cmd`. State
  the three decisions plainly, including "not shown to the model" and
  the 4 MiB display cap and the esc-affects-both rule.

## Changes by file

- `tools.zig`: `Context.max_output_bytes` (default = the tool cap);
  `ShellRun` + `runShell(ctx, command)`; `bash` formats `ShellRun` into
  today's text. Tests: `bash` text unchanged (existing tests cover);
  `runShell` returns separated streams; `max_output_bytes` honoured.
- `agent.zig`: `Event.shell_end: struct { command, stdout, stderr,
  stopped, term_ok }` — or the formatted pieces; the UI formats.
- `tui.zig`: the `!` branch in `submit` (idle and busy `.enter`);
  `ShellWorker`; `shell_running`, `active()`; `runShell`;
  `.shell_end` render (dim output, non-zero exit line); esc/ctrl+c
  gate; `pump` joins the shell worker; exit defer; `/help`.
- `README.md`: the feature.

## Tests

1. Unit (`harness_test.zig`): `runShell` separates stdout/stderr,
   reports a non-zero exit, honours `max_output_bytes` (a small cap
   stops a `yes`-like command with "output limit exceeded"); `bash`'s
   text is byte-identical to before for a fixed command (regression
   on the refactor).
2. Pty, idle: `!echo hi` → the cyan `❯ !echo hi` block, then `hi`,
   prompt back, **no** `exit 0` line; `!echo err >&2; exit 3` → `err`
   then `exit 3` in dim; `!` alone → the usage complaint.
3. Pty, concurrent: a `MockLlm.slow_text` turn streaming, `!echo side`
   mid-stream → `side` prints between deltas, the reply's paragraph
   continues on a new line after it (assert order: delta-before,
   `side`, delta-after), the turn completes normally.
4. Pty, interrupt: `!sleep 30` idle → esc → `interrupted by user`
   within ~1 s, prompt back; and mid-turn: `!sleep 30` + a turn, esc →
   both end (`interrupted` for the turn, `interrupted by user` for the
   job).
5. Pty, cap: `!yes | head -c 20000000` is stopped at 4 MiB with the
   limit line (keep the fixture small: a 4 MiB `yes` takes <1 s).
6. Transcript untouched: after `!echo hi`, `store.listSessions`/the
   transcript shows no new message and `/cost` reports `calls 0`
   (decision 1 regression).
7. Exit: quit while `!sleep 30` runs → the process exits 0 within
   the test's window (the exit defer joined and killed it).

## Risks / open items to resolve while building

- [x] `session_alloc` is a plain arena: the shell worker uses its own
      arena, the event owns it (above). The turn's existing race is a
      separate fix (`ThreadSafeAllocator` in `main.zig`).
- [ ] `pump`'s "turn done" branch must not fire on the shell worker's
      `done` (two flags).
- [ ] The `run` exit defer joins the turn; add the shell worker.
- [ ] `.status => if (self.live == 2) tickStatus()` — with the menu
      open (live ≥ 2) a status change is skipped until the next tick;
      should be `live >= 2`. Side fix, one character; include.
- [x] `markdown.userBlock` writes the text verbatim (no markdown):
      `!ls` prints as-is.
- [ ] esc semantics when both run (above) — confirm with the operator
      that "esc interrupts both" is wanted; the alternative is a
      second flag for the shell job and "esc stops the job first, the
      turn on the second press", which needs the UI to know what was
      interrupted. Document whichever is chosen in the keys table.
